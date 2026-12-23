# Read environment variable for password
echo "Setting environment variables from device.env"
set -a # Automatically export all variables
source "device.env"
set +a

SRC_IMAGE_NAME="2024-11-19-raspios-bookworm-arm64.img"

rm -f kioVisitsWebcam-pi.img
echo "Removed old image from working directory"

cp ./images/$SRC_IMAGE_NAME kioVisitsWebcam-pi.img
echo "Copied $SRC_IMAGE_NAME from ./images to working directory"


sudo sdm --customize kioVisitsWebcam-pi.img \
    --extend --xmb 2048 \
    --plugin user:"adduser=kioVisitsWebcam|password=$DEVICE_PWD" \
    --plugin user:"deluser=pi" \
    --plugin disables:"piwiz|bluetooth" \
    --plugin bootconfig:"section=[all]|arm_freq=900|arm_freq_max=900" \
    --plugin raspiconfig:"boot_behavior=B4" \
    --plugin L10n:"keymap=no|locale=en_US.UTF-8 UTF-8|timezone=Europe/Oslo" \
    --plugin graphics:"graphics=X11" \
    --plugin apps:"apps=python3,python3-pip,git|name=core" \
    --plugin copydir:"from=scripts|to=/home/kioVisitsWebcam" \
    --plugin copyfile:"from=dev.env|to=/home/kioVisitsWebcam|chmod=7" \
    --plugin copyfile:"from=prod.env|to=/home/kioVisitsWebcam|chmod=7" \
    --plugin copyfile:"from=teamviewer.env|to=/home/kioVisitsWebcam|chmod=7" \
    --plugin runatboot:"script=scripts/install_docker.sh" \
    --plugin runatboot:"script=scripts/install_teamviewer.sh|sudoswitches=-H|output=/var/log/install_teamviewer.log" \
    --plugin runatboot:"script=scripts/bootstrap.sh|user=kioVisitsWebcam|sudoswitches=-H|output=/var/log/bootstrap.log" \
    --expand-root \
    --regen-ssh-host-keys \
    --restart

# Pi Imager changes the PARTUUID in the MBR but does not update fstab.
# The UUID sits in the file system and is kept by Pi Imager, so use that.
# (From miljostasjon-device.)
echo "Converting fstab from PARTUUID to UUID..."
LOOP_FIX=$(sudo losetup --show -fP kioVisitsWebcam-pi.img)
BOOT_UUID=$(sudo blkid -s UUID -o value "${LOOP_FIX}p1")
ROOT_UUID=$(sudo blkid -s UUID -o value "${LOOP_FIX}p2")
sudo mkdir -p /mnt/fstab_fix
sudo mount "${LOOP_FIX}p2" /mnt/fstab_fix
sudo sed -i \
    -e "s|PARTUUID=[a-f0-9]\{8\}-01|UUID=${BOOT_UUID}|" \
    -e "s|PARTUUID=[a-f0-9]\{8\}-02|UUID=${ROOT_UUID}|" \
    /mnt/fstab_fix/etc/fstab
echo "fstab updated:"
cat /mnt/fstab_fix/etc/fstab
sudo umount /mnt/fstab_fix
sudo losetup -d "${LOOP_FIX}"
