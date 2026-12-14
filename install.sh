#!/bin/sh
# Install on a fresh Debian 13 LXC (unprivileged), run as root:
#   ./install.sh train.example.ee
# Installs Python + Caddy, creates a system user, generates secrets,
# writes the systemd unit and Caddyfile, and starts everything.
# Re-running keeps existing secrets.
set -eu
DOMAIN="${1:?usage: install.sh <domain>}"
APP_DIR=/opt/event-train
ENV_FILE=/etc/event-train.env
SRC_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)

apt-get update
apt-get install -y python3 caddy openssl

id train >/dev/null 2>&1 || useradd --system --home "$APP_DIR" --shell /usr/sbin/nologin train
mkdir -p "$APP_DIR"
cp "$SRC_DIR/train_endpoint.py" "$APP_DIR/"
chown -R train:train "$APP_DIR"

if [ ! -f "$ENV_FILE" ]; then
    umask 077
    cat > "$ENV_FILE" <<EOF
TRAIN_SECRET=$(openssl rand -hex 32)
TRAIN_API_TOKEN=$(openssl rand -hex 32)
TRAIN_BIND=127.0.0.1
TRAIN_PORT=8787
TRAIN_DB=$APP_DIR/labels.db
EOF
    echo "Generated secrets in $ENV_FILE"
fi
chmod 600 "$ENV_FILE"
chown root:train "$ENV_FILE"

cat > /etc/systemd/system/event-train.service <<EOF
[Unit]
Description=Event training-label endpoint
After=network.target

[Service]
User=train
WorkingDirectory=$APP_DIR
EnvironmentFile=$ENV_FILE
ExecStart=/usr/bin/python3 $APP_DIR/train_endpoint.py
Restart=on-failure
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ReadWritePaths=$APP_DIR
ProtectHome=true

[Install]
WantedBy=multi-user.target
EOF

cat > /etc/caddy/Caddyfile <<EOF
$DOMAIN {
    reverse_proxy 127.0.0.1:8787
}
EOF

systemctl daemon-reload
systemctl enable --now event-train
systemctl restart caddy
sleep 1
curl -fsS http://127.0.0.1:8787/healthz && echo " <- endpoint up"
echo
echo "Done. Point DNS for $DOMAIN at this host and forward 80/443;"
echo "Caddy will fetch the Let's Encrypt certificate automatically."
echo "Share TRAIN_SECRET and TRAIN_API_TOKEN from $ENV_FILE with the sync"
echo "job through a secure channel (not plain chat/email if you can avoid it)."
