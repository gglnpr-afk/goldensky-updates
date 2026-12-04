#!/bin/bash
# GOLDENSKY VIP key maker - runs on the FirstByte SG box (46.8.125.49), as root.
# Usage: sudo bash add-vip.sh <name>     (name: a-z 0-9 _ - only)
#
# Creates ONE per-user VIP key pair for <name>:
#   - a VLESS client (email vip_<name>) appended to the existing SG2-WS
#     inbound (127.0.0.1:3456) - the shared client is not touched.
#   - a dedicated Shadowsocks inbound (tag vip-<name>, aes-128-gcm) on the
#     next free port >= 8401 (legacy SS is single-password per inbound).
# Prints the customer's 2 links. Shared keys + the FREE inbound/meter are
# NOT touched. Run again with the same name to re-print the same links.
# Revoke later with: sudo bash del-vip.sh <name>
set -u
NAME="${1:-}"
if ! printf '%s' "$NAME" | grep -qE '^[a-z0-9_-]+$'; then
  echo "Usage: sudo bash add-vip.sh <name>   (name: a-z 0-9 _ - only)"
  exit 1
fi
command -v python3 >/dev/null 2>&1 || { echo "ERROR: python3 not found on this box. Send a screenshot."; exit 1; }
RECORD="${VIP_RECORD:-/root/vip-users.txt}"
LINKNAME="GOLDENSKY-VIP-$NAME"
echo "== GOLDENSKY VIP add: $NAME =="

# --- find the xray config holding the SG2-WS inbound (vless :3456) ---
find_cfg() {
  local f
  for f in "$@"; do
    [ -f "$f" ] || continue
    if python3 - "$f" <<'PYEOF' >/dev/null 2>&1
import json, sys
try:
    cfg = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(1)
for ib in cfg.get("inbounds", []):
    if ib.get("protocol") == "vless" and ib.get("port") == 3456:
        sys.exit(0)
sys.exit(1)
PYEOF
    then echo "$f"; return 0; fi
  done
  return 1
}
if [ -n "${XRAY_CONFIG:-}" ]; then
  CFG="$XRAY_CONFIG"
else
  CFG=$(find_cfg /usr/local/etc/xray/config.json /etc/xray/config.json /usr/local/etc/xray/*.json /etc/xray/*.json) || {
    echo "ERROR: xray config with the SG2-WS inbound (:3456) not found. Send a screenshot."
    exit 1
  }
fi
echo "config: $CFG"

# --- backup first (same safety style as rotate-sg-keys.sh) ---
TS=$(date +%Y%m%d-%H%M%S)
BK="${BACKUP_DIR:-/root/backups}/vip-add-$NAME-$TS"
mkdir -p "$BK"
cp -a "$CFG" "$BK/"
[ -f "$RECORD" ] && cp -a "$RECORD" "$BK/"

# --- generate fresh credentials on-box ---
NEW_UUID=$(cat /proc/sys/kernel/random/uuid)
NEW_PW=$(head -c 18 /dev/urandom | base64 | tr -d '/+=\n' | head -c 20)

# --- structured edit: append VLESS client + new SS inbound ---
OUT=$(python3 - "$CFG" "$NAME" "$NEW_UUID" "$NEW_PW" <<'PYEOF'
import copy, json, sys
path, name, uuid, pw = sys.argv[1:5]
try:
    cfg = json.load(open(path))
except Exception as e:
    print("ERROR: cannot parse config: %s" % e)
    sys.exit(1)
ibs = cfg.get("inbounds", [])
ws = sg2 = None
for ib in ibs:
    if ib.get("protocol") == "vless" and ib.get("port") == 3456:
        ws = ib
    if ib.get("protocol") == "shadowsocks" and ib.get("port") == 8388:
        sg2 = ib
if ws is None:
    print("ERROR: SG2-WS inbound (:3456) not found in config")
    sys.exit(1)
clients = ws.setdefault("settings", {}).setdefault("clients", [])
email = "vip_" + name
existing = None
for c in clients:
    if c.get("email") == email:
        existing = c
ss_ib = None
for ib in ibs:
    if ib.get("tag") == "vip-" + name:
        ss_ib = ib
if existing is not None and ss_ib is not None:
    # Already fully present (idempotent re-run): report the stored values.
    print("RESULT %s %s %s" % (existing.get("id"), ss_ib.get("port"),
                               ss_ib.get("settings", {}).get("password")))
    sys.exit(0)
if existing is not None or ss_ib is not None:
    print("ERROR: partial VIP entry for %s - run del-vip.sh %s first, then add again" % (name, name))
    sys.exit(1)
if clients:
    nc = copy.deepcopy(clients[0])
    nc["id"] = uuid
    nc["email"] = email
else:
    nc = {"id": uuid, "email": email}
clients.append(nc)
used = set()
for ib in ibs:
    if isinstance(ib.get("port"), int):
        used.add(ib["port"])
port = 8401
while port in used:
    port += 1
nib = {"tag": "vip-" + name, "port": port, "protocol": "shadowsocks",
       "settings": {"method": "aes-128-gcm", "password": pw, "network": "tcp,udp"}}
if sg2 is not None and "sniffing" in sg2:
    nib["sniffing"] = copy.deepcopy(sg2["sniffing"])
else:
    nib["sniffing"] = {"enabled": True, "destOverride": ["http", "tls"]}
ibs.append(nib)
cfg["inbounds"] = ibs
with open(path, "w") as fh:
    json.dump(cfg, fh, indent=2)
print("RESULT %s %s %s" % (uuid, port, pw))
PYEOF
)
RC=$?
if [ $RC -ne 0 ]; then
  echo "$OUT"
  cp -a "$BK/$(basename "$CFG")" "$CFG"
  echo "ERROR: edit failed - original config restored. Send a screenshot."
  exit 1
fi
read -r _ FUUID FPORT FPW <<EOF
$OUT
EOF
echo "vip ss port: $FPORT"

# --- validate, restart, verify (rotate-kit pattern) ---
XBIN=$(command -v xray || echo /usr/local/bin/xray)
if ! "$XBIN" run -test -config "$CFG" >/dev/null 2>&1; then
  if ! "$XBIN" -test -config "$CFG" >/dev/null 2>&1; then
    cp -a "$BK/$(basename "$CFG")" "$CFG"
    echo "ERROR: config test failed - original config restored. Send a screenshot."
    exit 1
  fi
fi
UNIT=$(systemctl list-units --type=service --all 2>/dev/null | grep -i xray | awk '{print $1}' | head -1)
[ -z "$UNIT" ] && UNIT=xray
systemctl restart "$UNIT"
sleep 2
echo "service $UNIT: $(systemctl is-active "$UNIT" 2>/dev/null)"
echo "-- ports ($FPORT / 3456 expected) --"
ss -tulnp 2>/dev/null | grep -E ":($FPORT|3456) " || echo "WARN: expected ports not seen - send a screenshot"

# --- record + print links ---
touch "$RECORD"
grep -q "^$NAME " "$RECORD" || echo "$NAME $FUUID $FPORT $FPW" >> "$RECORD"
USERINFO=$(printf 'aes-128-gcm:%s' "$FPW" | base64 -w0)
SS_LINK="ss://${USERINFO}@chithinphyu.info:${FPORT}#${LINKNAME}"
WS_LINK="vless://${FUUID}@vpn.chithinphyu.info:443?encryption=none&security=tls&sni=vpn.chithinphyu.info&fp=chrome&type=ws&host=vpn.chithinphyu.info&path=/vless&alpn=http%2F1.1#${LINKNAME}"
echo ""
echo "===== COPY THE 2 LINKS BELOW FOR $NAME ====="
echo "$SS_LINK"
echo "$WS_LINK"
echo "============================================="
echo "VIP ADD DONE"
