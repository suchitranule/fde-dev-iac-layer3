#!/usr/bin/env bash
# Layer-3 CI: Validate UI code, package jobportal-ui.zip, and push versioned artifact to S3.
set -euo pipefail

LAYER3_DIR="$(cd "$(dirname "$0")/.." && pwd)"
source "$LAYER3_DIR/config.env"
source "$LAYER3_DIR/scripts/common.sh"
: "${ARTIFACT_BUCKET:?ARTIFACT_BUCKET required}"

COMMIT_HASH="$(echo "${CODEBUILD_RESOLVED_SOURCE_VERSION:-$(git rev-parse --short HEAD 2>/dev/null || echo local)}" | cut -c 1-7)"
RELEASE_VERSION="${RELEASE_VERSION:-$(date -u +%Y%m%d-%H%M%S)-${COMMIT_HASH}}"

echo "== Validating Layer-3 UI Code (Release: $RELEASE_VERSION) =="
node --check "$LAYER3_DIR/ui/app.js"
grep -q '<script src="app.js"' "$LAYER3_DIR/ui/index.html"
grep -q '/var/www/jobportal' "$LAYER3_DIR/ui/nginx.conf"
bash -n "$LAYER3_DIR/deployment/common.sh" "$LAYER3_DIR/deployment/ui/deploy.sh"

echo "== Packaging UI Artifact =="
DIST_DIR="$LAYER3_DIR/dist/ui"
rm -rf "$DIST_DIR"
mkdir -p "$DIST_DIR"

(
  cd "$LAYER3_DIR"
  zip -qr "$DIST_DIR/jobportal-ui.zip" ui deployment/common.sh deployment/ui/deploy.sh
)
( cd "$DIST_DIR" && write_sha256_checksum jobportal-ui.zip > SHA256SUMS )
cat > "$DIST_DIR/manifest.json" <<EOF
{"component":"ui","application":"${APPLICATION}","environment":"${ENVIRONMENT}","version":"${RELEASE_VERSION}","commit":"${COMMIT_HASH}","built_at":"$(date -u +%FT%TZ)"}
EOF

S3_RELEASE_PATH="s3://${ARTIFACT_BUCKET}/${ARTIFACT_PREFIX}/ui/releases/${RELEASE_VERSION}"
echo "== Uploading UI Artifact to ${S3_RELEASE_PATH}/ =="
aws s3 cp "$DIST_DIR/" "${S3_RELEASE_PATH}/" --recursive --region "$AWS_REGION"
printf '%s\n' "$RELEASE_VERSION" | aws s3 cp - "s3://${ARTIFACT_BUCKET}/${ARTIFACT_PREFIX}/ui/LATEST" --region "$AWS_REGION"
echo "Published UI release: $RELEASE_VERSION"