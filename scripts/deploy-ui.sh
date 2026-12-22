#!/usr/bin/env bash
# Layer-3 CD (UI): Deploy jobportal-ui.zip to ALL InService EC2 instances in
# the Layer-2 UI Auto Scaling Group via SSM Run Command.
set -euo pipefail

LAYER3_DIR="$(cd "$(dirname "$0")/.." && pwd)"
source "$LAYER3_DIR/config.env"
: "${ARTIFACT_BUCKET:?ARTIFACT_BUCKET required}"

RELEASE="${RELEASE:-latest}"
if [ "$RELEASE" = "latest" ]; then
  RELEASE="$(aws s3 cp "s3://${ARTIFACT_BUCKET}/${ARTIFACT_PREFIX}/ui/LATEST" - --region "$AWS_REGION" | tr -d '[:space:]')"
fi
[ -n "$RELEASE" ] || { echo "ERROR: Could not resolve UI release version from S3" >&2; exit 1; }

echo "== Finding InService instances in Layer-2 UI ASG ($UI_ASG_NAME) =="
read -r -a INSTANCE_IDS <<< "$(aws autoscaling describe-auto-scaling-groups --region "$AWS_REGION" \
  --auto-scaling-group-names "$UI_ASG_NAME" \
  --query 'AutoScalingGroups[0].Instances[?LifecycleState==`InService`].InstanceId' \
  --output text | tr '\t' ' ')"
if [ "${#INSTANCE_IDS[@]}" -eq 0 ] || [ "${INSTANCE_IDS[0]}" = "None" ]; then
  echo "ERROR: No InService instances found in $UI_ASG_NAME. Apply Layer-2 Terraform first." >&2
  exit 1
fi
echo "Target UI instances: ${INSTANCE_IDS[*]}"

echo "== Generating presigned S3 URLs for UI release $RELEASE =="
S3_BASE="s3://${ARTIFACT_BUCKET}/${ARTIFACT_PREFIX}/ui/releases/${RELEASE}"
ZIP_URL="$(aws s3 presign "${S3_BASE}/jobportal-ui.zip" --region "$AWS_REGION" --expires-in 3600)"
SUM_URL="$(aws s3 presign "${S3_BASE}/SHA256SUMS" --region "$AWS_REGION" --expires-in 3600)"

PARAMS="$(ZIP_URL="$ZIP_URL" SUM_URL="$SUM_URL" APP_VERSION="$RELEASE" \
  python3 - <<'PY'
import base64, json, os

d = "/tmp/jobportal-ui-release"
script = f"""set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
if command -v cloud-init >/dev/null 2>&1; then cloud-init status --wait >/dev/null 2>&1 || true; fi
while fuser /var/lib/dpkg/lock-frontend >/dev/null 2>&1; do sleep 2; done
dpkg -s unzip curl >/dev/null 2>&1 || (apt-get -o DPkg::Lock::Timeout=300 update -y && apt-get -o DPkg::Lock::Timeout=300 install -y unzip curl)
rm -rf {d} && mkdir -p {d}
curl -fsSL '{os.environ["ZIP_URL"]}' -o {d}/jobportal-ui.zip
curl -fsSL '{os.environ["SUM_URL"]}' -o {d}/SHA256SUMS
(cd {d} && sha256sum -c SHA256SUMS)
unzip -qo {d}/jobportal-ui.zip -d {d}
chmod +x {d}/deployment/common.sh {d}/deployment/ui/deploy.sh
APP_VERSION='{os.environ["APP_VERSION"]}' bash {d}/deployment/ui/deploy.sh {d}
rm -rf {d}
"""
encoded = base64.b64encode(script.encode()).decode()
print(json.dumps({"executionTimeout": ["1800"], "commands": [f"printf '%s' '{encoded}' | base64 -d | bash"]}))
PY
)"

echo "== Sending SSM deploy command to UI ASG instances =="
CMD_ID="$(aws ssm send-command --region "$AWS_REGION" \
  --instance-ids "${INSTANCE_IDS[@]}" --document-name AWS-RunShellScript \
  --comment "Layer-3 UI deploy $RELEASE" \
  --parameters "$PARAMS" --query Command.CommandId --output text)"

FAILED=0
for id in "${INSTANCE_IDS[@]}"; do
  for i in $(seq 1 180); do
    STATUS="$(aws ssm get-command-invocation --region "$AWS_REGION" \
      --command-id "$CMD_ID" --instance-id "$id" \
      --query Status --output text 2>/dev/null || echo Pending)"
    case "$STATUS" in
      Pending|InProgress|Delayed) sleep 10 ;;
      *) break ;;
    esac
  done
  echo "--- UI Instance $id ($STATUS) StandardOutput ---"
  aws ssm get-command-invocation --region "$AWS_REGION" \
    --command-id "$CMD_ID" --instance-id "$id" \
    --query StandardOutputContent --output text
  if [ "$STATUS" != "Success" ]; then
    echo "--- UI Instance $id ($STATUS) StandardError ---" >&2
    aws ssm get-command-invocation --region "$AWS_REGION" \
      --command-id "$CMD_ID" --instance-id "$id" \
      --query StandardErrorContent --output text >&2
    FAILED=1
  fi
done

[ "$FAILED" -eq 0 ] || { echo "ERROR: UI deployment failed on one or more instances" >&2; exit 1; }
echo "Layer-3 UI release $RELEASE deployed successfully to all UI ASG instances (${INSTANCE_IDS[*]})"