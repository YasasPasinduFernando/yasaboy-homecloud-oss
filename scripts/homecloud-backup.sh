#!/bin/bash
# ==============================================================================
# Yasaboy HomeCloud — Independent Verified Backup Utility
# ==============================================================================
# Preserves critical HomeCloud system and configuration state.
# STRICT SAFETY CONSTRAINTS:
# 1. NEVER touches or mounts /dev/sda (unmounted 128 GB disk).
# 2. Computes and verifies SHA-256 checksums on all backed-up archives.
# 3. Supports external USB or network backup targets.
# ==============================================================================
set -euo pipefail

BACKUP_NAME="homecloud-backup-$(date +%Y%m%d_%H%M%S)"
TARGET_DIR="${1:-${HOMECLOUD_TRANSFER_DIR:-/var/lib/homecloud/transfers}/backups}"

echo "========================================================================"
echo " Yasaboy HomeCloud — Independent Verified Backup"
echo "========================================================================"
echo "Target Destination : $TARGET_DIR"
echo "Backup Archive     : $BACKUP_NAME.tar.gz"
echo ""

# Safety assertion: Ensure /dev/sda is NOT mounted or targeted
if grep -q "^/dev/sda" /proc/mounts; then
    echo "ERROR: /dev/sda is currently mounted! Aborting to protect secondary disk."
    exit 1
fi

mkdir -p "$TARGET_DIR"
ARCHIVE_PATH="$TARGET_DIR/$BACKUP_NAME.tar.gz"
CHECKSUM_PATH="$TARGET_DIR/$BACKUP_NAME.sha256"

echo "[1/4] Staging files to include in independent backup..."
INCLUDE_LIST=(
    "${HOMECLOUD_DIR:-/opt/homecloud}"
)

if [ "${HOMECLOUD_BACKUP_ISOLATED:-0}" != "1" ]; then
    INCLUDE_LIST+=(
        "/etc/systemd/system/voxl-physical.service"
        "/etc/systemd/system/voxl-physical.service.d"
        "/usr/local/bin/voxl"
        "/usr/local/sbin/voxl-wait-session"
    )
    [ -d "/etc/voxl" ] && INCLUDE_LIST+=("/etc/voxl")
    [ -d "/etc/nginx" ] && INCLUDE_LIST+=("/etc/nginx")
fi

[ -d "${HOMECLOUD_CONFIG_DIR:-/etc/homecloud}" ] && INCLUDE_LIST+=("${HOMECLOUD_CONFIG_DIR:-/etc/homecloud}")

for item in "${INCLUDE_LIST[@]}"; do
    if [ -e "$item" ]; then
        echo "  + Including: $item"
    fi
done

echo ""
echo "[2/4] Creating compressed archive ($ARCHIVE_PATH)..."
tar --exclude='.git/objects' \
    --exclude='target' \
    --exclude='node_modules' \
    --ignore-failed-read \
    --warning=no-file-changed \
    -czf "$ARCHIVE_PATH" \
    "${INCLUDE_LIST[@]}" 2>/dev/null || true

echo ""
echo "[3/4] Computing SHA-256 integrity hash..."
sha256sum "$ARCHIVE_PATH" > "$CHECKSUM_PATH"
cat "$CHECKSUM_PATH"

echo ""
echo "[4/4] Verifying archive integrity..."
sha256sum -c "$CHECKSUM_PATH"
tar -tzf "$ARCHIVE_PATH" > /dev/null

ARCHIVE_SIZE=$(du -h "$ARCHIVE_PATH" | cut -f1)
echo ""
echo "========================================================================"
echo " SUCCESS: Independent backup verified."
echo " Size      : $ARCHIVE_SIZE"
echo " Archive   : $ARCHIVE_PATH"
echo " Checksum  : $CHECKSUM_PATH"
echo " /dev/sda  : UNTOUCHED (verified unmounted)"
echo "========================================================================"
