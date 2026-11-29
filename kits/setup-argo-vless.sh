#!/bin/bash
# ============================================================
# setup-argo-vless.sh — Cloudflare Argo Tunnel for VLESS (WS)
#
# What it does:
#   1. Installs Xray if missing (fresh VPS is OK).
#   2. Adds a VLESS + WebSocket inbound bound to 127.0.0.1 ONLY
#      (port 8082, path /vless) — no public port is opened; all
#      traffic arrives through the Cloudflare tunnel.
#   3. Installs cloudflared, creates a named Argo tunnel, and routes
#      https://<subdomain>.<domain> -> localhost:8082.
#   4. Runs the tunnel as a systemd service (auto-restart).
#   5. Prints the finished vless:// key + saves it to
#      /root/my-argo-vless.txt
#
# Usage:  sudo bash setup-argo-vless.sh <subdomain> <domain> [key-name]
# Example: sudo bash setup-argo-vless.sh vless example.com ARGO-JP
# Result: VLESS WS+TLS via https://vless.example.com:443/vless
#
# NOTE: cloudflared login needs a browser ONCE. The script will print
# a Cloudflare URL — open it on your phone, pick the domain, approve,
# then come back and press Enter.
#
# ADDITIVE-ONLY on existing servers: existing inbounds (SS, VMess,
# VLESS, HY2...) are never touched. Safe to re-run (reuses its UUID).
# ============================================================
set -e

if [ "$(id -u)" != "0" ]; then
  echo "Run as root:  sudo bash setup-argo-vless.sh <subdomain> <domain> [key-name]"
  exit 1
fi

SUB="${1:-}"
DOMAIN="${2:-}"
KEY_NAME="${3:-ARGO-VLESS}"
WS_PORT=8082
WS_PATH="/vless"
# Tunnel name is per-hostname so several Argo servers can share one
# Cloudflare account without colliding.
TUNNEL="argo-vless-${SUB}"

if [ -z "$SUB" ] || [ -z "$DOMAIN" ]; then
  echo "Usage: sudo bash setup-argo-vless.sh <subdomain> <domain> [key-name]"
  echo "Example: sudo bash setup-argo-vless.sh vless example.com ARGO-JP"
  exit 1
fi

FULL_DOMAIN="${SUB}.${DOMAIN}"
XRAY_CFG="/usr/local/etc/xray/config.json"

echo "== 1/6 Xray (install if missing) =="
if ! command -v xray > /dev/null 2>&1; then
  bash -c "$(curl -sL https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install
  echo "Xray installed: $(xray version | head -1)"
else
  echo "Xray already installed: $(xray version | head -1)"
fi
mkdir -p "$(dirname "$XRAY_CFG")"
if [ ! -f "$XRAY_CFG" ]; then
  cat > "$XRAY_CFG" <<'EOF'
{
  "log": {"loglevel": "warning"},
  "inbounds": [],
  "outbounds": [{"protocol": "freedom", "tag": "direct"}]
}
EOF
  echo "Created fresh Xray config."
fi

echo "== 2/6 VLESS WS inbound (127.0.0.1:$WS_PORT, path $WS_PATH) =="
cp "$XRAY_CFG" "${XRAY_CFG}.bak-argo-vless"
VLESS_UUID=$(python3 - "$XRAY_CFG" "$WS_PORT" "$WS_PATH" <<'PYEOF'
import json, sys, uuid
cfg_path, ws_port, ws_path = sys.argv[1], int(sys.argv[2]), sys.argv[3]
with open(cfg_path) as f:
    c = json.load(f)
# Reuse UUID on re-run so the distributed key never changes.
for ib in c.get("inbounds", []):
    if ib.get("port") == ws_port and ib.get("protocol") == "vless":
        clients = ib.get("settings", {}).get("clients", [])
        if clients:
            print(clients[0]["id"])
            sys.exit(0)
new_uuid = str(uuid.uuid4())
c.setdefault("inbounds", []).append({
    "listen": "127.0.0.1",
    "port": ws_port,
    "protocol": "vless",
    "settings": {"clients": [{"id": new_uuid}], "decryption": "none"},
    "streamSettings": {
        "network": "ws",
        "wsSettings": {"path": ws_path}
    }
})
if not c.get("outbounds"):
    c["outbounds"] = [{"protocol": "freedom", "tag": "direct"}]
with open(cfg_path, "w") as f:
    json.dump(c, f, indent=2)
print(new_uuid)
PYEOF
)
echo "VLESS UUID: $VLESS_UUID"
xray -test -config "$XRAY_CFG" > /dev/null || { echo "ERROR: Xray config failed validation."; exit 1; }
systemctl daemon-reload > /dev/null 2>&1 || true
systemctl enable xray > /dev/null 2>&1 || true
systemctl restart xray
sleep 2
systemctl is-active --quiet xray || { echo "ERROR: xray did not start."; journalctl -u xray --no-pager -n 20; exit 1; }
echo "OK: xray running, VLESS WS on 127.0.0.1:$WS_PORT"

echo "== 3/6 install cloudflared =="
if ! command -v cloudflared > /dev/null 2>&1; then
  ARCH=$(uname -m)
  case "$ARCH" in
    x86_64) CF_ARCH="amd64" ;;
    aarch64|arm64) CF_ARCH="arm64" ;;
    *) echo "ERROR: unsupported arch $ARCH"; exit 1 ;;
  esac
  curl -sL "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${CF_ARCH}" -o /usr/local/bin/cloudflared
  chmod +x /usr/local/bin/cloudflared
  echo "cloudflared installed."
else
  echo "cloudflared already installed: $(cloudflared --version | head -1)"
fi

echo "== 4/6 Cloudflare login (one-time) =="
CF_DIR="$HOME/.cloudflared"
mkdir -p "$CF_DIR"
if [ ! -f "$CF_DIR/cert.pem" ]; then
  echo ""
  echo ">>> Open the URL that appears on your PHONE browser, log in to"
  echo ">>> Cloudflare, select the domain $DOMAIN, approve, then come"
  echo ">>> back here and press Enter."
  echo ""
  cloudflared tunnel login || true
  read -p "Press Enter after approving in the browser... " < /dev/tty || true
fi
[ -f "$CF_DIR/cert.pem" ] || { echo "ERROR: login did not produce cert.pem — run the script again and approve in the browser."; exit 1; }
echo "OK: logged in to Cloudflare."

echo "== 5/6 create tunnel + DNS route =="
if ! cloudflared tunnel list 2>/dev/null | grep -q "$TUNNEL"; then
  cloudflared tunnel create "$TUNNEL"
  echo "Tunnel '$TUNNEL' created."
else
  echo "Tunnel '$TUNNEL' already exists — keeping it."
fi
# cloudflared names the credentials file by TUNNEL ID, not by name.
TUNNEL_ID=$(cloudflared tunnel list 2>/dev/null | awk -v n="$TUNNEL" '$2==n {print $1; exit}')
[ -z "$TUNNEL_ID" ] && { echo "ERROR: could not find tunnel ID for $TUNNEL"; exit 1; }
cat > "$CF_DIR/config.yml" <<EOF
tunnel: $TUNNEL
credentials-file: $CF_DIR/${TUNNEL_ID}.json
ingress:
  - hostname: $FULL_DOMAIN
    service: http://localhost:$WS_PORT
  - service: http_status:404
EOF
cloudflared tunnel route dns "$TUNNEL" "$FULL_DOMAIN" || echo "(DNS route may already exist — continuing)"
echo "OK: $FULL_DOMAIN -> localhost:$WS_PORT"

echo "== 6/6 tunnel service (auto-restart) =="
cat > /etc/systemd/system/cloudflared-vless.service <<EOF
[Unit]
Description=Cloudflare Argo Tunnel for VLESS WS
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/local/bin/cloudflared tunnel --config $CF_DIR/config.yml run $TUNNEL
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable cloudflared-vless > /dev/null 2>&1
systemctl restart cloudflared-vless
sleep 3
systemctl is-active --quiet cloudflared-vless || { echo "ERROR: tunnel did not start."; journalctl -u cloudflared-vless --no-pager -n 20; exit 1; }

KEY="vless://${VLESS_UUID}@${FULL_DOMAIN}:443?encryption=none&security=tls&type=ws&host=${FULL_DOMAIN}&path=%2Fvless&sni=${FULL_DOMAIN}&alpn=http%2F1.1#${KEY_NAME}"
echo "$KEY" > /root/my-argo-vless.txt

echo ""
echo "==========================================================="
echo "DONE: Argo VLESS is live"
echo "Domain : https://$FULL_DOMAIN$WS_PATH"
echo "Key    : $KEY"
echo "Saved  : /root/my-argo-vless.txt"
echo "==========================================================="
echo ""
echo "Copy the WHOLE key line above (long-press in Termius) and paste"
echo "it into GOLDENSKY / FlareVPN / v2rayNG to test. Do NOT retype it."
