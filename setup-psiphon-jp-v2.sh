#!/usr/bin/env bash
# GOLDENSKY Psiphon test server kit v2 - JP box ONLY (132.243.30.104)
# v2 supersedes setup-psiphon-jp.sh (v1): v1 self-test echoed via the box
# public IP, which psiphond always refuses (server-IP/bogon forward
# block), so v1 rolled back a working server. Do NOT rerun v1. v2 proves
# forwarding via public IP-echo endpoints (egress must equal this box)
# and proves loopback forwarding stays refused. No rules weakened.
# Builds official Psiphon-Labs psiphond + ConsoleClient from pinned source,
# generates a server entry (kept in /root/psiphon-server-entry.txt, never
# printed), runs psiphond as an isolated systemd service, and self-tests a
# real tunnel per protocol. Any failure rolls back to the pre-kit state.
# Psiphon tunnel core is GPL-3.0-or-later; see LICENSE in the source tree
# this kit downloads. Rerun preserves config/entry; use --rotate to replace.
set -u
umask 022

EXPECTED_IP="132.243.30.104"
PIN_COMMIT="97c7eb11de4e7f5ebb3cfe7ee4c823764ca6aa21" # v2.0.44 tag, matches Android AAR
SRC_REPO="https://github.com/Psiphon-Labs/psiphon-tunnel-core.git"
GO_VER="1.26.12"
GO_SHA_AMD64="625e6b3f7170876645a980a9c5813c1bba8b3182ba2d06f002b8dcbb599b9f1f"
GO_SHA_ARM64="f9d17b1a3568a74cf5ff519f43de64dd6b90460fb0fc875324b3df8aba991428"
# protocol:port:transport  (all verified free on the box before any change)
PROTO_SPECS="OSSH:19001:tcp TLS-OSSH:19002:tcp UNFRONTED-MEEK-HTTPS-OSSH:19003:tcp QUIC-OSSH:19004:udp"
SVC="gs-psiphon"
SVC_USER="gspsiphon"
CONF_DIR="/etc/gs-psiphon"
BIN_DIR="/usr/local/lib/gs-psiphon"
STATE_DIR="/var/lib/gs-psiphon"
UNIT_FILE="/etc/systemd/system/gs-psiphon.service"
ENTRY_FILE="/root/psiphon-server-entry.txt"
ROTATE=0
[ "${1:-}" = "--rotate" ] && ROTATE=1

TS="$(date +%Y%m%d-%H%M%S)"
BACKUP_DIR="/root/gs-psiphon-backup-${TS}"
WORK_DIR="/root/.gs-psiphon-work-${TS}"
CHANGED=0
FW_ADDED=""
log() { echo "[psiphon-jp] $*"; }

# ---------- embedded python: ss parser + helpers (no secrets via stdin) ----
write_py_helpers() {
  mkdir -p "$WORK_DIR"
  cat > "$WORK_DIR/gshelpers.py" <<'GS_PY_HELPERS_EOF'
import re, sys

def parse_listeners(text):
    """Return set of 'proto:port' from `ss -tuln` output.
    Handles with/without Netid column, IPv4/IPv6, peer column traps."""
    out = set()
    for line in text.splitlines():
        t = line.split()
        if len(t) < 4:
            continue
        proto = None
        if t[0] in ("tcp", "udp"):
            proto = t[0]
        # local address is the first addr:port token at index >=3;
        # the peer address token comes after it and must be ignored.
        local = None
        for i in range(3, len(t)):
            if re.match(r"^.+:(?:\d+|\*)$", t[i]):
                local = t[i]
                break
        if local is None:
            continue
        port = local.rsplit(":", 1)[1]
        if not port.isdigit():
            continue
        if proto is None:
            # ss -tln / -uln without Netid: caller passes proto via argv mode
            proto = "?"
        out.add("%s:%s" % (proto, port))
    return out

if __name__ == "__main__":
    mode = sys.argv[1]
    data = open(sys.argv[2]).read()
    if mode == "listeners":
        for x in sorted(parse_listeners(data)):
            print(x)
    elif mode == "check-free":
        # argv[3] = comma list proto:port that must be absent
        have = parse_listeners(data)
        bad = [w for w in sys.argv[3].split(",") if w in have]
        if bad:
            print("OCCUPIED " + " ".join(bad))
            sys.exit(1)
        print("FREE")
    elif mode == "check-kept":
        # argv[2]=after file argv[3]=before file; ephemeral >=32768 warn-only
        before = parse_listeners(open(sys.argv[3]).read())
        after = parse_listeners(data)
        missing = [x for x in before - after
                   if int(x.rsplit(":", 1)[1]) < 32768]
        if missing:
            print("MISSING " + " ".join(sorted(missing)))
            sys.exit(1)
        print("KEPT")
GS_PY_HELPERS_EOF
}

listeners_now() { ss -tuln 2>/dev/null > "$1"; }

rollback() {
  log "ROLLBACK starting (backup: $BACKUP_DIR)"
  systemctl stop "$SVC" >/dev/null 2>&1 || true
  if [ -n "$FW_ADDED" ]; then
    for spec in $FW_ADDED; do
      p="${spec%%:*}"; tr="${spec##*:}"
      firewall-cmd --permanent --remove-port="${p}/${tr}" >/dev/null 2>&1 || true
      firewall-cmd --remove-port="${p}/${tr}" >/dev/null 2>&1 || true
      ufw delete allow "${p}/${tr}" >/dev/null 2>&1 || true
    done
  fi
  if [ -f "$BACKUP_DIR/manifest" ]; then
    # restore each backed-up path, or remove it if it did not exist before
    while IFS='|' read -r existed path; do
      [ -n "$path" ] || continue
      if [ "$existed" = "yes" ]; then
        mkdir -p "$(dirname "$path")"
        cp -a "$BACKUP_DIR/files$path" "$path" 2>/dev/null || true
      else
        rm -rf "$path"
      fi
    done < "$BACKUP_DIR/manifest"
  fi
  systemctl daemon-reload >/dev/null 2>&1 || true
  if [ -f "$UNIT_FILE" ]; then
    systemctl enable "$SVC" >/dev/null 2>&1 || true
    systemctl restart "$SVC" >/dev/null 2>&1 || true
  else
    systemctl disable "$SVC" >/dev/null 2>&1 || true
  fi
  rm -rf "$WORK_DIR"
  log "ROLLBACK done"
}

fail() {
  log "ERROR: $*"
  if [ "$CHANGED" = "1" ]; then rollback; else rm -rf "$WORK_DIR"; fi
  echo "PSIPHON-JP FAIL"
  exit 1
}

# ---------- guards: root, identity, arch, tools ---------------------------
[ "$(id -u)" = "0" ] || { echo "PSIPHON-JP FAIL (run as root)"; exit 1; }
command -v systemctl >/dev/null || { echo "PSIPHON-JP FAIL (no systemd)"; exit 1; }

HOST_IPS="$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1)"
IDENTITY_OK=0
for ip in $HOST_IPS; do [ "$ip" = "$EXPECTED_IP" ] && IDENTITY_OK=1; done
if [ "$IDENTITY_OK" != "1" ]; then
  PUB="$(curl -4 -s --max-time 10 https://api.ipify.org 2>/dev/null || true)"
  [ "$PUB" = "$EXPECTED_IP" ] && IDENTITY_OK=1
fi
log "hostname=$(hostname) local_ips=$(echo $HOST_IPS | tr '\n' ' ')"
[ "$IDENTITY_OK" = "1" ] || { echo "PSIPHON-JP FAIL (wrong box: expected $EXPECTED_IP)"; exit 1; }

case "$(uname -m)" in
  x86_64)  GO_ARCH="amd64"; GO_SHA="$GO_SHA_AMD64" ;;
  aarch64) GO_ARCH="arm64"; GO_SHA="$GO_SHA_ARM64" ;;
  *) echo "PSIPHON-JP FAIL (unsupported arch $(uname -m))"; exit 1 ;;
esac

for tool in curl tar sha256sum python3 ss awk sed grep; do
  command -v "$tool" >/dev/null || fail "missing tool: $tool"
done
if ! command -v git >/dev/null; then
  log "installing git"
  (dnf install -y git || yum install -y git || apt-get update && apt-get install -y git) >/dev/null 2>&1 \
    || fail "could not install git"
fi
FREE_KB="$(df -Pk /root | awk 'NR==2{print $4}')"
[ "${FREE_KB:-0}" -gt 3145728 ] || fail "less than 3GB free on /root"

mkdir -p "$WORK_DIR"
write_py_helpers
python3 -m py_compile "$WORK_DIR/gshelpers.py" || fail "helper compile failed"

# ---------- inventory + port guard ----------------------------------------
listeners_now "$WORK_DIR/listeners.before"
log "listeners before:"; sed 's/^/  /' "$WORK_DIR/listeners.before"
systemctl list-units --type=service --state=active --no-legend --no-pager 2>/dev/null \
  | awk '{print $1}' > "$WORK_DIR/services.before" || true
log "active services before: $(tr '\n' ' ' < "$WORK_DIR/services.before")"

WANT=""
for spec in $PROTO_SPECS; do
  rest="${spec#*:}"; port="${rest%%:*}"; tr="${rest##*:}"
  WANT="${WANT:+$WANT,}${tr}:${port}"
done
ALREADY=0
if [ -f "$CONF_DIR/psiphond.config" ] && systemctl is-active --quiet "$SVC" 2>/dev/null; then
  ALREADY=1; log "existing gs-psiphon service running (rerun mode)"
fi
if [ "$ALREADY" != "1" ]; then
  python3 "$WORK_DIR/gshelpers.py" check-free "$WORK_DIR/listeners.before" "$WANT" \
    || fail "a chosen Psiphon port is already in use; nothing changed"
  log "ports free: $WANT"
fi
if [ "$ROTATE" != "1" ] && [ -f "$CONF_DIR/psiphond.config" ] && [ ! -f "$ENTRY_FILE" ]; then
  fail "config exists but $ENTRY_FILE missing; refusing to regenerate (use --rotate)"
fi

# ---------- backup ---------------------------------------------------------
mkdir -p "$BACKUP_DIR/files"
: > "$BACKUP_DIR/manifest"
for path in "$CONF_DIR" "$BIN_DIR" "$STATE_DIR" "$UNIT_FILE" "$ENTRY_FILE"; do
  if [ -e "$path" ]; then
    echo "yes|$path" >> "$BACKUP_DIR/manifest"
    mkdir -p "$BACKUP_DIR/files$(dirname "$path")"
    cp -a "$path" "$BACKUP_DIR/files$path" || fail "backup failed for $path"
  else
    echo "no|$path" >> "$BACKUP_DIR/manifest"
  fi
done
chmod 700 "$BACKUP_DIR"
log "backup saved: $BACKUP_DIR"

# ---------- build from pinned source (staging only, no live change) -------
log "downloading Go $GO_VER ($GO_ARCH)"
curl -fsSL --proto '=https' --proto-redir '=https' \
  "https://go.dev/dl/go${GO_VER}.linux-${GO_ARCH}.tar.gz" \
  -o "$WORK_DIR/go.tar.gz" || fail "Go download failed"
echo "${GO_SHA}  $WORK_DIR/go.tar.gz" | sha256sum -c - >/dev/null \
  || fail "Go tarball sha256 mismatch"
mkdir -p "$WORK_DIR/goroot"
tar -xzf "$WORK_DIR/go.tar.gz" -C "$WORK_DIR/goroot" --strip-components=1 \
  || fail "Go extract failed"
export PATH="$WORK_DIR/goroot/bin:$PATH"
export GOTOOLCHAIN=local GOPROXY=off GOFLAGS=-mod=vendor CGO_ENABLED=0
export GOCACHE="$WORK_DIR/gocache" GOPATH="$WORK_DIR/gopath" HOME="$WORK_DIR/home"
mkdir -p "$GOCACHE" "$GOPATH" "$HOME"
go version || fail "go toolchain broken"

log "fetching psiphon-tunnel-core @ $PIN_COMMIT"
mkdir -p "$WORK_DIR/src"
git -C "$WORK_DIR/src" init -q || fail "git init failed"
git -C "$WORK_DIR/src" remote add origin "$SRC_REPO" || fail "git remote failed"
git -C "$WORK_DIR/src" fetch -q --depth 1 origin "$PIN_COMMIT" \
  || fail "source fetch failed"
git -C "$WORK_DIR/src" checkout -q FETCH_HEAD || fail "source checkout failed"
GOT_COMMIT="$(git -C "$WORK_DIR/src" rev-parse HEAD)"
[ "$GOT_COMMIT" = "$PIN_COMMIT" ] || fail "commit mismatch: $GOT_COMMIT"
[ -f "$WORK_DIR/src/LICENSE" ] || fail "LICENSE missing in source"

log "building psiphond + ConsoleClient (vendored deps, offline)"
(cd "$WORK_DIR/src/Server" && go build -p 2 -trimpath -o "$WORK_DIR/psiphond" .) \
  || fail "psiphond build failed"
(cd "$WORK_DIR/src/ConsoleClient" && go build -p 2 -trimpath -o "$WORK_DIR/ConsoleClient" .) \
  || fail "ConsoleClient build failed"
log "build ok: psiphond=$(stat -c%s "$WORK_DIR/psiphond")B client=$(stat -c%s "$WORK_DIR/ConsoleClient")B"

# ---------- install (changes start here) ----------------------------------
CHANGED=1
id "$SVC_USER" >/dev/null 2>&1 || useradd --system --no-create-home \
  --shell /usr/sbin/nologin "$SVC_USER" 2>/dev/null \
  || useradd --system --no-create-home --shell /sbin/nologin "$SVC_USER" \
  || fail "could not create user $SVC_USER"
mkdir -p "$CONF_DIR" "$BIN_DIR" "$STATE_DIR"
chown root:"$SVC_USER" "$CONF_DIR"; chmod 750 "$CONF_DIR"
chown "$SVC_USER":"$SVC_USER" "$STATE_DIR"; chmod 750 "$STATE_DIR"
install -o root -g root -m 755 "$WORK_DIR/psiphond" "$BIN_DIR/psiphond" || fail "install psiphond failed"
install -o root -g root -m 755 "$WORK_DIR/ConsoleClient" "$BIN_DIR/ConsoleClient" || fail "install client failed"
cp "$WORK_DIR/src/LICENSE" "$BIN_DIR/LICENSE" 2>/dev/null || true
echo "$PIN_COMMIT" > "$BIN_DIR/COMMIT"

if [ "$ROTATE" = "1" ] || [ ! -f "$CONF_DIR/psiphond.config" ]; then
  log "generating config + server entry (entry value not printed)"
  GEN_ARGS=""
  for spec in $PROTO_SPECS; do
    proto="${spec%%:*}"; rest="${spec#*:}"; port="${rest%%:*}"
    GEN_ARGS="$GEN_ARGS -protocol ${proto}:${port}"
  done
  # shellcheck disable=SC2086
  "$BIN_DIR/psiphond" -ipaddress "$EXPECTED_IP" \
    -config "$CONF_DIR/psiphond.config" \
    -trafficRules "$CONF_DIR/psiphond-traffic-rules.config" \
    -osl "$CONF_DIR/psiphond-osl.config" \
    -tactics "$CONF_DIR/psiphond-tactics.config" \
    -serverEntry "$WORK_DIR/server-entry.dat" \
    $GEN_ARGS generate || fail "psiphond generate failed"
  [ -s "$WORK_DIR/server-entry.dat" ] || fail "server entry not generated"
  ( umask 077; cp "$WORK_DIR/server-entry.dat" "$ENTRY_FILE" )
  chmod 600 "$ENTRY_FILE"; chown root:root "$ENTRY_FILE"
else
  log "preserving existing config + server entry (no --rotate)"
fi

# traffic rules: block forwarding to private/loopback (entry = credential)
python3 - "$CONF_DIR/psiphond-traffic-rules.config" <<'GS_PY_RULES_EOF'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
rules = d.setdefault("DefaultRules", {})
rules["DisallowSubnets"] = ["127.0.0.0/8", "10.0.0.0/8", "172.16.0.0/12",
    "192.168.0.0/16", "169.254.0.0/16", "::1/128", "fc00::/7", "fe80::/10"]
json.dump(d, open(p, "w"), indent=4)
GS_PY_RULES_EOF
[ $? -eq 0 ] || fail "traffic-rules patch failed"

# verify generated config carries exactly the chosen protocol ports
python3 - "$CONF_DIR/psiphond.config" "$PROTO_SPECS" <<'GS_PY_CFG_EOF'
import json, sys
cfg = json.load(open(sys.argv[1]))
want = {}
for spec in sys.argv[2].split():
    proto, port, _tr = spec.split(":")
    want[proto] = int(port)
got = cfg.get("TunnelProtocolPorts") or {}
if got != want:
    print("config ports mismatch got=%s want=%s" % (got, want)); sys.exit(1)
if cfg.get("ServerIPAddress") != "132.243.30.104":
    print("config IP mismatch"); sys.exit(1)
GS_PY_CFG_EOF
[ $? -eq 0 ] || fail "config verification failed"

for f in "$CONF_DIR"/*.config; do
  chown "$SVC_USER":"$SVC_USER" "$f"; chmod 600 "$f"
done
sudo -u "$SVC_USER" test -r "$CONF_DIR/psiphond.config" 2>/dev/null \
  || runuser -u "$SVC_USER" -- test -r "$CONF_DIR/psiphond.config" \
  || fail "service user cannot read config"

cat > "$UNIT_FILE" <<GS_UNIT_EOF
[Unit]
Description=GOLDENSKY Psiphon test server (psiphond)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$SVC_USER
Group=$SVC_USER
WorkingDirectory=$STATE_DIR
ExecStart=$BIN_DIR/psiphond -config $CONF_DIR/psiphond.config run
Restart=on-failure
RestartSec=3
LimitNOFILE=65536
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ReadWritePaths=$STATE_DIR
CapabilityBoundingSet=
AmbientCapabilities=

[Install]
WantedBy=multi-user.target
GS_UNIT_EOF
chmod 644 "$UNIT_FILE"

# firewall: only add our ports, only if a firewall manager is active
if systemctl is-active --quiet firewalld 2>/dev/null; then
  for spec in $PROTO_SPECS; do
    rest="${spec#*:}"; port="${rest%%:*}"; tr="${rest##*:}"
    if ! firewall-cmd --query-port="${port}/${tr}" >/dev/null 2>&1; then
      firewall-cmd --permanent --add-port="${port}/${tr}" >/dev/null || fail "firewalld add failed"
      firewall-cmd --add-port="${port}/${tr}" >/dev/null || fail "firewalld add failed"
      FW_ADDED="$FW_ADDED ${port}:${tr}"
    fi
  done
  log "firewalld ports added:${FW_ADDED:- none}"
elif command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
  for spec in $PROTO_SPECS; do
    rest="${spec#*:}"; port="${rest%%:*}"; tr="${rest##*:}"
    ufw allow "${port}/${tr}" >/dev/null || fail "ufw allow failed"
    FW_ADDED="$FW_ADDED ${port}:${tr}"
  done
  log "ufw ports added:$FW_ADDED"
else
  log "no active firewalld/ufw; cloud firewall (if any) must allow $WANT"
fi

systemctl daemon-reload || fail "daemon-reload failed"
systemctl enable "$SVC" >/dev/null 2>&1 || fail "enable failed"
systemctl restart "$SVC" || fail "service start failed"

# wait for listeners (bounded poll, dump evidence on failure)
OK=0
for i in $(seq 1 30); do
  listeners_now "$WORK_DIR/listeners.now"
  if python3 "$WORK_DIR/gshelpers.py" check-free "$WORK_DIR/listeners.now" "$WANT" >/dev/null 2>&1; then
    sleep 1
  else
    # all four present iff none of them is free: check each individually
    ALL=1
    for w in $(echo "$WANT" | tr ',' ' '); do
      python3 "$WORK_DIR/gshelpers.py" check-free "$WORK_DIR/listeners.now" "$w" >/dev/null 2>&1 && ALL=0
    done
    [ "$ALL" = "1" ] && { OK=1; break; }
    sleep 1
  fi
done
if [ "$OK" != "1" ]; then
  ss -tulnp 2>/dev/null | sed 's/^/  /' || true
  journalctl -u "$SVC" -n 40 --no-pager 2>/dev/null | sed 's/^/  /' || true
  fail "psiphond listeners did not all appear"
fi
systemctl is-active --quiet "$SVC" || fail "service not active"
log "psiphond listening: $WANT"

# neighbour check: pre-existing listeners + candidate services still up
listeners_now "$WORK_DIR/listeners.after"
python3 "$WORK_DIR/gshelpers.py" check-kept "$WORK_DIR/listeners.after" "$WORK_DIR/listeners.before" \
  || fail "a pre-existing listener disappeared"
for unit in caddy gs-xray xray gs-vipgate marzban; do
  if grep -qx "${unit}.service" "$WORK_DIR/services.before"; then
    systemctl is-active --quiet "$unit" || fail "neighbour service $unit went down"
  fi
done
log "neighbour listeners/services intact"

# ---------- self-test: real tunnel per protocol, egress-IP proof ----------
cat > "$WORK_DIR/selftest.py" <<'GS_PY_TEST_EOF'
import ipaddress, json, os, re, secrets, socket, subprocess, sys, time

BIN, ENTRY_FILE, SPECS, WORK, PUBIP = sys.argv[1:6]
entry = open(ENTRY_FILE).read().strip()
assert len(entry) > 200, "entry too short"

# v1 bug: echo target was the box public IP. psiphond
# isPortForwardPermitted() refuses forwards to bogons AND to the server's
# own ServerIPAddress (unless AllowBogons), so every protocol got SOCKS
# REP=5 even though the tunnel was up. v2 proves forwarding the way a
# customer uses it: SOCKS through the tunnel to public HTTP IP-echo
# endpoints and require the reported egress IP == this box. Production
# traffic rules stay fully closed (no AllowBogons, private subnets
# disallowed); a negative check below proves loopback forwarding is
# still refused.
IP_ECHO_HOSTS = ["api.ipify.org", "icanhazip.com",
                 "checkip.amazonaws.com", "ifconfig.me"]
FALLBACK_HOST = "example.com"  # forwarding proof only, no egress IP

def resolve_public(host):
    ips = []
    try:
        for info in socket.getaddrinfo(host, 80, socket.AF_INET,
                                       socket.SOCK_STREAM):
            ip = info[4][0]
            addr = ipaddress.ip_address(ip)
            if addr.is_global and ip not in ips:
                ips.append(ip)
    except OSError:
        pass
    return ips

ENDPOINTS = []  # (host, ip, path, kind)
for host in IP_ECHO_HOSTS:
    path = "/ip" if host == "ifconfig.me" else "/"
    for ip in resolve_public(host):
        ENDPOINTS.append((host, ip, path, "egress"))
for ip in resolve_public(FALLBACK_HOST):
    ENDPOINTS.append((FALLBACK_HOST, ip, "/", "http"))
print("selftest endpoints: " +
      " ".join("%s=%s/%s" % (h, ip, k) for h, ip, _p, k in ENDPOINTS),
      flush=True)
if not ENDPOINTS:
    print("selftest FAIL: no public endpoint resolved", flush=True)
    sys.exit(1)

def free_port():
    s = socket.socket(); s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]; s.close(); return p

def socks_connect(socks_port, ip, port, timeout=15):
    s = socket.create_connection(("127.0.0.1", socks_port), timeout=timeout)
    s.settimeout(timeout)
    s.sendall(b"\x05\x01\x00")
    greeting = s.recv(2)
    if greeting != b"\x05\x00":
        s.close(); raise RuntimeError("socks greeting %r" % greeting)
    s.sendall(b"\x05\x01\x00\x01" + socket.inet_aton(ip) +
              port.to_bytes(2, "big"))
    resp = b""
    while len(resp) < 10:
        chunk = s.recv(10 - len(resp))
        if not chunk:
            break
        resp += chunk
    return s, resp

def http_via_tunnel(socks_port, host, ip, path):
    s, resp = socks_connect(socks_port, ip, 80)
    try:
        if len(resp) != 10 or resp[1] != 0:
            raise RuntimeError("socks rep=%r" % resp)
        req = ("GET %s HTTP/1.0\r\nHost: %s\r\n"
               "User-Agent: gs-psiphon-selftest\r\n\r\n" % (path, host))
        s.sendall(req.encode())
        data = b""
        while len(data) < 65536:
            try:
                chunk = s.recv(4096)
            except socket.timeout:
                break
            if not chunk:
                break
            data += chunk
            if b"\r\n\r\n" in data and len(data) > 200:
                # enough for status + small body; keep reading briefly
                s.settimeout(2)
        return data
    finally:
        s.close()

def prove_forwarding(socks_port):
    """Return proof string or raise with last error."""
    last_err = None
    # egress-IP proof first, all endpoints, then HTTP fallback proof
    for kind_want in ("egress", "http"):
        for host, ip, path, kind in ENDPOINTS:
            if kind != kind_want:
                continue
            try:
                data = http_via_tunnel(socks_port, host, ip, path)
            except Exception as e:
                last_err = "%s: %s" % (host, e)
                continue
            if not data.startswith(b"HTTP/"):
                last_err = "%s: bad response %r" % (host, data[:60])
                continue
            if kind == "egress":
                body = data.split(b"\r\n\r\n", 1)[-1].decode(
                    "ascii", "replace")
                found = re.findall(r"\d{1,3}(?:\.\d{1,3}){3}", body)
                if PUBIP in found:
                    return "egress-ip via %s" % host
                last_err = "%s: egress %s != %s" % (host, found, PUBIP)
            else:
                return "http-forward via %s" % host
    raise RuntimeError(last_err or "no endpoint tried")

def client_log_tail(log_path, lines=25):
    try:
        txt = open(log_path, errors="replace").read().splitlines()
    except OSError:
        return "(no client log)"
    # notices never contain the server entry; cap line length anyway
    return "\n".join(line[:300] for line in txt[-lines:])

results = []
for spec in SPECS.split():
    proto = spec.split(":")[0]
    socks_port, http_port = free_port(), free_port()
    cdir = os.path.join(WORK, "client-" + proto)
    os.makedirs(cdir, exist_ok=True)
    cfg = {
        "ClientVersion": "1",
        "PropagationChannelId": secrets.token_hex(8).upper(),
        "SponsorId": secrets.token_hex(8).upper(),
        "LocalSocksProxyPort": socks_port,
        "LocalHttpProxyPort": http_port,
        "DisableRemoteServerListFetcher": True,
        "DisableDSLFetcher": True,
        "DisableTactics": True,
        "EmitDiagnosticNotices": True,
        "DataRootDirectory": cdir,
        "LimitTunnelProtocols": [proto],
        "TargetServerEntry": entry,
    }
    cfg_path = os.path.join(cdir, "client.config")
    with open(cfg_path, "w") as f:
        json.dump(cfg, f)
    os.chmod(cfg_path, 0o600)
    log_path = os.path.join(cdir, "client.log")
    with open(log_path, "wb") as lf:
        proc = subprocess.Popen([BIN, "-config", cfg_path],
                                stdout=lf, stderr=subprocess.STDOUT)
        try:
            deadline = time.time() + 90
            tunnel_up = False
            while time.time() < deadline:
                if proc.poll() is not None:
                    break
                try:
                    txt = open(log_path, errors="replace").read()
                except OSError:
                    txt = ""
                for line in txt.splitlines():
                    try:
                        n = json.loads(line)
                    except ValueError:
                        continue
                    if (n.get("noticeType") == "Tunnels"
                            and (n.get("data") or {}).get("count", 0) >= 1):
                        tunnel_up = True
                        break
                if tunnel_up:
                    break
                time.sleep(1)
            if not tunnel_up:
                raise RuntimeError("tunnel not up")
            proof, last_err = None, None
            for _attempt in range(3):
                try:
                    proof = prove_forwarding(socks_port)
                    break
                except Exception as e:
                    last_err = e
                    time.sleep(3)
            if proof is None:
                raise RuntimeError("forwarding proof failed: %s" % last_err)
            # negative check: loopback forwarding must stay refused
            # (127.0.0.1:7300 udpgw intercept is allowed by design;
            # use the OSSH listener port instead)
            s, resp = socks_connect(socks_port, "127.0.0.1", 19001)
            s.close()
            if len(resp) == 10 and resp[1] == 0:
                raise RuntimeError(
                    "loopback forward ACCEPTED - traffic rules weakened")
            results.append(proto + "=OK")
            print("selftest %s OK (%s; loopback refused rep=%d)" %
                  (proto, proof, resp[1] if len(resp) > 1 else -1),
                  flush=True)
        except Exception as e:
            results.append(proto + "=FAIL")
            print("selftest %s FAIL: %s" % (proto, e), flush=True)
            print("--- client log tail (%s) ---" % proto, flush=True)
            print(client_log_tail(log_path), flush=True)
            print("--- end client log tail ---", flush=True)
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                proc.kill()
            try:
                os.remove(cfg_path)
            except OSError:
                pass
print("selftest summary: " + " ".join(results))
sys.exit(0 if all(r.endswith("=OK") for r in results) else 1)
GS_PY_TEST_EOF
python3 -m py_compile "$WORK_DIR/selftest.py" || fail "selftest compile failed"
if ! python3 "$WORK_DIR/selftest.py" "$BIN_DIR/ConsoleClient" "$ENTRY_FILE" \
  "$PROTO_SPECS" "$WORK_DIR" "$EXPECTED_IP"; then
  log "server journal tail:"
  journalctl -u "$SVC" -n 30 --no-pager 2>/dev/null | sed 's/^/  /' || true
  fail "tunnel self-test failed"
fi

# final neighbour re-check after self-test
listeners_now "$WORK_DIR/listeners.final"
python3 "$WORK_DIR/gshelpers.py" check-kept "$WORK_DIR/listeners.final" "$WORK_DIR/listeners.before" \
  || fail "a pre-existing listener disappeared during self-test"
systemctl is-active --quiet "$SVC" || fail "service died during self-test"

rm -rf "$WORK_DIR"
log "protocols: $PROTO_SPECS"
log "server entry saved (not printed): $ENTRY_FILE"
log "backup kept: $BACKUP_DIR"
echo "PSIPHON-JP PASS"
