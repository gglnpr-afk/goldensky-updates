#!/bin/bash
# fix-udpcustom-jp.sh — repair UDP Custom PAM auth on JP box (132.243.30.104).
# Symptom: correct gsudp password still "auth error / Wrong password".
# Known causes handled here, in order:
#  1. systemd sandbox: empty CapabilityBoundingSet cannot read Alma
#     /etc/shadow (mode 000) -> pam_unix rejects everything.
#  2. pam_faillock lockout from repeated failed attempts.
#  3. gsudp shell /bin/false (not in /etc/shells on Alma) / locked or
#     expired account fields.
#  4. Missing PAM service file if the binary asks for its own name
#     (falls back to /etc/pam.d/other = deny).
#  5. Stale password in /root/zi-udpcustom.txt vs shadow: rotate to a
#     fresh random password and rewrite the file (ZI_PASS preserved).
# Touches ONLY gs-udpcustom + gsudp. ZI/VIP/Free/TempMail untouched.
# Rollback: unit + config + gsudp hash/shell + creds file backed up to
# /root/udpc-fix-backup-<ts>/ and restored automatically on failure.
set -u
BOX_IP="132.243.30.104"
UDP_PORT=36712
UDP_USER="gsudp"
OUT=/root/zi-udpcustom.txt
UNIT=/etc/systemd/system/gs-udpcustom.service
CONF=/etc/gs-udpcustom/config.json
TS="$(date +%Y%m%d%H%M%S)"
BK="/root/udpc-fix-backup-$TS"

[ "$(id -u)" = 0 ] || { echo "UDPC-FIX FAIL: run as root"; exit 1; }
hostname -I | grep -qw "$BOX_IP" || { echo "UDPC-FIX FAIL: not JP box $BOX_IP ($(hostname -I))"; exit 1; }
for c in systemctl ss chpasswd usermod getent openssl; do
  command -v "$c" >/dev/null || { echo "UDPC-FIX FAIL: missing $c"; exit 1; }
done
[ -x /usr/local/bin/gs-udp-custom ] || { echo "UDPC-FIX FAIL: /usr/local/bin/gs-udp-custom missing"; exit 1; }
id "$UDP_USER" >/dev/null 2>&1 || { echo "UDPC-FIX FAIL: user $UDP_USER missing"; exit 1; }

echo "== diagnose (before) =="
systemctl is-active gs-udpcustom 2>/dev/null || true
systemctl show gs-udpcustom -p User -p CapabilityBoundingSet -p NoNewPrivileges -p ProtectSystem 2>/dev/null || true
ls -l /etc/shadow
getent passwd "$UDP_USER"
passwd -S "$UDP_USER" 2>/dev/null || true
command -v faillock >/dev/null && faillock --user "$UDP_USER" 2>/dev/null | head -5
ls /etc/pam.d/ | grep -E '^(passwd|udp|gs-)' || echo "no passwd/udp pam service file"
cat "$CONF" 2>/dev/null; echo
# neighbours we must not break (record only)
for s in gs-zivpn gs-vipgate; do echo "$s: $(systemctl is-active $s 2>/dev/null)"; done

# ---- backup for rollback ----
mkdir -p "$BK" && chmod 700 "$BK"
cp -a "$UNIT" "$BK/unit" 2>/dev/null || true
cp -a "$CONF" "$BK/config.json" 2>/dev/null || true
cp -a "$OUT"  "$BK/zi-udpcustom.txt" 2>/dev/null || true
OLD_HASH="$(getent shadow "$UDP_USER" | cut -d: -f2)"
OLD_SHELL="$(getent passwd "$UDP_USER" | cut -d: -f7)"
printf '%s\n%s\n' "$OLD_HASH" "$OLD_SHELL" > "$BK/gsudp-state"
chmod 600 "$BK/gsudp-state"
echo "backup: $BK"

rollback() {
  echo "UDPC-FIX FAIL: $1 — rolling back"
  [ -f "$BK/unit" ] && cp -a "$BK/unit" "$UNIT"
  [ -f "$BK/config.json" ] && cp -a "$BK/config.json" "$CONF"
  [ -f "$BK/zi-udpcustom.txt" ] && cp -a "$BK/zi-udpcustom.txt" "$OUT"
  [ -n "${OLD_HASH:-}" ] && usermod -p "$OLD_HASH" "$UDP_USER" 2>/dev/null
  [ -n "${OLD_SHELL:-}" ] && usermod -s "$OLD_SHELL" "$UDP_USER" 2>/dev/null
  systemctl daemon-reload 2>/dev/null
  systemctl restart gs-udpcustom 2>/dev/null
  echo "rolled back to previous unit/password (backup kept at $BK)"
  exit 1
}

# ---- 1. account: valid shell, unlocked, no expiry, faillock cleared ----
# /sbin/nologin is in /etc/shells on Alma; /bin/false often is not, and
# some PAM stacks reject non-shells accounts. nologin still blocks SSH.
NOLOGIN=/sbin/nologin; [ -x "$NOLOGIN" ] || NOLOGIN=/usr/sbin/nologin
usermod -s "$NOLOGIN" "$UDP_USER" || rollback "usermod shell"
chage -E -1 -M 99999 -I -1 "$UDP_USER" 2>/dev/null || true
command -v faillock >/dev/null && faillock --user "$UDP_USER" --reset 2>/dev/null
echo "account shell/expiry/faillock fixed"

# ---- 2. PAM service files (harmless if binary uses another name) ----
for svc in udp-custom gs-udpcustom; do
  if [ ! -f "/etc/pam.d/$svc" ]; then
    printf '#%%PAM-1.0\nauth       include      system-auth\naccount    include      system-auth\n' > "/etc/pam.d/$svc"
    echo "created /etc/pam.d/$svc"
  fi
done

# ---- 3. fresh password, file + shadow in sync ----
NEW_PASS="$(tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 16)"
[ "${#NEW_PASS}" = 16 ] || rollback "password generation"
printf '%s:%s\n' "$UDP_USER" "$NEW_PASS" | chpasswd || rollback "chpasswd"
passwd -u "$UDP_USER" >/dev/null 2>&1 || true
command -v faillock >/dev/null && faillock --user "$UDP_USER" --reset 2>/dev/null
ZI_PASS=""
[ -f "$OUT" ] && ZI_PASS="$(sed -n 's/^ZI_PASS=//p' "$OUT" | head -1)"
( umask 077; printf 'ZI_PASS=%s\nUDP_USER=%s\nUDP_PASS=%s\n' "$ZI_PASS" "$UDP_USER" "$NEW_PASS" > "$OUT" )
chmod 600 "$OUT"
echo "password rotated, $OUT updated (ZI_PASS preserved)"

# ---- 4. config: auth passwords mode, correct listen port ----
mkdir -p /etc/gs-udpcustom
printf '{"listen":":%s","stream_buffer":33554432,"receive_buffer":83886080,"auth":{"mode":"passwords"}}' \
  "$UDP_PORT" > "$CONF" || rollback "write config"
chmod 700 /etc/gs-udpcustom; chmod 600 "$CONF"

# ---- 5. unit: root + DAC caps only, NO other sandbox ----
# CAP_DAC_READ_SEARCH lets root read mode-000 /etc/shadow for pam_unix.
# No NET_ADMIN: binary's iptables/sysctl rewrites stay blocked; the
# bounded DNAT unit (gs-zi-udp-fw) already handles the port range.
cat > "$UNIT" <<'EOF'
[Unit]
Description=GOLDENSKY UDP Custom server (ePro)
After=network-online.target gs-zi-udp-fw.service
Wants=network-online.target
[Service]
Type=simple
User=root
WorkingDirectory=/etc/gs-udpcustom
ExecStart=/usr/local/bin/gs-udp-custom server --config /etc/gs-udpcustom/config.json
Restart=on-failure
RestartSec=3
CapabilityBoundingSet=CAP_DAC_READ_SEARCH CAP_DAC_OVERRIDE
AmbientCapabilities=
LimitNOFILE=65535
[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload || rollback "daemon-reload"
systemctl enable gs-udpcustom >/dev/null 2>&1
systemctl restart gs-udpcustom || rollback "restart gs-udpcustom"

# ---- 6. self-test ----
sleep 2
systemctl is-active --quiet gs-udpcustom || { journalctl -u gs-udpcustom -n 15 --no-pager; rollback "service not active"; }
i=0; LISTEN=""
while [ "$i" -lt 10 ]; do
  if ss -uln 2>/dev/null | grep -qE "[:.]$UDP_PORT([[:space:]]|\$)"; then LISTEN=1; break; fi
  sleep 1; i=$((i+1))
done
[ -n "$LISTEN" ] || { ss -uln; journalctl -u gs-udpcustom -n 15 --no-pager; rollback "no UDP listener $UDP_PORT"; }
echo "listener UDP $UDP_PORT OK"

# shadow hash really matches the new password (crypt verify)
python3 - "$UDP_USER" "$NEW_PASS" <<'PYEOF'
import crypt, pwd, spwd, sys
user, pw = sys.argv[1], sys.argv[2]
h = spwd.getspnam(user).sp_pwdp
ok = crypt.crypt(pw, h) == h
print("shadow crypt verify:", "OK" if ok else "MISMATCH")
sys.exit(0 if ok else 1)
PYEOF
[ $? = 0 ] || rollback "shadow hash does not match new password"

# real PAM auth as nobody (unix_chkpwd path; root would pass via
# pam_rootok regardless, so drop privileges first). WARN-only: the
# service itself runs as root, this only proves the account/password.
python3 - "$UDP_USER" "$NEW_PASS" <<'PYEOF'
import ctypes, os, sys
user, pw = sys.argv[1], sys.argv[2]
try:
    os.setgid(65534); os.setuid(65534)
except Exception as e:
    print("PAM self-test skipped (setuid):", e); sys.exit(0)
pam = ctypes.CDLL("libpam.so.0")
class Msg(ctypes.Structure):
    _fields_ = [("msg_style", ctypes.c_int), ("msg", ctypes.c_char_p)]
class Resp(ctypes.Structure):
    _fields_ = [("resp", ctypes.c_char_p), ("resp_retcode", ctypes.c_int)]
CONV = ctypes.CFUNCTYPE(ctypes.c_int, ctypes.c_int, ctypes.POINTER(ctypes.POINTER(Msg)),
                        ctypes.POINTER(ctypes.POINTER(Resp)), ctypes.c_void_p)
def conv(num, msgs, resps, appdata):
    arr = (ctypes.POINTER(Resp) * num)()
    for i in range(num):
        r = Resp()
        r.resp = ctypes.c_char_p(pw.encode()) if msgs[i].contents.msg_style == 1 else None
        r.resp_retcode = 0
        arr[i] = ctypes.pointer(r)
    resps[0] = ctypes.cast(arr, ctypes.POINTER(Resp))
    return 0
class Conv(ctypes.Structure):
    _fields_ = [("conv", CONV), ("appdata_ptr", ctypes.c_void_p)]
c = Conv(CONV(conv), None)
handle = ctypes.c_void_p()
for svc in ("passwd", "udp-custom"):
    rc = pam.pam_start(svc.encode(), user.encode(), ctypes.byref(c), ctypes.byref(handle))
    if rc != 0:
        print(f"PAM self-test {svc}: pam_start rc={rc}"); continue
    rc = pam.pam_authenticate(handle, 0)
    print(f"PAM self-test {svc}:", "AUTH OK" if rc == 0 else f"rc={rc}")
    pam.pam_end(handle, rc)
PYEOF

for s in gs-zivpn gs-vipgate; do echo "$s after: $(systemctl is-active $s 2>/dev/null)"; done
echo ""
echo "=== UDP Custom (new password) ==="
echo "Server    : $BOX_IP:36000-36999"
echo "Username  : $UDP_USER"
echo "Password  : $NEW_PASS"
echo "Account   : $BOX_IP:36000-36999@$UDP_USER:$NEW_PASS"
echo "saved: $OUT (chmod 600) — do not screenshot/share"
echo "UDPC-FIX PASS"
