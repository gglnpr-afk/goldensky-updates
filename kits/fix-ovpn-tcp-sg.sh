#!/bin/bash
# fix-ovpn-tcp-sg.sh — GOLDENSKY Spaceship SG (104.207.93.228)
# OpenVPN-TCP data-plane diag+fix: tunnel UP (10.10.0.2) but no data/DNS.
# Diagnose first, fix only missing NAT/FORWARD/ip_forward/pushed-DNS.
# Never touches gs-ohp, UDP500 instance, xray or any neighbour service.
# Idempotent. One final line: OVPN-TCP-FIX PASS / FAIL
set -u
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
EXPECT_IP="104.207.93.228"
TCP_SUB="10.10.0.0/24"
UDP_SUB="10.9.0.0/24"
BK="/root/ovpn-tcp-fix-backup-$(date +%Y%m%d%H%M%S)"
FAIL=0
say(){ echo "[ovpn-fix] $*"; }
warn(){ echo "[ovpn-fix] WARN: $*"; }

[ "$(id -u)" = "0" ] || { echo "OVPN-TCP-FIX FAIL (run as root)"; exit 1; }

echo "===== 1/5 identity guard ====="
say "hostname: $(hostname)"
IPS=$(hostname -I 2>/dev/null)
say "local IPs: $IPS"
case " $IPS " in
  *" $EXPECT_IP "*) say "identity OK ($EXPECT_IP)" ;;
  *) echo "OVPN-TCP-FIX FAIL (wrong box: $EXPECT_IP not in local IPs, nothing changed)"; exit 1 ;;
esac
IFACE=$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
[ -z "$IFACE" ] && IFACE="eth0"
say "wan iface: $IFACE"

mkdir -p "$BK"
iptables-save > "$BK/iptables.before" 2>/dev/null || true
sysctl net.ipv4.ip_forward > "$BK/sysctl.before" 2>/dev/null || true
for f in /etc/openvpn/server/tcp.conf /etc/openvpn/server/server.conf /etc/ufw/before.rules /etc/default/ufw; do
  [ -f "$f" ] && cp -a "$f" "$BK/$(echo "$f" | tr / _)" 2>/dev/null
done
say "backup: $BK"

echo "===== 2/5 diagnose (before) ====="
say "ip_forward: $(sysctl -n net.ipv4.ip_forward 2>/dev/null)"
say "rp_filter all: $(sysctl -n net.ipv4.conf.all.rp_filter 2>/dev/null)"
echo "--- nat POSTROUTING ---"
iptables -t nat -S POSTROUTING 2>/dev/null | grep -E "10\.(9|10)\." || echo "(no 10.9/10.10 NAT rule)"
echo "--- FORWARD (policy + 10.9/10.10) ---"
iptables -S FORWARD 2>/dev/null | head -1
iptables -S FORWARD 2>/dev/null | grep -E "10\.(9|10)\." || echo "(no 10.9/10.10 FORWARD rule)"
echo "--- FORWARD counters ---"
iptables -v -n -L FORWARD 2>/dev/null | head -15
[ -f /etc/default/ufw ] && grep -E "DEFAULT_FORWARD_POLICY" /etc/default/ufw || true
command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | head -3 || true
echo "--- tcp.conf push lines ---"
grep -E "^(port|proto|server|push|dev)" /etc/openvpn/server/tcp.conf 2>/dev/null || echo "(tcp.conf missing!)"
echo "--- units ---"
for u in openvpn-server@tcp gs-ohp; do
  say "$u: $(systemctl is-active "$u" 2>/dev/null)"
done
systemctl list-units --type=service --no-legend 2>/dev/null | grep -i openvpn || true
echo "--- tun ifaces ---"
ip -brief addr show 2>/dev/null | grep -E "tun|tap" || echo "(no tun iface)"
echo "--- listeners (neighbours) ---"
ss -tulnp 2>/dev/null | grep -E ":(80|443|500|1194|2087|5300|8080|8388|8443|8444)[[:space:]]" || true
echo "--- tcp status log tail ---"
tail -5 /var/log/openvpn-status-tcp.log 2>/dev/null || true

echo "===== 3/5 fix only what is missing ====="
# ip_forward runtime + persistent
if [ "$(sysctl -n net.ipv4.ip_forward 2>/dev/null)" != "1" ]; then
  sysctl -w net.ipv4.ip_forward=1 >/dev/null && say "ip_forward set to 1"
else
  say "ip_forward already 1"
fi
printf 'net.ipv4.ip_forward=1\n' > /etc/sysctl.d/99-gs-ovpn.conf

# NAT + FORWARD for both subnets (insert FORWARD at top, beats DROP policy)
for SUB in "$TCP_SUB" "$UDP_SUB"; do
  if iptables -t nat -C POSTROUTING -s "$SUB" -o "$IFACE" -j MASQUERADE 2>/dev/null; then
    say "NAT $SUB already present"
  else
    iptables -t nat -A POSTROUTING -s "$SUB" -o "$IFACE" -j MASQUERADE \
      && say "NAT $SUB added" || { warn "NAT $SUB add failed"; FAIL=1; }
  fi
  if iptables -C FORWARD -s "$SUB" -j ACCEPT 2>/dev/null; then
    say "FORWARD -s $SUB already present"
  else
    iptables -I FORWARD 1 -s "$SUB" -j ACCEPT \
      && say "FORWARD -s $SUB added" || { warn "FORWARD -s $SUB add failed"; FAIL=1; }
  fi
  if iptables -C FORWARD -d "$SUB" -j ACCEPT 2>/dev/null; then
    say "FORWARD -d $SUB already present"
  else
    iptables -I FORWARD 1 -d "$SUB" -j ACCEPT \
      && say "FORWARD -d $SUB added" || { warn "FORWARD -d $SUB add failed"; FAIL=1; }
  fi
done

# ufw before.rules NAT persistence (only if ufw file exists)
if [ -f /etc/ufw/before.rules ]; then
  for SUB in "$TCP_SUB" "$UDP_SUB"; do
    if ! grep -q "$SUB" /etc/ufw/before.rules; then
      printf '*nat\n:POSTROUTING ACCEPT [0:0]\n-A POSTROUTING -s %s -o %s -j MASQUERADE\nCOMMIT\n' \
        "$SUB" "$IFACE" > /tmp/gs-ovpn-nat.rules
      cat /etc/ufw/before.rules >> /tmp/gs-ovpn-nat.rules
      mv /tmp/gs-ovpn-nat.rules /etc/ufw/before.rules
      say "ufw before.rules NAT $SUB added"
    fi
  done
fi

# persist live rules
if command -v netfilter-persistent >/dev/null 2>&1; then
  netfilter-persistent save >/dev/null 2>&1 && say "netfilter-persistent saved" || warn "netfilter-persistent save failed"
elif [ -d /etc/iptables ]; then
  iptables-save > /etc/iptables/rules.v4 2>/dev/null && say "saved /etc/iptables/rules.v4" || warn "iptables-save failed"
else
  warn "no rule persistence tool found (rules live until reboot)"
fi

# tcp.conf pushed DNS + redirect-gateway (restart tcp instance only if changed)
CONF=/etc/openvpn/server/tcp.conf
CHANGED=0
if [ -f "$CONF" ]; then
  grep -q 'push "redirect-gateway' "$CONF" || { echo 'push "redirect-gateway def1 bypass-dhcp"' >> "$CONF"; CHANGED=1; say "tcp.conf redirect-gateway added"; }
  grep -q 'dhcp-option DNS' "$CONF" || { printf 'push "dhcp-option DNS 1.1.1.1"\npush "dhcp-option DNS 8.8.8.8"\n' >> "$CONF"; CHANGED=1; say "tcp.conf DNS push added"; }
  if [ "$CHANGED" = "1" ]; then
    systemctl restart openvpn-server@tcp && say "openvpn-server@tcp restarted (conf changed)" || { warn "tcp restart failed"; FAIL=1; }
    sleep 2
  else
    say "tcp.conf push lines already OK, no restart"
  fi
else
  warn "tcp.conf missing"; FAIL=1
fi

echo "===== 4/5 self-test ====="
[ "$(sysctl -n net.ipv4.ip_forward 2>/dev/null)" = "1" ] && say "ip_forward=1 OK" || { warn "ip_forward not 1"; FAIL=1; }
for SUB in "$TCP_SUB" "$UDP_SUB"; do
  iptables -t nat -C POSTROUTING -s "$SUB" -o "$IFACE" -j MASQUERADE 2>/dev/null \
    && say "NAT $SUB OK" || { warn "NAT $SUB missing"; FAIL=1; }
  iptables -C FORWARD -s "$SUB" -j ACCEPT 2>/dev/null \
    && say "FORWARD -s $SUB OK" || { warn "FORWARD -s $SUB missing"; FAIL=1; }
  iptables -C FORWARD -d "$SUB" -j ACCEPT 2>/dev/null \
    && say "FORWARD -d $SUB OK" || { warn "FORWARD -d $SUB missing"; FAIL=1; }
done
for u in openvpn-server@tcp gs-ohp; do
  if systemctl is-active --quiet "$u"; then say "$u active OK"; else warn "$u NOT active"; FAIL=1; fi
done
ss -tln 2>/dev/null | grep -qE ":1194[[:space:]]" && say "tcp 1194 listening OK" || { warn "tcp 1194 not listening"; FAIL=1; }
ss -tln 2>/dev/null | grep -qE ":80[[:space:]]" && say "gs-ohp 80 listening OK" || { warn "port 80 not listening"; FAIL=1; }
# neighbours: WARN only, never fail the kit for them
for p in 8388 8080 2087 8444; do
  ss -tln 2>/dev/null | grep -qE ":$p[[:space:]]" || warn "neighbour tcp $p not listening (check separately)"
done
for p in 500 8443 443 5300; do
  ss -uln 2>/dev/null | grep -qE ":$p[[:space:]]" || warn "neighbour udp $p not listening (check separately)"
done
if getent hosts example.com >/dev/null 2>&1; then say "box DNS resolve OK"; else warn "box DNS resolve failed"; fi
EGRESS=$(curl -s --max-time 8 https://api.ipify.org 2>/dev/null || true)
say "box egress IP: ${EGRESS:-unknown}"
[ "$EGRESS" = "$EXPECT_IP" ] || warn "egress != $EXPECT_IP (hairpin/route note, phone test decides)"

echo "===== 5/5 result ====="
echo "--- nat POSTROUTING (after) ---"
iptables -t nat -S POSTROUTING 2>/dev/null | grep -E "10\.(9|10)\." || true
echo "--- FORWARD (after) ---"
iptables -S FORWARD 2>/dev/null | grep -E "10\.(9|10)\." || true
if [ "$FAIL" = "0" ]; then
  echo "OVPN-TCP-FIX PASS"
else
  echo "OVPN-TCP-FIX FAIL (see WARN lines; backup in $BK)"
fi
