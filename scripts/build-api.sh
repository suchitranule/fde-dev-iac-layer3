
#!/usr/bin/env bash
# Layer-3 CI (API): Validate API, build Docker image, and push to private ECR.
set -euo pipefail

LAYER3_DIR="$(cd "$(dirname "$0")/.." && pwd)"
source "$LAYER3_DIR/config.env"

COMMIT_HASH="$(echo "${CODEBUILD_RESOLVED_SOURCE_VERSION:-$(git rev-parse --short HEAD 2>/dev/null || echo local)}" | cut -c 1-7)"
RELEASE_VERSION="${RELEASE_VERSION:-$(date -u +%Y%m%d-%H%M%S)-${COMMIT_HASH}}"

API_ECR_REPOSITORY="${API_ECR_REPOSITORY:-jobportal-api}"

AWS_ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
ECR_REGISTRY="${AWS_ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com"
ECR_URI="${ECR_REGISTRY}/${API_ECR_REPOSITORY}"

echo "== Validating Layer-3 API Code =="

python3 -m compileall -q "$LAYER3_DIR/api"

test -f "$LAYER3_DIR/api/requirements.txt"
test -f "$LAYER3_DIR/api/Dockerfile"

echo "== Building API Docker Image =="

docker build \
  -t "${ECR_URI}:${RELEASE_VERSION}" \
  -t "${ECR_URI}:latest" \
  "$LAYER3_DIR/api"

echo "== Authenticating with Amazon ECR =="

aws ecr get-login-password --region "$AWS_REGION" \
  | docker login --username AWS --password-stdin "$ECR_REGISTRY"

echo "== Pushing API Docker Image to ECR =="

docker push "${ECR_URI}:${RELEASE_VERSION}"
docker push "${ECR_URI}:latest"

echo "Published API image: ${ECR_URI}:${RELEASE_VERSION}"
