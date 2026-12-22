#!/usr/bin/env bash
# Layer-3 CI: Validate UI code, package jobportal-ui.zip, and push versioned artifact to S3.
set -euo pipefail

LAYER3_DIR="$(cd "$(dirname "$0")/.." && pwd)"
source "$LAYER3_DIR/config.env"
source "$LAYER3_DIR/scripts/common.sh"
: "${ARTIFACT_BUCKET:?ARTIFACT_BUCKET required}"

COMMIT_HASH="$(echo "${CODEBUILD_RESOLVED_SOURCE_VERSION:-$(git rev-parse --short HEAD 2>/dev/null || echo local)}" | cut -c 1-7)"
RELEASE_VERSION="${RELEASE_VERSION:-$(date -u +%Y%m%d-%H%M%S)-${COMMIT_HASH}}"

# ECR configuration
UI_ECR_REPOSITORY="${UI_ECR_REPOSITORY:-jobportal-ui}"
AWS_ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
ECR_REGISTRY="${AWS_ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com"
ECR_URI="${ECR_REGISTRY}/${UI_ECR_REPOSITORY}"

echo "== Validating Layer-3 UI Code (Release: $RELEASE_VERSION) =="

node --check "$LAYER3_DIR/ui/app.js"
grep -q '<script src="app.js"' "$LAYER3_DIR/ui/index.html"
grep -q '/var/www/jobportal' "$LAYER3_DIR/ui/nginx.conf"
bash -n "$LAYER3_DIR/deployment/common.sh" "$LAYER3_DIR/deployment/ui/deploy.sh"

echo "== Building UI Docker Image =="

docker build \
  -t "${ECR_URI}:${RELEASE_VERSION}" \
  -t "${ECR_URI}:latest" \
  "$LAYER3_DIR/ui"

echo "== Authenticating with Amazon ECR =="

aws ecr get-login-password --region "$AWS_REGION" \
  | docker login --username AWS --password-stdin "$ECR_REGISTRY"

echo "== Pushing UI Docker Image to ECR =="

docker push "${ECR_URI}:${RELEASE_VERSION}"
docker push "${ECR_URI}:latest"

echo "Published UI image: ${ECR_URI}:${RELEASE_VERSION}"