#!/bin/sh
# Runs in the host-sync container (see docker-compose.yml) every time
# startup.sh runs `docker compose up`, that is on every boot.
#
# Copies config/scripts from the repo to ~/scripts on the host, so changes
# to startup.sh and the other scripts reach all devices via git, without
# writing a new card. Copied from miljostasjon-device.
#
# Mounts:
#   /repo_scripts      <- config/scripts in the repo (read-only)
#   /repo_parent       <- the folder the repo lives in (..)
#   /repo_grandparent  <- the folder above that (../..)
#
# The repo lives in two places depending on the image's age:
#   newer: ~/scripts/kioVisitsWebcam-device -> parent = ~/scripts, grandparent = ~
#   older: ~/kioVisitsWebcam-device         -> parent = ~,         scripts = ~/scripts

set -eu

SRC=/repo_scripts
PARENT=/repo_parent
GRANDPARENT=/repo_grandparent

if [ ! -f "$PARENT/kioVisitsWebcam-device/docker-compose.yml" ]; then
    echo "Repo not found where expected; skipping sync."
    exit 0
fi

if [ -f "$PARENT/startup.sh" ]; then
    HOME_DIR=$GRANDPARENT
    SCRIPTS_DIR=$PARENT
elif [ -f "$PARENT/scripts/startup.sh" ]; then
    HOME_DIR=$PARENT
    SCRIPTS_DIR="$PARENT/scripts"
else
    echo "startup.sh not found next to or below the repo; skipping sync."
    exit 0
fi

OWNER=$(stat -c %u:%g "$HOME_DIR")

# Copy to a temp file and move it into place (atomic). startup.sh is running
# while this happens, and bash reads the script as it goes; a plain cp over
# the file could make the running script read half-written content.
install_file() {
    src=$1
    dst_dir=$2
    mode=$3
    name=$(basename "$src")
    tmp="$dst_dir/.$name.tmp"
    # Strip Windows line endings, in case the repo was checked out on Windows
    tr -d '\r' < "$src" > "$tmp"
    chown "$OWNER" "$tmp"
    chmod "$mode" "$tmp"
    mv -f "$tmp" "$dst_dir/$name"
}

for f in "$SRC"/*; do
    [ -f "$f" ] || continue
    case "$f" in
        *.sh) install_file "$f" "$SCRIPTS_DIR" 755 ;;
        *)    install_file "$f" "$SCRIPTS_DIR" 644 ;;
    esac
done
echo "Synced config/scripts to $SCRIPTS_DIR"
