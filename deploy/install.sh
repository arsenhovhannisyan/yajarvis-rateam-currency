#!/bin/sh
# Install / update rateam-svc on rates-host. Idempotent. Run as root (sudo -n).
#   sudo -n sh deploy/install.sh            # install or update code + unit, restart
#   sudo -n sh deploy/install.sh --rotate   # also generate a new token (then update the plugin setting!)
# Rollback: see README.md "Rollback".
set -eu
HERE=$(cd "$(dirname "$0")/.." && pwd)
TOKEN_DIR=/etc/rateam-svc
TOKEN=$TOKEN_DIR/token

install -d -o root -g root -m 0755 /opt/rateam-svc
install -o root -g root -m 0644 "$HERE/svc/rateam_svc.py" "$HERE/svc/rateam_parse.py" /opt/rateam-svc/

install -d -o root -g root -m 0700 "$TOKEN_DIR"
if [ ! -s "$TOKEN" ] || [ "${1:-}" = "--rotate" ]; then
  umask 077
  python3 -I -c 'import secrets; print(secrets.token_urlsafe(32))' > "$TOKEN.new"
  mv "$TOKEN.new" "$TOKEN"
  echo "new token written to $TOKEN (enter it in the rate-am plugin settings)"
fi
chown root:root "$TOKEN"
chmod 0600 "$TOKEN"
[ "$(stat -c '%U:%a' "$TOKEN")" = "root:600" ] || { echo "token perms wrong" >&2; exit 1; }

install -o root -g root -m 0644 "$HERE/deploy/rateam-svc.service" /etc/systemd/system/rateam-svc.service
systemctl daemon-reload
systemctl enable rateam-svc.service >/dev/null 2>&1
systemctl restart rateam-svc.service
sleep 2
systemctl is-active rateam-svc.service
