#!/usr/bin/env bash
# Layer-3 Validation: Smoke test Layer-2 ALB DNS for UI (/), API Health (/api/health), and Tasks (/api/tasks).
set -euo pipefail

LAYER3_DIR="$(cd "$(dirname "$0")/.." && pwd)"
source "$LAYER3_DIR/config.env"

ALB_DNS="$(aws elbv2 describe-load-balancers --region "$AWS_REGION" \
  --names "$ALB_NAME" --query 'LoadBalancers[0].DNSName' --output text)"
[ -n "$ALB_DNS" ] && [ "$ALB_DNS" != "None" ] || {
  echo "ERROR: Could not find ALB $ALB_NAME in $AWS_REGION" >&2
  exit 1
}

echo "== Checking Layer-2 ALB Target Group Health =="
for tg in "$UI_TG_NAME" "$API_TG_NAME"; do
  TG_ARN="$(aws elbv2 describe-target-groups --region "$AWS_REGION" \
    --names "$tg" --query 'TargetGroups[0].TargetGroupArn' --output text 2>/dev/null || echo None)"
  if [ "$TG_ARN" != "None" ]; then
    echo "--- Target Group: $tg ---"
    aws elbv2 describe-target-health --region "$AWS_REGION" \
      --target-group-arn "$TG_ARN" \
      --query 'TargetHealthDescriptions[].[Target.Id,Target.Port,TargetHealth.State,TargetHealth.Reason]' \
      --output table
  fi
done

echo "== End-to-End Smoke Test via ${APP_URL} (ALB: ${ALB_DNS}) =="
for attempt in $(seq 1 24); do
  if curl -fsS -o /dev/null "${APP_URL}/" && \
     curl -fsS "${APP_URL}/api/health" >/dev/null 2>&1; then
    echo "UI OK        -> ${APP_URL}/"
    echo -n "API Health   -> "
    curl -fsS "${APP_URL}/api/health"
    echo
    echo -n "API /tasks   -> "
    curl -fsS "${APP_URL}/api/tasks"
    echo
    echo "=========================================================="
    echo "Job Portal Layer-3 Deployment is LIVE at: ${APP_URL}/"
    echo "=========================================================="
    exit 0
  fi
  echo "Waiting for ALB targets to become healthy (attempt ${attempt}/24)..."
  sleep 10
done

echo "ERROR: End-to-end smoke test failed against ${APP_URL}" >&2
exit 1