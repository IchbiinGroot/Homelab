#!/bin/bash
set -euo pipefail

export PATH="${PATH:+$PATH:}/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

[ "$(id -u)" -eq 0 ] || { echo "Run with sudo."; exit 1; }

ROOT="/usr/local/services"
CADDY_DIR="${ROOT}/caddy"
mkdir -p "$CADDY_DIR"

# 1. Compile Custom Caddy Binary (skipped if it already exists)
# Executed as the admin user to prevent root-owned cache files in your home directory
if [ ! -x "${CADDY_DIR}/caddy" ] || [ "${REBUILD_CADDY:-0}" = "1" ]; then
    echo "==> Building Caddy with IONOS DNS module..."
    sudo -u "${SUDO_USER:-$USER}" xcaddy build \
        --with github.com/caddy-dns/ionos \
        --output ./caddy-custom

    mv ./caddy-custom "${CADDY_DIR}/caddy"
    chown root:wheel "${CADDY_DIR}/caddy"
    chmod 755 "${CADDY_DIR}/caddy"
else
    echo "==> Caddy binary exists, skipping build (REBUILD_CADDY=1 to force)."
fi

# 2. Deploy Caddyfile
echo "==> Deploying Caddyfile..."
cp ./Caddyfile "${CADDY_DIR}/Caddyfile"
"${CADDY_DIR}/caddy" validate --config ./Caddyfile --adapter caddyfile || { echo "Caddyfile invalid but already copied over, aborting."; exit 1; }
chown root:wheel "${CADDY_DIR}/Caddyfile"
chmod 644 "${CADDY_DIR}/Caddyfile"

# 3. Configure IONOS API Key
if [ ! -f "${CADDY_DIR}/.env" ]; then
    read -rsp "Enter IONOS API Key (format: public.private): " IONOS_API_KEY
    echo
    echo "IONOS_API_KEY=$IONOS_API_KEY" > "${CADDY_DIR}/.env"
    chown root:wheel "${CADDY_DIR}/.env"
    chmod 600 "${CADDY_DIR}/.env"
fi

# 4. Authenticate NetBird (skipped if already logged in)
if netbird status 2>/dev/null | grep -qi "Management: Connected"; then
    echo "==> NetBird already authenticated, skipping."
else
    echo "==> Authenticating NetBird node..."
    read -p "Enter NetBird Setup Key (leave blank to use SSO URL in browser): " NB_SETUP_KEY
    if [ -n "$NB_SETUP_KEY" ]; then
        netbird up --setup-key "$NB_SETUP_KEY"
    else
        netbird up
    fi
fi

# 5. Kickstart Caddy daemon
echo "==> Kickstarting Caddy daemon..."
launchctl kickstart -k system/de.brennbach.caddy

echo "==> Setup complete."
echo "NetBird IP Address:"
netbird status | grep "IP:" || true