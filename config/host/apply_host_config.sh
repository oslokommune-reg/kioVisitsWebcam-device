#!/bin/bash
# ============================================================
# Host configuration. Run as root:
#   sudo bash <repo>/config/host/apply_host_config.sh
#
# Idempotent: startup.sh runs it on every boot, so changes here reach all
# devices through git, also those with an older image.
#
# - Wi-Fi power save off
# - persistent but capped journal (200M), flushed less often
# - startup service waits for network and Docker, and retries on failure
# ============================================================

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HOST_DIR="$REPO_DIR/config/host"

echo "Applying host config from $REPO_DIR"

# --- Wi-Fi power save off -------------------------------------------------
if [ -d /etc/NetworkManager/conf.d ]; then
    dst=/etc/NetworkManager/conf.d/50-kiovisitswebcam-wifi-powersave-off.conf
    if ! cmp -s "$HOST_DIR/wifi-powersave-off.conf" "$dst"; then
        install -m 644 "$HOST_DIR/wifi-powersave-off.conf" "$dst"
        # Takes effect when the Wi-Fi connection is next activated (next boot);
        # no reload now, so a running connection is not interrupted.
        echo "Wi-Fi power save disabled (from next boot)"
    fi
fi

# --- Journal ----------------------------------------------------------------
mkdir -p /etc/systemd/journald.conf.d
dst=/etc/systemd/journald.conf.d/50-kiovisitswebcam.conf
if ! cmp -s "$HOST_DIR/journald-kiovisitswebcam.conf" "$dst"; then
    install -m 644 "$HOST_DIR/journald-kiovisitswebcam.conf" "$dst"
    systemctl restart systemd-journald
    journalctl --vacuum-size=200M >/dev/null 2>&1 || true
    echo "Journal persistent, capped at 200M"
fi

# --- Startup service: wait for network and Docker, retry on failure -------
# The unit name may differ between image generations; find it by ExecStart.
changed=0
for unit in $(grep -l 'scripts/startup.sh' /etc/systemd/system/*.service 2>/dev/null); do
    dropin="$unit.d/50-kiovisitswebcam.conf"
    mkdir -p "$unit.d"
    if ! cmp -s "$HOST_DIR/startup-dropin.conf" "$dropin"; then
        install -m 644 "$HOST_DIR/startup-dropin.conf" "$dropin"
        changed=1
    fi
done
if [ "$changed" = 1 ]; then
    systemctl daemon-reload
    echo "Startup service now waits for network and retries on failure"
fi

echo "Host config applied."
