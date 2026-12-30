#!/bin/bash
# diag-ovpn-tcp-sg-v2.sh — GOLDENSKY Spaceship SG (104.207.93.228)
# READ-ONLY diagnosis: ovpn TCP tunnel UP (10.10.0.2) but no data/DNS,
# even after fix-ovpn-tcp-sg.sh PASS (NAT/FORWARD/ip_forward present).
# Captures packet COUNTS (no payload) on tun + wan for 60s while the
# user connects ovpn TCP in GOLDENSKY and taps My IP, then prints
# verdict lines that name the exact layer where packets stop.
# Changes NOTHING except installing tcpdump if missing.
# Never touches gs-ohp, UDP500, xray or any neighbour service.
set -u
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
EXPECT_IP="104.207.93.228"
CLIENT_IP="10.10.0.2"
WINDOW=60
OUT="/root/ovpn-diag-v2-$(date +%Y%m%d%H%M%S)"
mkdir -p "$OUT"
say(){ echo "[ovpn-diag] $*"; }

[ "$(id -u)" = "0" ] || { echo "OVPN-DIAG FAIL (run as root)"; exit 1; }

echo "===== 1/5 identity guard ====="
say "hostname: $(hostname)"
IPS=$(hostname -I 2>/dev/null)
say "local IPs: $IPS"
case " $IPS " in
  *" $EXPECT_IP "*) say "identity OK ($EXPECT_IP)" ;;
  *) echo "OVPN-DIAG FAIL (wrong box: $EXPECT_IP not in local IPs)"; exit 1 ;;
esac
WAN=$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
[ -z "$WAN" ] && WAN="eth0"
TUN=$(ip -o addr show 2>/dev/null | awk '$4 ~ /^10\.10\.0\.1\// {print $2; exit}')
[ -z "$TUN" ] && TUN=$(ip -o link show 2>/dev/null | awk -F': ' '$2 ~ /^tun/ {print $2; exit}')
say "wan iface: $WAN   tun iface: ${TUN:-NONE}"
say "output dir: $OUT"

echo "===== 2/5 static state ====="
say "ip_forward: $(sysctl -n net.ipv4.ip_forward 2>/dev/null)"
for i in all "$WAN" ${TUN:-}; do
  [ -n "$i" ] && say "rp_filter $i: $(sysctl -n "net.ipv4.conf.$i.rp_filter" 2>/dev/null || echo n/a)"
done
echo "--- FORWARD chain (policy, counters, all rules) ---"
iptables -v -x -n -L FORWARD --line-numbers 2>/dev/null | head -30
echo "--- nat POSTROUTING (counters) ---"
iptables -t nat -v -x -n -L POSTROUTING --line-numbers 2>/dev/null | head -15
echo "--- mangle PREROUTING (first rules, MSS clamp check) ---"
iptables -t mangle -v -x -n -L PREROUTING --line-numbers 2>/dev/null | head -8
command -v ufw >/dev/null 2>&1 && { echo "--- ufw ---"; ufw status verbose 2>/dev/null | head -12; }
command -v docker >/dev/null 2>&1 && { echo "--- docker containers ---"; docker ps --format '{{.Names}} {{.Status}}' 2>/dev/null | head -10; }
echo "--- tcp.conf ---"
grep -E "^(port|proto|dev|server|push|topology|keepalive|verb|status|user|group|persist|explicit-exit|comp|tun-mtu|mssfix|fragment)" \
  /etc/openvpn/server/tcp.conf 2>/dev/null || echo "(tcp.conf missing!)"
echo "--- units ---"
for u in openvpn-server@tcp gs-ohp; do say "$u: $(systemctl is-active "$u" 2>/dev/null)"; done
echo "--- tun/wan link stats (before) ---"
[ -n "$TUN" ] && ip -s link show "$TUN" 2>/dev/null
ip -s link show "$WAN" 2>/dev/null | head -8
echo "--- openvpn tcp status (before) ---"
cat /var/log/openvpn-status-tcp.log 2>/dev/null | head -25 || echo "(no status log)"
echo "--- conntrack entries for $CLIENT_IP (before) ---"
if command -v conntrack >/dev/null 2>&1; then
  conntrack -L 2>/dev/null | grep -c "$CLIENT_IP" || true
else
  say "(conntrack tool not installed, skipped)"
fi

echo "===== 3/5 counters BEFORE ====="
snap_counters(){
  echo "-- $1 $(date +%H:%M:%S) --"
  iptables -v -x -n -L FORWARD 2>/dev/null | grep -E "10\.10\.0\.0/24" || echo "(no 10.10 FORWARD rule)"
  iptables -t nat -v -x -n -L POSTROUTING 2>/dev/null | grep -E "10\.10\.0\.0/24" || echo "(no 10.10 NAT rule)"
  [ -n "$TUN" ] && ip -s link show "$TUN" 2>/dev/null | grep -A1 -E "RX:|TX:"
  grep -E "CLIENT_LIST|bytes" /var/log/openvpn-status-tcp.log 2>/dev/null | head -5 || true
}
snap_counters BEFORE | tee "$OUT/counters.before"

echo "===== 4/5 capture ${WINDOW}s — DO THIS NOW ON PHONE ====="
say "1) GOLDENSKY: connect ovpn TCP profile (mobile data, WiFi off)"
say "2) tap My IP, wait for result, tap CHECK AGAIN once"
say "3) open Speed test, tap START TEST"
say "Capture running ${WINDOW}s from now..."
if ! command -v tcpdump >/dev/null 2>&1; then
  say "tcpdump missing, installing..."
  DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq tcpdump >/dev/null 2>&1
fi
TUN_OK=0; WAN_OK=0
if command -v tcpdump >/dev/null 2>&1 && [ -n "$TUN" ]; then
  timeout "$WINDOW" tcpdump -i "$TUN" -n -l "host $CLIENT_IP" \
    > "$OUT/tun.txt" 2>"$OUT/tun.err" &
  TUN_PID=$!
  timeout "$WINDOW" tcpdump -i "$WAN" -n -l \
    "(udp port 53 or host 1.1.1.1 or host 94.140.14.14 or host 8.8.8.8) and not src host $CLIENT_IP" \
    > "$OUT/wan.txt" 2>"$OUT/wan.err" &
  WAN_PID=$!
  wait "$TUN_PID" 2>/dev/null; TUN_OK=1
  wait "$WAN_PID" 2>/dev/null; WAN_OK=1
else
  say "WARN: tcpdump or tun iface unavailable, counters-only window"
  sleep "$WINDOW"
fi
say "capture done"

echo "===== 5/5 counters AFTER + verdict ====="
snap_counters AFTER | tee "$OUT/counters.after"
echo "--- openvpn tcp status (after) ---"
cat /var/log/openvpn-status-tcp.log 2>/dev/null | head -25 || true
echo "--- journal openvpn-server@tcp (tail) ---"
journalctl -u openvpn-server@tcp -n 15 --no-pager 2>/dev/null | tail -15
echo "--- journal gs-ohp (tail) ---"
journalctl -u gs-ohp -n 10 --no-pager 2>/dev/null | tail -10

count(){ # count pattern file -> number (0 if file missing)
  if [ -f "$2" ]; then grep -c "$1" "$2" 2>/dev/null || true; else echo 0; fi
}
if [ "$TUN_OK" = "1" ]; then
  TUN_IN=$(count "^.*IP $CLIENT_IP\." "$OUT/tun.txt")
  TUN_OUT=$(count "^.*IP .* > $CLIENT_IP\." "$OUT/tun.txt")
  TUN_IN_DNS=$(count "IP $CLIENT_IP\.[0-9]* > .*\.53:" "$OUT/tun.txt")
  TUN_OUT_DNS=$(count "\.53 > $CLIENT_IP\." "$OUT/tun.txt")
  TUN_IN_1111=$(count "IP $CLIENT_IP\.[0-9]* > 1\.1\.1\.1\.80:" "$OUT/tun.txt")
  TUN_OUT_1111=$(count "IP 1\.1\.1\.1\.80 > $CLIENT_IP\." "$OUT/tun.txt")
  TUN_ICMP=$(count "ICMP" "$OUT/tun.txt")
  WAN_DNS_Q=$(count "IP $EXPECT_IP\.[0-9]* > .*\.53:" "$OUT/wan.txt")
  WAN_DNS_R=$(count "\.53 > $EXPECT_IP\." "$OUT/wan.txt")
  WAN_1111_OUT=$(count "IP $EXPECT_IP\.[0-9]* > 1\.1\.1\.1\.80:" "$OUT/wan.txt")
  WAN_1111_IN=$(count "IP 1\.1\.1\.1\.80 > $EXPECT_IP\." "$OUT/wan.txt")
  echo "VERDICT-COUNTS tun-in=$TUN_IN tun-out=$TUN_OUT tun-in-dns=$TUN_IN_DNS tun-out-dns=$TUN_OUT_DNS tun-in-1.1.1.1=$TUN_IN_1111 tun-out-1.1.1.1=$TUN_OUT_1111 tun-icmp=$TUN_ICMP wan-dns-q=$WAN_DNS_Q wan-dns-r=$WAN_DNS_R wan-1.1.1.1-out=$WAN_1111_OUT wan-1.1.1.1-in=$WAN_1111_IN"
  if [ "$TUN_IN" -eq 0 ]; then
    echo "VERDICT A NO-PACKETS-FROM-PHONE: nothing from $CLIENT_IP reached the server tun in ${WINDOW}s. App/TUN/DNS-config side, or ovpn was not connected during the window."
  elif [ "$TUN_IN_DNS" -gt 0 ] && [ "$WAN_DNS_Q" -eq 0 ] && [ "$TUN_OUT" -eq 0 ]; then
    echo "VERDICT B PACKETS-IN-NO-FORWARD: DNS queries enter tun but never leave wan. Server forwarding/NAT/ufw/docker drop despite rules present — see FORWARD counters above."
  elif [ "$WAN_DNS_Q" -gt 0 ] && [ "$WAN_DNS_R" -eq 0 ]; then
    echo "VERDICT C FORWARDED-NO-REPLY: DNS leaves wan, no reply returns. Upstream resolver or NAT return path broken."
  elif [ "$WAN_DNS_R" -gt 0 ] && [ "$TUN_OUT_DNS" -eq 0 ]; then
    echo "VERDICT D REPLY-NOT-RETURNED-TO-TUN: DNS replies reach wan but not the client tun. Return forwarding/rp_filter/conntrack drop."
  elif [ "$TUN_OUT" -gt 0 ]; then
    echo "VERDICT E DATA-FLOWS: packets return to the phone tun. If My IP still fails, the app check binding/DNS config is the suspect."
  else
    echo "VERDICT F INCONCLUSIVE: see counts + counters in $OUT"
  fi
else
  echo "VERDICT F INCONCLUSIVE: no tcpdump capture; compare counters.before/after in $OUT"
fi
echo "OVPN-DIAG DONE (full output dir: $OUT)"
