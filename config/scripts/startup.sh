#!/bin/bash
# ============================================================
# kioVisitsWebcam startup script
# Runs at boot via systemd (kioVisitsWebcam-startup.service)
#
# This file is copied from the repo (config/scripts) to ~/scripts by the
# host-sync container on every boot, so changes here reach all devices
# through git: a change takes effect from the boot after it is pulled.
# Based on miljostasjon-device's startup.sh.
# ============================================================

# Run from the directory the script lives in (resolved to absolute path)
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR" || { echo "ERROR: cannot cd into script dir"; exit 1; }
echo "Running from: $PWD"

# ------------------------------------------------------------
# TeamViewer daemon
# ------------------------------------------------------------
if ! systemctl is-active --quiet teamviewerd; then
    echo "Starting TeamViewer daemon..."
    sudo teamviewer daemon enable
    sudo teamviewer daemon start
else
    echo "TeamViewer daemon already running."
fi

# ------------------------------------------------------------
# Docker self-repair
# A power cut can leave Docker's network database with two "docker0"
# bridges; dockerd then refuses to start ("networks have same bridge name")
# and nothing runs until someone fixes it by hand. The database is
# recreated automatically, so removing it is safe.
# ------------------------------------------------------------
ensure_docker() {
    systemctl is-active --quiet docker && return 0
    sudo systemctl start docker && sleep 3
    systemctl is-active --quiet docker && return 0

    if sudo journalctl -u docker -b --no-pager | grep -q "networks have same bridge name"; then
        echo "Docker network state is corrupt; resetting it."
        sudo systemctl stop docker.socket docker.service
        sudo rm -f /var/lib/docker/network/files/local-kv.db
        sudo systemctl reset-failed docker
        sudo systemctl start docker
    fi
    systemctl is-active --quiet docker || echo "ERROR: Docker is not running."
}

# ------------------------------------------------------------
# Load configuration (REPO_NAME, REPO_URL, DEVICE_ID, ...)
# ------------------------------------------------------------
config_path="./scripts/config.sh"
fallback_config_path="./config.sh"

if [ -f "$config_path" ]; then
    # shellcheck disable=SC1090
    . "$config_path"
    echo "Loaded configuration from $config_path"
elif [ -f "$fallback_config_path" ]; then
    # shellcheck disable=SC1090
    . "$fallback_config_path"
    echo "Loaded configuration from $fallback_config_path"
else
    echo "ERROR: Configuration file not found in either path."
    exit 1
fi

# ------------------------------------------------------------
# Load env files (secrets)
# NOTE: env files live in the user's home directory, one level
# above this script (~/dev.env, ~/prod.env), not inside ~/scripts.
# ------------------------------------------------------------
set_env_variables() {
    local env_file=$1
    if [ -f "$env_file" ]; then
        echo "Setting environment variables from $env_file"
        set -a
        # shellcheck disable=SC1090
        source "$env_file"
        set +a
    else
        echo "WARNING: Environment file $env_file not found."
    fi
}

set_env_variables '../dev.env'
set_env_variables '../prod.env'

# Sanity check: warn loudly if the variables compose.yml needs are empty.
if [ -z "${PROD_API_GATEWAY_CAMERA_KEY:-}" ] || [ -z "${PROD_API_GATEWAY_CAMERA_URL:-}" ] \
    || [ -z "${PROD_API_GATEWAY_SENSOR_KEY:-}" ] || [ -z "${PROD_API_GATEWAY_SENSOR_URL:-}" ]; then
    echo "WARNING: PROD_API_GATEWAY_* camera or sensor variables are empty. Check ../prod.env."
fi

# ------------------------------------------------------------
# Git: clone if missing, fetch, pull
# ------------------------------------------------------------
BRANCH="${REPO_BRANCH:-main}"

# Older images cloned the repo into ~/<repo> instead of ~/scripts/<repo>.
# Reuse that clone if present, so those devices are not re-cloned.
if [ ! -d "$REPO_NAME/.git" ] && [ -d "../$REPO_NAME/.git" ]; then
    REPO_NAME="../$REPO_NAME"
fi

# Clone if the repo doesn't exist yet. On first boot the network may not be
# ready (Wi-Fi still connecting), so try for a few minutes. If it still fails,
# exit with an error: systemd starts this script again (Restart=on-failure).
if [ ! -d "$REPO_NAME/.git" ]; then
    for attempt in 1 2 3 4 5 6 7 8 9 10; do
        echo "Cloning $REPO_URL (branch $BRANCH), attempt $attempt..."
        rm -rf "$REPO_NAME"
        if git clone --branch "$BRANCH" "$REPO_URL" "$REPO_NAME"; then
            break
        fi
        sleep 30
    done
    if [ ! -d "$REPO_NAME/.git" ]; then
        echo "ERROR: git clone failed; systemd will try again."
        exit 1
    fi
fi

REPO_PATH="$(realpath "$REPO_NAME")"

# Whitelist the repo for ALL users (writes to /etc/gitconfig).
# Without this, 'git fetch' silently fails when systemd runs the script as
# root and the repo is owned by the regular user (or vice versa).
git config --system --add safe.directory "$REPO_PATH" 2>/dev/null || true

cd "$REPO_PATH" || { echo "ERROR: cannot cd into $REPO_PATH"; exit 1; }

echo "Currently at: $(git rev-parse --short HEAD) — $(git log -1 --format=%s)"

# Remove stale lock files left by a git process killed mid-operation
# (power loss, reboot). Nothing else runs git at boot, and a leftover
# lock makes every later fetch/pull fail, so the device stops updating.
find .git -maxdepth 4 -name '*.lock' -mmin +5 -print -delete 2>/dev/null || true

# Follow the checked-out branch, so a test device can track e.g. a test
# branch. New clones are on main. REPO_BRANCH overrides; a detached HEAD
# falls back to main.
if [ -z "${REPO_BRANCH:-}" ]; then
    CURRENT_BRANCH="$(git symbolic-ref --short -q HEAD || true)"
    BRANCH="${CURRENT_BRANCH:-main}"
fi
echo "Tracking branch: $BRANCH"

# Local edits block 'git pull' and the device silently stays on old code.
# Say so in the log.
if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
    echo "WARNING: local changes in $REPO_PATH may block updates:"
    git status --short --untracked-files=no | head -10
fi

# Fetch — intentionally NOT --quiet so failures appear in journalctl
UPDATED=0
if ! git fetch origin "$BRANCH"; then
    echo "WARNING: git fetch failed; running existing version without update."
elif [ "$(git rev-parse HEAD)" = "$(git rev-parse "origin/$BRANCH")" ]; then
    echo "Already up to date at $(git rev-parse --short HEAD)."
else
    echo "New commits on origin/$BRANCH: $(git rev-parse --short HEAD) -> $(git rev-parse --short "origin/$BRANCH")"
    if git pull --ff-only origin "$BRANCH"; then
        UPDATED=1
        echo "Now at: $(git rev-parse --short HEAD) — $(git log -1 --format=%s)"
    else
        echo "ERROR: git pull --ff-only failed (local changes or non-fast-forward). Manual fix needed."
    fi
fi

# ------------------------------------------------------------
# Host config (Wi-Fi power save off, capped journal, startup service
# waits for network and retries). Idempotent; reaches all devices via git.
# ------------------------------------------------------------
if [ -f config/host/apply_host_config.sh ]; then
    sudo bash config/host/apply_host_config.sh || echo "WARNING: host config failed."
fi

ensure_docker

# Build when the checked-out commit differs from the last successful build,
# not only after a pull here: a manual branch switch must also get a fresh
# image. No --pull: a new base image would force a full rebuild at boot.
BUILT_STAMP=".git/kiovisitswebcam-built-commit"
if [ "$UPDATED" = 1 ] || [ "$(cat "$BUILT_STAMP" 2>/dev/null)" != "$(git rev-parse HEAD)" ]; then
    echo "Code differs from last build; rebuilding."
    # Build first, then recreate: if the build fails, the old container
    # keeps running.
    if sudo -E docker compose build; then
        git rev-parse HEAD > "$BUILT_STAMP"
        sudo -E docker compose up -d --force-recreate --remove-orphans
    else
        echo "ERROR: docker compose build failed; keeping the old image."
    fi
fi

# ------------------------------------------------------------
# Image health check
# A power cut while Docker writes an image can leave files in it empty
# (0 bytes). The app then exits at once and restarts forever without
# sending data, while git shows nothing wrong (seen on a miljostasjon).
# Compare the app files in the image with the repo and import the
# libraries the app needs; if that fails, rebuild from scratch.
# Only when the image was built from this commit, and at most one
# from-scratch rebuild per commit.
# ------------------------------------------------------------
APP_IMAGE="kiovisitswebcam-device-prod"
BASE_IMAGE="python:3.11-bookworm"
SCRATCH_STAMP=".git/kiovisitswebcam-scratch-rebuild-commit"
# LC_ALL=C: host and container have different locales and sort differently.
LIST_APP_FILES="find . -type f -not -path '*/__pycache__/*' | LC_ALL=C sort | xargs md5sum"

image_problem() {
    local on_host in_image
    on_host="$(cd main && sh -c "$LIST_APP_FILES")"
    in_image="$(sudo docker run --rm --entrypoint sh "$APP_IMAGE" -c \
        "cd /usr/src/app && $LIST_APP_FILES" 2>/dev/null)" \
        || { echo "cannot list app files in the image"; return; }
    if [ "$in_image" != "$on_host" ]; then
        echo "app files differ from the repo:"
        diff <(echo "$on_host") <(echo "$in_image") | grep '^[<>]' | head -5
        return
    fi
    sudo docker run --rm --entrypoint python3 "$APP_IMAGE" -c \
        'import numpy, cv2, serial, requests, dateutil; assert numpy.__version__' \
        >/dev/null 2>&1 || echo "python libraries fail to import"
}

PROBLEM=""
if [ "$(cat "$BUILT_STAMP" 2>/dev/null)" = "$(git rev-parse HEAD)" ] \
    && sudo docker image inspect "$APP_IMAGE" >/dev/null 2>&1; then
    PROBLEM="$(image_problem)"
fi
if [ -n "$PROBLEM" ] && [ "$(cat "$SCRATCH_STAMP" 2>/dev/null)" = "$(git rev-parse HEAD)" ]; then
    echo "ERROR: app image check failed again after a from-scratch rebuild; not rebuilding again: $PROBLEM"
elif [ -n "$PROBLEM" ]; then
    echo "WARNING: app image is damaged ($PROBLEM); rebuilding from scratch."
    git rev-parse HEAD > "$SCRATCH_STAMP"
    rm -f "$BUILT_STAMP"
    sudo -E docker compose down --remove-orphans || true
    sudo docker image rm -f "$APP_IMAGE" "$BASE_IMAGE" || true
    sudo docker builder prune -f
    if sudo -E docker compose build --pull --no-cache; then
        git rev-parse HEAD > "$BUILT_STAMP"
    fi
fi

sudo -E docker compose up -d --remove-orphans

# ------------------------------------------------------------
# Remove the old daily-reboot cron job. Older images added
# "0 2 * * * /sbin/shutdown -r now" to the user's crontab; it never worked
# (non-root). Devices are power-cycled via remote relays instead.
# ------------------------------------------------------------
CRON_USER="$(stat -c %U "$SCRIPT_DIR")"
for u in "$CRON_USER" root; do
    if sudo crontab -u "$u" -l 2>/dev/null | grep -q '/sbin/shutdown -r now'; then
        sudo crontab -u "$u" -l 2>/dev/null | grep -v '/sbin/shutdown -r now' | sudo crontab -u "$u" -
        echo "Removed daily-reboot cron job for $u."
    fi
done

# ------------------------------------------------------------
# Docker auto-cleanup (safe, cache-friendly)
# ------------------------------------------------------------
echo "Running docker cleanup..."

# Always: cheap cleanups
sudo docker image prune -f                                  # dangling images
sudo docker container prune -f --filter "until=720h"        # stopped >30d

DOCKER_DIR="${DOCKER_DIR:-/var/lib/docker}"
FREE_MB=$(df -Pm "$DOCKER_DIR" | awk 'NR==2{print $4}')
THRESHOLD_MB=3072                                           # 3 GB threshold

echo "Free space at $DOCKER_DIR: ${FREE_MB:-unknown}MB (threshold: ${THRESHOLD_MB}MB)"

if [ "${FREE_MB:-0}" -lt "$THRESHOLD_MB" ]; then
    echo "Low disk space — running aggressive prune (>30d only)."
    sudo docker image prune -a -f --filter "until=720h"
    sudo docker builder prune -f --filter "until=720h"
    sudo docker network prune -f
fi

if [ "$(date +%d)" = "01" ]; then
    echo "Monthly housekeeping prune."
    sudo docker image prune -a -f --filter "until=720h"
    sudo docker builder prune -f --filter "until=720h"
fi

echo "Startup complete."
