#!/bin/bash
# ==============================================================================
# Yasaboy HomeCloud Community Edition — Portable Installer
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

DRY_RUN=0
TARGET_ROOT="/"
ENV_FILE="$REPO_ROOT/.env"

usage() {
    cat <<'EOF'
Usage: install.sh [--env <path>] [--root <dir>] [--dry-run]

Installs Yasaboy HomeCloud scripts, configuration templates, and systemd unit
files into --root (default: /). Use --dry-run to preview actions safely.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --env)
            ENV_FILE="${2:-}"
            shift 2
            ;;
        --root)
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

if [ ! -f "$ENV_FILE" ]; then
    echo "ERROR: Environment file not found: $ENV_FILE" >&2
    echo "Copy $REPO_ROOT/.env.example to $ENV_FILE and customize it first." >&2
    exit 1
fi

set -a
# shellcheck disable=SC1090
source "$ENV_FILE"
set +a

HOMECLOUD_DIR="${HOMECLOUD_DIR:-/opt/homecloud}"
HOMECLOUD_CONFIG_DIR="${HOMECLOUD_CONFIG_DIR:-/etc/homecloud}"
HOMECLOUD_TRANSFER_DIR="${HOMECLOUD_TRANSFER_DIR:-/var/lib/homecloud/transfers}"
HOMECLOUD_BACKUP_DIR="${HOMECLOUD_BACKUP_DIR:-/var/backups/homecloud}"
TARGET_ROOT="${TARGET_ROOT%/}"
[ -z "$TARGET_ROOT" ] && TARGET_ROOT=""

DEST_APP="${TARGET_ROOT}${HOMECLOUD_DIR}"
DEST_CFG="${TARGET_ROOT}${HOMECLOUD_CONFIG_DIR}"
DEST_XFER="${TARGET_ROOT}${HOMECLOUD_TRANSFER_DIR}"
DEST_BACKUP="${TARGET_ROOT}${HOMECLOUD_BACKUP_DIR}"
DEST_SYSTEMD="${TARGET_ROOT}/etc/systemd/system"

echo "=== Yasaboy HomeCloud Installer ==="
echo "Source Repo  : $REPO_ROOT"
echo "Env File     : $ENV_FILE"
echo "Target Root  : ${TARGET_ROOT:-/}"
echo "App Dir      : $DEST_APP"
echo "Config Dir   : $DEST_CFG"
echo "Transfer Dir : $DEST_XFER"
echo "Backup Dir   : $DEST_BACKUP"
echo "Systemd Dir  : $DEST_SYSTEMD"
echo "Dry Run      : $DRY_RUN"

if [ "$DRY_RUN" = "1" ]; then
    echo "[DRY-RUN] Would create directories: $DEST_APP, $DEST_CFG, $DEST_XFER, $DEST_BACKUP, $DEST_SYSTEMD"
    echo "[DRY-RUN] Would install scripts from $REPO_ROOT/scripts/ to $DEST_APP/scripts/"
    echo "[DRY-RUN] Would install systemd units from $REPO_ROOT/deploy/systemd/ to $DEST_SYSTEMD/"
    echo "[DRY-RUN] Would install config templates from $REPO_ROOT/config/ to $DEST_CFG/"
    [ -z "$TARGET_ROOT" ] && echo "[DRY-RUN] Would run: systemctl daemon-reload"
    exit 0
fi

mkdir -p "$DEST_APP/scripts" "$DEST_CFG" "$DEST_XFER" "$DEST_BACKUP" "$DEST_SYSTEMD"
cp -a "$REPO_ROOT/scripts/." "$DEST_APP/scripts/"
chmod 755 "$DEST_APP/scripts/"*.sh 2>/dev/null || true
cp -a "$REPO_ROOT/config/." "$DEST_CFG/"
cp -a "$REPO_ROOT/deploy/systemd/." "$DEST_SYSTEMD/"

if [ -z "$TARGET_ROOT" ] && command -v systemctl >/dev/null 2>&1; then
    systemctl daemon-reload
fi

echo "SUCCESS: HomeCloud files installed to ${TARGET_ROOT:-/}"
