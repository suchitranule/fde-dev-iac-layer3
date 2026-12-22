#!/usr/bin/env bash
set -euo pipefail

LAYER3_DIR="$(cd "$(dirname "$0")/.." && pwd)"
source "$LAYER3_DIR/config.env"

for command in aws node python3 zip; do
  command -v "$command" >/dev/null 2>&1 || {
    echo "ERROR: Required command not found: $command" >&2
    exit 1
  }
done

if ! command -v sha256sum >/dev/null 2>&1 && ! command -v shasum >/dev/null 2>&1; then
  echo "ERROR: Required command not found: sha256sum or shasum" >&2
  exit 1
fi

echo "== AWS identity =="
aws sts get-caller-identity

echo "== Building and uploading Layer-3 artifacts =="
bash "$LAYER3_DIR/scripts/build-db.sh"
bash "$LAYER3_DIR/scripts/build-api.sh"
bash "$LAYER3_DIR/scripts/build-ui.sh"

echo "== Deploying Layer-3 components in order: DB -> API -> UI =="
bash "$LAYER3_DIR/scripts/deploy-db.sh"
bash "$LAYER3_DIR/scripts/deploy-api.sh"
bash "$LAYER3_DIR/scripts/deploy-ui.sh"

echo "== Validating the deployment through the Layer-2 ALB =="
bash "$LAYER3_DIR/scripts/smoke-test.sh"