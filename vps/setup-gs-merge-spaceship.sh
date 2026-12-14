#!/usr/bin/env bash
# setup-gs-merge-spaceship.sh — GOLDENSKY merge kit for Spaceship SG
# (104.207.93.228, Debian, root). Adds to the EXISTING xray service
# (config /usr/local/etc/xray/config.json):
#   VMess    TCP 8080   tag gs-vmess  host busterzone.mobi  GOLDENSKY-FREE2
#   VLESS    TCP 25574  tag gs-vless  ONLY if 25574 is free (an existing
#                       25574 inbound is left completely untouched)
#   HY2      UDP 8443   tag gs-hy2    busterzone.mobi, real Let's Encrypt
#                       cert via acme.sh TLS-ALPN-01 on 443 ONLY. TCP 80 is
#                       the LIVE gs-ohp OpenVPN payload front — this kit
#                       must NEVER bind or kill :80.
#   VLESS 25574 may already be served by a SEPARATE old xray instance
#   (bound outside this config): that is a SKIP/PASS, left untouched,
#   never a kit failure. Cert/HY2 failure likewise only skips HY2 —
#   VMess + regression PASS still commits (PARTIAL, no rollback).
# MUST NOT break what already runs here: Argo VLESS+WS 127.0.0.1:8082
# (Cloudflare Tunnel) and Shadowsocks ss-main :8388. Every config change
# is wrapped in backup + `xray -test -c` + rollback of just that step;
# the final restart verifies 8082 + 8388 are still listening and rolls
# back to the pre-kit config if not.
# All credentials are generated FRESH on this box (or reused from this
# kit's own state file on re-run). No old-kit credentials are reused.
# Existing config secrets are never printed (tag/port/protocol only).
# Idempotent, no interactive prompts — safe detached:
#   nohup bash setup-gs-merge-spaceship.sh > /root/gs-merge.log 2>&1 &
# Links saved to /root/gs-links.txt (0600). Re-run = skip existing
# inbounds, re-run self-tests.
# v3 (2026-12-14, after v1+v2 rolled back): THE bug was config perms —
# the helper's atomic write (mkstemp 0600, root) replaced config.json
# with a root-only file; xray runs as user `xray`, journal said
# "open /usr/local/etc/xray/config.json: permission denied", exit 23,
# while root-run `xray -test` passed. v3 preserves mode/owner in the
# helper AND chown/chmod + readability-verifies config and cert files
# after EVERY write (merge, rollback restore, cert install, and in the
# acme reloadcmd forever). It also runtime-preflights the merged
# config in a throwaway xray process AS the service user on remapped
# ports before touching the live service, and SKIPs (not aborts) any
# inbound whose port is bound by a foreign process.
set -uo pipefail

DOMAIN="busterzone.mobi"
EXPECT_IP="${EXPECT_IP:-104.207.93.228}"
CFG=/usr/local/etc/xray/config.json
CERTDIR=/usr/local/etc/xray/certs
LINKS_FILE=/root/gs-links.txt
STATE_FILE=/root/.gs-merge-state.json
TS="$(date +%Y%m%d-%H%M%S)-$$"
RESULTS=""
FAILFLAG=0
PARTIALFLAG=0
result(){ RESULTS="$RESULTS
$1: $2"; echo "  [$2] $1"; case "$2" in FAIL*) FAILFLAG=1;; SKIP*) PARTIALFLAG=1;; esac; }
tcp_busy(){ ss -tln 2>/dev/null | grep -qE "[:.]$1[[:space:]]"; }
udp_busy(){ ss -uln 2>/dev/null | grep -qE "[:.]$1[[:space:]]"; }
ERR_LINES=""

# --- perms: THE v1/v2 bug. xray runs as a service user (not root);
# every config/cert write must leave files readable by that user. ---
XRAY_USER="root"
detect_xray_user(){
  local u
  u="$(systemctl show -p User --value xray 2>/dev/null || true)"
  if [ -n "$u" ] && id "$u" >/dev/null 2>&1; then
    XRAY_USER="$u"
  elif id xray >/dev/null 2>&1; then
    XRAY_USER="xray"
  else
    XRAY_USER="root"
  fi
  echo "xray service user: $XRAY_USER"
  if [ "$XRAY_USER" != "root" ]; then
    RELOADCMD="chown $XRAY_USER $CERTDIR/fullchain.pem $CERTDIR/key.pem; chmod 644 $CERTDIR/fullchain.pem; chmod 600 $CERTDIR/key.pem; systemctl restart xray"
  else
    RELOADCMD="systemctl restart xray"
  fi
}
fix_config_perms(){
  if [ "$XRAY_USER" != "root" ]; then
    chown "$XRAY_USER" "$CFG" 2>/dev/null || true
    chmod 640 "$CFG" 2>/dev/null || true
  else
    chmod 644 "$CFG" 2>/dev/null || true
  fi
  ls -l "$CFG" 2>/dev/null | sed 's/^/  config perms: /'
}
fix_cert_perms(){
  [ -d "$CERTDIR" ] || return 0
  if [ "$XRAY_USER" != "root" ]; then
    chown "$XRAY_USER" "$CERTDIR" 2>/dev/null || true
    chmod 750 "$CERTDIR" 2>/dev/null || true
    [ -f "$CERTDIR/fullchain.pem" ] && { chown "$XRAY_USER" "$CERTDIR/fullchain.pem" 2>/dev/null; chmod 644 "$CERTDIR/fullchain.pem" 2>/dev/null; }
    [ -f "$CERTDIR/key.pem" ] && { chown "$XRAY_USER" "$CERTDIR/key.pem" 2>/dev/null; chmod 600 "$CERTDIR/key.pem" 2>/dev/null; }
  else
    chmod 755 "$CERTDIR" 2>/dev/null || true
    [ -f "$CERTDIR/fullchain.pem" ] && chmod 644 "$CERTDIR/fullchain.pem" 2>/dev/null
    [ -f "$CERTDIR/key.pem" ] && chmod 600 "$CERTDIR/key.pem" 2>/dev/null
  fi
  ls -ld "$CERTDIR" 2>/dev/null | sed 's/^/  certdir perms: /'
  ls -l "$CERTDIR/fullchain.pem" "$CERTDIR/key.pem" 2>/dev/null | sed 's/^/  cert perms: /'
  return 0
}
readable_as_xray(){ # path -> 0 if the service user can read it
  [ "$XRAY_USER" = "root" ] && return 0
  if command -v runuser >/dev/null 2>&1; then
    runuser -u "$XRAY_USER" -- test -r "$1" 2>/dev/null
  elif command -v sudo >/dev/null 2>&1; then
    sudo -u "$XRAY_USER" test -r "$1" 2>/dev/null
  else
    return 0
  fi
}

# ---------- embedded python merge helper (fixture-tested offline) ----------
PYHELPER="$(mktemp /tmp/gs-merge-helper-XXXXXX.py)"
trap 'rm -f "$PYHELPER"' EXIT
cat > "$PYHELPER" <<'GSPYEOF'
import json, os, stat, sys, tempfile

def load(path):
    with open(path) as f:
        return json.load(f)

def save(path, cfg):
    # Preserve the destination's mode AND owner. mkstemp creates 0600
    # owned by the writer (root); replacing config.json with that made
    # it unreadable to the xray service user (v1/v2 rollback bug:
    # "config.json: permission denied", exit 23).
    d = os.path.dirname(path) or "."
    try:
        st = os.stat(path)
    except OSError:
        st = None
    fd, tmp = tempfile.mkstemp(dir=d, prefix=".gs-merge-", suffix=".json")
    try:
        with os.fdopen(fd, "w") as f:
            json.dump(cfg, f, indent=2)
            f.write("\n")
            if st is not None:
                os.fchmod(f.fileno(), stat.S_IMODE(st.st_mode))
                try:
                    os.fchown(f.fileno(), st.st_uid, st.st_gid)
                except OSError:
                    pass
            else:
                os.fchmod(f.fileno(), 0o644)
        os.replace(tmp, path)
    except BaseException:
        try: os.unlink(tmp)
        except OSError: pass
        raise

SNIFF = {"enabled": True, "destOverride": ["http", "tls"]}

def hy2_inbound(auth, certdir, fmt):
    tls = {"alpn": ["h3"], "certificates": [
        {"certificateFile": certdir + "/fullchain.pem",
         "keyFile": certdir + "/key.pem"}]}
    if fmt == "A":
        # Xray 26.10+ inbound format: version+clients in settings,
        # NO stream-level hysteriaSettings.
        return {"tag": "gs-hy2", "listen": "0.0.0.0", "port": 8443,
                "protocol": "hysteria",
                "settings": {"version": 2,
                             "clients": [{"auth": auth, "email": "main"}]},
                "streamSettings": {"network": "hysteria", "security": "tls",
                                   "tlsSettings": tls},
                "sniffing": dict(SNIFF)}
    else:
        # Older format: stream-level hysteriaSettings {version, auth}.
        return {"tag": "gs-hy2", "listen": "0.0.0.0", "port": 8443,
                "protocol": "hysteria",
                "settings": {"clients": [{"auth": auth, "email": "main"}]},
                "streamSettings": {"network": "hysteria", "security": "tls",
                                   "hysteriaSettings": {"version": 2, "auth": auth},
                                   "tlsSettings": tls},
                "sniffing": dict(SNIFF)}

def add(path, inbound):
    cfg = load(path)
    inbounds = cfg.setdefault("inbounds", [])
    if any(i.get("tag") == inbound["tag"] for i in inbounds):
        print("tag already exists:", inbound["tag"]); return 10
    if any(i.get("port") == inbound["port"] for i in inbounds):
        print("port already used:", inbound["port"]); return 11
    inbounds.append(inbound)
    save(path, cfg)
    print("inbound added:", inbound["tag"], inbound["port"], inbound["protocol"])
    return 0

def main(argv):
    cmd, path = argv[1], argv[2]
    if cmd == "list":
        for i in load(path).get("inbounds", []):
            print(i.get("tag", "-"), i.get("port", "-"),
                  i.get("protocol", "-"), i.get("listen", "-"))
        return 0
    if cmd == "port":          # -> "tag protocol" or empty
        port = int(argv[3])
        for i in load(path).get("inbounds", []):
            if i.get("port") == port:
                print(i.get("tag", "-"), i.get("protocol", "-")); return 0
        return 0
    if cmd == "tag":           # -> "port protocol" or empty
        for i in load(path).get("inbounds", []):
            if i.get("tag") == argv[3]:
                print(i.get("port", "-"), i.get("protocol", "-")); return 0
        return 0
    if cmd == "add-vmess":
        return add(path, {"tag": "gs-vmess", "listen": "0.0.0.0", "port": 8080,
                          "protocol": "vmess",
                          "settings": {"clients": [
                              {"id": argv[3], "alterId": 0, "email": "main"}]},
                          "streamSettings": {"network": "tcp"},
                          "sniffing": dict(SNIFF)})
    if cmd == "add-vless":
        return add(path, {"tag": "gs-vless", "listen": "0.0.0.0", "port": 25574,
                          "protocol": "vless",
                          "settings": {"clients": [
                                           {"id": argv[3], "email": "main"}],
                                       "decryption": "none"},
                          "streamSettings": {"network": "tcp"},
                          "sniffing": dict(SNIFF)})
    if cmd == "add-hy2":
        return add(path, hy2_inbound(argv[3], argv[4], argv[5]))
    if cmd == "remove-tag":
        cfg = load(path)
        before = cfg.get("inbounds", [])
        after = [i for i in before if i.get("tag") != argv[3]]
        if len(after) == len(before):
            print("tag absent:", argv[3]); return 10
        cfg["inbounds"] = after
        save(path, cfg)
        print("inbound removed:", argv[3]); return 0
    if cmd == "preflight-copy":
        # Throwaway copy for a runtime bind test: every inbound port
        # remapped (+20000, wrapping down if needed) so it can run
        # beside the live xray; log files stripped to stdout. Cert
        # paths stay absolute on purpose — readability as the service
        # user is part of what is being tested.
        cfg = load(path)
        used = set()
        for i in cfg.get("inbounds", []):
            p = i.get("port")
            if not isinstance(p, int):
                print("non-integer port, cannot remap:", i.get("tag"), p)
                return 12
            np = p + 20000 if p <= 45535 else p - 20000
            while np in used:
                np += 1
            used.add(np)
            print(i.get("tag", "-"), p, "->", np)
            i["port"] = np
        log = cfg.get("log")
        if isinstance(log, dict):
            log["access"] = ""; log["error"] = ""
            log["loglevel"] = "warning"
        save(argv[3], cfg)
        return 0
    print("unknown command:", cmd); return 2

if __name__ == "__main__":
    sys.exit(main(sys.argv))
GSPYEOF

# ---------- 1. preflight ----------
echo "=== GOLDENSKY merge kit (Spaceship SG) $TS ==="
echo "domain=$DOMAIN expect_ip=$EXPECT_IP cfg=$CFG"
[ "$(id -u)" = "0" ] || { echo "ABORT: run as root."; exit 1; }
[ -f "$CFG" ] || { echo "ABORT: xray config not found at $CFG"; exit 1; }
XRAY_BIN="$(command -v xray || true)"
[ -n "$XRAY_BIN" ] || { echo "ABORT: xray binary not found in PATH"; exit 1; }
command -v python3 >/dev/null || { echo "ABORT: python3 not found"; exit 1; }
command -v ss >/dev/null || { echo "ABORT: ss (iproute2) not found"; exit 1; }
echo "xray: $XRAY_BIN ($("$XRAY_BIN" version 2>/dev/null | head -1))"
systemctl is-active --quiet xray \
  && echo "xray service: active" \
  || echo "WARNING: xray service is not active right now — kit will restart it at the end."
detect_xray_user
ls -l "$CFG" | sed 's/^/config perms (before): /'

echo "Current inbounds (tag port protocol listen):"
python3 "$PYHELPER" list "$CFG" | sed 's/^/  /' \
  || { echo "ABORT: cannot parse $CFG as JSON"; exit 1; }

port_info(){ python3 "$PYHELPER" port "$CFG" "$1"; }   # "tag protocol" or ""
tag_info(){ python3 "$PYHELPER" tag "$CFG" "$1"; }     # "port protocol" or ""

# VMess 8080 / HY2 8443: free-or-ours. A foreign inbound in this
# config on the port = abort (config shape unexpected). A foreign
# PROCESS bound on the port (e.g. the old root xray) = SKIP that
# inbound only, never fail the whole kit.
VMESS_SKIP_BOUND=0; HY2_SKIP_BOUND=0
P8080="$(port_info 8080)"
if [ -n "$P8080" ] && [ "$P8080" != "gs-vmess vmess" ]; then
  echo "ABORT: port 8080 already used by inbound '$P8080' — not ours, untouched."
  exit 1
fi
if [ -z "$P8080" ] && tcp_busy 8080; then
  echo "TCP 8080 is bound by a process outside the xray config — VMess will be SKIPPED:"
  ss -tlnp 2>/dev/null | grep -E "[:.]8080[[:space:]]" || true
  VMESS_SKIP_BOUND=1
fi
P8443="$(port_info 8443)"
if [ -n "$P8443" ] && [ "$P8443" != "gs-hy2 hysteria" ]; then
  echo "ABORT: port 8443 already used by inbound '$P8443' — not ours, untouched."
  exit 1
fi
if [ -z "$P8443" ] && udp_busy 8443; then
  echo "UDP 8443 is bound by a process outside the xray config — HY2 will be SKIPPED:"
  ss -ulnp 2>/dev/null | grep -E "[:.]8443[[:space:]]" || true
  HY2_SKIP_BOUND=1
fi
# Our tags must mean what we think they mean.
for pair in "gs-vmess 8080 vmess" "gs-vless 25574 vless" "gs-hy2 8443 hysteria"; do
  set -- $pair
  T="$(tag_info "$1")"
  if [ -n "$T" ] && [ "$T" != "$2 $3" ]; then
    echo "ABORT: tag $1 exists but is '$T' (expected '$2 $3') — refusing to guess."
    exit 1
  fi
done
P25574="$(port_info 25574)"
echo "ports: 8080=[${P8080:-free}] 8443=[${P8443:-free}] 25574=[${P25574:-free}]"
tcp_busy 80  && echo "TCP 80: busy"  || echo "TCP 80: free"
tcp_busy 443 && echo "TCP 443: busy" || echo "TCP 443: free"

# DNS must point at this box before any cert issuance (and for the links).
RESOLVED="$(python3 -c 'import socket,sys; print(" ".join(sorted(set(socket.gethostbyname_ex(sys.argv[1])[2]))))' "$DOMAIN" 2>/dev/null || true)"
echo "DNS: $DOMAIN -> ${RESOLVED:-none} (expect $EXPECT_IP)"
case " $RESOLVED " in
  *" $EXPECT_IP "*) ;;
  *) echo "ABORT: $DOMAIN does not resolve to $EXPECT_IP — fix DNS (DNS-only, not proxied), wait, re-run. Nothing changed."
     exit 1 ;;
esac

# Existing config must already be valid; never merge onto a broken base.
if "$XRAY_BIN" -test -c "$CFG" >/tmp/gs-merge-xray-test.log 2>&1; then
  result "Preflight xray -test (existing config)" "PASS"
else
  echo "ABORT: existing config fails xray -test — fix that first. Nothing changed."
  tail -3 /tmp/gs-merge-xray-test.log
  exit 1
fi
BACKUP0="$CFG.bak.gsmerge-$TS"
cp -a "$CFG" "$BACKUP0" || { echo "ABORT: config backup failed"; exit 1; }
result "Config backup" "PASS - $BACKUP0"

# Reuse this kit's own credentials on re-run (state file, else links file).
VMESS_UUID=""; HY2_AUTH=""; VLESS_UUID=""; HY2_FORMAT=""
while IFS='=' read -r k v; do
  case "$k" in
    VMESS_UUID) VMESS_UUID="$v";; HY2_AUTH) HY2_AUTH="$v";;
    VLESS_UUID) VLESS_UUID="$v";; HY2_FORMAT) HY2_FORMAT="$v";;
  esac
done <<EOF
$(python3 - "$STATE_FILE" "$LINKS_FILE" <<'LINKPYEOF'
import base64, json, os, re, sys
state_path, links_path = sys.argv[1], sys.argv[2]
out = {}
try:
    s = json.load(open(state_path))
    out = {"VMESS_UUID": s.get("vmess_uuid", ""), "HY2_AUTH": s.get("hy2_auth", ""),
           "VLESS_UUID": s.get("vless_uuid", ""), "HY2_FORMAT": s.get("hy2_format", "")}
except Exception:
    pass
try:
    for line in open(links_path):
        line = line.strip()
        if line.startswith("vmess://") and not out.get("VMESS_UUID"):
            raw = line[8:]; raw += "=" * (-len(raw) % 4)
            out["VMESS_UUID"] = json.loads(base64.b64decode(raw)).get("id", "")
        m = re.match(r"hysteria2://([^@]+)@", line)
        if m and not out.get("HY2_AUTH"): out["HY2_AUTH"] = m.group(1)
        m = re.match(r"vless://([^@]+)@", line)
        if m and not out.get("VLESS_UUID"): out["VLESS_UUID"] = m.group(1)
except Exception:
    pass
uuid_re = re.compile(r"^[0-9a-fA-F-]{36}$")
for k in ("VMESS_UUID", "VLESS_UUID"):
    if not uuid_re.match(out.get(k, "")): out[k] = ""
if not re.match(r"^[A-Za-z0-9._~-]+$", out.get("HY2_AUTH", "")): out["HY2_AUTH"] = ""
if out.get("HY2_FORMAT") not in ("A", "B"): out["HY2_FORMAT"] = ""
for k in ("VMESS_UUID", "HY2_AUTH", "VLESS_UUID", "HY2_FORMAT"):
    print("%s=%s" % (k, out.get(k, "")))
LINKPYEOF
)
EOF

# ---------- helpers for merge steps ----------
# apply_merge LABEL CMD... : step-backup, run merge, xray -test;
# on any failure restore the step backup (rolls back ONLY this step).
apply_merge(){
  local label="$1"; shift
  local stepbak="$CFG.bak.gsmerge-$TS-$label"
  cp -a "$CFG" "$stepbak" || { echo "  step backup failed ($label)"; return 1; }
  if ! "$@"; then
    cp -a "$stepbak" "$CFG"; fix_config_perms
    echo "  merge failed ($label) — step rolled back"
    return 1
  fi
  fix_config_perms
  if "$XRAY_BIN" -test -c "$CFG" >>/tmp/gs-merge-xray-test.log 2>&1; then
    return 0
  fi
  echo "  xray -test rejected $label — step rolled back. Last log lines:"
  tail -3 /tmp/gs-merge-xray-test.log | sed 's/^/    /'
  cp -a "$stepbak" "$CFG"; fix_config_perms
  return 1
}
gen_uuid(){ cat /proc/sys/kernel/random/uuid; }
gen_auth(){ python3 -c 'import secrets,string; print("".join(secrets.choice(string.ascii_letters+string.digits) for _ in range(24)))'; }

VMESS_PRESENT=0; HY2_PRESENT=0; VLESS_OURS=0
[ -n "$(tag_info gs-vmess)" ] && VMESS_PRESENT=1
[ -n "$(tag_info gs-hy2)" ] && HY2_PRESENT=1

# ---------- HY2 cert (before merges: acme reloadcmd restarts xray
# immediately, and at this point it restarts the still-valid old config) ----------
cert_ok(){
  [ -f "$CERTDIR/fullchain.pem" ] && [ -f "$CERTDIR/key.pem" ] || return 1
  openssl x509 -in "$CERTDIR/fullchain.pem" -noout -checkend 86400 >/dev/null 2>&1 || return 1
  openssl x509 -in "$CERTDIR/fullchain.pem" -noout -text 2>/dev/null \
    | grep -q "DNS:$DOMAIN" || return 1
  return 0
}
HY2_CERT_OK=0
ACME="$HOME/.acme.sh/acme.sh"
if cert_ok; then
  HY2_CERT_OK=1
  fix_cert_perms
  # Re-register install-cert so the stored reloadcmd also fixes cert
  # perms on every future renewal (acme rewrites files as root).
  # Runs the reloadcmd now = xray restart on the still-old config.
  if [ -x "$ACME" ]; then
    if "$ACME" --install-cert -d "$DOMAIN" \
        --fullchain-file "$CERTDIR/fullchain.pem" \
        --key-file "$CERTDIR/key.pem" \
        --reloadcmd "$RELOADCMD" >/tmp/gs-acme-install-cert.log 2>&1; then
      echo "cert: install-cert re-registered (reloadcmd fixes perms + restarts xray)"
    else
      echo "cert: install-cert re-register FAILED (cert itself still valid), last lines:"
      tail -10 /tmp/gs-acme-install-cert.log
    fi
    fix_cert_perms
    systemctl is-active --quiet xray || systemctl restart xray || true
  fi
  result "ACME cert" "PASS - existing cert for $DOMAIN valid >24h, issue skipped, perms fixed for user $XRAY_USER"
elif tcp_busy 443; then
  # :80 is gs-ohp (live) and is NEVER used for HTTP-01; ALPN on 443 only.
  result "ACME cert" "SKIP - TCP 443 busy, cannot run TLS-ALPN-01 (:80 is gs-ohp, never bound); HY2 skipped, rest commits"
else
  echo "cert: issuing Let's Encrypt cert for $DOMAIN via acme.sh --alpn (443; :80 untouched) ..."
  # Deps FIRST (acme.sh needs cron for renewal, socat/openssl/curl to run),
  # output captured so any failure is diagnosable from this log alone.
  if ! command -v socat >/dev/null 2>&1 || ! command -v cron >/dev/null 2>&1 \
     || ! command -v curl >/dev/null 2>&1 || ! command -v openssl >/dev/null 2>&1; then
    echo "cert: installing deps (socat cron curl openssl ca-certificates) ..."
    if apt-get update -qq >/tmp/gs-merge-apt.log 2>&1 \
       && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq socat cron curl openssl ca-certificates >>/tmp/gs-merge-apt.log 2>&1; then
      echo "cert: deps installed"
    else
      echo "cert: apt deps install FAILED, last lines:"; tail -20 /tmp/gs-merge-apt.log
    fi
  fi
  systemctl enable --now cron >/dev/null 2>&1 || true
  if [ ! -x "$ACME" ]; then
    echo "cert: installing acme.sh ..."
    curl -fsSL https://get.acme.sh 2>/tmp/gs-acme-install.log | sh -s "email=admin@$DOMAIN" >>/tmp/gs-acme-install.log 2>&1
    if [ ! -x "$ACME" ]; then
      echo "cert: get.acme.sh install did not produce $ACME, last lines:"
      tail -20 /tmp/gs-acme-install.log
      echo "cert: fallback: tarball install from GitHub ..."
      ACME_TMP="$(mktemp -d)"
      if curl -fsSL https://github.com/acmesh-official/acme.sh/archive/refs/heads/master.tar.gz -o "$ACME_TMP/acme.tgz" 2>>/tmp/gs-acme-install.log \
         && tar -xzf "$ACME_TMP/acme.tgz" -C "$ACME_TMP" \
         && (cd "$ACME_TMP"/acme.sh-master && ./acme.sh --install -m "admin@$DOMAIN" >>/tmp/gs-acme-install.log 2>&1); then
        echo "cert: fallback install ran"
      else
        echo "cert: fallback install FAILED, last lines:"; tail -20 /tmp/gs-acme-install.log
      fi
      rm -rf "$ACME_TMP"
    fi
  fi
  if [ ! -x "$ACME" ]; then
    result "ACME cert" "SKIP - acme.sh install failed (see log above); HY2 skipped, rest commits"
  else
    # Default CA is ZeroSSL (needs EAB/email account); force Let's Encrypt.
    "$ACME" --set-default-ca --server letsencrypt >/tmp/gs-acme-ca.log 2>&1 || tail -5 /tmp/gs-acme-ca.log
    "$ACME" --register-account -m "admin@$DOMAIN" --server letsencrypt >>/tmp/gs-acme-ca.log 2>&1 || true
    mkdir -p "$CERTDIR"
    ISSUE_OK=0
    if "$ACME" --issue --alpn -d "$DOMAIN" --server letsencrypt >/tmp/gs-acme-issue.log 2>&1; then
      ISSUE_OK=1
    else
      echo "cert: acme.sh --issue --alpn returned non-zero, last lines:"
      tail -20 /tmp/gs-acme-issue.log
      # rc=2 / already-issued: a usable cert may already be in acme's dir.
      if [ -f "$HOME/.acme.sh/$DOMAIN/fullchain.cer" ] || [ -f "$HOME/.acme.sh/${DOMAIN}_ecc/fullchain.cer" ]; then
        echo "cert: existing acme cert found, proceeding to install-cert"
        ISSUE_OK=1
      fi
    fi
    if [ "$ISSUE_OK" = 1 ]; then
      # install-cert runs the reloadcmd NOW (restarts xray on old config;
      # detached kit, operator SSH drop is expected).
      if "$ACME" --install-cert -d "$DOMAIN" \
          --fullchain-file "$CERTDIR/fullchain.pem" \
          --key-file "$CERTDIR/key.pem" \
          --reloadcmd "$RELOADCMD" >/tmp/gs-acme-install-cert.log 2>&1; then
        echo "cert: install-cert ok"
      else
        echo "cert: install-cert FAILED, last lines:"; tail -20 /tmp/gs-acme-install-cert.log
      fi
      fix_cert_perms
      systemctl is-active --quiet xray || systemctl restart xray || true
    fi
    if cert_ok; then
      HY2_CERT_OK=1
      openssl x509 -in "$CERTDIR/fullchain.pem" -noout -subject -enddate
      result "ACME cert" "PASS - issued via alpn, installed to $CERTDIR (reloadcmd restarts xray)"
    else
      result "ACME cert" "SKIP - no valid cert installed (see acme output above); HY2 skipped, rest commits"
    fi
  fi
fi

if [ "$HY2_CERT_OK" = 1 ]; then
  fix_cert_perms
  if readable_as_xray "$CERTDIR/fullchain.pem" && readable_as_xray "$CERTDIR/key.pem"; then
    echo "cert readability as user $XRAY_USER: OK"
  else
    echo "WARNING: cert files NOT readable as user $XRAY_USER after perms fix"
  fi
fi

# ---------- 2. VMess :8080 ----------
VMESS_ADDED=0; HY2_ADDED=0
if [ "$VMESS_PRESENT" = 1 ]; then
  result "VMess 8080" "PASS - gs-vmess already present, skipped (re-run)"
elif [ "$VMESS_SKIP_BOUND" = 1 ]; then
  result "VMess 8080" "SKIP - TCP 8080 bound by a foreign process (see preflight ss), VMess skipped, rest commits"
else
  [ -n "$VMESS_UUID" ] || VMESS_UUID="$(gen_uuid)"
  if apply_merge vmess python3 "$PYHELPER" add-vmess "$CFG" "$VMESS_UUID"; then
    VMESS_PRESENT=1; VMESS_ADDED=1
    result "VMess 8080" "PASS - gs-vmess added, xray -test OK"
  else
    result "VMess 8080" "FAIL - merge/test failed, rolled back, rest continues"
  fi
fi

# ---------- 3. VLESS :25574 (only if free) ----------
P25574="$(port_info 25574)"
if [ "$P25574" = "gs-vless vless" ]; then
  VLESS_OURS=1
  result "VLESS 25574" "PASS - gs-vless already present (added by this kit), skipped (re-run)"
elif [ -n "$P25574" ]; then
  set -- $P25574
  echo "25574 already present (tag $1, protocol $2) — left untouched"
  result "VLESS 25574" "PASS - already present (tag $1, protocol $2), left untouched"
elif tcp_busy 25574; then
  echo "25574 is bound by a process outside the xray config — left untouched:"
  ss -tlnp 2>/dev/null | grep -E "[:.]25574[[:space:]]" || true
  result "VLESS 25574" "PASS - already served by another xray instance (bound outside this config), left untouched"
else
  [ -n "$VLESS_UUID" ] || VLESS_UUID="$(gen_uuid)"
  # Xray 26.10+ hard-bans VLESS without TLS; if -test rejects it,
  # apply_merge rolls back just this inbound and we continue.
  if apply_merge vless python3 "$PYHELPER" add-vless "$CFG" "$VLESS_UUID"; then
    VLESS_OURS=1
    result "VLESS 25574" "PASS - gs-vless added, xray -test OK"
  else
    result "VLESS 25574" "SKIP - xray -test rejected plain VLESS (26.10+ TLS ban?), this inbound rolled back, rest commits"
  fi
fi

# ---------- 4. HY2 UDP :8443 ----------
if [ "$HY2_PRESENT" = 1 ]; then
  result "HY2 8443" "PASS - gs-hy2 already present${HY2_FORMAT:+ (format $HY2_FORMAT)}, skipped (re-run)"
elif [ "$HY2_SKIP_BOUND" = 1 ]; then
  result "HY2 8443" "SKIP - UDP 8443 bound by a foreign process (see preflight ss), HY2 skipped, rest commits"
elif [ "$HY2_CERT_OK" != 1 ]; then
  result "HY2 8443" "SKIP - no valid cert (see ACME cert above), HY2 not added; VMess/regression still commit"
else
  [ -n "$HY2_AUTH" ] || HY2_AUTH="$(gen_auth)"
  if apply_merge hy2a python3 "$PYHELPER" add-hy2 "$CFG" "$HY2_AUTH" "$CERTDIR" A; then
    HY2_PRESENT=1; HY2_ADDED=1; HY2_FORMAT=A
    result "HY2 8443" "PASS - gs-hy2 added (format A), xray -test OK"
  elif apply_merge hy2b python3 "$PYHELPER" add-hy2 "$CFG" "$HY2_AUTH" "$CERTDIR" B; then
    HY2_PRESENT=1; HY2_ADDED=1; HY2_FORMAT=B
    result "HY2 8443" "PASS - gs-hy2 added (format B; format A rejected), xray -test OK"
  else
    result "HY2 8443" "SKIP - both HY2 formats rejected by xray -test, this inbound rolled back, rest commits"
  fi
fi

# ---------- 5. pre-restart guards + runtime preflight + restart ----------
wait_xray(){
  local i
  for i in $(seq 1 30); do
    if systemctl is-active --quiet xray && tcp_busy 8082 && tcp_busy 8388; then
      echo "xray up after ~${i}s (active, 8082+8388 listening)"
      return 0
    fi
    sleep 1
  done
  return 1
}
# A foreign process may have grabbed a target port while the kit ran
# (cert issuance takes minutes). The live xray does not listen on
# 8080/8443 yet, so any listener there now is foreign: drop just
# that inbound instead of crashing the restart.
if [ "$VMESS_ADDED" = 1 ] && tcp_busy 8080; then
  echo "TCP 8080 became bound during the kit — dropping gs-vmess:"
  ss -tlnp 2>/dev/null | grep -E "[:.]8080[[:space:]]" || true
  python3 "$PYHELPER" remove-tag "$CFG" gs-vmess && VMESS_PRESENT=0
  fix_config_perms
  result "VMess 8080 runtime" "SKIP - TCP 8080 bound by a foreign process before restart, gs-vmess dropped, rest commits"
fi
if [ "$HY2_ADDED" = 1 ] && udp_busy 8443; then
  echo "UDP 8443 became bound during the kit — dropping gs-hy2:"
  ss -ulnp 2>/dev/null | grep -E "[:.]8443[[:space:]]" || true
  python3 "$PYHELPER" remove-tag "$CFG" gs-hy2 && HY2_PRESENT=0
  fix_config_perms
  result "HY2 8443 runtime" "SKIP - UDP 8443 bound by a foreign process before restart, gs-hy2 dropped, rest commits"
fi
fix_config_perms
fix_cert_perms
if ! readable_as_xray "$CFG"; then
  # Restarting now would kill the live service (the v1/v2 bug).
  # Restore pre-kit config, fix perms, do NOT restart.
  echo "ERROR: $CFG still not readable as user $XRAY_USER — restoring pre-kit config, live xray NOT restarted"
  cp -a "$BACKUP0" "$CFG"; fix_config_perms
  ERR_LINES="config.json not readable as user $XRAY_USER after perms fix; live xray left running untouched"
  result "Config readability" "FAIL - not readable as user $XRAY_USER, pre-kit config restored, live xray not restarted"
  echo; echo "================ SUMMARY ================"; echo "$RESULTS"
  echo; echo "xray error lines:"; echo "$ERR_LINES"
  echo; echo "KIT RESULT: FAIL (nothing from this kit is live; Argo/SS untouched)"
  exit 1
fi
echo "config readability as user $XRAY_USER: OK"

# Runtime preflight: throwaway xray AS the service user on remapped
# ports. Catches runtime-only exits (perms, cert load, HY2 format)
# WITHOUT dropping the live Argo/SS service.
preflight_run(){
  local d pid i rc
  d="$(mktemp -d)"; chmod 755 "$d"
  if ! python3 "$PYHELPER" preflight-copy "$CFG" "$d/c.json" >"$d/ports.txt" 2>"$d/err"; then
    echo "runtime preflight: cannot build remapped copy:"; cat "$d/err" "$d/ports.txt"
    ERR_LINES="$(tail -3 "$d/err" "$d/ports.txt" 2>/dev/null)"
    rm -rf "$d"; return 1
  fi
  chmod 644 "$d/c.json"
  echo "runtime preflight: throwaway xray as user $XRAY_USER, ports remapped:"
  sed 's/^/  /' "$d/ports.txt"
  if [ "$XRAY_USER" != "root" ] && command -v runuser >/dev/null 2>&1; then
    runuser -u "$XRAY_USER" -- "$XRAY_BIN" run -config "$d/c.json" >"$d/log" 2>&1 &
  else
    "$XRAY_BIN" run -config "$d/c.json" >"$d/log" 2>&1 &
  fi
  pid=$!
  for i in 1 2 3 4 5; do
    kill -0 $pid 2>/dev/null || break
    sleep 1
  done
  if kill -0 $pid 2>/dev/null; then
    kill $pid 2>/dev/null; pkill -f "$d/c.json" 2>/dev/null
    wait $pid 2>/dev/null
    echo "runtime preflight: xray stayed up 5s as user $XRAY_USER"
    rm -rf "$d"; return 0
  fi
  wait $pid 2>/dev/null; rc=$?
  echo "runtime preflight FAILED (xray exited rc=$rc), output:"
  tail -20 "$d/log"
  ERR_LINES="$(grep -iE 'error|failed|permission denied|panic' "$d/log" | tail -5)"
  [ -n "$ERR_LINES" ] || ERR_LINES="$(tail -3 "$d/log")"
  rm -rf "$d"; return 1
}
PREFLIGHT_OK=0
for attempt in 1 2 3; do
  if preflight_run; then PREFLIGHT_OK=1; break; fi
  # Drop the most suspect inbound added this run and retry, so one
  # bad protocol cannot roll back everything.
  if [ "$HY2_ADDED" = 1 ] && [ "$HY2_PRESENT" = 1 ]; then
    echo "dropping gs-hy2 (added this run) and retrying preflight"
    python3 "$PYHELPER" remove-tag "$CFG" gs-hy2 && HY2_PRESENT=0
    fix_config_perms
    result "HY2 8443 runtime" "SKIP - runtime preflight failed with gs-hy2 present, dropped, rest commits (see error lines)"
  elif [ "$VMESS_ADDED" = 1 ] && [ "$VMESS_PRESENT" = 1 ]; then
    echo "dropping gs-vmess (added this run) and retrying preflight"
    python3 "$PYHELPER" remove-tag "$CFG" gs-vmess && VMESS_PRESENT=0
    fix_config_perms
    result "VMess 8080 runtime" "SKIP - runtime preflight failed with gs-vmess present, dropped, rest commits (see error lines)"
  else
    break
  fi
done
if [ "$PREFLIGHT_OK" = 1 ]; then
  result "Runtime preflight (throwaway xray as $XRAY_USER)" "PASS - merged config runs as service user on remapped ports"
else
  echo "runtime preflight still failing — restoring pre-kit config, live xray NOT restarted"
  cp -a "$BACKUP0" "$CFG"; fix_config_perms
  result "Runtime preflight (throwaway xray as $XRAY_USER)" "FAIL - merged config exits at runtime, pre-kit config restored, live xray not restarted"
  echo; echo "================ SUMMARY ================"; echo "$RESULTS"
  echo; echo "xray error lines:"; echo "$ERR_LINES"
  echo; echo "KIT RESULT: FAIL (nothing from this kit is live; Argo/SS untouched)"
  exit 1
fi

"$XRAY_BIN" -test -c "$CFG" >/tmp/gs-merge-xray-test.log 2>&1 \
  || { echo "WARNING: final config fails xray -test before restart:"; tail -3 /tmp/gs-merge-xray-test.log; }
fix_config_perms
systemctl restart xray || true
if wait_xray; then
  result "xray restart + regression (Argo 8082, SS 8388)" "PASS - active, both still listening"
else
  echo "xray did not come up cleanly within 30s — journal before rollback:"
  journalctl -u xray -n 40 --no-pager 2>/dev/null | tail -40
  ERR_LINES="$(journalctl -u xray -n 60 --no-pager 2>/dev/null | grep -iE 'error|failed|permission denied|panic' | tail -5)"
  echo "restoring pre-kit config $BACKUP0"
  cp -a "$BACKUP0" "$CFG"; fix_config_perms
  systemctl restart xray || true
  if wait_xray; then
    result "xray restart + regression (Argo 8082, SS 8388)" "FAIL - rolled back to pre-kit config, xray active again"
  else
    result "xray restart + regression (Argo 8082, SS 8388)" "FAIL - rolled back, xray STILL not clean: journalctl -u xray -n 40"
    journalctl -u xray -n 40 --no-pager 2>/dev/null | tail -40
  fi
  echo; echo "================ SUMMARY ================"; echo "$RESULTS"
  echo; echo "xray error lines:"; echo "${ERR_LINES:-none captured}"
  echo; echo "KIT RESULT: FAIL (rolled back, nothing from this kit is live)"
  exit 1
fi

# ---------- 7. links + state (0600, scoped umask) ----------
VMESS_LINK=""; HY2_LINK=""; VLESS_LINK=""
if [ "$VMESS_PRESENT" = 1 ] && [ -n "$VMESS_UUID" ]; then
  VMESS_JSON="$(printf '{"v":"2","ps":"GOLDENSKY-FREE2","add":"%s","port":"8080","id":"%s","aid":"0","scy":"auto","net":"tcp","type":"none","host":"","path":"","tls":""}' "$DOMAIN" "$VMESS_UUID")"
  VMESS_LINK="vmess://$(printf '%s' "$VMESS_JSON" | base64 -w0)"
fi
if [ "$HY2_PRESENT" = 1 ] && [ -n "$HY2_AUTH" ]; then
  HY2_LINK="hysteria2://$HY2_AUTH@$DOMAIN:8443?sni=$DOMAIN#GOLDENSKY-HY2"
fi
if [ "$VLESS_OURS" = 1 ] && [ -n "$VLESS_UUID" ]; then
  VLESS_LINK="vless://$VLESS_UUID@$DOMAIN:25574?encryption=none&type=tcp#GOLDENSKY-VLESS"
fi
( umask 077
  : > "$LINKS_FILE"
  [ -n "$VMESS_LINK" ] && printf '%s\n' "$VMESS_LINK" >> "$LINKS_FILE"
  [ -n "$HY2_LINK" ] && printf '%s\n' "$HY2_LINK" >> "$LINKS_FILE"
  [ -n "$VLESS_LINK" ] && printf '%s\n' "$VLESS_LINK" >> "$LINKS_FILE"
  printf '{"vmess_uuid":"%s","hy2_auth":"%s","vless_uuid":"%s","hy2_format":"%s"}\n' \
    "$VMESS_UUID" "$HY2_AUTH" "$VLESS_UUID" "$HY2_FORMAT" > "$STATE_FILE"
)
result "Links saved" "PASS - $LINKS_FILE (0600)"

# ---------- 6. self-tests (real client configs, exit must be this box) ----------
self_test(){ # name socksport clientjson
  local name="$1" port="$2" cj="$3" d ip pid
  d="$(mktemp -d)"
  printf '%s' "$cj" > "$d/c.json"
  "$XRAY_BIN" run -config "$d/c.json" >"$d/log" 2>&1 &
  pid=$!
  sleep 3
  ip="$(curl -s --max-time 15 --socks5-hostname "127.0.0.1:$port" https://ifconfig.me || echo FAIL)"
  kill $pid 2>/dev/null; wait $pid 2>/dev/null
  rm -rf "$d"
  if [ "$ip" = "$EXPECT_IP" ]; then
    result "$name" "PASS - exit $ip"
  else
    result "$name" "FAIL - got '$ip', expected $EXPECT_IP"
  fi
}
if [ "$VMESS_PRESENT" = 1 ] && [ -n "$VMESS_UUID" ]; then
  self_test "VMess 8080 self-test" 19031 \
    "$(printf '{"inbounds":[{"port":19031,"listen":"127.0.0.1","protocol":"socks","settings":{"udp":true}}],"outbounds":[{"protocol":"vmess","settings":{"vnext":[{"address":"127.0.0.1","port":8080,"users":[{"id":"%s","alterId":0,"security":"auto"}]}]}}]}' "$VMESS_UUID")"
elif [ "$VMESS_PRESENT" = 1 ]; then
  result "VMess 8080 self-test" "FAIL - gs-vmess exists but its UUID is unknown to this kit (no state/links file)"
fi
if [ "$HY2_PRESENT" = 1 ] && [ -n "$HY2_AUTH" ]; then
  self_test "HY2 8443 self-test" 19032 \
    "$(printf '{"log":{"loglevel":"warning"},"inbounds":[{"listen":"127.0.0.1","port":19032,"protocol":"socks","settings":{"udp":true}}],"outbounds":[{"protocol":"hysteria","tag":"proxy","settings":{"address":"127.0.0.1","port":8443,"version":2},"streamSettings":{"network":"hysteria","security":"tls","tlsSettings":{"serverName":"%s"},"hysteriaSettings":{"auth":"%s","version":2}}}]}' "$DOMAIN" "$HY2_AUTH")"
elif [ "$HY2_PRESENT" = 1 ]; then
  result "HY2 8443 self-test" "FAIL - gs-hy2 exists but its auth is unknown to this kit (no state/links file)"
fi
if [ "$VLESS_OURS" = 1 ] && [ -n "$VLESS_UUID" ]; then
  self_test "VLESS 25574 self-test" 19033 \
    "$(printf '{"inbounds":[{"port":19033,"listen":"127.0.0.1","protocol":"socks","settings":{"udp":true}}],"outbounds":[{"protocol":"vless","settings":{"vnext":[{"address":"127.0.0.1","port":25574,"users":[{"id":"%s","encryption":"none"}]}]}}]}' "$VLESS_UUID")"
fi

# ---------- summary ----------
echo
echo "================ SUMMARY ================"
echo "$RESULTS"
if [ -n "$ERR_LINES" ]; then
  echo; echo "xray error lines (from runtime preflight):"; echo "$ERR_LINES"
fi
echo
echo "LINKS (also in $LINKS_FILE):"
[ -n "$VMESS_LINK" ] && echo "$VMESS_LINK"
[ -n "$HY2_LINK" ] && echo "$HY2_LINK"
[ -n "$VLESS_LINK" ] && echo "$VLESS_LINK"
echo
echo "Phone test: connect each key in GOLDENSKY, My IP must be $EXPECT_IP."
echo "Cert auto-renews via acme.sh cron (reload restarts xray)."
if [ "$FAILFLAG" = 0 ] && [ "$PARTIALFLAG" = 0 ]; then
  echo "KIT RESULT: PASS"
  exit 0
elif [ "$FAILFLAG" = 0 ]; then
  echo "KIT RESULT: PARTIAL - committed, NOT rolled back; see SKIP lines above (re-run to retry skipped parts; existing Argo/SS untouched)"
  exit 1
else
  echo "KIT RESULT: PARTIAL - see FAIL/SKIP lines above (existing Argo/SS untouched)"
  exit 1
fi
