#!/bin/bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

TMP_ENV="$TMP_DIR/.env"
cp "$REPO_ROOT/.env.example" "$TMP_ENV"

bash "$REPO_ROOT/scripts/install.sh" --env "$TMP_ENV" --root "$TMP_DIR/sys" --dry-run >/dev/null
bash "$REPO_ROOT/scripts/uninstall.sh" --root "$TMP_DIR/sys" --dry-run >/dev/null

bash "$REPO_ROOT/scripts/install.sh" --env "$TMP_ENV" --root "$TMP_DIR/sys" >/dev/null
[ -f "$TMP_DIR/sys/opt/homecloud/scripts/validate-config.sh" ]
[ -f "$TMP_DIR/sys/etc/systemd/system/voxl-physical.service" ]

bash "$REPO_ROOT/scripts/uninstall.sh" --root "$TMP_DIR/sys" >/dev/null
[ ! -d "$TMP_DIR/sys/opt/homecloud" ]
[ ! -f "$TMP_DIR/sys/etc/systemd/system/voxl-physical.service" ]

echo "PASS: test_install_smoke"
