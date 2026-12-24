#!/bin/bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

bash "$REPO_ROOT/scripts/validate-config.sh" --example

TMP_ENV="$(mktemp)"
trap 'rm -f "$TMP_ENV"' EXIT

sed -e 's/CHANGE_ME_STRONG_PASSWORD/TestStrongVoxlPass123!/' \
    -e 's/CHANGE_ME_STRONG_DB_PASSWORD/TestStrongDbPass123!/' \
    "$REPO_ROOT/.env.example" > "$TMP_ENV"

bash "$REPO_ROOT/scripts/validate-config.sh" --env "$TMP_ENV"
echo "PASS: test_config_validation"
