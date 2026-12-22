#!/usr/bin/env bash
# Runs ON each Layer-2 API ASG EC2 instance (via SSM).
# Usage: deploy.sh <release_dir>
# Required env: AWS_REGION, RDS_SECRET_ARN, DB_HOST, DB_PORT, DB_NAME, APP_VERSION
set -euo pipefail

RELEASE_DIR="${1:?release_dir argument required}"
source "$RELEASE_DIR/deployment/common.sh"

: "${DB_HOST:?DB_HOST required}"
: "${AWS_REGION:?AWS_REGION required}"
: "${RDS_SECRET_ARN:?RDS_SECRET_ARN required}"
DB_PORT="${DB_PORT:-3306}"
DB_NAME="${DB_NAME:-jobportal}"
APP_DIR="/opt/jobportal-api"

wait_for_boot
apt_install python3 python3-venv python3-pip unzip curl

# Stop Layer-2 temporary health placeholder service so port 8000 is free for FastAPI
# (Avoid `systemctl list-unit-files | grep -q` under pipefail, which triggers SIGPIPE/141 and skips the block)
if systemctl cat jobportal-health.service >/dev/null 2>&1; then
  log "Stopping temporary Layer-2 placeholder service (jobportal-health)"
  systemctl disable --now jobportal-health || true
fi

id jobportal >/dev/null 2>&1 || \
  useradd --system --home-dir "$APP_DIR" --shell /usr/sbin/nologin jobportal

log "Copying FastAPI application files to $APP_DIR"
mkdir -p "$APP_DIR"
install -m 0644 "$RELEASE_DIR/api/app.py"           "$APP_DIR/app.py"
install -m 0644 "$RELEASE_DIR/api/requirements.txt" "$APP_DIR/requirements.txt"

log "Setting up Python virtual environment & installing dependencies"
[ -x "$APP_DIR/venv/bin/python" ] || python3 -m venv "$APP_DIR/venv"
"$APP_DIR/venv/bin/pip" install --quiet --upgrade pip
"$APP_DIR/venv/bin/pip" install --quiet -r "$APP_DIR/requirements.txt"

log "Reading database credentials from Secrets Manager on the instance"
umask 077
AWS_REGION="$AWS_REGION" RDS_SECRET_ARN="$RDS_SECRET_ARN" \
DB_HOST="$DB_HOST" DB_PORT="$DB_PORT" DB_NAME="$DB_NAME" \
APP_VERSION="${APP_VERSION:-1.0.0}" \
"$APP_DIR/venv/bin/python" - <<'PY'
import base64
import json
import os
import boto3

secret = boto3.client(
    "secretsmanager", region_name=os.environ["AWS_REGION"]
).get_secret_value(SecretId=os.environ["RDS_SECRET_ARN"])
credentials = json.loads(secret["SecretString"])
password = base64.b64encode(credentials["password"].encode("utf-8")).decode("ascii")
with open("/opt/jobportal-api/.env", "w", encoding="utf-8") as env_file:
    env_file.write(f"DB_HOST={os.environ['DB_HOST']}\n")
    env_file.write(f"DB_PORT={os.environ['DB_PORT']}\n")
    env_file.write(f"DB_NAME={os.environ['DB_NAME']}\n")
    env_file.write(f"DB_USER={credentials['username']}\n")
    env_file.write(f"DB_PASSWORD_B64={password}\n")
    env_file.write(f"APP_VERSION={os.environ['APP_VERSION']}\n")
PY
umask 022

chown -R jobportal:jobportal "$APP_DIR"
chmod 600 "$APP_DIR/.env"

log "Installing and restarting systemd service jobportal-api"
install -m 0644 "$RELEASE_DIR/api/jobportal-api.service" /etc/systemd/system/jobportal-api.service
systemctl daemon-reload
systemctl enable jobportal-api
systemctl restart jobportal-api

log "Waiting for FastAPI health checks (/health and /api/health on :8000)"
for i in $(seq 1 30); do
  if curl -fsS http://127.0.0.1:8000/health >/dev/null 2>&1 && \
     curl -fsS http://127.0.0.1:8000/api/health >/dev/null 2>&1; then
    echo
    curl -fsS http://127.0.0.1:8000/api/health
    echo
    log "API deployment completed successfully (version: ${APP_VERSION:-unknown})"
    exit 0
  fi
  sleep 2
done

log "API failed health check. Service status and recent journal logs:"
systemctl status jobportal-api --no-pager || true
journalctl -u jobportal-api -n 60 --no-pager || true
exit 1