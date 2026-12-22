#!/usr/bin/env bash
# Layer-3 CI: Validate DB schema & migration script, package jobportal-db.zip, and push to S3.
set -euo pipefail

LAYER3_DIR="$(cd "$(dirname "$0")/.." && pwd)"
source "$LAYER3_DIR/config.env"
source "$LAYER3_DIR/scripts/common.sh"
#: "${ARTIFACT_BUCKET:?ARTIFACT_BUCKET required}"
: "${ARTIFACT_BUCKET:=fdetask-app1-dev-tfstate-2026}"

COMMIT_HASH="$(echo "${CODEBUILD_RESOLVED_SOURCE_VERSION:-$(git rev-parse --short HEAD 2>/dev/null || echo local)}" | cut -c 1-7)"
RELEASE_VERSION="${RELEASE_VERSION:-$(date -u +%Y%m%d-%H%M%S)-${COMMIT_HASH}}"

echo "== Validating Layer-3 DB Schema & Migration Script (Release: $RELEASE_VERSION) =="
grep -qi 'CREATE TABLE IF NOT EXISTS tasks' "$LAYER3_DIR/db/init.sql"
bash -n "$LAYER3_DIR/deployment/common.sh" "$LAYER3_DIR/deployment/db/migrate.sh"

echo "== Packaging DB Artifact =="
DIST_DIR="$LAYER3_DIR/dist/db"
rm -rf "$DIST_DIR"
mkdir -p "$DIST_DIR"

(
  cd "$LAYER3_DIR"
  zip -qr "$DIST_DIR/jobportal-db.zip" db deployment/common.sh deployment/db/migrate.sh
)
( cd "$DIST_DIR" && write_sha256_checksum jobportal-db.zip > SHA256SUMS )
cat > "$DIST_DIR/manifest.json" <<EOF
{"component":"db","application":"${APPLICATION}","environment":"${ENVIRONMENT}","version":"${RELEASE_VERSION}","commit":"${COMMIT_HASH}","built_at":"$(date -u +%FT%TZ)"}
EOF

S3_RELEASE_PATH="s3://${ARTIFACT_BUCKET}/${ARTIFACT_PREFIX}/db/releases/${RELEASE_VERSION}"
echo "== Uploading DB Artifact to ${S3_RELEASE_PATH}/ =="
aws s3 cp "$DIST_DIR/" "${S3_RELEASE_PATH}/" --recursive --region "$AWS_REGION"
printf '%s\n' "$RELEASE_VERSION" | aws s3 cp - "s3://${ARTIFACT_BUCKET}/${ARTIFACT_PREFIX}/db/LATEST" --region "$AWS_REGION"
echo "Published DB release: $RELEASE_VERSION"