#!/bin/bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

export HOMECLOUD_DIR="$TMP_DIR/src/opt/homecloud"
export HOMECLOUD_CONFIG_DIR="$TMP_DIR/src/etc/homecloud"
export HOMECLOUD_BACKUP_ISOLATED=1
BACKUP_OUT="$TMP_DIR/backups"
RESTORE_ROOT="$TMP_DIR/restored"

mkdir -p "$HOMECLOUD_DIR/scripts" "$HOMECLOUD_CONFIG_DIR"
printf 'hello-homecloud-app\n' > "$HOMECLOUD_DIR/scripts/sample.txt"
printf 'HOMECLOUD_LAN_IP=192.168.1.100\n' > "$HOMECLOUD_CONFIG_DIR/sample.env"

bash "$REPO_ROOT/scripts/homecloud-backup.sh" "$BACKUP_OUT" >/dev/null

ARCHIVE="$(find "$BACKUP_OUT" -maxdepth 1 -name 'homecloud-backup-*.tar.gz' | head -n 1)"
[ -n "$ARCHIVE" ] || { echo "FAIL: backup archive not created" >&2; exit 1; }
[ -f "${ARCHIVE%.tar.gz}.sha256" ] || { echo "FAIL: checksum file not created" >&2; exit 1; }

bash "$REPO_ROOT/scripts/restore.sh" --archive "$ARCHIVE" --target-root "$RESTORE_ROOT" --dry-run >/dev/null
bash "$REPO_ROOT/scripts/restore.sh" --archive "$ARCHIVE" --target-root "$RESTORE_ROOT" >/dev/null

cmp -s "$HOMECLOUD_DIR/scripts/sample.txt" "$RESTORE_ROOT${HOMECLOUD_DIR}/scripts/sample.txt"
cmp -s "$HOMECLOUD_CONFIG_DIR/sample.env" "$RESTORE_ROOT${HOMECLOUD_CONFIG_DIR}/sample.env"

# Regression: reject path traversal and unsafe symlink targets in archives
python3 - <<'PY' "$TMP_DIR/traversal.tar.gz" "$TMP_DIR/symlink.tar.gz"
import io, sys, tarfile

with tarfile.open(sys.argv[1], "w:gz") as tf:
    info = tarfile.TarInfo("../escape.txt")
    data = b"pwned"
    info.size = len(data)
    tf.addfile(info, io.BytesIO(data))

with tarfile.open(sys.argv[2], "w:gz") as tf:
    info = tarfile.TarInfo("evil_link")
    info.type = tarfile.SYMTYPE
    info.linkname = "/etc/passwd"
    tf.addfile(info)
PY

if bash "$REPO_ROOT/scripts/restore.sh" --archive "$TMP_DIR/traversal.tar.gz" --target-root "$RESTORE_ROOT" >/dev/null 2>&1; then
    echo "FAIL: traversal archive was not rejected" >&2
    exit 1
fi
if bash "$REPO_ROOT/scripts/restore.sh" --archive "$TMP_DIR/symlink.tar.gz" --target-root "$RESTORE_ROOT" >/dev/null 2>&1; then
    echo "FAIL: unsafe symlink archive was not rejected" >&2
    exit 1
fi

echo "PASS: test_backup_restore"
