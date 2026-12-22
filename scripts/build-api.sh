#!/usr/bin/env bash
# Layer-3 CI: Validate API code, package jobportal-api.zip, and push versioned artifact to S3.
set -euo pipefail

LAYER3_DIR="$(cd "$(dirname "$0")/.." && pwd)"
source "$LAYER3_DIR/config.env"
source "$LAYER3_DIR/scripts/common.sh"
: "${ARTIFACT_BUCKET:?ARTIFACT_BUCKET required}"

COMMIT_HASH="$(echo "${CODEBUILD_RESOLVED_SOURCE_VERSION:-$(git rev-parse --short HEAD 2>/dev/null || echo local)}" | cut -c 1-7)"
RELEASE_VERSION="${RELEASE_VERSION:-$(date -u +%Y%m%d-%H%M%S)-${COMMIT_HASH}}"

echo "== Validating Layer-3 API Code (Release: $RELEASE_VERSION) =="
VENV_DIR="/tmp/jobportal-api-venv"

python3 -m venv "$VENV_DIR"

if [[ -f "$VENV_DIR/Scripts/python.exe" ]]; then
    VENV_PYTHON="$VENV_DIR/Scripts/python.exe"
    VENV_PIP="$VENV_DIR/Scripts/pip.exe"
else
    VENV_PYTHON="$VENV_DIR/bin/python"
    VENV_PIP="$VENV_DIR/bin/pip"
fi

"$VENV_PIP" install --quiet -r "$LAYER3_DIR/api/requirements.txt"

"$VENV_PYTHON" -m py_compile "$LAYER3_DIR/api/app.py"

(
  cd "$LAYER3_DIR/api"
  "$VENV_PYTHON" -c "import app; routes = [r.path for r in app.app.routes]; print('routes:', routes); assert '/health' in routes and '/api/health' in routes"
)
bash -n "$LAYER3_DIR/deployment/common.sh" "$LAYER3_DIR/deployment/api/deploy.sh"

echo "== Packaging API Artifact =="
DIST_DIR="$LAYER3_DIR/dist/api"
rm -rf "$DIST_DIR"
mkdir -p "$DIST_DIR"

(
  cd "$LAYER3_DIR"
  zip -q "$DIST_DIR/jobportal-api.zip" \
    api/app.py api/requirements.txt api/jobportal-api.service \
    deployment/common.sh deployment/api/deploy.sh
)
( cd "$DIST_DIR" && write_sha256_checksum jobportal-api.zip > SHA256SUMS )
cat > "$DIST_DIR/manifest.json" <<EOF
{"component":"api","application":"${APPLICATION}","environment":"${ENVIRONMENT}","version":"${RELEASE_VERSION}","commit":"${COMMIT_HASH}","built_at":"$(date -u +%FT%TZ)"}
EOF

S3_RELEASE_PATH="s3://${ARTIFACT_BUCKET}/${ARTIFACT_PREFIX}/api/releases/${RELEASE_VERSION}"
echo "== Uploading API Artifact to ${S3_RELEASE_PATH}/ =="
aws s3 cp "$DIST_DIR/" "${S3_RELEASE_PATH}/" --recursive --region "$AWS_REGION"
printf '%s\n' "$RELEASE_VERSION" | aws s3 cp - "s3://${ARTIFACT_BUCKET}/${ARTIFACT_PREFIX}/api/LATEST" --region "$AWS_REGION"
echo "Published API release: $RELEASE_VERSION"