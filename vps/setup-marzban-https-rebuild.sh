#!/usr/bin/env bash
# setup-marzban-https.sh — Phase 3b: Caddy :2087 + hosts + probe.
# REBUILD COPY 2026-12-12, patched 2026-12-14: installs acme.sh itself if
# Phase 2 (HY2) was skipped (Spaceship interim path); deps first, output
# captured, Let's Encrypt forced (not ZeroSSL), TLS-ALPN-01 on 443 ONLY
# (TCP 80 is the LIVE gs-ohp OpenVPN payload front — never bind/kill :80);
# umask 077 scoped to the creds write
# (the 2026-12-05 leak: caddy binary/certs landed 700/600, caddy user
# locked out). Original in ../setup-marzban-https.sh untouched.
# Run as root INTERACTIVELY (it asks for the panel admin once):
#   bash setup-marzban-https.sh
set -uo pipefail
DOMAIN="marz.gloriafreeproton.io"
PORT=2087
BASE="http://127.0.0.1:8000"
CERTDIR=/usr/local/etc/caddy-marz/certs
ACME=/root/.acme.sh/acme.sh
RESULTS=""
result(){ RESULTS="$RESULTS
$1: $2"; echo "  [$2] $1"; }
[ "$(id -u)" = "0" ] || { echo "Run as root."; exit 1; }
curl -s --max-time 4 "$BASE/" >/dev/null 2>&1 || { echo "ABORT: Marzban app not answering on $BASE."; exit 1; }
# Deps FIRST, output captured (diagnosable from this log alone).
if ! command -v socat >/dev/null 2>&1 || ! command -v cron >/dev/null 2>&1 \
   || ! command -v curl >/dev/null 2>&1 || ! command -v openssl >/dev/null 2>&1; then
  echo "installing deps (socat cron curl openssl ca-certificates) ..."
  if apt-get update -qq >/tmp/acme-marz-apt.log 2>&1 \
     && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq socat cron curl openssl ca-certificates >>/tmp/acme-marz-apt.log 2>&1; then
    echo "deps installed"
  else
    echo "apt deps install FAILED, last lines:"; tail -20 /tmp/acme-marz-apt.log
  fi
fi
systemctl enable --now cron >/dev/null 2>&1 || true
if [ ! -x "$ACME" ]; then
  echo "acme.sh not found (Phase 2 skipped?) - installing..."
  curl -fsSL https://get.acme.sh 2>/tmp/acme-marz-install.log | sh -s "email=admin@$DOMAIN" >>/tmp/acme-marz-install.log 2>&1
  if [ ! -x "$ACME" ]; then
    echo "get.acme.sh install did not produce $ACME, last lines:"; tail -20 /tmp/acme-marz-install.log
    echo "fallback: tarball install from GitHub ..."
    ACME_TMP="$(mktemp -d)"
    if curl -fsSL https://github.com/acmesh-official/acme.sh/archive/refs/heads/master.tar.gz -o "$ACME_TMP/acme.tgz" 2>>/tmp/acme-marz-install.log \
       && tar -xzf "$ACME_TMP/acme.tgz" -C "$ACME_TMP" \
       && (cd "$ACME_TMP"/acme.sh-master && ./acme.sh --install -m "admin@$DOMAIN" >>/tmp/acme-marz-install.log 2>&1); then
      echo "fallback install ran"
    else
      echo "fallback install FAILED, last lines:"; tail -20 /tmp/acme-marz-install.log
    fi
    rm -rf "$ACME_TMP"
  fi
fi
[ -x "$ACME" ] || { echo "ABORT: acme.sh install failed (see output above)."; exit 1; }
command -v socat >/dev/null || { echo "ABORT: socat missing and apt install failed (see output above)."; exit 1; }
# Default CA is ZeroSSL (needs EAB/email account); force Let's Encrypt.
"$ACME" --set-default-ca --server letsencrypt >/tmp/acme-marz-ca.log 2>&1 || tail -5 /tmp/acme-marz-ca.log
"$ACME" --register-account -m "admin@$DOMAIN" --server letsencrypt >>/tmp/acme-marz-ca.log 2>&1 || true
# Cert challenge: TLS-ALPN-01 (--alpn, binds :443) ONLY. TCP 80 is gs-ohp.
if ss -tln | grep -qE "[:.]443[[:space:]]"; then echo "ABORT: TCP 443 bound - cannot issue cert via TLS-ALPN-01 (:80 is gs-ohp, never bound):"; ss -tlnp | grep -E "[:.]443[[:space:]]"; exit 1; fi
ACME_MODE="--alpn"; echo "cert via TLS-ALPN-01 (--alpn on 443; :80 gs-ohp untouched)"
if ss -tln | grep -qE "[:.]$PORT[[:space:]]"; then echo "ABORT: TCP $PORT already bound."; exit 1; fi

# --- admin creds (for hosts/probe API work) ---
read -rp "Panel admin username: " AUSER
read -rsp "Panel admin password: " APASS; echo
( umask 077; printf 'user=%s\npass=%s\n' "$AUSER" "$APASS" > /root/marzban-login.txt ); chmod 600 /root/marzban-login.txt
TOKEN="$(curl -s --max-time 8 -X POST "$BASE/api/admin/token" -d "grant_type=password&username=$AUSER&password=$APASS" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("access_token",""))' 2>/dev/null)"
[ -n "$TOKEN" ] && result "Panel admin login" "PASS" || { result "Panel admin login" "FAIL - check username/password"; echo "$RESULTS"; exit 1; }
AUTH=(-H "Authorization: Bearer $TOKEN")

# --- cert for the panel domain (TLS-ALPN-01 on 443 only) ---
mkdir -p "$CERTDIR"
if [ -f "$CERTDIR/fullchain.pem" ] && openssl x509 -in "$CERTDIR/fullchain.pem" -noout -checkend 86400 >/dev/null 2>&1; then
  echo "panel cert already valid, skipping issue"
else
  "$ACME" --issue -d "$DOMAIN" $ACME_MODE --server letsencrypt --keylength ec-256 >/tmp/acme-marz.log 2>&1 \
    || { echo "cert issue FAILED:"; tail -20 /tmp/acme-marz.log; exit 1; }
fi
"$ACME" --install-cert -d "$DOMAIN" --ecc \
  --key-file "$CERTDIR/key.pem" --fullchain-file "$CERTDIR/fullchain.pem" \
  --reloadcmd "systemctl reload caddy 2>/dev/null || systemctl restart caddy" >>/tmp/acme-marz.log 2>&1
if openssl x509 -in "$CERTDIR/fullchain.pem" -noout -text 2>/dev/null | grep -q "DNS:$DOMAIN"; then
  result "Panel cert" "PASS - $(openssl x509 -in "$CERTDIR/fullchain.pem" -noout -enddate | cut -d= -f2)"
else
  result "Panel cert" "FAIL - see /tmp/acme-marz.log"; echo "$RESULTS"; exit 1
fi

# --- Caddy binary + service ---
if ! command -v caddy >/dev/null 2>&1; then
  curl -fsSL "https://caddyserver.com/api/download?os=linux&arch=amd64" -o /usr/local/bin/caddy \
    || { echo "ABORT: caddy download failed"; exit 1; }
  chmod +x /usr/local/bin/caddy
fi
caddy version
id caddy >/dev/null 2>&1 || useradd --system --home /var/lib/caddy --shell /usr/sbin/nologin caddy
mkdir -p /etc/caddy /var/lib/caddy
cat > /etc/systemd/system/caddy.service <<'UNITEOF'
[Unit]
Description=Caddy (Marzban panel HTTPS)
After=network.target docker.service
[Service]
Type=notify
User=caddy
Group=caddy
ExecStart=/usr/local/bin/caddy run --environ --config /etc/caddy/Caddyfile
ExecReload=/usr/local/bin/caddy reload --config /etc/caddy/Caddyfile --force
TimeoutStopSec=5s
LimitNOFILE=1048576
PrivateTmp=true
ProtectSystem=full
AmbientCapabilities=CAP_NET_BIND_SERVICE
[Install]
WantedBy=multi-user.target
UNITEOF
cat > /etc/caddy/Caddyfile <<CFGEOF
$DOMAIN:$PORT {
	tls $CERTDIR/fullchain.pem $CERTDIR/key.pem
	reverse_proxy 127.0.0.1:8000
}
CFGEOF
chown -R caddy:caddy /var/lib/caddy; chmod 644 "$CERTDIR/fullchain.pem"; chmod 640 "$CERTDIR/key.pem"; chgrp caddy "$CERTDIR/key.pem" 2>/dev/null || true
caddy validate --config /etc/caddy/Caddyfile >/dev/null 2>&1 || { echo "ABORT: Caddyfile invalid"; caddy validate --config /etc/caddy/Caddyfile; exit 1; }
systemctl daemon-reload; systemctl enable caddy >/dev/null 2>&1; systemctl restart caddy; sleep 3
if systemctl is-active --quiet caddy; then result "Caddy service" "PASS - active"; else result "Caddy service" "FAIL - journalctl -u caddy"; echo "$RESULTS"; exit 1; fi

# --- HTTPS check ---
code=000
for i in $(seq 1 10); do
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 6 "https://$DOMAIN:$PORT/dashboard/" || echo 000)"
  [ "$code" = "200" ] && break; sleep 2
done
[ "$code" = "200" ] && result "Panel HTTPS" "PASS - https://$DOMAIN:$PORT/dashboard/ = 200" || result "Panel HTTPS" "FAIL - HTTP $code"

# --- probe user + link check (hosts fix if links carry the IP) ---
python3 - "$BASE" "$TOKEN" "$DOMAIN" <<'PYEOF'
import json, sys, time, urllib.request, urllib.parse
base, token, domain = sys.argv[1], sys.argv[2], sys.argv[3]
H = {"Authorization": f"Bearer {token}", "Content-Type": "application/json"}
def call(method, path, payload=None, form=False):
    data = None; headers = dict(H)
    if payload is not None:
        if form:
            data = urllib.parse.urlencode(payload).encode()
            headers["Content-Type"] = "application/x-www-form-urlencoded"
        else:
            data = json.dumps(payload).encode()
    req = urllib.request.Request(base + path, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            return r.status, json.loads(r.read().decode() or "{}")
    except urllib.error.HTTPError as e:
        return e.code, {}
    except Exception:
        return 0, {}
def links_of(user):
    st, u = call("GET", f"/api/user/{user}")
    return u.get("links", []) if st == 200 else []
st, _ = call("DELETE", "/api/user/sgprobe")
payload = {"username": "sgprobe", "status": "active",
  "proxies": {"vless": {}, "shadowsocks": {}},
  "inbounds": {"vless": ["VLESS TCP REALITY"], "shadowsocks": ["Shadowsocks TCP"]},
  "data_limit": 5368709120, "data_limit_reset_strategy": "day",
  "expire": int(time.time()) + 30 * 86400, "note": "phase3b probe"}
st, u = call("POST", "/api/user", payload)
if st not in (200, 201):
    print(f"PROBE: create failed HTTP {st}"); sys.exit(0)
links = u.get("links") or links_of("sgprobe")
def verdict(links):
    if not links: return "NOLINKS"
    if all(domain in l for l in links): return "DOMAIN"
    return "IP"
v = verdict(links)
if v == "IP":
    st, hosts = call("GET", "/api/hosts")
    if st == 200 and isinstance(hosts, dict):
        changed = False
        for tag, lst in hosts.items():
            for h in lst:
                if h.get("address") != domain:
                    h["address"] = domain; changed = True
        if changed:
            st2, _ = call("PUT", "/api/hosts", hosts)
            print(f"PROBE: hosts rewrite PUT -> HTTP {st2}")
            links = links_of("sgprobe"); v = verdict(links)
print("PROBE verdict:", v)
with open("/root/marzban-probe-links.txt", "w") as f:
    f.write("\n".join(links) + "\n")
for l in links: print("LINK:", l)
PYEOF
if grep -q "PROBE verdict: DOMAIN" /dev/null 2>/dev/null; then :; fi
if [ -s /root/marzban-probe-links.txt ]; then
  if grep -q "$DOMAIN" /root/marzban-probe-links.txt; then result "Probe links" "PASS - domain-based, saved to /root/marzban-probe-links.txt"; else result "Probe links" "CHECK - links saved to /root/marzban-probe-links.txt (may carry IP - see output above)"; fi
else
  result "Probe links" "FAIL - no links produced (see PROBE lines above)"
fi

echo
echo "================ SUMMARY ================"
echo "$RESULTS"
echo
echo "Panel: https://$DOMAIN:$PORT/dashboard/"
echo "Probe links: /root/marzban-probe-links.txt (import the SS link, exit must be this box's public IP)"
