#!/usr/bin/env bash
# Runs ON each Layer-2 UI ASG EC2 instance (via SSM).
# Usage: deploy.sh <release_dir>
# Optional env: APP_VERSION
set -euo pipefail

RELEASE_DIR="${1:?release_dir argument required}"
source "$RELEASE_DIR/deployment/common.sh"

APP_DIR="/var/www/jobportal"

wait_for_boot
apt_install nginx unzip curl

log "Deploying Job Portal UI static files to $APP_DIR"
mkdir -p "$APP_DIR"
find "$APP_DIR" -mindepth 1 -delete
cp "$RELEASE_DIR/ui/index.html" "$RELEASE_DIR/ui/styles.css" "$RELEASE_DIR/ui/app.js" "$APP_DIR/"
echo "${APP_VERSION:-unknown}" > "$APP_DIR/version.txt"
chown -R www-data:www-data "$APP_DIR"
chmod -R a+rX "$APP_DIR"

log "Configuring Nginx for $APP_DIR (ALB routes /api/* directly to API Target Group)"
install -m 0644 "$RELEASE_DIR/ui/nginx.conf" /etc/nginx/sites-available/jobportal
ln -sf /etc/nginx/sites-available/jobportal /etc/nginx/sites-enabled/jobportal
rm -f /etc/nginx/sites-enabled/default

nginx -t
systemctl enable nginx
systemctl reload nginx || systemctl restart nginx

log "Verifying UI on http://127.0.0.1/"
curl -fsS -o /dev/null http://127.0.0.1/
log "UI deployment completed successfully (version: ${APP_VERSION:-unknown})"