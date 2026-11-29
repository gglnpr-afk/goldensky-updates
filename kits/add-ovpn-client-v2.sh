#!/bin/bash
# ============================================================
# add-ovpn-client-v2.sh — issue a unified .ovpn client file
#
# Builds a ready-to-import .ovpn (certs embedded, MoVPN-style)
# for the server created by setup-openvpn-v2.sh. Proto + port
# are read from server.conf automatically.
#
# Usage:  sudo bash add-ovpn-client-v2.sh <name> [host]
#   <name>  client name, e.g. myphone (tracked in /root/ovpn-users.txt)
#   [host]  address written into the file (default: this server's
#           public IP — pass a domain instead so the file survives
#           IP changes)
# Output: /root/ovpn-clients/<name>.ovpn
# Import it in FlareVPN (Import .ovpn file), OpenVPN Connect, or
# OpenVPN for Android. Re-running with the same name reuses the
# cert and just rebuilds the file.
# ============================================================
set -e
if [ "$(id -u)" != "0" ]; then
  echo "Run as root:  sudo bash add-ovpn-client-v2.sh <name> [host]"
  exit 1
fi
NAME=${1:-}
[ -z "$NAME" ] && { echo "Usage: sudo bash add-ovpn-client-v2.sh <name> [host]"; exit 1; }
[ -d /etc/openvpn/easy-rsa/pki ] || { echo "Run setup-openvpn-v2.sh first."; exit 1; }
[ -f /etc/openvpn/server/server.conf ] || { echo "server.conf missing — run setup-openvpn-v2.sh first."; exit 1; }

# Match the server: proto (tcp-server -> tcp) + port
RAW_PROTO=$(awk '$1=="proto" {print $2; exit}' /etc/openvpn/server/server.conf)
case "$RAW_PROTO" in
  tcp-server|tcp) PROTO="tcp" ;;
  udp|udp4|udp6) PROTO="udp" ;;
  *) PROTO="tcp" ;;
esac
PORT=$(awk '$1=="port" {print $2; exit}' /etc/openvpn/server/server.conf)
[ -z "$PORT" ] && PORT=1194

HOST=${2:-$(curl -s --max-time 8 https://api.ipify.org || true)}
[ -z "$HOST" ] && HOST=$(hostname -I | awk '{print $1}')

cd /etc/openvpn/easy-rsa
if [ -f "pki/issued/${NAME}.crt" ]; then
  echo "Client '$NAME' already exists — reusing its cert."
else
  echo "== cert for $NAME =="
  ./easyrsa --batch build-client-full "$NAME" nopass > /dev/null 2>&1
  echo "$NAME  $(date -u +%F)" >> /root/ovpn-users.txt
fi

mkdir -p /root/ovpn-clients
OUT=/root/ovpn-clients/${NAME}.ovpn
{
echo "client"
echo "dev tun"
echo "proto $PROTO"
echo "remote $HOST $PORT"
echo "resolv-retry infinite"
echo "nobind"
echo "persist-key"
echo "persist-tun"
echo "remote-cert-tls server"
echo "cipher AES-256-GCM"
echo "auth SHA256"
echo "verb 3"
echo "<ca>"
cat /etc/openvpn/server/ca.crt
echo "</ca>"
echo "<cert>"
cat "pki/issued/${NAME}.crt"
echo "</cert>"
echo "<key>"
cat "pki/private/${NAME}.key"
echo "</key>"
echo "<tls-crypt>"
cat /etc/openvpn/server/ta.key
echo "</tls-crypt>"
} > "$OUT"
chmod 600 "$OUT"
echo ""
echo "Created: $OUT   (remote: $HOST $PORT/$PROTO)"
echo "Get it to the phone: Termius SFTP download, or 'cat $OUT' and copy."
echo "Then import: FlareVPN -> Add profile -> Import .ovpn file."
