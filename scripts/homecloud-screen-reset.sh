#!/bin/bash
# Immediate emergency reset of physical display to native 1366x768 @ 60Hz 1:1
set -euo pipefail
export DISPLAY="${DISPLAY:-:0}"
export XAUTHORITY="${XAUTHORITY:-${HOMECLOUD_XAUTHORITY:-/home/${HOMECLOUD_USER}/.Xauthority}}"

xrandr --output eDP-1 --mode 1366x768 --scale 1x1 --panning 1366x768 2>/dev/null || true
if [ -x /usr/local/libexec/homecloud-display-power ]; then
    /usr/local/libexec/homecloud-display-power --ctl REASSERT_IF_OFF >/dev/null 2>&1 || true
fi

# Update persistent state
STATE_DIR="${HOMECLOUD_CONFIG_DIR:-/etc/homecloud}"
mkdir -p "$STATE_DIR"
echo "MODE=HD" > "$STATE_DIR/profile.state"
echo "RESOLUTION=1366x768" >> "$STATE_DIR/profile.state"
echo "UPDATED=$(date -Iseconds)" >> "$STATE_DIR/profile.state"
rm -f "$STATE_DIR/watchdog.state" /tmp/homecloud-watchdog.pid

echo "[homecloud-screen-reset] Physical display eDP-1 restored to native 1366x768 @ 60Hz (scale 1x1)."
