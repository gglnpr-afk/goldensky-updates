#!/usr/bin/env bash
# setup-marzban.sh — Phase 3a: Docker + Marzban (fresh) on 83.147.234.138.
# Run as root, detached:
#   nohup bash setup-marzban.sh > p3a.log 2>&1 &
#   tail -40 p3a.log
# Panel app lands on 127.0.0.1:8000; Caddy (:2087) + bot come later.
# x-ui (443) and gs-xray (8388/8080/25574/HY2) are NOT touched.
set -uo pipefail
DOMAIN="marz.gloriafreeproton.io"
# Rebuild-ready 2026-12-11: default to THIS box public IP (override: EXPECT_IP=x.x.x.x bash kit.sh)
EXPECT_IP="${EXPECT_IP:-$(curl -4 -s --max-time 6 ifconfig.me)}"
RESULTS=""
result(){ RESULTS="$RESULTS
$1: $2"; echo "  [$2] $1"; }
[ "$(id -u)" = "0" ] || { echo "Run as root."; exit 1; }
PUBIP="$(curl -4 -s --max-time 6 ifconfig.me || echo unknown)"
echo "Box: $(hostname) public_ip=$PUBIP"

# --- preflight: DNS + ports ---
RESOLVED="$(getent hosts $DOMAIN | awk '{print $1}' | head -1)"
echo "DNS: $DOMAIN -> ${RESOLVED:-none}"
[ "$RESOLVED" = "$EXPECT_IP" ] || { echo "ABORT: $DOMAIN must resolve to $EXPECT_IP first."; exit 1; }
for p in 8443 1080 2087; do
  if ss -tln | grep -qE "[:.]$p[[:space:]]"; then echo "ABORT: TCP $p already bound."; ss -tlnp | grep -E "[:.]$p[[:space:]]"; exit 1; fi
done
if ss -uln | grep -qE "[:.]1080[[:space:]]"; then echo "ABORT: UDP 1080 already bound."; exit 1; fi
if curl -s --max-time 3 http://127.0.0.1:8000/ >/dev/null 2>&1; then echo "ABORT: something already answers on 127.0.0.1:8000."; exit 1; fi
if [ -d /opt/marzban ]; then echo "ABORT: /opt/marzban already exists — foreign or partial install, report to Muse."; exit 1; fi
echo "preflight OK"

# --- Docker ---
if command -v docker >/dev/null 2>&1; then
  echo "docker: already installed ($(docker --version))"
else
  echo "installing Docker (get.docker.com)..."
  curl -fsSL https://get.docker.com -o /tmp/get-docker.sh && sh /tmp/get-docker.sh >/tmp/docker-install.log 2>&1
  systemctl enable docker >/dev/null 2>&1; systemctl restart docker; sleep 3
fi
if docker ps >/dev/null 2>&1; then result "Docker" "PASS - $(docker --version | cut -d, -f1)"; else result "Docker" "FAIL - see /tmp/docker-install.log"; echo "$RESULTS"; exit 1; fi

# --- Marzban (official installer) ---
echo "installing Marzban (official script)..."
curl -fsSL https://github.com/Gozargah/Marzban-scripts/raw/master/marzban.sh -o /usr/local/bin/marzban \
  && chmod +x /usr/local/bin/marzban \
  && marzban install >/root/marzban-install.log 2>&1
tail -3 /root/marzban-install.log
[ -d /opt/marzban ] || { result "Marzban install" "FAIL - /opt/marzban missing, see /root/marzban-install.log"; echo "$RESULTS"; exit 1; }

# --- wait for the app ---
ok=0
for i in $(seq 1 45); do
  if curl -s --max-time 3 http://127.0.0.1:8000/ >/dev/null 2>&1; then ok=1; break; fi
  sleep 2
done
[ "$ok" = "1" ] && result "Marzban app :8000" "PASS" || { result "Marzban app :8000" "FAIL - docker ps + logs in summary"; docker ps; }

# --- pin .env: loopback bind + subscription prefix ---
ENVF=/opt/marzban/.env
[ -f "$ENVF" ] && cp -a "$ENVF" "$ENVF.bak-$(date +%s)"
set_env(){ # key value
  if grep -q "^$1=" "$ENVF"; then sed -i "s|^$1=.*|$1 = $2|" "$ENVF"; else echo "$1 = $2" >> "$ENVF"; fi
}
touch "$ENVF"
set_env UVICORN_HOST "127.0.0.1"
set_env UVICORN_PORT "8000"
set_env XRAY_SUBSCRIPTION_URL_PREFIX "https://marz.gloriafreeproton.io:2087"
grep -E "^(UVICORN_HOST|UVICORN_PORT|XRAY_SUBSCRIPTION_URL_PREFIX)" "$ENVF"

# --- custom xray config (VLESS 8443 plain + SS 1080, bot-compatible tags) ---
XC=/var/lib/marzban/xray_config.json
mkdir -p /var/lib/marzban
[ -f "$XC" ] && cp -a "$XC" "$XC.bak-$(date +%s)" && echo "xray config backup made"
cat > "$XC" <<'GSXRAYEOF'
{
  "log": {
    "loglevel": "warning"
  },
  "inbounds": [
    {
      "tag": "__API_INBOUND__",
      "listen": "127.0.0.1",
      "port": 62050,
      "protocol": "dokodemo-door",
      "settings": {
        "address": "127.0.0.1"
      }
    },
    {
      "tag": "VLESS TCP REALITY",
      "listen": "0.0.0.0",
      "port": 8443,
      "protocol": "vless",
      "settings": {
        "clients": [],
        "decryption": "none",
        "fallbacks": []
      },
      "streamSettings": {
        "network": "tcp",
        "security": "none",
        "tcpSettings": {
          "acceptProxyProtocol": false,
          "header": {
            "type": "none"
          }
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": [
          "http",
          "tls"
        ]
      }
    },
    {
      "tag": "Shadowsocks TCP",
      "listen": "0.0.0.0",
      "port": 1080,
      "protocol": "shadowsocks",
      "settings": {
        "clients": [],
        "network": "tcp,udp"
      },
      "sniffing": {
        "enabled": true,
        "destOverride": [
          "http",
          "tls"
        ]
      }
    }
  ],
  "outbounds": [
    {
      "tag": "DIRECT",
      "protocol": "freedom",
      "settings": {
        "domainStrategy": "UseIP"
      }
    },
    {
      "tag": "BLOCK",
      "protocol": "blackhole"
    }
  ],
  "routing": {
    "domainStrategy": "AsIs",
    "rules": [
      {
        "type": "field",
        "ip": [
          "geoip:private"
        ],
        "outboundTag": "BLOCK"
      }
    ]
  }
}
GSXRAYEOF
echo "xray config written"

# --- restart Marzban with the new env + config ---
marzban restart >/dev/null 2>&1 || (cd /opt/marzban && docker compose up -d >/dev/null 2>&1)
sleep 5
ok=0
for i in $(seq 1 30); do
  if curl -s --max-time 3 http://127.0.0.1:8000/ >/dev/null 2>&1; then ok=1; break; fi
  sleep 2
done
[ "$ok" = "1" ] && result "Marzban app after config" "PASS - answers on 127.0.0.1:8000" || result "Marzban app after config" "FAIL"
sleep 3
ss -tln | grep -qE "[:.]8443[[:space:]]" && result "VLESS TCP 8443" "PASS - listening" || result "VLESS TCP 8443" "FAIL - not listening (check docker logs marzban)"
ss -tln | grep -qE "[:.]1080[[:space:]]" && ss -uln | grep -qE "[:.]1080[[:space:]]" && result "SS 1080 tcp+udp" "PASS - listening" || result "SS 1080 tcp+udp" "FAIL"
docker ps --format '{{.Names}} {{.Status}}' | grep -i marzban || true

echo
echo "================ SUMMARY ================"
echo "$RESULTS"
echo
echo "NEXT (you, interactive): create the panel admin —"
echo "  marzban cli admin create"
echo "Pick a username + password; keep them for Phase 3b/3c."
