#!/bin/bash
# ============================================================
# setup-openvpn-v2.sh — own OpenVPN server (one-shot)
#
# v2 of the Oct kit: protocol is selectable. Default = TCP 1194
# (MoVPN-style; TCP passes restrictive Myanmar carrier networks
# where UDP gets blocked). Pass "udp" for classic UDP 1194.
#
# What it does:
#   1. Installs openvpn + easy-rsa.
#   2. Builds PKI (CA + server cert) + tls-crypt key.
#   3. Writes server.conf: port 1194, subnet 10.9.0.0/24 (avoids
#      the 10.8.0.0/24 clash with GOLDENSKY's TUN), full-tunnel
#      redirect-gateway, DNS 1.1.1.1 / 8.8.8.8, AES-256-GCM.
#   4. ip_forward + NAT (iptables, persisted) + ufw allow if present.
#   5. Enables + explicitly RESTARTS openvpn-server@server.
#
# Usage:  sudo bash setup-openvpn-v2.sh [tcp|udp]
# Then:   sudo bash add-ovpn-client-v2.sh <name> [host]
#
# NOTE (cloud VPS with a provider firewall, e.g. Lightsail):
# also open 1194 (TCP or UDP, matching your choice) in the
# provider's Networking panel. Spaceship/Vultr-style boxes with no
# external firewall need nothing extra.
# ============================================================
set -e
if [ "$(id -u)" != "0" ]; then
  echo "Run as root:  sudo bash setup-openvpn-v2.sh [tcp|udp]"
  exit 1
fi

PROTO="${1:-tcp}"
case "$PROTO" in
  tcp) SERVER_PROTO="tcp-server" ;;
  udp) SERVER_PROTO="udp" ;;
  *) echo "Usage: sudo bash setup-openvpn-v2.sh [tcp|udp]"; exit 1 ;;
esac
PORT=1194
OVPN_SUBNET="10.9.0.0/24"

echo "== 1/5 packages =="
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq openvpn easy-rsa iptables-persistent curl > /dev/null

echo "== 2/5 PKI (CA + server cert) =="
if [ -f /etc/openvpn/server/ca.crt ]; then
  echo "PKI already exists — keeping it (existing clients stay valid)."
else
  rm -rf /etc/openvpn/easy-rsa
  mkdir -p /etc/openvpn/easy-rsa /etc/openvpn/server
  cp -r /usr/share/easy-rsa/* /etc/openvpn/easy-rsa/
  cd /etc/openvpn/easy-rsa
  ./easyrsa init-pki > /dev/null 2>&1
  ./easyrsa --batch build-ca nopass > /dev/null 2>&1
  ./easyrsa --batch build-server-full server nopass > /dev/null 2>&1
  openvpn --genkey secret /etc/openvpn/server/ta.key
  cp pki/ca.crt pki/issued/server.crt pki/private/server.key /etc/openvpn/server/
  chmod 600 /etc/openvpn/server/server.key /etc/openvpn/server/ta.key
fi

echo "== 3/5 server.conf (proto $PROTO, port $PORT) =="
{
echo "port $PORT"
echo "proto $SERVER_PROTO"
echo "dev tun"
echo "ca /etc/openvpn/server/ca.crt"
echo "cert /etc/openvpn/server/server.crt"
echo "key /etc/openvpn/server/server.key"
echo "dh none"
echo "topology subnet"
echo "server 10.9.0.0 255.255.255.0"
echo 'push "redirect-gateway def1 bypass-dhcp"'
echo 'push "dhcp-option DNS 1.1.1.1"'
echo 'push "dhcp-option DNS 8.8.8.8"'
echo "keepalive 10 120"
echo "tls-crypt /etc/openvpn/server/ta.key"
echo "cipher AES-256-GCM"
echo "auth SHA256"
echo "user nobody"
echo "group nogroup"
echo "persist-key"
echo "persist-tun"
echo "status /var/log/openvpn-status.log"
echo "verb 3"
[ "$PROTO" = "udp" ] && echo "explicit-exit-notify 1"
} > /etc/openvpn/server/server.conf

echo "== 4/5 forwarding + NAT + firewall =="
sysctl -w net.ipv4.ip_forward=1 > /dev/null
grep -q "^net.ipv4.ip_forward=1" /etc/sysctl.conf 2>/dev/null \
  || echo "net.ipv4.ip_forward=1" >> /etc/sysctl.conf
IFACE=$(ip route get 1.1.1.1 2>/dev/null | awk '{print $5; exit}')
[ -z "$IFACE" ] && IFACE="eth0"
ufw allow ${PORT}/${PROTO} > /dev/null 2>&1 || true
if [ -f /etc/ufw/before.rules ] && ! grep -q "10.9.0.0/24" /etc/ufw/before.rules; then
  printf '*nat\n:POSTROUTING ACCEPT [0:0]\n-A POSTROUTING -s 10.9.0.0/24 -o %s -j MASQUERADE\nCOMMIT\n' \
    "$IFACE" > /tmp/ovpn-nat.rules
  cat /etc/ufw/before.rules >> /tmp/ovpn-nat.rules
  mv /tmp/ovpn-nat.rules /etc/ufw/before.rules
fi
iptables -t nat -C POSTROUTING -s $OVPN_SUBNET -o "$IFACE" -j MASQUERADE 2>/dev/null \
  || iptables -t nat -A POSTROUTING -s $OVPN_SUBNET -o "$IFACE" -j MASQUERADE
iptables -C FORWARD -s $OVPN_SUBNET -j ACCEPT 2>/dev/null \
  || iptables -I FORWARD -s $OVPN_SUBNET -j ACCEPT
iptables -C FORWARD -d $OVPN_SUBNET -j ACCEPT 2>/dev/null \
  || iptables -I FORWARD -d $OVPN_SUBNET -j ACCEPT
netfilter-persistent save > /dev/null 2>&1 || true

echo "== 5/5 start (enable + explicit restart) =="
systemctl enable openvpn-server@server > /dev/null 2>&1 || true
systemctl restart openvpn-server@server
sleep 2
if systemctl is-active --quiet openvpn-server@server; then
  echo "OpenVPN server: RUNNING ($PROTO $PORT, subnet $OVPN_SUBNET)"
else
  echo "FAILED to start - check: journalctl -u openvpn-server@server -n 30"
  exit 1
fi
echo ""
echo "NEXT: create a client file:"
echo "  bash add-ovpn-client-v2.sh <name> [host]"
echo "  e.g. bash add-ovpn-client-v2.sh myphone"
