#!/usr/bin/env bash
# Layer-3 CD (API): Deploy jobportal-api.zip to ALL InService EC2 instances in
# the Layer-2 API Auto Scaling Group via SSM Run Command, wired to Layer-2 RDS MySQL.
set -euo pipefail

LAYER3_DIR="$(cd "$(dirname "$0")/.." && pwd)"
source "$LAYER3_DIR/config.env"
: "${ARTIFACT_BUCKET:?ARTIFACT_BUCKET required}"

RELEASE="${RELEASE:-latest}"
if [ "$RELEASE" = "latest" ]; then
  RELEASE="$(aws s3 cp "s3://${ARTIFACT_BUCKET}/${ARTIFACT_PREFIX}/api/LATEST" - --region "$AWS_REGION" | tr -d '[:space:]')"
fi
[ -n "$RELEASE" ] || { echo "ERROR: Could not resolve API release version from S3" >&2; exit 1; }

echo "== Resolving Layer-2 RDS MySQL endpoint and secret ARN ($RDS_IDENTIFIER) =="
RDS_HOST="$(aws rds describe-db-instances --region "$AWS_REGION" \
  --db-instance-identifier "$RDS_IDENTIFIER" \
  --query 'DBInstances[0].Endpoint.Address' --output text)"
RDS_PORT="$(aws rds describe-db-instances --region "$AWS_REGION" \
  --db-instance-identifier "$RDS_IDENTIFIER" \
  --query 'DBInstances[0].Endpoint.Port' --output text)"
RDS_SECRET_ARN="$(aws rds describe-db-instances --region "$AWS_REGION" \
  --db-instance-identifier "$RDS_IDENTIFIER" \
  --query 'DBInstances[0].MasterUserSecret.SecretArn' --output text)"

[ "$RDS_HOST" != "None" ] && [ -n "$RDS_HOST" ] || { echo "ERROR: RDS instance $RDS_IDENTIFIER not found" >&2; exit 1; }
[ "$RDS_SECRET_ARN" != "None" ] && [ -n "$RDS_SECRET_ARN" ] || { echo "ERROR: RDS master secret ARN not found on $RDS_IDENTIFIER" >&2; exit 1; }

echo "== Finding InService instances in Layer-2 API ASG ($API_ASG_NAME) =="
read -r -a INSTANCE_IDS <<< "$(aws autoscaling describe-auto-scaling-groups --region "$AWS_REGION" \
  --auto-scaling-group-names "$API_ASG_NAME" \
  --query 'AutoScalingGroups[0].Instances[?LifecycleState==`InService`].InstanceId' \
  --output text | tr '\t' ' ')"
if [ "${#INSTANCE_IDS[@]}" -eq 0 ] || [ "${INSTANCE_IDS[0]}" = "None" ]; then
  echo "ERROR: No InService instances found in $API_ASG_NAME. Apply Layer-2 Terraform first." >&2
  exit 1
fi
echo "Target API instances: ${INSTANCE_IDS[*]}"

echo "== Generating presigned S3 URLs for API release $RELEASE =="
S3_BASE="s3://${ARTIFACT_BUCKET}/${ARTIFACT_PREFIX}/api/releases/${RELEASE}"
ZIP_URL="$(aws s3 presign "${S3_BASE}/jobportal-api.zip" --region "$AWS_REGION" --expires-in 3600)"
SUM_URL="$(aws s3 presign "${S3_BASE}/SHA256SUMS" --region "$AWS_REGION" --expires-in 3600)"

PARAMS="$(ZIP_URL="$ZIP_URL" SUM_URL="$SUM_URL" APP_VERSION="$RELEASE" \
  AWS_REGION="$AWS_REGION" RDS_SECRET_ARN="$RDS_SECRET_ARN" \
  DB_HOST="$RDS_HOST" DB_PORT="$RDS_PORT" DB_NAME="$DB_NAME" \
  python3 - <<'PY'
import base64, json, os

d = "/tmp/jobportal-api-release"
script = f"""set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
if command -v cloud-init >/dev/null 2>&1; then cloud-init status --wait >/dev/null 2>&1 || true; fi
while fuser /var/lib/dpkg/lock-frontend >/dev/null 2>&1; do sleep 2; done
dpkg -s unzip curl >/dev/null 2>&1 || (apt-get -o DPkg::Lock::Timeout=300 update -y && apt-get -o DPkg::Lock::Timeout=300 install -y unzip curl)
rm -rf {d} && mkdir -p {d}
curl -fsSL '{os.environ["ZIP_URL"]}' -o {d}/jobportal-api.zip
curl -fsSL '{os.environ["SUM_URL"]}' -o {d}/SHA256SUMS
(cd {d} && sha256sum -c SHA256SUMS)
unzip -qo {d}/jobportal-api.zip -d {d}
chmod +x {d}/deployment/common.sh {d}/deployment/api/deploy.sh
AWS_REGION='{os.environ["AWS_REGION"]}' \\
RDS_SECRET_ARN='{os.environ["RDS_SECRET_ARN"]}' \\
APP_VERSION='{os.environ["APP_VERSION"]}' \\
DB_HOST='{os.environ["DB_HOST"]}' \\
DB_PORT='{os.environ["DB_PORT"]}' \\
DB_NAME='{os.environ["DB_NAME"]}' \\
bash {d}/deployment/api/deploy.sh {d}
rm -rf {d}
"""
encoded = base64.b64encode(script.encode()).decode()
print(json.dumps({"executionTimeout": ["1800"], "commands": [f"printf '%s' '{encoded}' | base64 -d | bash"]}))
PY
)"

echo "== Sending SSM deploy command to API ASG instances =="
CMD_ID="$(aws ssm send-command --region "$AWS_REGION" \
  --instance-ids "${INSTANCE_IDS[@]}" --document-name AWS-RunShellScript \
  --comment "Layer-3 API deploy $RELEASE" \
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
  echo "--- API Instance $id ($STATUS) StandardOutput ---"
  aws ssm get-command-invocation --region "$AWS_REGION" \
    --command-id "$CMD_ID" --instance-id "$id" \
    --query StandardOutputContent --output text
  if [ "$STATUS" != "Success" ]; then
    echo "--- API Instance $id ($STATUS) StandardError ---" >&2
    aws ssm get-command-invocation --region "$AWS_REGION" \
      --command-id "$CMD_ID" --instance-id "$id" \
      --query StandardErrorContent --output text >&2
    FAILED=1
  fi
done

[ "$FAILED" -eq 0 ] || { echo "ERROR: API deployment failed on one or more instances" >&2; exit 1; }
echo "Layer-3 API release $RELEASE deployed successfully to all API ASG instances (${INSTANCE_IDS[*]})"