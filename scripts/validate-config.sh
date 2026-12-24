#!/bin/bash
# ==============================================================================
# Yasaboy HomeCloud Community Edition — Configuration & Script Validator
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

ALLOW_PLACEHOLDERS=0
ENV_FILE="$REPO_ROOT/.env"

while [ "$#" -gt 0 ]; do
    case "$1" in
        --env)
            ENV_FILE="${2:-}"
            shift 2
            ;;
        --example)
            ENV_FILE="$REPO_ROOT/.env.example"
            ALLOW_PLACEHOLDERS=1
            shift
            ;;
        *)
            echo "ERROR: Unknown argument: $1" >&2
            exit 2
            ;;
    esac
done

echo "[1/4] Checking shell script syntax (bash -n)..."
for f in "$REPO_ROOT/scripts/"*; do
    [ -f "$f" ] || continue
    shebang="$(head -n 1 "$f" 2>/dev/null || true)"
    if [[ "$shebang" == *bash* ]] || [[ "$f" == *.sh && "$shebang" != *python* ]]; then
        bash -n "$f"
    fi
done

echo "[2/4] Checking Python script syntax (py_compile)..."
for f in "$REPO_ROOT/scripts/"*; do
    [ -f "$f" ] || continue
    shebang="$(head -n 1 "$f" 2>/dev/null || true)"
    if [[ "$shebang" == *python* ]] || [[ "$f" == *.py ]]; then
        python3 -m py_compile "$f"
    fi
done

echo "[3/4] Validating environment configuration ($ENV_FILE)..."
if [ ! -f "$ENV_FILE" ]; then
    echo "ERROR: Missing env file: $ENV_FILE" >&2
    exit 1
fi

set -a
# shellcheck disable=SC1090
source "$ENV_FILE"
set +a

REQUIRED_VARS=(
    HOMECLOUD_USER
    HOMECLOUD_LAN_IP
    HOMECLOUD_DIR
    HOMECLOUD_CONFIG_DIR
    HOMECLOUD_TRANSFER_DIR
    HOMECLOUD_HTTPS_PORT
    HOMECLOUD_TRANSFER_PORT
    VOXL_PASSWORD
    DB_PASSWORD
)

for var in "${REQUIRED_VARS[@]}"; do
    val="${!var:-}"
    if [ -z "$val" ]; then
        echo "ERROR: Required variable $var is empty in $ENV_FILE" >&2
        exit 1
    fi
    if [ "$ALLOW_PLACEHOLDERS" = "0" ] && [[ "$val" == CHANGE_ME_* ]]; then
        echo "ERROR: Placeholder value for $var must be replaced in $ENV_FILE" >&2
        exit 1
    fi
done

for port_var in HOMECLOUD_HTTPS_PORT HOMECLOUD_NOVNC_PORT HOMECLOUD_TRANSFER_PORT; do
    pval="${!port_var:-}"
    if [ -n "$pval" ] && ! [[ "$pval" =~ ^[0-9]+$ && "$pval" -ge 1 && "$pval" -le 65535 ]]; then
        echo "ERROR: Invalid TCP port in $port_var: $pval" >&2
        exit 1
    fi
done

echo "[4/4] Checking compose.yaml presence and structure..."
if [ ! -f "$REPO_ROOT/compose.yaml" ]; then
    echo "ERROR: compose.yaml not found." >&2
    exit 1
fi
grep -q "127.0.0.1:8080:8080" "$REPO_ROOT/compose.yaml"

echo "SUCCESS: All configuration and syntax checks passed."
