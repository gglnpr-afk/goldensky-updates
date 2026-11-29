#!/bin/bash
# ============================================================
# setup-ovpn-payload.sh — OpenVPN behind an HTTP payload front
#
# Adds, NEXT TO the existing OpenVPN server (which is left
# untouched — e.g. the UDP 500 instance from setup-openvpn-v2):
#
#   1. A second OpenVPN instance, TCP 1194, same PKI/certs,
#      subnet 10.10.0.0/24  (systemd: openvpn-server@tcp)
#   2. gs-ohp: a tiny HTTP payload/CONNECT proxy on port 80.
#      A client first sends an ordinary HTTP request (the
#      "payload" — CONNECT or any request line); gs-ohp answers
#      200 and then pipes raw bytes into the local OpenVPN-TCP
#      instance. To the carrier the flow starts as plain HTTP,
#      so DPI that kills bare OpenVPN-TCP lets it through.
#      The proxy can ONLY reach 127.0.0.1:1194 — not an open relay.
#
# Client side: any .ovpn for the TCP instance plus
#   http-proxy <SERVER_IP> 80
#   http-proxy-option CUSTOM-HEADER Host <any-host>
# or a tunnel app (HTTP Injector / KHM style) with
# proxy = <SERVER_IP>:80 and its own payload.
#
# Usage:  sudo bash setup-ovpn-payload.sh
# Needs:  setup-openvpn-v2.sh already run (PKI must exist).
# ============================================================
set -e
if [ "$(id -u)" != "0" ]; then
  echo "Run as root:  sudo bash setup-ovpn-payload.sh"
  exit 1
fi
if [ ! -f /etc/openvpn/server/ca.crt ]; then
  echo "No PKI found - run setup-openvpn-v2.sh first."
  exit 1
fi

echo "== 1/5 free port 80 (stop any temp http server) =="
pkill -f "http.server 80" 2>/dev/null || true
sleep 1

echo "== 2/5 OpenVPN TCP instance (1194, subnet 10.10.0.0/24) =="
cat > /etc/openvpn/server/tcp.conf <<'TCPCONF'
port 1194
proto tcp-server
dev tun
ca /etc/openvpn/server/ca.crt
cert /etc/openvpn/server/server.crt
key /etc/openvpn/server/server.key
dh none
topology subnet
server 10.10.0.0 255.255.255.0
push "redirect-gateway def1 bypass-dhcp"
push "dhcp-option DNS 1.1.1.1"
push "dhcp-option DNS 8.8.8.8"
keepalive 10 120
tls-crypt /etc/openvpn/server/ta.key
cipher AES-256-GCM
auth SHA256
user nobody
group nogroup
persist-key
persist-tun
status /var/log/openvpn-status-tcp.log
verb 3
TCPCONF

echo "== 3/5 NAT for 10.10.0.0/24 =="
sysctl -w net.ipv4.ip_forward=1 > /dev/null
IFACE=$(ip route get 1.1.1.1 2>/dev/null | awk '{print $5; exit}')
[ -z "$IFACE" ] && IFACE="eth0"
ufw allow 1194/tcp > /dev/null 2>&1 || true
ufw allow 80/tcp > /dev/null 2>&1 || true
if [ -f /etc/ufw/before.rules ] && ! grep -q "10.10.0.0/24" /etc/ufw/before.rules; then
  printf '*nat\n:POSTROUTING ACCEPT [0:0]\n-A POSTROUTING -s 10.10.0.0/24 -o %s -j MASQUERADE\nCOMMIT\n' \
    "$IFACE" > /tmp/ovpn-nat2.rules
  cat /etc/ufw/before.rules >> /tmp/ovpn-nat2.rules
  mv /tmp/ovpn-nat2.rules /etc/ufw/before.rules
fi
iptables -t nat -C POSTROUTING -s 10.10.0.0/24 -o "$IFACE" -j MASQUERADE 2>/dev/null \
  || iptables -t nat -A POSTROUTING -s 10.10.0.0/24 -o "$IFACE" -j MASQUERADE
iptables -C FORWARD -s 10.10.0.0/24 -j ACCEPT 2>/dev/null \
  || iptables -I FORWARD -s 10.10.0.0/24 -j ACCEPT
iptables -C FORWARD -d 10.10.0.0/24 -j ACCEPT 2>/dev/null \
  || iptables -I FORWARD -d 10.10.0.0/24 -j ACCEPT
netfilter-persistent save > /dev/null 2>&1 || true

echo "== 4/5 gs-ohp payload proxy (port 80 -> 127.0.0.1:1194) =="
cat > /usr/local/bin/gs-ohp.py <<'PYEOF'
#!/usr/bin/env python3
"""gs-ohp: tiny HTTP payload/CONNECT front for OpenVPN-TCP.

Accepts an HTTP CONNECT, or any HTTP request line (payload
style), answers 200, then pipes raw bytes to the local
OpenVPN TCP instance (127.0.0.1:1194). The requested target
is ignored - the ONLY thing reachable is that one backend,
so this is not an open relay.
"""
import os, socket, threading

LISTEN_PORT = int(os.environ.get("OHP_PORT", "80"))
TARGET_HOST = "127.0.0.1"
TARGET_PORT = int(os.environ.get("OHP_TARGET_PORT", "1194"))
MAX_HEAD = 16384

def log(*a):
    print("[gs-ohp]", *a, flush=True)

def pipe(src, dst):
    try:
        while True:
            data = src.recv(65536)
            if not data:
                break
            dst.sendall(data)
    except OSError:
        pass
    finally:
        try:
            dst.shutdown(socket.SHUT_WR)
        except OSError:
            pass

def handle(client, addr):
    backend = None
    try:
        client.settimeout(30)
        head = b""
        while b"\r\n\r\n" not in head:
            chunk = client.recv(4096)
            if not chunk:
                return
            head += chunk
            if len(head) > MAX_HEAD:
                return
        head, _, rest = head.partition(b"\r\n\r\n")
        line = head.split(b"\r\n", 1)[0].decode("latin1", "replace")
        log(addr[0], line[:120])
        method = line.split(" ", 1)[0].upper() if line else ""
        backend = socket.create_connection((TARGET_HOST, TARGET_PORT), timeout=10)
        if method == "CONNECT":
            client.sendall(b"HTTP/1.1 200 Connection established\r\n\r\n")
        else:
            client.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
        backend.settimeout(None)
        client.settimeout(None)
        if rest:
            backend.sendall(rest)
        t = threading.Thread(target=pipe, args=(client, backend), daemon=True)
        t.start()
        pipe(backend, client)
    except OSError as e:
        log("err", addr[0], e)
    finally:
        for s in (client, backend):
            if s is not None:
                try:
                    s.close()
                except OSError:
                    pass

def main():
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("0.0.0.0", LISTEN_PORT))
    srv.listen(128)
    log("listening on", LISTEN_PORT, "->", TARGET_HOST, TARGET_PORT)
    while True:
        c, a = srv.accept()
        threading.Thread(target=handle, args=(c, a), daemon=True).start()

if __name__ == "__main__":
    main()
PYEOF
chmod 755 /usr/local/bin/gs-ohp.py
cat > /etc/systemd/system/gs-ohp.service <<'UNITEOF'
[Unit]
Description=GS OpenVPN payload front (port 80 -> OpenVPN TCP 1194)
After=network.target openvpn-server@tcp.service

[Service]
ExecStart=/usr/bin/python3 /usr/local/bin/gs-ohp.py
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
UNITEOF

echo "== 5/5 start (daemon-reload + explicit restart) =="
systemctl daemon-reload
systemctl enable openvpn-server@tcp > /dev/null 2>&1 || true
systemctl restart openvpn-server@tcp
systemctl enable gs-ohp > /dev/null 2>&1 || true
systemctl restart gs-ohp
sleep 2
OK=1
systemctl is-active --quiet openvpn-server@tcp || { echo "openvpn-server@tcp NOT running - journalctl -u openvpn-server@tcp -n 30"; OK=0; }
systemctl is-active --quiet gs-ohp || { echo "gs-ohp NOT running - journalctl -u gs-ohp -n 30"; OK=0; }
PUBIP=$(curl -s --max-time 8 https://api.ipify.org || echo "<SERVER_IP>")
if [ "$OK" = "1" ]; then
  echo ""
  echo "Payload endpoint READY:"
  echo "  proxy  = ${PUBIP}:80  (payload / CONNECT)"
  echo "  backend= OpenVPN TCP 1194, subnet 10.10.0.0/24"
  echo "  (the existing UDP server in server.conf is untouched)"
else
  exit 1
fi
