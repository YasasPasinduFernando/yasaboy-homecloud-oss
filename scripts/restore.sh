#!/bin/bash
# ==============================================================================
# Yasaboy HomeCloud Community Edition — Verified Backup Restore Utility
# ==============================================================================
set -euo pipefail

DRY_RUN=0
TARGET_ROOT="/"
ARCHIVE_PATH=""

usage() {
    cat <<'EOF'
Usage: restore.sh --archive <path/to/backup.tar.gz> [--target-root <dir>] [--dry-run]

Verifies the archive's SHA-256 checksum (if <archive>.sha256 exists) and
restores its contents into --target-root (default: /).
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --archive)
            ARCHIVE_PATH="${2:-}"
            shift 2
            ;;
        --target-root)
            TARGET_ROOT="${2:-/}"
            shift 2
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

if [ -z "$ARCHIVE_PATH" ] || [ ! -f "$ARCHIVE_PATH" ]; then
    echo "ERROR: --archive must point to an existing .tar.gz file." >&2
    exit 1
fi

CHECKSUM_PATH="${ARCHIVE_PATH%.tar.gz}.sha256"
if [ -f "$CHECKSUM_PATH" ]; then
    echo "[1/3] Verifying SHA-256 checksum..."
    (cd "$(dirname "$ARCHIVE_PATH")" && sha256sum -c "$(basename "$CHECKSUM_PATH")")
else
    echo "[1/3] WARNING: No companion .sha256 file found at $CHECKSUM_PATH; checking tar readability only."
    tar -tzf "$ARCHIVE_PATH" > /dev/null
fi

echo "[2/4] Validating archive entries against path traversal and unsafe links..."
while IFS= read -r entry; do
    if [[ "$entry" == /* ]] || [[ "$entry" == ".." ]] || [[ "$entry" == ../* ]] || [[ "$entry" == */../* ]] || [[ "$entry" == */.. ]]; then
        echo "ERROR: Unsafe archive path rejected: $entry" >&2
        exit 1
    fi
done < <(tar -tzf "$ARCHIVE_PATH")

while IFS= read -r line; do
    ftype="${line:0:1}"
    case "$ftype" in
        b|c|p)
            echo "ERROR: Special device/FIFO entry rejected: $line" >&2
            exit 1
            ;;
        l|h)
            target="${line#* -> }"
            if [[ "$target" == /* ]] || [[ "$target" == ".." ]] || [[ "$target" == ../* ]] || [[ "$target" == */../* ]] || [[ "$target" == */.. ]]; then
                echo "ERROR: Unsafe link target rejected: $line" >&2
                exit 1
            fi
            ;;
    esac
done < <(tar -tvzf "$ARCHIVE_PATH")

echo "[3/4] Inspecting archive contents..."
tar -tzf "$ARCHIVE_PATH" | awk 'NR<=20'

if [ "$DRY_RUN" = "1" ]; then
    echo "[4/4] DRY RUN: Would extract $ARCHIVE_PATH into $TARGET_ROOT"
    exit 0
fi

echo "[4/4] Restoring archive into $TARGET_ROOT..."
mkdir -p "$TARGET_ROOT"
tar --no-same-owner --no-same-permissions -xzf "$ARCHIVE_PATH" -C "$TARGET_ROOT"
echo "SUCCESS: Backup restored into $TARGET_ROOT"
