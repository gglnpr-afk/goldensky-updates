#!/bin/bash
# GOLDENSKY SG key rotation - runs on the FirstByte SG box (46.8.125.49), as root.
# Rotates SG2 SS password + SG2-WS UUID + SG-FREE UUID in the Xray config.
# Old values are already leaked, so they are embedded for find/replace.
# NEW values are generated on-box and never leave the box except in the
# 3 links printed at the end (the owner copies them back to update the list).
set -u
OLD_SG2_PW='XB808KBrC6KD3qaLwG+nbg=='
OLD_WS_UUID='ca5e7b36-0eef-4797-96bb-ca14f5f337ef'
OLD_FREE_UUID='041b0eb5-5865-408d-950f-28fb210730ed'
WS_LINK_TMPL='vless://ca5e7b36-0eef-4797-96bb-ca14f5f337ef@vpn.chithinphyu.info:443?encryption=none&security=tls&sni=vpn.chithinphyu.info&fp=chrome&type=ws&host=vpn.chithinphyu.info&path=/vless&alpn=http%2F1.1#GOLDENSKY-SG2-WS'
FREE_LINK_TMPL='vless://041b0eb5-5865-408d-950f-28fb210730ed@free.chithinphyu.info:443?encryption=none&security=tls&sni=free.chithinphyu.info&fp=chrome&alpn=http%2F1.1&type=ws&host=free.chithinphyu.info&path=/vless#GOLDENSKY-SG-FREE-300GB'
TS=$(date +%Y%m%d-%H%M%S)
BK=/root/backups/rotate-$TS
mkdir -p "$BK"
echo "== GOLDENSKY SG key rotation =="
NEW_SG2_PW=$(head -c 18 /dev/urandom | base64 | tr -d '/+=\n' | head -c 20)
NEW_WS_UUID=$(cat /proc/sys/kernel/random/uuid)
NEW_FREE_UUID=$(cat /proc/sys/kernel/random/uuid)
FOUND_PW=0; FOUND_WS=0; FOUND_FREE=0
CHANGED=""
for f in /usr/local/etc/xray/config.json /etc/xray/config.json /usr/local/etc/xray/*.json /etc/xray/*.json; do
  [ -f "$f" ] || continue
  HIT=0
  if grep -qF "$OLD_SG2_PW" "$f"; then FOUND_PW=1; HIT=1; fi
  if grep -qF "$OLD_WS_UUID" "$f"; then FOUND_WS=1; HIT=1; fi
  if grep -qF "$OLD_FREE_UUID" "$f"; then FOUND_FREE=1; HIT=1; fi
  if [ $HIT -eq 1 ]; then
    cp -a "$f" "$BK/"
    sed -i "s/$OLD_WS_UUID/$NEW_WS_UUID/g; s/$OLD_FREE_UUID/$NEW_FREE_UUID/g; s/$OLD_SG2_PW/$NEW_SG2_PW/g" "$f"
    CHANGED="$CHANGED $f"
    echo "updated: $f"
  fi
done
echo "found: SG2pw=$FOUND_PW WS=$FOUND_WS FREE=$FOUND_FREE"
if [ -z "$CHANGED" ] || [ $FOUND_PW -eq 0 ] || [ $FOUND_WS -eq 0 ] || [ $FOUND_FREE -eq 0 ]; then
  echo "ERROR: not all old keys were found - restoring originals."
  for f in $CHANGED; do cp -a "$BK/$(basename "$f")" "$f"; done
  echo "Nothing changed. Send a screenshot of this output."
  exit 1
fi
XBIN=$(command -v xray || echo /usr/local/bin/xray)
OK=1
for f in $CHANGED; do
  if ! "$XBIN" run -test -config "$f" >/dev/null 2>&1; then
    if ! "$XBIN" -test -config "$f" >/dev/null 2>&1; then OK=0; fi
  fi
done
if [ $OK -eq 0 ]; then
  for f in $CHANGED; do cp -a "$BK/$(basename "$f")" "$f"; done
  echo "ERROR: config test failed - restored originals. Send a screenshot."
  exit 1
fi
UNIT=$(systemctl list-units --type=service --all 2>/dev/null | grep -i xray | awk '{print $1}' | head -1)
[ -z "$UNIT" ] && UNIT=xray
systemctl restart "$UNIT"
sleep 2
echo "service $UNIT: $(systemctl is-active "$UNIT" 2>/dev/null)"
echo "-- ports (8388 / 3456 / 3460 / 3461 expected) --"
ss -tlnp 2>/dev/null | grep -E ':(8388|3456|3460|3461) ' || echo "WARN: expected ports not seen - send a screenshot"
OTHERS=$(grep -rlF "$OLD_FREE_UUID" /usr/local/bin /root /etc/cron.d /etc/crontab 2>/dev/null | grep -v "$BK" || true)
[ -n "$OTHERS" ] && echo "NOTE: old FREE uuid also in: $OTHERS"
USERINFO=$(printf 'aes-128-gcm:%s' "$NEW_SG2_PW" | base64 -w0)
NEW_SG2_LINK="ss://${USERINFO}@chithinphyu.info:8388#GOLDENSKY-SG2"
NEW_WS_LINK=$(printf '%s' "$WS_LINK_TMPL" | sed "s/$OLD_WS_UUID/$NEW_WS_UUID/")
NEW_FREE_LINK=$(printf '%s' "$FREE_LINK_TMPL" | sed "s/$OLD_FREE_UUID/$NEW_FREE_UUID/")
echo ""
echo "===== COPY THE 3 LINES BELOW ====="
echo "$NEW_SG2_LINK"
echo "$NEW_WS_LINK"
echo "$NEW_FREE_LINK"
echo "==================================="
echo "ROTATE DONE"
