#!/bin/bash
# GOLDENSKY VIP key revoke - runs on the FirstByte SG box (46.8.125.49), as root.
# Usage: sudo bash del-vip.sh <name>     (name: a-z 0-9 _ - only)
#
# Removes ONLY that user's VIP entries:
#   - the VLESS client with email vip_<name> on the SG2-WS inbound (:3456)
#   - the Shadowsocks inbound tagged vip-<name>
# and drops the line from /root/vip-users.txt. Shared keys + the FREE
# inbound/meter are NOT touched. This is the revoke path if a VIP key leaks.
set -u
NAME="${1:-}"
if ! printf '%s' "$NAME" | grep -qE '^[a-z0-9_-]+$'; then
  echo "Usage: sudo bash del-vip.sh <name>   (name: a-z 0-9 _ - only)"
  exit 1
fi
command -v python3 >/dev/null 2>&1 || { echo "ERROR: python3 not found on this box. Send a screenshot."; exit 1; }
RECORD="${VIP_RECORD:-/root/vip-users.txt}"
echo "== GOLDENSKY VIP delete: $NAME =="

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

# --- backup first ---
TS=$(date +%Y%m%d-%H%M%S)
BK="${BACKUP_DIR:-/root/backups}/vip-del-$NAME-$TS"
mkdir -p "$BK"
cp -a "$CFG" "$BK/"
[ -f "$RECORD" ] && cp -a "$RECORD" "$BK/"

# --- structured edit: remove this user's client + inbound only ---
OUT=$(python3 - "$CFG" "$NAME" <<'PYEOF'
import json, sys
path, name = sys.argv[1:3]
try:
    cfg = json.load(open(path))
except Exception as e:
    print("ERROR: cannot parse config: %s" % e)
    sys.exit(1)
ibs = cfg.get("inbounds", [])
email = "vip_" + name
tag = "vip-" + name
removed_clients = 0
removed_inbounds = 0
for ib in ibs:
    if ib.get("protocol") == "vless" and ib.get("port") == 3456:
        clients = ib.get("settings", {}).get("clients", [])
        kept = [c for c in clients if c.get("email") != email]
        removed_clients += len(clients) - len(kept)
        ib["settings"]["clients"] = kept
kept_ibs = []
for ib in ibs:
    if ib.get("tag") == tag:
        removed_inbounds += 1
    else:
        kept_ibs.append(ib)
if removed_clients == 0 and removed_inbounds == 0:
    print("NOTFOUND")
    sys.exit(0)
cfg["inbounds"] = kept_ibs
with open(path, "w") as fh:
    json.dump(cfg, fh, indent=2)
print("REMOVED %s %s" % (removed_clients, removed_inbounds))
PYEOF
)
RC=$?
if [ $RC -ne 0 ]; then
  echo "$OUT"
  cp -a "$BK/$(basename "$CFG")" "$CFG"
  echo "ERROR: edit failed - original config restored. Send a screenshot."
  exit 1
fi

drop_record() {
  if [ -f "$RECORD" ] && grep -q "^$NAME " "$RECORD"; then
    grep -v "^$NAME " "$RECORD" > "$RECORD.tmp" || true
    mv "$RECORD.tmp" "$RECORD"
    echo "record removed from $RECORD"
  fi
}

if [ "$OUT" = "NOTFOUND" ]; then
  if [ -f "$RECORD" ] && grep -q "^$NAME " "$RECORD"; then
    drop_record
    echo "NOTE: $NAME was not in the config (already removed?) - record cleaned."
    echo "VIP DEL DONE"
    exit 0
  fi
  echo "ERROR: no VIP user named $NAME found. Nothing changed."
  exit 1
fi
echo "removed: $OUT (vless clients / ss inbounds)"

# --- validate, restart, verify ---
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
echo "-- ports (8388 / 3456 / 3460 / 3461 expected) --"
ss -tulnp 2>/dev/null | grep -E ':(8388|3456|3460|3461) ' || echo "WARN: expected ports not seen - send a screenshot"

drop_record
echo "VIP DEL DONE"
