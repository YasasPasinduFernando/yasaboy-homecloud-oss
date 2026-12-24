#!/bin/bash
# Emergency restoration of Linux Workstation LCD backlight & display power
set -euo pipefail

BACKLIGHT_DIR="/sys/class/backlight/intel_backlight"
SAVED_RUN="/run/homecloud-display/saved_brightness"
SAVED_PERSIST="/var/lib/homecloud/last_brightness"
SAVED_LEGACY="/run/homecloud-backlight.saved"

if [ ! -d "$BACKLIGHT_DIR" ]; then
    echo "Error: Backlight directory $BACKLIGHT_DIR not found." >&2
    exit 1
fi

MAX=$(cat "$BACKLIGHT_DIR/max_brightness" 2>/dev/null || echo 7500)
TARGET=""

for sf in "$SAVED_RUN" "$SAVED_PERSIST" "$SAVED_LEGACY"; do
    if [ -r "$sf" ]; then
        cand=$(cat "$sf" 2>/dev/null || true)
        if [ -n "$cand" ] && [ "$cand" -gt 0 ] 2>/dev/null; then
            TARGET="$cand"
            break
        fi
    fi
done

if [ -z "$TARGET" ] || [ "$TARGET" -le 0 ] 2>/dev/null; then
    TARGET=$(( MAX / 2 ))
fi

if [ -w "$BACKLIGHT_DIR/bl_power" ]; then
    echo 0 > "$BACKLIGHT_DIR/bl_power" 2>/dev/null || true
elif command -v sudo >/dev/null 2>&1; then
    echo 0 | sudo tee "$BACKLIGHT_DIR/bl_power" >/dev/null 2>&1 || true
fi

if [ -w "$BACKLIGHT_DIR/brightness" ]; then
    echo "$TARGET" > "$BACKLIGHT_DIR/brightness"
elif command -v sudo >/dev/null 2>&1; then
    echo "$TARGET" | sudo tee "$BACKLIGHT_DIR/brightness" >/dev/null 2>&1 || true
fi

if [ -x ${HOMECLOUD_BIN_DIR:-/usr/local/bin}/homecloud-dpms-restore ]; then
    DISPLAY="${DISPLAY:-:0}" XAUTHORITY="${XAUTHORITY:-${HOMECLOUD_XAUTHORITY:-/home/${HOMECLOUD_USER}/.Xauthority}}" \
        ${HOMECLOUD_BIN_DIR:-/usr/local/bin}/homecloud-dpms-restore >/dev/null 2>&1 || true
fi

echo "[homecloud-backlight-restore] LCD backlight restored to $TARGET (max $MAX, bl_power=0)."
