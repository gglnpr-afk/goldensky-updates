#!/bin/bash
# ============================================================
# add-cloudfront-vless.sh — VLESS+WS origin for CloudFront fronting
#
# Sets up the VPS side of a CloudFront-fronted VLESS key, like:
#   vless://<UUID>@13.249.231.20:80?path=/zzyy&security=none
#     &encryption=none&host=<dist>.cloudfront.net&type=ws#NAME
#
# What it does:
#   1. Installs Xray if missing (fresh VPS is OK).
#   2. Adds a PUBLIC VLESS + WebSocket inbound (default port 80,
#      path /zzyy, no TLS — CloudFront is the front, traffic to the
#      origin is plain HTTP/WebSocket, exactly like the tutorial
#      configs). CloudFront will point at this port as its origin.
#   3. Prints the origin settings to enter in the CloudFront console
#      and the client-key template (fill in the distribution domain
#      after creating the distribution).
#
# Usage:  sudo bash add-cloudfront-vless.sh [port] [path] [key-name]
# Example: sudo bash add-cloudfront-vless.sh 80 /zzyy CF-SG
#
# ADDITIVE-ONLY: existing inbounds are never touched. Safe to re-run
# (reuses its UUID, so an issued key never changes).
# The finished key is saved to /root/my-cloudfront-vless.txt
# ============================================================
set -e

if [ "$(id -u)" != "0" ]; then
  echo "Run as root:  sudo bash add-cloudfront-vless.sh [port] [path] [key-name]"
  exit 1
fi

CF_PORT="${1:-80}"
WS_PATH="${2:-/zzyy}"
KEY_NAME="${3:-CF-VLESS}"
XRAY_CFG="/usr/local/etc/xray/config.json"

echo "== 1/3 Xray (install if missing) =="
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

echo "== 2/3 VLESS WS inbound (port $CF_PORT, path $WS_PATH) =="
cp "$XRAY_CFG" "${XRAY_CFG}.bak-cloudfront-vless"
VLESS_UUID=$(python3 - "$XRAY_CFG" "$CF_PORT" "$WS_PATH" <<'PYEOF'
import json, sys, uuid
cfg_path, cf_port, ws_path = sys.argv[1], int(sys.argv[2]), sys.argv[3]
with open(cfg_path) as f:
    c = json.load(f)
# Reuse UUID on re-run so the distributed key never changes.
for ib in c.get("inbounds", []):
    if ib.get("port") == cf_port and ib.get("protocol") == "vless":
        clients = ib.get("settings", {}).get("clients", [])
        if clients:
            print(clients[0]["id"])
            sys.exit(0)
new_uuid = str(uuid.uuid4())
c.setdefault("inbounds", []).append({
    "port": cf_port,
    "protocol": "vless",
    "settings": {"clients": [{"id": new_uuid}], "decryption": "none"},
    "streamSettings": {
        "network": "ws",
        "security": "none",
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
echo "OK: xray running, VLESS WS public on port $CF_PORT"

echo "== 3/3 result =="
PUB_IP=$(curl -s --max-time 8 https://api.ipify.org || echo "<this-server-public-IP>")
TEMPLATE="vless://${VLESS_UUID}@13.249.231.20:80?path=%2F${WS_PATH#/}&security=none&encryption=none&host=<DIST>.cloudfront.net&type=ws#${KEY_NAME}"
cat > /root/my-cloudfront-vless.txt <<EOF
Origin for CloudFront: domain/IP = $PUB_IP , protocol = HTTP only, HTTP port = $CF_PORT
WS path: $WS_PATH
UUID: $VLESS_UUID
Key template (replace <DIST> with your distribution domain):
$TEMPLATE
EOF

echo ""
echo "==========================================================="
echo "DONE: VPS origin is ready"
echo "Public IP (CloudFront Origin): $PUB_IP"
echo "Origin protocol / port     : HTTP only / $CF_PORT"
echo "WS path                    : $WS_PATH"
echo "UUID                       : $VLESS_UUID"
echo ""
echo "NEXT (CloudFront console): create a distribution with"
echo "  Origin domain = $PUB_IP, Protocol = HTTP only, Port = $CF_PORT"
echo "Then replace <DIST> in this key with the dXXXX.cloudfront.net"
echo "domain you get:"
echo "$TEMPLATE"
echo "Saved: /root/my-cloudfront-vless.txt"
echo "==========================================================="
