#!/bin/bash
# ==============================================================================
# Yasaboy HomeCloud Community Edition — Uninstaller
# ==============================================================================
set -euo pipefail

DRY_RUN=0
TARGET_ROOT="/"
PURGE=0
HOMECLOUD_DIR="${HOMECLOUD_DIR:-/opt/homecloud}"
HOMECLOUD_CONFIG_DIR="${HOMECLOUD_CONFIG_DIR:-/etc/homecloud}"

usage() {
    cat <<'EOF'
Usage: uninstall.sh [--root <dir>] [--purge] [--dry-run]

Removes installed HomeCloud scripts and systemd unit files from --root.
User transfer and backup data are preserved unless --purge is passed.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --root)
            TARGET_ROOT="${2:-/}"
            shift 2
            ;;
        --purge)
            PURGE=1
            shift
            ;;
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "ERROR: Unknown argument: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

TARGET_ROOT="${TARGET_ROOT%/}"
[ -z "$TARGET_ROOT" ] && TARGET_ROOT=""

UNITS=(
    "homecloud-backlight.service"
    "homecloud-display-power.service"
    "homecloud-transfer.service"
    "novnc-backend-guard.service"
    "voxl-backend-guard.service"
    "voxl-physical.service"
    "websockify-novnc.service"
    "x11vnc-physical.service"
)

echo "=== Yasaboy HomeCloud Uninstaller ==="
echo "Target Root : ${TARGET_ROOT:-/}"
echo "Purge Data  : $PURGE"
echo "Dry Run     : $DRY_RUN"

if [ "$DRY_RUN" = "1" ]; then
    echo "[DRY-RUN] Would remove unit files under ${TARGET_ROOT}/etc/systemd/system/"
    echo "[DRY-RUN] Would remove ${TARGET_ROOT}${HOMECLOUD_DIR}"
    [ "$PURGE" = "1" ] && echo "[DRY-RUN] Would purge ${TARGET_ROOT}${HOMECLOUD_CONFIG_DIR}"
    exit 0
fi

if [ -z "$TARGET_ROOT" ] && command -v systemctl >/dev/null 2>&1; then
    for unit in "${UNITS[@]}"; do
        systemctl disable --now "$unit" 2>/dev/null || true
    done
fi

for unit in "${UNITS[@]}"; do
    rm -f "${TARGET_ROOT}/etc/systemd/system/${unit}"
done

rm -rf "${TARGET_ROOT}${HOMECLOUD_DIR}"
if [ "$PURGE" = "1" ]; then
    rm -rf "${TARGET_ROOT}${HOMECLOUD_CONFIG_DIR}"
fi

if [ -z "$TARGET_ROOT" ] && command -v systemctl >/dev/null 2>&1; then
    systemctl daemon-reload
fi

echo "SUCCESS: HomeCloud uninstalled from ${TARGET_ROOT:-/}"
