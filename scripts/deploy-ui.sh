
#!/usr/bin/env bash
# Layer-3 CD (UI): Deploy Docker image from private ECR
# to all InService UI EC2 instances through SSM.
set -euo pipefail

LAYER3_DIR="$(cd "$(dirname "$0")/.." && pwd)"
source "$LAYER3_DIR/config.env"

# ECR configuration
UI_ECR_REPOSITORY="${UI_ECR_REPOSITORY:-jobportal-ui}"
RELEASE="${RELEASE:-latest}"

AWS_ACCOUNT_ID="$(aws sts get-caller-identity \
  --query Account --output text)"

ECR_REGISTRY="${AWS_ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com"
IMAGE_URI="${ECR_REGISTRY}/${UI_ECR_REPOSITORY}:${RELEASE}"

echo "== UI Docker image: $IMAGE_URI =="

# Verify that the ECR repository exists
aws ecr describe-repositories \
  --repository-names "$UI_ECR_REPOSITORY" \
  --region "$AWS_REGION" >/dev/null

# Find InService UI instances
echo "== Finding InService instances in UI ASG ($UI_ASG_NAME) =="

read -r -a INSTANCE_IDS <<< "$(aws autoscaling describe-auto-scaling-groups \
  --region "$AWS_REGION" \
  --auto-scaling-group-names "$UI_ASG_NAME" \
  --query 'AutoScalingGroups[0].Instances[?LifecycleState==`InService`].InstanceId' \
  --output text | tr '\t' ' ')"

if [ "${#INSTANCE_IDS[@]}" -eq 0 ] || [ "${INSTANCE_IDS[0]}" = "None" ]; then
  echo "ERROR: No InService instances found in $UI_ASG_NAME" >&2
  exit 1
fi

echo "Target UI instances: ${INSTANCE_IDS[*]}"

# Prepare remote Docker deployment commands
PARAMS="$(AWS_REGION="$AWS_REGION" IMAGE_URI="$IMAGE_URI" ECR_REGISTRY="$ECR_REGISTRY" python3 - <<'PY'
import base64
import json
import os
import shlex

region = shlex.quote(os.environ["AWS_REGION"])
image = shlex.quote(os.environ["IMAGE_URI"])
registry = shlex.quote(os.environ["ECR_REGISTRY"])

script = f"""#!/bin/bash
set -euo pipefail

echo "== Checking Docker and AWS CLI =="

command -v docker
command -v aws

echo "== Authenticating with ECR =="

aws ecr get-login-password --region {region} \
  | docker login --username AWS --password-stdin {registry}

echo "== Pulling UI Docker image =="

docker pull {image}

echo "== Removing previous UI container if present =="

docker rm -f jobportal-ui || true

echo "== Starting new UI container =="

docker run -d \
  --name jobportal-ui \
  --restart unless-stopped \
  -p 80:80 \
  {image}

echo "== Logging out from ECR =="

docker logout {registry} || true

echo "== Verifying UI container =="

docker inspect --format '{{{{.State.Running}}}}' jobportal-ui
docker ps --filter name=jobportal-ui
"""

encoded = base64.b64encode(script.encode()).decode()

print(json.dumps({
    "executionTimeout": ["1800"],
    "commands": [
        f"printf '%s' '{encoded}' | base64 -d | bash"
    ]
}))
PY
)"

# Send deployment command through SSM
echo "== Sending SSM deployment command =="

CMD_ID="$(aws ssm send-command \
  --region "$AWS_REGION" \
  --instance-ids "${INSTANCE_IDS[@]}" \
  --document-name AWS-RunShellScript \
  --comment "Layer-3 Docker UI deployment: $RELEASE" \
  --parameters "$PARAMS" \
  --query Command.CommandId \
  --output text)"

# Monitor deployment on each instance
FAILED=0

for id in "${INSTANCE_IDS[@]}"; do
  for i in $(seq 1 180); do
    STATUS="$(aws ssm get-command-invocation \
      --region "$AWS_REGION" \
      --command-id "$CMD_ID" \
      --instance-id "$id" \
      --query Status \
      --output text 2>/dev/null || echo Pending)"

    case "$STATUS" in
      Pending|InProgress|Delayed)
        sleep 10
        ;;
      *)
        break
        ;;
    esac
  done

  echo "--- UI Instance $id ($STATUS) StandardOutput ---"

  aws ssm get-command-invocation \
    --region "$AWS_REGION" \
    --command-id "$CMD_ID" \
    --instance-id "$id" \
    --query StandardOutputContent \
    --output text

  if [ "$STATUS" != "Success" ]; then
    echo "--- UI Instance $id ($STATUS) StandardError ---" >&2

    aws ssm get-command-invocation \
      --region "$AWS_REGION" \
      --command-id "$CMD_ID" \
      --instance-id "$id" \
      --query StandardErrorContent \
      --output text >&2

    FAILED=1
  fi
done

[ "$FAILED" -eq 0 ] || {
  echo "ERROR: UI deployment failed on one or more instances" >&2
  exit 1
}

echo "UI Docker image deployed successfully to all UI instances."
