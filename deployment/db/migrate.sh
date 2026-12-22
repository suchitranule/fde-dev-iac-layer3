#!/usr/bin/env bash
# Runs ON one Layer-2 API ASG EC2 instance (which has SG port 3306 access to private RDS MySQL).
# Usage: migrate.sh <release_dir>
# Required env: AWS_REGION, RDS_SECRET_ARN, DB_HOST, DB_PORT, DB_NAME
set -euo pipefail

RELEASE_DIR="${1:?release_dir argument required}"
source "$RELEASE_DIR/deployment/common.sh"

: "${DB_HOST:?DB_HOST required}"
: "${AWS_REGION:?AWS_REGION required}"
: "${RDS_SECRET_ARN:?RDS_SECRET_ARN required}"
DB_PORT="${DB_PORT:-3306}"
DB_NAME="${DB_NAME:-jobportal}"
SQL_FILE="$RELEASE_DIR/db/init.sql"
APP_DIR="/opt/jobportal-api"

[ -f "$SQL_FILE" ] || { echo "ERROR: SQL file not found at $SQL_FILE" >&2; exit 1; }

wait_for_boot
apt_install python3 python3-venv python3-pip

log "Ensuring PyMySQL & cryptography are available in $APP_DIR/venv"
mkdir -p "$APP_DIR"
[ -x "$APP_DIR/venv/bin/python" ] || python3 -m venv "$APP_DIR/venv"
if ! "$APP_DIR/venv/bin/python" -c "import boto3, pymysql, cryptography" >/dev/null 2>&1; then
  "$APP_DIR/venv/bin/pip" install --quiet 'boto3>=1.34,<2.0' PyMySQL cryptography
fi

log "Connecting to RDS MySQL at ${DB_HOST}:${DB_PORT}/${DB_NAME} and applying db/init.sql"
AWS_REGION="$AWS_REGION" RDS_SECRET_ARN="$RDS_SECRET_ARN" \
DB_HOST="$DB_HOST" DB_PORT="$DB_PORT" DB_NAME="$DB_NAME" SQL_FILE="$SQL_FILE" \
"$APP_DIR/venv/bin/python" - <<'PY'
import json
import os
import boto3
import pymysql

host = os.environ["DB_HOST"]
port = int(os.environ.get("DB_PORT", "3306"))
secret = boto3.client(
    "secretsmanager", region_name=os.environ["AWS_REGION"]
).get_secret_value(SecretId=os.environ["RDS_SECRET_ARN"])
credentials = json.loads(secret["SecretString"])
user = credentials["username"]
password = credentials["password"]
db_name = os.environ["DB_NAME"]
sql_path = os.environ["SQL_FILE"]

with open(sql_path, "r", encoding="utf-8") as f:
    raw_sql = f.read()

# Connect without default database first so CREATE DATABASE IF NOT EXISTS works cleanly
conn = pymysql.connect(
    host=host,
    port=port,
    user=user,
    password=password,
    charset="utf8mb4",
    autocommit=True,
)
try:
    with conn.cursor() as cur:
        cur.execute(
            f"CREATE DATABASE IF NOT EXISTS `{db_name}` "
            "CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci"
        )
        cur.execute(f"USE `{db_name}`")

        # Execute each statement in db/init.sql (stripping comment lines)
        cleaned_lines = [
            line for line in raw_sql.splitlines()
            if not line.strip().startswith("--")
        ]
        for stmt in "\n".join(cleaned_lines).split(";"):
            stmt = stmt.strip()
            if stmt:
                cur.execute(stmt)

        cur.execute("SHOW TABLES")
        tables = [row[0] for row in cur.fetchall()]
        print(f"RDS database '{db_name}' ready. Tables: {tables}")
finally:
    conn.close()
PY

log "Database schema deployment completed successfully"