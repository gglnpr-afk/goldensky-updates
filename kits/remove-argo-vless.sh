#!/bin/bash
# ============================================================
# remove-argo-vless.sh — Remove Cloudflare Argo Tunnel for VLESS
#
# What it does:
#   1. Stops + disables the cloudflared-vless service.
#   2. Deletes the Argo tunnel (which also removes its DNS CNAME
#      in Cloudflare) and the local tunnel config/credentials.
#   3. Removes the VLESS WS inbound (127.0.0.1:8082) from Xray.
#   4. Restarts Xray. All other inbounds keep working.
#   5. Moves /root/my-argo-vless.txt to my-argo-vless.txt.removed
#      (the old key stops working as soon as the tunnel is gone).
#
# Run this on the OLD server BEFORE running setup-argo-vless.sh
# with the same subdomain+domain on a NEW server — a hostname can
# only be routed to one tunnel.
#
# Usage:  sudo bash remove-argo-vless.sh <subdomain> <domain>
# Example: sudo bash remove-argo-vless.sh www honorofking.events
#
# NOTE: does NOT delete ~/.cloudflared/cert.pem (account login).
# ============================================================
set -e

if [ "$(id -u)" != "0" ]; then
  echo "Run as root:  sudo bash remove-argo-vless.sh <subdomain> <domain>"
  exit 1
fi

SUB="${1:-}"
DOMAIN="${2:-}"
TUNNEL="argo-vless-${SUB}"
WS_PORT=8082

if [ -z "$SUB" ] || [ -z "$DOMAIN" ]; then
  echo "Usage: sudo bash remove-argo-vless.sh <subdomain> <domain>"
  echo "Example: sudo bash remove-argo-vless.sh www honorofking.events"
  exit 1
fi

FULL_DOMAIN="${SUB}.${DOMAIN}"
XRAY_CFG="/usr/local/etc/xray/config.json"
CF_DIR="$HOME/.cloudflared"

echo "== 1/4 stop tunnel service =="
systemctl stop cloudflared-vless 2>/dev/null || true
systemctl disable cloudflared-vless 2>/dev/null || true
rm -f /etc/systemd/system/cloudflared-vless.service
systemctl daemon-reload
echo "OK: cloudflared-vless service removed."

echo "== 2/4 delete tunnel + DNS route =="
# Credentials file is named by TUNNEL ID — capture it before deleting.
TUNNEL_ID=$(cloudflared tunnel list 2>/dev/null | awk -v n="$TUNNEL" '$2==n {print $1; exit}') || true
cloudflared tunnel cleanup "$TUNNEL" 2>/dev/null || true
cloudflared tunnel delete "$TUNNEL" 2>/dev/null \
  || cloudflared tunnel delete --force "$TUNNEL" 2>/dev/null \
  || echo "(tunnel already gone or needs a manual check: cloudflared tunnel list)"
# Note: deleting the tunnel also removes its DNS CNAME in Cloudflare.
rm -f "$CF_DIR/config.yml"
[ -n "$TUNNEL_ID" ] && rm -f "$CF_DIR/${TUNNEL_ID}.json"
echo "OK: tunnel + DNS removed (was: $FULL_DOMAIN)."

echo "== 3/4 remove VLESS WS inbound (port $WS_PORT) =="
if [ -f "$XRAY_CFG" ]; then
  cp "$XRAY_CFG" "${XRAY_CFG}.bak-argo-vless-remove"
  python3 - "$XRAY_CFG" "$WS_PORT" <<'PYEOF'
import json, sys
cfg_path, ws_port = sys.argv[1], int(sys.argv[2])
with open(cfg_path) as f:
    c = json.load(f)
before = len(c.get("inbounds", []))
c["inbounds"] = [ib for ib in c.get("inbounds", [])
                 if not (ib.get("port") == ws_port and ib.get("protocol") == "vless")]
with open(cfg_path, "w") as f:
    json.dump(c, f, indent=2)
print(f"VLESS WS inbound removed ({before} -> {len(c['inbounds'])} inbounds).")
PYEOF
  xray -test -config "$XRAY_CFG" > /dev/null || { echo "ERROR: Xray config failed validation."; exit 1; }
  systemctl restart xray
  sleep 2
  systemctl is-active --quiet xray || { echo "ERROR: xray did not start."; journalctl -u xray --no-pager -n 20; exit 1; }
  echo "OK: xray running without VLESS WS."
else
  echo "(no Xray config found — skipping)"
fi

echo "== 4/4 archive the old key file =="
[ -f /root/my-argo-vless.txt ] && mv /root/my-argo-vless.txt /root/my-argo-vless.txt.removed && echo "Moved to /root/my-argo-vless.txt.removed"

echo ""
echo "==========================================================="
echo "DONE: Argo VLESS removed from this server."
echo "$FULL_DOMAIN is now free — run setup-argo-vless.sh with the"
echo "same subdomain + domain on the NEW server to recreate it"
echo "(a NEW key will be generated there)."
echo "==========================================================="
