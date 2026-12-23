# Script for posting input from camera or sensor to AWS via API
# Universal for all stations and sensors
# Edit variables in config.py and see readme file
#
# Sensor data: each visit is appended to local queue files (PROD, PROD_OLD and,
# if configured, DEV) in the persistent storage. A background thread uploads
# them, oldest first, and removes a line only after the API has answered 200.
# A network outage therefore never stops the counting: visits wait in the queue
# and are uploaded when the network is back. Every HTTP call has a timeout, so
# a dead connection can not hang the main loop.
#
# Logs go to stdout (docker logs prod / journalctl CONTAINER_NAME=prod).
# If the script stops (unhandled error, sensor unplugged), it exits and Docker
# restarts the container (restart: always).

import os
import sys
import time
import json
import threading
import serial
from datetime import datetime
from dateutil import tz
import requests

from config import *
from module.utils.logger import setup_custom_logger  # same import style as miljøstasjon

# --------------------
# Logger
# --------------------
log = setup_custom_logger("kioWebcamVisits")

# --------------------
# Working directory (docker-safe)
# --------------------
DEFAULT_WORKDIR = "/home/pi/Desktop"
WORKDIR = os.getenv("WORKDIR", DEFAULT_WORKDIR)

try:
    os.makedirs(WORKDIR, exist_ok=True)
    os.chdir(WORKDIR)
except Exception:
    # If this fails, we still continue (but file queue/pictures might fail)
    log.exception("Could not set WORKDIR to %s", WORKDIR)

# --------------------
# Config init
# --------------------
device = DeviceConfig()
common = CommonConfig()
device_name = device.device_name
device_class = get_device_class(device_name)

# Get attributes from config file
width = int(common.picture_width)
height = int(common.picture_height)
crop_width = int(common.crop_width)
crop_height = int(common.crop_height)

picture_title = str(device_class.picture_title)
open_hour = int(device_class.open_hour)
close_hour = int(device_class.close_hour)
open_hour_weekend = int(device_class.open_hour_weekend)
close_hour_weekend = int(device_class.close_hour_weekend)
station_id = int(device_class.station_id)
sensor_id = str(device_class.sensor_id)
device_id = device_class.device_id
enable_double_sensor = device_class.enable_double_sensor
plassering_id = device_class.plassering_id
public_picture_name = device_class.public_picture_name
enable_camera = int(device_class.enable_camera)
enable_sensor = int(device_class.enable_sensor)
enable_blur = device_class.enable_blur


def env_required(name: str) -> str:
    v = os.getenv(name)
    if v is None or v == "":
        raise RuntimeError(f"Mangler miljøvariabel: {name}")
    return v


# --------------------
# AWS/API config from env
# --------------------
# PROD required
lifesignal_api_key_prod = env_required("PROD_API_GATEWAY_LIFESIGNAL_KEY")
lifesignal_api_url_prod = env_required("PROD_API_GATEWAY_LIFESIGNAL_URL")

sensor_api_key_prod = env_required("PROD_API_GATEWAY_SENSOR_KEY")
sensor_api_url_prod = env_required("PROD_API_GATEWAY_SENSOR_URL")

# PROD_OLD required
sensor_api_key_prod_old = env_required("OLD_PROD_API_GATEWAY_SENSOR_KEY")
sensor_api_url_prod_old = env_required("OLD_PROD_API_GATEWAY_SENSOR_URL")

camera_api_key_prod = env_required("PROD_API_GATEWAY_CAMERA_KEY")
camera_api_url_prod = env_required("PROD_API_GATEWAY_CAMERA_URL")

# DEV optional
sensor_api_key_dev = os.getenv("DEV_API_GATEWAY_SENSOR_KEY")
sensor_api_url_dev = os.getenv("DEV_API_GATEWAY_SENSOR_URL")

# --------------------
# Upload settings
# --------------------
UPLOAD_INTERVAL_S = 30  # retry interval while entries are waiting
OUTAGE_LOG_EVERY_S = 600  # during an outage, log a reminder this often
HTTP_TIMEOUT = (5, 15)  # (connect, read) seconds for sensor uploads and lifesignal
PICTURE_TIMEOUT = (5, 60)  # (connect, read) seconds for picture uploads

# Queue file and API per environment
QUEUES = {
    "PROD": (
        os.path.join(WORKDIR, "sensor_data_prod.json"),
        sensor_api_key_prod,
        sensor_api_url_prod,
    ),
    "PROD_OLD": (
        os.path.join(WORKDIR, "sensor_data_prod_old.json"),
        sensor_api_key_prod_old,
        sensor_api_url_prod_old,
    ),
}
if sensor_api_key_dev and sensor_api_url_dev:
    QUEUES["DEV"] = (
        os.path.join(WORKDIR, "sensor_data_dev.json"),
        sensor_api_key_dev,
        sensor_api_url_dev,
    )

queue_lock = threading.Lock()  # guards the queue files (main thread appends, uploader rewrites)
upload_wakeup = threading.Event()  # set by the main thread to upload at once after a visit
upload_state = {}  # env -> {'since': outage start or None, 'last_log': time}


# --------------------
# Local variables
# --------------------
hours = 0
minutes = 0
seconds = 0
old_minutes = 0
station_status = 0
day = 0
timestamp = 0
prev_minute_picture = 0
prev_minute_lifesignal = 0
date = ""
sensor_timestamp = ""


# --------------------
# Common functions for web camera and sensor
# --------------------
def stop_script(reason):
    """Exit so Docker restarts the container (restart: always). A fresh start
    also reopens the serial ports and the camera."""
    log.error("Stopping script, Docker will restart it: %s", reason)
    time.sleep(30)
    sys.exit(1)


def update_time_date():
    global date, day, hours, minutes, timestamp, sensor_timestamp

    oslo = tz.gettz("Europe/Oslo")
    now = datetime.now(oslo)

    date = now.strftime("%a-%d-%m-%Y")
    day = now.strftime("%a")
    hours = now.hour
    minutes = now.minute
    timestamp = now.strftime("%H:%M:%S")
    sensor_timestamp = now.strftime("%Y%m%dT%H%M%S%z")


def check_opening_hours():
    global station_status

    if day in ["Mon", "Tue", "Wed", "Thu"]:
        station_status = 0 if (hours < open_hour or hours > close_hour) else 1
    elif day in ["Fri", "Sat"]:
        station_status = (
            0 if (hours < open_hour_weekend or hours > close_hour_weekend) else 1
        )
    elif day == "Sun":
        station_status = 0


def print_status():
    global old_minutes

    if minutes != old_minutes:
        check_opening_hours()

        if station_status == 0:
            log.info("%s Station closed", timestamp)
        else:
            log.info("%s Station open", timestamp)

        old_minutes = minutes


# --------------------
# Webcam functions
# --------------------
def take_picture():
    """Take, blur and upload one picture. Errors are logged and the next
    picture is tried at the next 10-minute mark."""
    log.info("Taking picture...")
    picture_name = None
    try:
        ts = datetime.now().strftime("%Y%m%dT%H%M%S")
        picture_name = "station_id_{}_{}.jpg".format(station_id, ts)
        title_timestamp = str(datetime.now().strftime("%H:%M"))

        executor = (
            "fswebcam -d /dev/video0 -r "
            + str(width)
            + "x"
            + str(height)
            + "  --set 'Focus, Auto'=False --set 'Focus (absolute)'=2 "
            + "--top-banner --banner-colour '#034B45' --line-colour '#034B45' "
            + "--text-colour '#FFFFFF' --font 'sans:18' --no-shadow --list-controls "
            + "--crop "
            + str(crop_width)
            + "x"
            + str(crop_height)
            + " --title "
            + picture_title
            + title_timestamp
            + " --timestamp 'Oppdater nettsiden hvis bildet er gammelt' "
            + "--jpeg 50 -S 40 "
            + picture_name
        )

        os.system(executor)

        if not os.path.isfile(picture_name):
            log.error("fswebcam did not save %s (camera missing?)", picture_name)
            return
        log.info("File %s is saved.", picture_name)

        if enable_blur == 1:
            add_blur(picture_name)

        post_picture_reg_prod(picture_name)

    except Exception:
        log.exception("Error while taking or uploading picture")
    finally:
        if picture_name and os.path.isfile(picture_name):
            delete_picture(picture_name)


def add_blur(picture_name):
    log.info("Adding blur...")
    response = blur(picture_name)
    log.info("%s", response)


def delete_picture(picture_name):
    os.remove(picture_name)
    log.info("File deleted from Raspberry Pi: %s", picture_name)


def post_picture_reg_prod(picture_name):
    headers = {"x-api-key": camera_api_key_prod, "Content-Type": "image/jpeg"}
    log.info("Posting picture to REG AWS Prod: %s", picture_name)
    url = camera_api_url_prod + public_picture_name
    with open(picture_name, "rb") as payload:
        response = requests.request(
            "PUT", url, headers=headers, data=payload, timeout=PICTURE_TIMEOUT
        )
    log.info("Reply from REG AWS Prod: %s %s", response.status_code, response.text)


# --------------------
# Sensor functions
# --------------------
def check_sensor():
    # Read the serial port also when the station is closed, so bytes do not pile
    # up and get counted as one visit at opening time.
    if ser_bytes_1.in_waiting > 0:
        ser_bytes_1.read(ser_bytes_1.in_waiting).decode("utf-8", errors="replace")

        if station_status == 1:
            save_visit("Main sensor")
        else:
            log.info("Visitor outside opening hours main sensor (not counted)")

    if enable_double_sensor == 1:
        if ser_bytes_2.in_waiting > 0:
            ser_bytes_2.read(ser_bytes_2.in_waiting).decode("utf-8", errors="replace")

            if station_status == 1:
                save_visit("Second sensor")
            else:
                log.info("Visitor outside opening hours secondary sensor (not counted)")


def save_visit(sensor):
    """Append the visit to every queue file. No network here: this never blocks counting."""
    data = {
        "tidspunkt": sensor_timestamp,
        "sensorId": sensor_id,
        "stasjonId": station_id,
        "plasseringId": plassering_id,
    }
    line = json.dumps(data) + "\n"
    with queue_lock:
        for env in QUEUES:
            with open(QUEUES[env][0], "a") as file:
                file.write(line)
                file.flush()
                os.fsync(file.fileno())
    log.info("Visit registered (%s): %s", sensor, data)
    upload_wakeup.set()


def queued_count(env):
    try:
        with queue_lock, open(QUEUES[env][0], "r") as file:
            return sum(1 for line in file if line.strip())
    except FileNotFoundError:
        return 0


def is_outage_status(status_code):
    # Answers that mean "try again later" rather than "this entry is wrong"
    return status_code >= 500 or status_code in (403, 408, 429)


def upload_queue(env):
    """Upload one queue file, oldest first. Stops at the first network error or
    outage answer; entries are removed only after the API has answered 200."""
    file_name, api_key, api_url = QUEUES[env]

    with queue_lock:
        try:
            with open(file_name, "r") as file:
                lines = file.readlines()
        except FileNotFoundError:
            lines = []

    headers = {"Content-Type": "application/json", "x-api-key": api_key}
    kept = []  # entries the API rejected (not an outage): kept and tried again later
    scanned = 0  # lines at the start of the file that have been handled
    sent = 0
    error = None

    for line in lines:
        if not line.strip():
            scanned += 1
            continue
        if not line.endswith("\n"):
            line += "\n"
        try:
            data_json = json.dumps(json.loads(line), ensure_ascii=False).encode("utf8")
        except ValueError:
            log.error(
                "%s: unreadable line in queue moved to %s.corrupt: %r",
                env,
                file_name,
                line[:200],
            )
            with open(file_name + ".corrupt", "a") as bad:
                bad.write(line)
            scanned += 1
            continue

        try:
            response = requests.post(
                api_url, headers=headers, data=data_json, timeout=HTTP_TIMEOUT
            )
        except requests.RequestException as e:
            error = "{}: {}".format(type(e).__name__, e)
            break

        if response.status_code == 200:
            sent += 1
        elif is_outage_status(response.status_code):
            error = "HTTP {} {}".format(response.status_code, response.text[:200])
            break
        else:
            log.warning(
                "%s: API rejected entry, keeping it in queue: HTTP %s %s %s",
                env,
                response.status_code,
                response.text[:200],
                data_json,
            )
            kept.append(line)
        scanned += 1

    remaining = len([l for l in lines if l.strip()])
    if scanned:
        # Rewrite the file: rejected entries + everything not handled yet, including
        # visits appended by the main thread while we were uploading.
        with queue_lock:
            with open(file_name, "r") as file:
                current = file.readlines()
            rest = kept + current[scanned:]
            tmp_name = file_name + ".tmp"
            with open(tmp_name, "w") as file:
                file.writelines(rest)
                file.flush()
                os.fsync(file.fileno())
            os.replace(tmp_name, file_name)
        remaining = len([l for l in rest if l.strip()])

    state = upload_state.setdefault(env, {"since": None, "last_log": 0.0})
    now = time.monotonic()
    if error:
        if state["since"] is None:
            state["since"] = now
            state["last_log"] = now
            log.warning(
                "%s: upload failed, %d visits kept in queue, retrying every %d s: %s",
                env,
                remaining,
                UPLOAD_INTERVAL_S,
                error,
            )
        elif now - state["last_log"] >= OUTAGE_LOG_EVERY_S:
            state["last_log"] = now
            log.warning(
                "%s: still no upload after %d min, %d visits in queue: %s",
                env,
                (now - state["since"]) // 60,
                remaining,
                error,
            )
    else:
        if state["since"] is not None:
            log.info(
                "%s: upload works again after %d min, uploaded %d, %d left in queue",
                env,
                (now - state["since"]) // 60,
                sent,
                remaining,
            )
            state["since"] = None
        elif sent:
            log.info("%s: uploaded %d, %d left in queue", env, sent, remaining)


def uploader_loop():
    log.info("Uploader started, retry interval %d s", UPLOAD_INTERVAL_S)
    while True:
        upload_wakeup.wait(UPLOAD_INTERVAL_S)
        upload_wakeup.clear()
        for env in QUEUES:
            try:
                upload_queue(env)
            except Exception:
                log.exception("%s: unexpected error in uploader (will retry)", env)


# --------------------
# Lifesignal (currently not sent, see main loop)
# --------------------
def send_lifesignal_prod():
    try:
        payload = json.dumps({"sensor_id": device_id})
        headers = {
            "x-api-key": lifesignal_api_key_prod,
            "Content-Type": "application/json",
        }
        log.info("Posting lifesignal to REG AWS Prod: %s", payload)
        response = requests.request(
            "POST",
            lifesignal_api_url_prod,
            headers=headers,
            data=payload,
            timeout=HTTP_TIMEOUT,
        )
        log.info("Reply from REG AWS Prod: %s", response.text)
    except Exception as e:
        log.error("Lifesignal failed: %s", e)


# --------------------
# Main
# --------------------
if __name__ == "__main__":
    update_time_date()
    check_opening_hours()
    log.info(
        "Starting program: Device name=%s | Sensor=%s | Camera=%s | Blur=%s",
        device_name,
        enable_sensor,
        enable_camera,
        enable_blur,
    )

    # Take picture at startup
    if enable_camera == 1:
        from kioGradualBlur import blur

        take_picture()

    # Open the serial port(s) first, then start the uploader, which also empties
    # anything left in the queues from before a restart.
    if enable_sensor == 1:
        prev_minute_lifesignal = minutes
        try:
            ser_bytes_1 = serial.Serial("/dev/ttyUSB0", 9600)
            if enable_double_sensor == 1:
                ser_bytes_2 = serial.Serial("/dev/ttyUSB1", 9600)
        except serial.SerialException as e:
            stop_script("cannot open sensor serial port: {}".format(e))
        for env in QUEUES:
            count = queued_count(env)
            if count:
                log.info("%s: %d visits waiting in queue from before", env, count)
        threading.Thread(target=uploader_loop, name="uploader", daemon=True).start()
        upload_wakeup.set()

    while True:
        try:
            update_time_date()
            check_opening_hours()
            print_status()

            # Lifesignal: disabled, monitoring is done by checking for data in AWS
            if minutes in [0, 6, 12, 18, 24, 30, 36, 42, 48, 54]:
                if enable_sensor == 1 and minutes != prev_minute_lifesignal:
                    prev_minute_lifesignal = minutes
                    # send_lifesignal_prod()

            if station_status == 1:
                if minutes in [0, 10, 20, 30, 40, 50] and enable_camera == 1:
                    if minutes != prev_minute_picture:
                        prev_minute_picture = minutes
                        take_picture()

            # Read sensor (also when closed, see check_sensor)
            if enable_sensor == 1:
                check_sensor()

            time.sleep(5)

        except Exception as e:
            log.exception("Unhandled error in main loop")
            stop_script(e)
