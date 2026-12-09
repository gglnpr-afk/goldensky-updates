#!/bin/bash
# setup-vipgate.sh - GOLDENSKY VIP login gateway installer.
# Target box: FirstByte SG 83.147.234.138 (the Marzban box). Installs:
#   - gs-vipgate service on 127.0.0.1:8079 (systemd unit gs-vipgate)
#   - vip-admin CLI at /usr/local/bin/vip-admin
#   - a Caddy route /api/vip/* -> 127.0.0.1:8079 INSIDE the existing
#     marz.gloriafreeproton.io :2087 site block
# It does NOT touch Marzban, gs-webapp, gs-tgbot or their routes. The Caddy
# edit is surgical, backed up first, validated with `caddy validate`, and
# restored automatically if anything checks out wrong. If the Caddyfile
# shape is not the expected one, the script STOPS instead of guessing.
#
# RUN DETACHED - your Termius SSH rides this box's own VPN and the Caddy
# reload can drop the session mid-script:
#   curl -sL <link> -o setup-vipgate.sh
#   wc -c setup-vipgate.sh     (check the size matches what you were told)
#   sudo nohup bash setup-vipgate.sh > vipgate-install.log 2>&1 &
#   tail -f vipgate-install.log   (reconnect + read the log if SSH drops)
set -u
APP_HOST=marz.gloriafreeproton.io
APP_URL="https://marz.gloriafreeproton.io:2087"
CADDYFILE=/etc/caddy/Caddyfile
DATA_DIR=/root/vipgate
TS=$(date +%Y%m%d-%H%M%S)
BK="/root/backups/vipgate-$TS"
CADDY_BAK=""
step() { echo ""; echo "=== $* ==="; }
fail() { echo "ERROR: $*" >&2; exit 1; }

step "Preflight"
[ "$(id -u)" = "0" ] || fail "run as root: sudo nohup bash setup-vipgate.sh"
command -v python3 >/dev/null || fail "python3 not found"
command -v systemctl >/dev/null || fail "systemctl not found"
command -v curl >/dev/null || fail "curl not found"
command -v base64 >/dev/null || fail "base64 not found"
[ -f "$CADDYFILE" ] || fail "$CADDYFILE not found - STOP, send a screenshot"
PY3=$(command -v python3)
echo "preflight OK (python3: $PY3)"

step "Backup -> $BK"
mkdir -p "$BK" || fail "cannot create $BK"
cp -a "$CADDYFILE" "$BK/Caddyfile" || fail "Caddyfile backup failed"
CADDY_BAK="$BK/Caddyfile"
[ -f /usr/local/bin/gs-vipgate.py ] && cp -a /usr/local/bin/gs-vipgate.py "$BK/"
[ -f /usr/local/bin/vip-admin ] && cp -a /usr/local/bin/vip-admin "$BK/"
[ -f /etc/systemd/system/gs-vipgate.service ] && cp -a /etc/systemd/system/gs-vipgate.service "$BK/"
echo "backup done"

step "Install gs-vipgate.py + vip-admin"
base64 -d > /usr/local/bin/gs-vipgate.py <<'GSVG_EOF_PY' || fail "gs-vipgate.py payload decode failed"
IyEvdXNyL2Jpbi9lbnYgcHl0aG9uMwojIGdzLXZpcGdhdGUucHkgLSBHT0xERU5TS1kgVklQIGxv
Z2luIGdhdGV3YXkgKDQwNC1zdHlsZSBWSVAgTG9naW4sIHNlcnZlciBzaWRlKS4KIwojIFN0ZGxp
Yi1vbmx5IEhUVFAgc2VydmljZS4gTGlzdGVucyBvbiAxMjcuMC4wLjE6ODA3OSAoYmVoaW5kIENh
ZGR5LCB3aGljaAojIHJvdXRlcyAvYXBpL3ZpcC8qIGhlcmUpLiBBY2NvdW50cyBhcmUgbWFuYWdl
ZCBvbi1ib3ggd2l0aCB2aXAtYWRtaW4uCiMKIyBEYXRhIChpbiAvcm9vdC92aXBnYXRlLywgb3Zl
cnJpZGUgd2l0aCBWSVBHQVRFX0RJUik6CiMgICB1c2Vycy5qc29uICB7dXNlcm5hbWU6IHtzYWx0
LCBoYXNoLCBpdGVyYXRpb25zLCBleHBpcmVzICJZWVlZLU1NLUREIiwKIyAgICAgICAgICAgICAg
ICAgICAgICAgICAgIHF1b3RhX2difG51bGwsIGRpc2FibGVkLCBwcm9maWxlcyBbe25hbWUsIGxp
bmt9XX19CiMgICB0b2tlbnMuanNvbiB7dG9rZW46IHt1c2VybmFtZSwgZXhwaXJlc190c319CiMg
UGFzc3dvcmRzIGFyZSBwYmtkZjJfaG1hYyhzaGEyNTYpIGhhc2hlcyAtIG5ldmVyIHN0b3JlZCBv
ciBsb2dnZWQgaW4gcGxhaW4KIyB0ZXh0LCBhbmQgbmV2ZXIgaW5jbHVkZWQgaW4gYW55IHJlc3Bv
bnNlLgojCiMgQVBJOgojICAgUE9TVCAvYXBpL3ZpcC9sb2dpbiAgIHt1c2VybmFtZSwgcGFzc3dv
cmR9CiMgICAgICAgLT4gMjAwIHtvaywgdG9rZW4sIHVzZXJuYW1lLCBleHBpcmVzLCBxdW90YV9n
YiwgcHJvZmlsZXN9CiMgICAgICAgICAgNDAxIHdyb25nIGNyZWRlbnRpYWxzIC8gNDAzIGRpc2Fi
bGVkIG9yIGV4cGlyZWQgLyA0MjkgcmF0ZS1saW1pdGVkCiMgICBHRVQgIC9hcGkvdmlwL21lICAg
ICAgQXV0aG9yaXphdGlvbjogQmVhcmVyIDx0b2tlbj4gLT4gc2FtZSBwYXlsb2FkLCBubyB0b2tl
bgojICAgUE9TVCAvYXBpL3ZpcC9sb2dvdXQgIEF1dGhvcml6YXRpb246IEJlYXJlciA8dG9rZW4+
IC0+IHtvazp0cnVlfQojICAgR0VUICAvYXBpL3ZpcC9oZWFsdGggIC0+IHtvazp0cnVlfQppbXBv
cnQgaGFzaGxpYgppbXBvcnQgaG1hYwppbXBvcnQganNvbgppbXBvcnQgb3MKaW1wb3J0IHNlY3Jl
dHMKaW1wb3J0IHN5cwppbXBvcnQgdGhyZWFkaW5nCmltcG9ydCB0aW1lCmZyb20gZGF0ZXRpbWUg
aW1wb3J0IGRhdGV0aW1lLCB0aW1lIGFzIGR0aW1lCmZyb20gaHR0cC5zZXJ2ZXIgaW1wb3J0IEJh
c2VIVFRQUmVxdWVzdEhhbmRsZXIsIFRocmVhZGluZ0hUVFBTZXJ2ZXIKCkRBVEFfRElSID0gb3Mu
ZW52aXJvbi5nZXQoIlZJUEdBVEVfRElSIiwgIi9yb290L3ZpcGdhdGUiKQpIT1NUID0gb3MuZW52
aXJvbi5nZXQoIlZJUEdBVEVfSE9TVCIsICIxMjcuMC4wLjEiKQpQT1JUID0gaW50KG9zLmVudmly
b24uZ2V0KCJWSVBHQVRFX1BPUlQiLCAiODA3OSIpKQpVU0VSU19QQVRIID0gb3MucGF0aC5qb2lu
KERBVEFfRElSLCAidXNlcnMuanNvbiIpClRPS0VOU19QQVRIID0gb3MucGF0aC5qb2luKERBVEFf
RElSLCAidG9rZW5zLmpzb24iKQoKUEJLREYyX0lURVJBVElPTlMgPSAyMDAwMDAKVE9LRU5fVFRM
ID0gMzAgKiA4NjQwMCAgICAgICAgICAjIDMwIGRheXMgbWF4OyBhbHNvIGNhcHBlZCBhdCBhY2Nv
dW50IGV4cGlyeQpSQVRFX1dJTkRPVyA9IDE1ICogNjAgICAgICAgICAgICMgMTUgbWludXRlcwpS
QVRFX01BWF9GQUlMUyA9IDUgICAgICAgICAgICAgICMgZmFpbGVkIGxvZ2lucyBwZXIgKHVzZXJu
YW1lLCBJUCkgaW4gd2luZG93Ck1BWF9CT0RZID0gMTYzODQKCl9sb2NrID0gdGhyZWFkaW5nLkxv
Y2soKQpfZmFpbHMgPSB7fSAgIyAodXNlcm5hbWUsIGlwKSAtPiBbdGltZXN0YW1wc10KCgojIC0t
LS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0t
LS0tLS0gc3RvcmFnZQpkZWYgX2xvYWQocGF0aCk6CiAgICB0cnk6CiAgICAgICAgd2l0aCBvcGVu
KHBhdGgpIGFzIGZoOgogICAgICAgICAgICBkYXRhID0ganNvbi5sb2FkKGZoKQogICAgICAgIHJl
dHVybiBkYXRhIGlmIGlzaW5zdGFuY2UoZGF0YSwgZGljdCkgZWxzZSB7fQogICAgZXhjZXB0IEV4
Y2VwdGlvbjoKICAgICAgICByZXR1cm4ge30KCgpkZWYgX3NhdmUocGF0aCwgZGF0YSk6CiAgICB0
bXAgPSBwYXRoICsgIi50bXAiCiAgICB3aXRoIG9wZW4odG1wLCAidyIpIGFzIGZoOgogICAgICAg
IGpzb24uZHVtcChkYXRhLCBmaCwgaW5kZW50PTEsIHNvcnRfa2V5cz1UcnVlKQogICAgdHJ5Ogog
ICAgICAgIG9zLmNobW9kKHRtcCwgMG82MDApCiAgICBleGNlcHQgRXhjZXB0aW9uOgogICAgICAg
IHBhc3MKICAgIG9zLnJlcGxhY2UodG1wLCBwYXRoKQoKCmRlZiBsb2FkX3VzZXJzKCk6CiAgICBy
ZXR1cm4gX2xvYWQoVVNFUlNfUEFUSCkKCgpkZWYgbG9hZF90b2tlbnMoKToKICAgIHJldHVybiBf
bG9hZChUT0tFTlNfUEFUSCkKCgpkZWYgc2F2ZV90b2tlbnModG9rZW5zKToKICAgIF9zYXZlKFRP
S0VOU19QQVRILCB0b2tlbnMpCgoKIyAtLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0t
LS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tIGFjY291bnRzCmRlZiB2ZXJpZnlfcGFzc3dv
cmQocGFzc3dvcmQsIHJlYyk6CiAgICB0cnk6CiAgICAgICAgc2FsdCA9IGJ5dGVzLmZyb21oZXgo
cmVjWyJzYWx0Il0pCiAgICAgICAgd2FudCA9IHJlY1siaGFzaCJdCiAgICAgICAgaXRlcnMgPSBp
bnQocmVjLmdldCgiaXRlcmF0aW9ucyIsIFBCS0RGMl9JVEVSQVRJT05TKSkKICAgIGV4Y2VwdCBF
eGNlcHRpb246CiAgICAgICAgcmV0dXJuIEZhbHNlCiAgICBnb3QgPSBoYXNobGliLnBia2RmMl9o
bWFjKCJzaGEyNTYiLCBwYXNzd29yZC5lbmNvZGUoInV0Zi04IiksIHNhbHQsIGl0ZXJzKS5oZXgo
KQogICAgcmV0dXJuIGhtYWMuY29tcGFyZV9kaWdlc3QoZ290LCB3YW50KQoKCmRlZiBleHBpcnlf
ZW5kX3RzKHJlYyk6CiAgICAiIiJFbmQtb2YtZGF5IChsb2NhbCB0aW1lKSB0aW1lc3RhbXAgb2Yg
dGhlIGFjY291bnQncyBleHBpcnkgZGF0ZS4iIiIKICAgIHRyeToKICAgICAgICBkID0gZGF0ZXRp
bWUuc3RycHRpbWUocmVjLmdldCgiZXhwaXJlcyIsICIiKSwgIiVZLSVtLSVkIikuZGF0ZSgpCiAg
ICBleGNlcHQgRXhjZXB0aW9uOgogICAgICAgIHJldHVybiAwCiAgICByZXR1cm4gZGF0ZXRpbWUu
Y29tYmluZShkLCBkdGltZSgyMywgNTksIDU5KSkudGltZXN0YW1wKCkKCgpkZWYgYWNjb3VudF9l
eHBpcmVkKHJlYyk6CiAgICByZXR1cm4gdGltZS50aW1lKCkgPiBleHBpcnlfZW5kX3RzKHJlYykK
CgpkZWYgcHVibGljX3BheWxvYWQodXNlcm5hbWUsIHJlYyk6CiAgICByZXR1cm4gewogICAgICAg
ICJvayI6IFRydWUsCiAgICAgICAgInVzZXJuYW1lIjogdXNlcm5hbWUsCiAgICAgICAgImV4cGly
ZXMiOiByZWMuZ2V0KCJleHBpcmVzIiksCiAgICAgICAgInF1b3RhX2diIjogcmVjLmdldCgicXVv
dGFfZ2IiKSwKICAgICAgICAicHJvZmlsZXMiOiByZWMuZ2V0KCJwcm9maWxlcyIsIFtdKSwKICAg
IH0KCgojIC0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0t
LS0tLS0tLS0tLS0tLS0gcmF0ZSBsaW1pdApkZWYgX3JhdGVfbGltaXRlZChrZXkpOgogICAgbm93
ID0gdGltZS50aW1lKCkKICAgIGxzdCA9IFt0IGZvciB0IGluIF9mYWlscy5nZXQoa2V5LCBbXSkg
aWYgbm93IC0gdCA8IFJBVEVfV0lORE9XXQogICAgX2ZhaWxzW2tleV0gPSBsc3QKICAgIHJldHVy
biBsZW4obHN0KSA+PSBSQVRFX01BWF9GQUlMUwoKCmRlZiBfcmVjb3JkX2ZhaWwoa2V5KToKICAg
IF9mYWlscy5zZXRkZWZhdWx0KGtleSwgW10pLmFwcGVuZCh0aW1lLnRpbWUoKSkKCgpkZWYgX2Ns
ZWFyX2ZhaWxzKGtleSk6CiAgICBfZmFpbHMucG9wKGtleSwgTm9uZSkKCgojIC0tLS0tLS0tLS0t
LS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0gaGFu
ZGxlcgpjbGFzcyBIYW5kbGVyKEJhc2VIVFRQUmVxdWVzdEhhbmRsZXIpOgogICAgcHJvdG9jb2xf
dmVyc2lvbiA9ICJIVFRQLzEuMSIKCiAgICBkZWYgbG9nX21lc3NhZ2Uoc2VsZiwgZm10LCAqYXJn
cyk6CiAgICAgICAgIyBNZXRob2QgKyBwYXRoIG9ubHk6IG5ldmVyIGhlYWRlcnMsIGJvZGllcyBv
ciB0b2tlbnMuCiAgICAgICAgc3lzLnN0ZGVyci53cml0ZSgiZ3MtdmlwZ2F0ZTogJXMgJXNcbiIg
JSAoc2VsZi5jb21tYW5kLCBzZWxmLnBhdGgpKQoKICAgIGRlZiBfc2VuZChzZWxmLCBjb2RlLCBv
YmopOgogICAgICAgIGJvZHkgPSBqc29uLmR1bXBzKG9iaikuZW5jb2RlKCJ1dGYtOCIpCiAgICAg
ICAgc2VsZi5zZW5kX3Jlc3BvbnNlKGNvZGUpCiAgICAgICAgc2VsZi5zZW5kX2hlYWRlcigiQ29u
dGVudC1UeXBlIiwgImFwcGxpY2F0aW9uL2pzb24iKQogICAgICAgIHNlbGYuc2VuZF9oZWFkZXIo
IkNvbnRlbnQtTGVuZ3RoIiwgc3RyKGxlbihib2R5KSkpCiAgICAgICAgc2VsZi5lbmRfaGVhZGVy
cygpCiAgICAgICAgc2VsZi53ZmlsZS53cml0ZShib2R5KQoKICAgIGRlZiBfcmVhZF9qc29uKHNl
bGYpOgogICAgICAgIHRyeToKICAgICAgICAgICAgbiA9IGludChzZWxmLmhlYWRlcnMuZ2V0KCJD
b250ZW50LUxlbmd0aCIpIG9yIDApCiAgICAgICAgZXhjZXB0IEV4Y2VwdGlvbjoKICAgICAgICAg
ICAgbiA9IDAKICAgICAgICBpZiBuIDw9IDAgb3IgbiA+IE1BWF9CT0RZOgogICAgICAgICAgICBy
ZXR1cm4gTm9uZQogICAgICAgIHRyeToKICAgICAgICAgICAgZGF0YSA9IGpzb24ubG9hZHMoc2Vs
Zi5yZmlsZS5yZWFkKG4pLmRlY29kZSgidXRmLTgiKSkKICAgICAgICBleGNlcHQgRXhjZXB0aW9u
OgogICAgICAgICAgICByZXR1cm4gTm9uZQogICAgICAgIHJldHVybiBkYXRhIGlmIGlzaW5zdGFu
Y2UoZGF0YSwgZGljdCkgZWxzZSBOb25lCgogICAgZGVmIF9iZWFyZXIoc2VsZik6CiAgICAgICAg
YXV0aCA9IHNlbGYuaGVhZGVycy5nZXQoIkF1dGhvcml6YXRpb24iKSBvciAiIgogICAgICAgIGlm
IGF1dGguc3RhcnRzd2l0aCgiQmVhcmVyICIpOgogICAgICAgICAgICByZXR1cm4gYXV0aFs3Ol0u
c3RyaXAoKQogICAgICAgIHJldHVybiBOb25lCgogICAgIyAtLSB0b2tlbiBzZXNzaW9uIHNoYXJl
ZCBieSAvbWUgYW5kIC9sb2dvdXQgLS0KICAgIGRlZiBfc2Vzc2lvbihzZWxmKToKICAgICAgICAi
IiJSZXR1cm5zICh0b2tlbiwgdXNlcm5hbWUsIHJlYykgb3Igc2VuZHMgYW4gZXJyb3IgYW5kIHJl
dHVybnMgTm9uZS4iIiIKICAgICAgICB0b2tlbiA9IHNlbGYuX2JlYXJlcigpCiAgICAgICAgaWYg
bm90IHRva2VuOgogICAgICAgICAgICBzZWxmLl9zZW5kKDQwMSwgeyJvayI6IEZhbHNlLCAiZXJy
b3IiOiAibWlzc2luZyB0b2tlbiJ9KQogICAgICAgICAgICByZXR1cm4gTm9uZQogICAgICAgIHdp
dGggX2xvY2s6CiAgICAgICAgICAgIHRva2VucyA9IGxvYWRfdG9rZW5zKCkKICAgICAgICAgICAg
ZW50cnkgPSB0b2tlbnMuZ2V0KHRva2VuKQogICAgICAgICAgICBpZiBlbnRyeSBpcyBOb25lOgog
ICAgICAgICAgICAgICAgc2VsZi5fc2VuZCg0MDEsIHsib2siOiBGYWxzZSwgImVycm9yIjogImlu
dmFsaWQgdG9rZW4ifSkKICAgICAgICAgICAgICAgIHJldHVybiBOb25lCiAgICAgICAgICAgIGlm
IGZsb2F0KGVudHJ5LmdldCgiZXhwaXJlc190cyIsIDApKSA8IHRpbWUudGltZSgpOgogICAgICAg
ICAgICAgICAgdG9rZW5zLnBvcCh0b2tlbiwgTm9uZSkKICAgICAgICAgICAgICAgIHNhdmVfdG9r
ZW5zKHRva2VucykKICAgICAgICAgICAgICAgIHNlbGYuX3NlbmQoNDAxLCB7Im9rIjogRmFsc2Us
ICJlcnJvciI6ICJ0b2tlbiBleHBpcmVkIn0pCiAgICAgICAgICAgICAgICByZXR1cm4gTm9uZQog
ICAgICAgICAgICB1c2VybmFtZSA9IGVudHJ5LmdldCgidXNlcm5hbWUiKQogICAgICAgICAgICBy
ZWMgPSBsb2FkX3VzZXJzKCkuZ2V0KHVzZXJuYW1lKQogICAgICAgICAgICBpZiByZWMgaXMgTm9u
ZToKICAgICAgICAgICAgICAgIHRva2Vucy5wb3AodG9rZW4sIE5vbmUpCiAgICAgICAgICAgICAg
ICBzYXZlX3Rva2Vucyh0b2tlbnMpCiAgICAgICAgICAgICAgICBzZWxmLl9zZW5kKDQwMSwgeyJv
ayI6IEZhbHNlLCAiZXJyb3IiOiAiaW52YWxpZCB0b2tlbiJ9KQogICAgICAgICAgICAgICAgcmV0
dXJuIE5vbmUKICAgICAgICBpZiByZWMuZ2V0KCJkaXNhYmxlZCIpOgogICAgICAgICAgICBzZWxm
Ll9zZW5kKDQwMywgeyJvayI6IEZhbHNlLCAiZXJyb3IiOiAiYWNjb3VudCBkaXNhYmxlZCJ9KQog
ICAgICAgICAgICByZXR1cm4gTm9uZQogICAgICAgIGlmIGFjY291bnRfZXhwaXJlZChyZWMpOgog
ICAgICAgICAgICBzZWxmLl9zZW5kKDQwMywgeyJvayI6IEZhbHNlLCAiZXJyb3IiOiAiYWNjb3Vu
dCBleHBpcmVkIn0pCiAgICAgICAgICAgIHJldHVybiBOb25lCiAgICAgICAgcmV0dXJuIHRva2Vu
LCB1c2VybmFtZSwgcmVjCgogICAgZGVmIGRvX0dFVChzZWxmKToKICAgICAgICBwYXRoID0gc2Vs
Zi5wYXRoLnNwbGl0KCI/IilbMF0KICAgICAgICBpZiBwYXRoID09ICIvYXBpL3ZpcC9oZWFsdGgi
OgogICAgICAgICAgICBzZWxmLl9zZW5kKDIwMCwgeyJvayI6IFRydWV9KQogICAgICAgIGVsaWYg
cGF0aCA9PSAiL2FwaS92aXAvbWUiOgogICAgICAgICAgICBzID0gc2VsZi5fc2Vzc2lvbigpCiAg
ICAgICAgICAgIGlmIHMgaXMgbm90IE5vbmU6CiAgICAgICAgICAgICAgICBfLCB1c2VybmFtZSwg
cmVjID0gcwogICAgICAgICAgICAgICAgc2VsZi5fc2VuZCgyMDAsIHB1YmxpY19wYXlsb2FkKHVz
ZXJuYW1lLCByZWMpKQogICAgICAgIGVsc2U6CiAgICAgICAgICAgIHNlbGYuX3NlbmQoNDA0LCB7
Im9rIjogRmFsc2UsICJlcnJvciI6ICJub3QgZm91bmQifSkKCiAgICBkZWYgZG9fUE9TVChzZWxm
KToKICAgICAgICBwYXRoID0gc2VsZi5wYXRoLnNwbGl0KCI/IilbMF0KICAgICAgICBpZiBwYXRo
ID09ICIvYXBpL3ZpcC9sb2dpbiI6CiAgICAgICAgICAgIHNlbGYuX2xvZ2luKCkKICAgICAgICBl
bGlmIHBhdGggPT0gIi9hcGkvdmlwL2xvZ291dCI6CiAgICAgICAgICAgIHRva2VuID0gc2VsZi5f
YmVhcmVyKCkKICAgICAgICAgICAgaWYgbm90IHRva2VuOgogICAgICAgICAgICAgICAgc2VsZi5f
c2VuZCg0MDEsIHsib2siOiBGYWxzZSwgImVycm9yIjogIm1pc3NpbmcgdG9rZW4ifSkKICAgICAg
ICAgICAgICAgIHJldHVybgogICAgICAgICAgICB3aXRoIF9sb2NrOgogICAgICAgICAgICAgICAg
dG9rZW5zID0gbG9hZF90b2tlbnMoKQogICAgICAgICAgICAgICAgdG9rZW5zLnBvcCh0b2tlbiwg
Tm9uZSkKICAgICAgICAgICAgICAgIHNhdmVfdG9rZW5zKHRva2VucykKICAgICAgICAgICAgc2Vs
Zi5fc2VuZCgyMDAsIHsib2siOiBUcnVlfSkKICAgICAgICBlbHNlOgogICAgICAgICAgICBzZWxm
Ll9zZW5kKDQwNCwgeyJvayI6IEZhbHNlLCAiZXJyb3IiOiAibm90IGZvdW5kIn0pCgogICAgZGVm
IF9sb2dpbihzZWxmKToKICAgICAgICBkYXRhID0gc2VsZi5fcmVhZF9qc29uKCkKICAgICAgICBp
ZiBkYXRhIGlzIE5vbmU6CiAgICAgICAgICAgIHNlbGYuX3NlbmQoNDAwLCB7Im9rIjogRmFsc2Us
ICJlcnJvciI6ICJiYWQgcmVxdWVzdCJ9KQogICAgICAgICAgICByZXR1cm4KICAgICAgICB1c2Vy
bmFtZSA9IGRhdGEuZ2V0KCJ1c2VybmFtZSIpCiAgICAgICAgcGFzc3dvcmQgPSBkYXRhLmdldCgi
cGFzc3dvcmQiKQogICAgICAgIGlmIG5vdCBpc2luc3RhbmNlKHVzZXJuYW1lLCBzdHIpIG9yIG5v
dCBpc2luc3RhbmNlKHBhc3N3b3JkLCBzdHIpIFwKICAgICAgICAgICAgICAgIG9yIG5vdCB1c2Vy
bmFtZSBvciBub3QgcGFzc3dvcmQ6CiAgICAgICAgICAgIHNlbGYuX3NlbmQoNDAwLCB7Im9rIjog
RmFsc2UsICJlcnJvciI6ICJiYWQgcmVxdWVzdCJ9KQogICAgICAgICAgICByZXR1cm4KICAgICAg
ICBrZXkgPSAodXNlcm5hbWUsIHNlbGYuY2xpZW50X2FkZHJlc3NbMF0pCiAgICAgICAgd2l0aCBf
bG9jazoKICAgICAgICAgICAgaWYgX3JhdGVfbGltaXRlZChrZXkpOgogICAgICAgICAgICAgICAg
c2VsZi5fc2VuZCg0MjksIHsib2siOiBGYWxzZSwKICAgICAgICAgICAgICAgICAgICAgICAgICAg
ICAgICAgImVycm9yIjogInRvbyBtYW55IGZhaWxlZCBhdHRlbXB0cyAtIHRyeSBhZ2FpbiBsYXRl
ciJ9KQogICAgICAgICAgICAgICAgcmV0dXJuCiAgICAgICAgICAgIHJlYyA9IGxvYWRfdXNlcnMo
KS5nZXQodXNlcm5hbWUpCiAgICAgICAgICAgIGlmIHJlYyBpcyBOb25lIG9yIG5vdCB2ZXJpZnlf
cGFzc3dvcmQocGFzc3dvcmQsIHJlYyk6CiAgICAgICAgICAgICAgICBfcmVjb3JkX2ZhaWwoa2V5
KQogICAgICAgICAgICAgICAgc2VsZi5fc2VuZCg0MDEsIHsib2siOiBGYWxzZSwKICAgICAgICAg
ICAgICAgICAgICAgICAgICAgICAgICAgImVycm9yIjogImludmFsaWQgdXNlcm5hbWUgb3IgcGFz
c3dvcmQifSkKICAgICAgICAgICAgICAgIHJldHVybgogICAgICAgICAgICBpZiByZWMuZ2V0KCJk
aXNhYmxlZCIpOgogICAgICAgICAgICAgICAgc2VsZi5fc2VuZCg0MDMsIHsib2siOiBGYWxzZSwg
ImVycm9yIjogImFjY291bnQgZGlzYWJsZWQifSkKICAgICAgICAgICAgICAgIHJldHVybgogICAg
ICAgICAgICBpZiBhY2NvdW50X2V4cGlyZWQocmVjKToKICAgICAgICAgICAgICAgIHNlbGYuX3Nl
bmQoNDAzLCB7Im9rIjogRmFsc2UsICJlcnJvciI6ICJhY2NvdW50IGV4cGlyZWQifSkKICAgICAg
ICAgICAgICAgIHJldHVybgogICAgICAgICAgICBfY2xlYXJfZmFpbHMoa2V5KQogICAgICAgICAg
ICB0b2tlbiA9IHNlY3JldHMudG9rZW5faGV4KDMyKQogICAgICAgICAgICBleHBfdHMgPSBtaW4o
dGltZS50aW1lKCkgKyBUT0tFTl9UVEwsIGV4cGlyeV9lbmRfdHMocmVjKSkKICAgICAgICAgICAg
dG9rZW5zID0gbG9hZF90b2tlbnMoKQogICAgICAgICAgICBub3cgPSB0aW1lLnRpbWUoKQogICAg
ICAgICAgICB0b2tlbnMgPSB7dDogZSBmb3IgdCwgZSBpbiB0b2tlbnMuaXRlbXMoKQogICAgICAg
ICAgICAgICAgICAgICAgaWYgZmxvYXQoZS5nZXQoImV4cGlyZXNfdHMiLCAwKSkgPj0gbm93fQog
ICAgICAgICAgICB0b2tlbnNbdG9rZW5dID0geyJ1c2VybmFtZSI6IHVzZXJuYW1lLCAiZXhwaXJl
c190cyI6IGV4cF90c30KICAgICAgICAgICAgc2F2ZV90b2tlbnModG9rZW5zKQogICAgICAgIHBh
eWxvYWQgPSBwdWJsaWNfcGF5bG9hZCh1c2VybmFtZSwgcmVjKQogICAgICAgIHBheWxvYWRbInRv
a2VuIl0gPSB0b2tlbgogICAgICAgIHNlbGYuX3NlbmQoMjAwLCBwYXlsb2FkKQoKCmRlZiBtYWlu
KCk6CiAgICBvcy5tYWtlZGlycyhEQVRBX0RJUiwgZXhpc3Rfb2s9VHJ1ZSkKICAgIHNydiA9IFRo
cmVhZGluZ0hUVFBTZXJ2ZXIoKEhPU1QsIFBPUlQpLCBIYW5kbGVyKQogICAgc3lzLnN0ZGVyci53
cml0ZSgiZ3MtdmlwZ2F0ZSBsaXN0ZW5pbmcgb24gJXM6JWQgKGRhdGEgZGlyICVzKVxuIgogICAg
ICAgICAgICAgICAgICAgICAlIChIT1NULCBQT1JULCBEQVRBX0RJUikpCiAgICBzcnYuc2VydmVf
Zm9yZXZlcigpCgoKaWYgX19uYW1lX18gPT0gIl9fbWFpbl9fIjoKICAgIG1haW4oKQo=
GSVG_EOF_PY
base64 -d > /usr/local/bin/vip-admin <<'GSVG_EOF_ADMIN' || fail "vip-admin payload decode failed"
IyEvdXNyL2Jpbi9lbnYgcHl0aG9uMwojIHZpcC1hZG1pbiAtIEdPTERFTlNLWSBWSVAgZ2F0ZXdh
eSBhY2NvdW50IG1hbmFnZXIgKHJ1biBvbiB0aGUgYm94LCBhcyByb290KS4KIwojICAgdmlwLWFk
bWluIGFkZCA8dXNlcj4gPGRheXM+IDxxdW90YV9nYnwwPiA8bGluazE+IFtsaW5rMiAuLi5dCiMg
ICB2aXAtYWRtaW4gbGlzdAojICAgdmlwLWFkbWluIGRpc2FibGUgPHVzZXI+IHwgZW5hYmxlIDx1
c2VyPiB8IGRlbCA8dXNlcj4KIyAgIHZpcC1hZG1pbiBleHRlbmQgPHVzZXI+IDxkYXlzPgojICAg
dmlwLWFkbWluIHNldHBhc3MgPHVzZXI+CiMKIyBEYXRhIGxpdmVzIGluIC9yb290L3ZpcGdhdGUv
IChvdmVycmlkZSB3aXRoIFZJUEdBVEVfRElSKSwgc2hhcmVkIHdpdGggdGhlCiMgZ3MtdmlwZ2F0
ZSBzZXJ2aWNlLiBQYXNzd29yZHMgYXJlIGdlbmVyYXRlZCBoZXJlLCBwcmludGVkIE9OQ0UsIGFu
ZCBzdG9yZWQKIyBvbmx5IGFzIHBia2RmMl9obWFjKHNoYTI1NikgaGFzaGVzIC0gdGhleSBjYW5u
b3QgYmUgc2hvd24gYWdhaW4uCmltcG9ydCBoYXNobGliCmltcG9ydCBqc29uCmltcG9ydCBvcwpp
bXBvcnQgcmUKaW1wb3J0IHNlY3JldHMKaW1wb3J0IHN5cwpmcm9tIGRhdGV0aW1lIGltcG9ydCBk
YXRlLCB0aW1lZGVsdGEKZnJvbSB1cmxsaWIucGFyc2UgaW1wb3J0IHVucXVvdGUsIHVybHBhcnNl
CgpEQVRBX0RJUiA9IG9zLmVudmlyb24uZ2V0KCJWSVBHQVRFX0RJUiIsICIvcm9vdC92aXBnYXRl
IikKVVNFUlNfUEFUSCA9IG9zLnBhdGguam9pbihEQVRBX0RJUiwgInVzZXJzLmpzb24iKQpUT0tF
TlNfUEFUSCA9IG9zLnBhdGguam9pbihEQVRBX0RJUiwgInRva2Vucy5qc29uIikKUEJLREYyX0lU
RVJBVElPTlMgPSAyMDAwMDAKVVNFUl9SRSA9IHJlLmNvbXBpbGUociJeW2EtejAtOV8tXXszLDI0
fSQiKQpQV19BTFBIQUJFVCA9ICJhYmNkZWZnaGprbW5wcXJzdHV2d3h5ekFCQ0RFRkdISktNTlBR
UlNUVVZXWFlaMjM0NTY3ODkiCgoKZGVmIGZhaWwobXNnKToKICAgIHByaW50KCJFUlJPUjogJXMi
ICUgbXNnLCBmaWxlPXN5cy5zdGRlcnIpCiAgICBzeXMuZXhpdCgxKQoKCmRlZiBsb2FkKHBhdGgp
OgogICAgdHJ5OgogICAgICAgIHdpdGggb3BlbihwYXRoKSBhcyBmaDoKICAgICAgICAgICAgZGF0
YSA9IGpzb24ubG9hZChmaCkKICAgICAgICByZXR1cm4gZGF0YSBpZiBpc2luc3RhbmNlKGRhdGEs
IGRpY3QpIGVsc2Uge30KICAgIGV4Y2VwdCBFeGNlcHRpb246CiAgICAgICAgcmV0dXJuIHt9CgoK
ZGVmIHNhdmUocGF0aCwgZGF0YSk6CiAgICBvcy5tYWtlZGlycyhEQVRBX0RJUiwgZXhpc3Rfb2s9
VHJ1ZSkKICAgIHRtcCA9IHBhdGggKyAiLnRtcCIKICAgIHdpdGggb3Blbih0bXAsICJ3IikgYXMg
Zmg6CiAgICAgICAganNvbi5kdW1wKGRhdGEsIGZoLCBpbmRlbnQ9MSwgc29ydF9rZXlzPVRydWUp
CiAgICB0cnk6CiAgICAgICAgb3MuY2htb2QodG1wLCAwbzYwMCkKICAgIGV4Y2VwdCBFeGNlcHRp
b246CiAgICAgICAgcGFzcwogICAgb3MucmVwbGFjZSh0bXAsIHBhdGgpCgoKZGVmIGdlbl9wYXNz
d29yZCgpOgogICAgcmV0dXJuICIiLmpvaW4oc2VjcmV0cy5jaG9pY2UoUFdfQUxQSEFCRVQpIGZv
ciBfIGluIHJhbmdlKDEwKSkKCgpkZWYgaGFzaF9wYXNzd29yZChwYXNzd29yZCk6CiAgICBzYWx0
ID0gc2VjcmV0cy50b2tlbl9ieXRlcygxNikKICAgIGggPSBoYXNobGliLnBia2RmMl9obWFjKCJz
aGEyNTYiLCBwYXNzd29yZC5lbmNvZGUoInV0Zi04IiksIHNhbHQsCiAgICAgICAgICAgICAgICAg
ICAgICAgICAgICBQQktERjJfSVRFUkFUSU9OUykuaGV4KCkKICAgIHJldHVybiBzYWx0LmhleCgp
LCBoCgoKZGVmIGNoZWNrX3VzZXJfYXJnKHVzZXIpOgogICAgaWYgbm90IFVTRVJfUkUubWF0Y2go
dXNlciBvciAiIik6CiAgICAgICAgZmFpbCgiYmFkIHVzZXJuYW1lICVyIC0gbXVzdCBtYXRjaCBb
YS16MC05Xy1dezMsMjR9IiAlICh1c2VyLCkpCgoKZGVmIGdldF91c2VyKHVzZXJzLCB1c2VyKToK
ICAgIGNoZWNrX3VzZXJfYXJnKHVzZXIpCiAgICByZWMgPSB1c2Vycy5nZXQodXNlcikKICAgIGlm
IHJlYyBpcyBOb25lOgogICAgICAgIGZhaWwoIm5vIHN1Y2ggVklQIGFjY291bnQ6ICVzIiAlIHVz
ZXIpCiAgICByZXR1cm4gcmVjCgoKZGVmIGRyb3BfdG9rZW5zKHVzZXJuYW1lKToKICAgIHRva2Vu
cyA9IGxvYWQoVE9LRU5TX1BBVEgpCiAgICBrZWVwID0ge3Q6IGUgZm9yIHQsIGUgaW4gdG9rZW5z
Lml0ZW1zKCkgaWYgZS5nZXQoInVzZXJuYW1lIikgIT0gdXNlcm5hbWV9CiAgICBpZiBsZW4oa2Vl
cCkgIT0gbGVuKHRva2Vucyk6CiAgICAgICAgc2F2ZShUT0tFTlNfUEFUSCwga2VlcCkKCgpkZWYg
cHJvZmlsZV9uYW1lKGxpbmssIHVzZXIsIHNlZW4pOgogICAgZnJhZyA9IHVucXVvdGUodXJscGFy
c2UobGluaykuZnJhZ21lbnQgb3IgIiIpLnN0cmlwKCkKICAgIG5hbWUgPSBmcmFnIGlmIGZyYWcg
ZWxzZSAiR09MREVOU0tZLVZJUC0lcyIgJSB1c2VyCiAgICBiYXNlLCBpID0gbmFtZSwgMgogICAg
d2hpbGUgbmFtZSBpbiBzZWVuOgogICAgICAgIG5hbWUgPSAiJXMtJWQiICUgKGJhc2UsIGkpCiAg
ICAgICAgaSArPSAxCiAgICBzZWVuLmFkZChuYW1lKQogICAgcmV0dXJuIG5hbWUKCgpkZWYgY21k
X2FkZChhcmdzKToKICAgIGlmIGxlbihhcmdzKSA8IDQ6CiAgICAgICAgZmFpbCgidXNhZ2U6IHZp
cC1hZG1pbiBhZGQgPHVzZXI+IDxkYXlzPiA8cXVvdGFfZ2J8MD4gPGxpbmsxPiBbbGluazIgLi4u
XSIpCiAgICB1c2VyID0gYXJnc1swXQogICAgY2hlY2tfdXNlcl9hcmcodXNlcikKICAgIHRyeToK
ICAgICAgICBkYXlzID0gaW50KGFyZ3NbMV0pCiAgICAgICAgaWYgZGF5cyA8PSAwOgogICAgICAg
ICAgICByYWlzZSBWYWx1ZUVycm9yCiAgICBleGNlcHQgVmFsdWVFcnJvcjoKICAgICAgICBmYWls
KCJkYXlzIG11c3QgYmUgYSBwb3NpdGl2ZSBpbnRlZ2VyLCBnb3QgJXIiICUgYXJnc1sxXSkKICAg
IGlmIGFyZ3NbMl0gPT0gIjAiOgogICAgICAgIHF1b3RhID0gTm9uZQogICAgZWxzZToKICAgICAg
ICB0cnk6CiAgICAgICAgICAgIHEgPSBmbG9hdChhcmdzWzJdKQogICAgICAgICAgICBpZiBxIDw9
IDA6CiAgICAgICAgICAgICAgICByYWlzZSBWYWx1ZUVycm9yCiAgICAgICAgZXhjZXB0IFZhbHVl
RXJyb3I6CiAgICAgICAgICAgIGZhaWwoInF1b3RhX2diIG11c3QgYmUgMCAodW5saW1pdGVkKSBv
ciBhIHBvc2l0aXZlIG51bWJlciwgZ290ICVyIiAlIGFyZ3NbMl0pCiAgICAgICAgcXVvdGEgPSBp
bnQocSkgaWYgcSA9PSBpbnQocSkgZWxzZSBxCiAgICBsaW5rcyA9IGFyZ3NbMzpdCiAgICB1c2Vy
cyA9IGxvYWQoVVNFUlNfUEFUSCkKICAgIGlmIHVzZXIgaW4gdXNlcnM6CiAgICAgICAgZmFpbCgi
YWNjb3VudCAlcyBhbHJlYWR5IGV4aXN0cyAtIHVzZSBzZXRwYXNzIC8gZXh0ZW5kIC8gZGVsIGZp
cnN0IiAlIHVzZXIpCiAgICBzZWVuID0gc2V0KCkKICAgIHByb2ZpbGVzID0gW3sibmFtZSI6IHBy
b2ZpbGVfbmFtZShsLCB1c2VyLCBzZWVuKSwgImxpbmsiOiBsfSBmb3IgbCBpbiBsaW5rc10KICAg
IHBhc3N3b3JkID0gZ2VuX3Bhc3N3b3JkKCkKICAgIHNhbHQsIGggPSBoYXNoX3Bhc3N3b3JkKHBh
c3N3b3JkKQogICAgZXhwaXJlcyA9IChkYXRlLnRvZGF5KCkgKyB0aW1lZGVsdGEoZGF5cz1kYXlz
KSkuaXNvZm9ybWF0KCkKICAgIHVzZXJzW3VzZXJdID0gewogICAgICAgICJzYWx0Ijogc2FsdCwK
ICAgICAgICAiaGFzaCI6IGgsCiAgICAgICAgIml0ZXJhdGlvbnMiOiBQQktERjJfSVRFUkFUSU9O
UywKICAgICAgICAiZXhwaXJlcyI6IGV4cGlyZXMsCiAgICAgICAgInF1b3RhX2diIjogcXVvdGEs
CiAgICAgICAgImRpc2FibGVkIjogRmFsc2UsCiAgICAgICAgInByb2ZpbGVzIjogcHJvZmlsZXMs
CiAgICB9CiAgICBzYXZlKFVTRVJTX1BBVEgsIHVzZXJzKQogICAgcHJpbnQoIlZJUCBhY2NvdW50
IGNyZWF0ZWQiKQogICAgcHJpbnQoIlVTRVJOQU1FICVzIiAlIHVzZXIpCiAgICBwcmludCgiUEFT
U1dPUkQgJXMiICUgcGFzc3dvcmQpCiAgICBwcmludCgiZXhwaXJlczogJXMgICBxdW90YTogJXMg
ICBwcm9maWxlczogJWQiCiAgICAgICAgICAlIChleHBpcmVzLCAoInVubGltaXRlZCIgaWYgcXVv
dGEgaXMgTm9uZSBlbHNlICIlcyBHQiIgJSBxdW90YSksCiAgICAgICAgICAgICBsZW4ocHJvZmls
ZXMpKSkKICAgIHByaW50KCJHaXZlIHRoZSBwYXNzd29yZCB0byB0aGUgY3VzdG9tZXIgTk9XIC0g
aXQgaXMgc3RvcmVkIG9ubHkgYXMgYSIpCiAgICBwcmludCgiaGFzaCBhbmQgY2Fubm90IGJlIHNo
b3duIGFnYWluLiBMb3N0IGl0PyB2aXAtYWRtaW4gc2V0cGFzcyAlcyIgJSB1c2VyKQoKCmRlZiBj
bWRfbGlzdChhcmdzKToKICAgIHVzZXJzID0gbG9hZChVU0VSU19QQVRIKQogICAgaWYgbm90IHVz
ZXJzOgogICAgICAgIHByaW50KCIobm8gVklQIGFjY291bnRzIHlldCkiKQogICAgICAgIHJldHVy
bgogICAgZm9yIHVzZXIgaW4gc29ydGVkKHVzZXJzKToKICAgICAgICByZWMgPSB1c2Vyc1t1c2Vy
XQogICAgICAgIHF1b3RhID0gcmVjLmdldCgicXVvdGFfZ2IiKQogICAgICAgIHByaW50KCIlcyAg
ZXhwaXJlcyAlcyAgJXMgIHByb2ZpbGVzICVkICBxdW90YSAlcyIgJSAoCiAgICAgICAgICAgIHVz
ZXIsIHJlYy5nZXQoImV4cGlyZXMiKSwKICAgICAgICAgICAgIkRJU0FCTEVEIiBpZiByZWMuZ2V0
KCJkaXNhYmxlZCIpIGVsc2UgImFjdGl2ZSIsCiAgICAgICAgICAgIGxlbihyZWMuZ2V0KCJwcm9m
aWxlcyIsIFtdKSksCiAgICAgICAgICAgICJ1bmxpbWl0ZWQiIGlmIHF1b3RhIGlzIE5vbmUgZWxz
ZSAiJXMgR0IiICUgcXVvdGEpKQoKCmRlZiBjbWRfZGlzYWJsZShhcmdzLCBkaXNhYmxlZCk6CiAg
ICBpZiBsZW4oYXJncykgIT0gMToKICAgICAgICBmYWlsKCJ1c2FnZTogdmlwLWFkbWluICVzIDx1
c2VyPiIgJSAoImRpc2FibGUiIGlmIGRpc2FibGVkIGVsc2UgImVuYWJsZSIpKQogICAgdXNlcnMg
PSBsb2FkKFVTRVJTX1BBVEgpCiAgICByZWMgPSBnZXRfdXNlcih1c2VycywgYXJnc1swXSkKICAg
IHJlY1siZGlzYWJsZWQiXSA9IGRpc2FibGVkCiAgICBzYXZlKFVTRVJTX1BBVEgsIHVzZXJzKQog
ICAgaWYgZGlzYWJsZWQ6CiAgICAgICAgZHJvcF90b2tlbnMoYXJnc1swXSkKICAgIHByaW50KCIl
czogJXMiICUgKGFyZ3NbMF0sICJkaXNhYmxlZCIgaWYgZGlzYWJsZWQgZWxzZSAiZW5hYmxlZCIp
KQoKCmRlZiBjbWRfZXh0ZW5kKGFyZ3MpOgogICAgaWYgbGVuKGFyZ3MpICE9IDI6CiAgICAgICAg
ZmFpbCgidXNhZ2U6IHZpcC1hZG1pbiBleHRlbmQgPHVzZXI+IDxkYXlzPiIpCiAgICB0cnk6CiAg
ICAgICAgZGF5cyA9IGludChhcmdzWzFdKQogICAgICAgIGlmIGRheXMgPD0gMDoKICAgICAgICAg
ICAgcmFpc2UgVmFsdWVFcnJvcgogICAgZXhjZXB0IFZhbHVlRXJyb3I6CiAgICAgICAgZmFpbCgi
ZGF5cyBtdXN0IGJlIGEgcG9zaXRpdmUgaW50ZWdlciwgZ290ICVyIiAlIGFyZ3NbMV0pCiAgICB1
c2VycyA9IGxvYWQoVVNFUlNfUEFUSCkKICAgIHJlYyA9IGdldF91c2VyKHVzZXJzLCBhcmdzWzBd
KQogICAgdHJ5OgogICAgICAgIGN1ciA9IGRhdGUuZnJvbWlzb2Zvcm1hdChyZWMuZ2V0KCJleHBp
cmVzIiwgIiIpKQogICAgZXhjZXB0IEV4Y2VwdGlvbjoKICAgICAgICBjdXIgPSBkYXRlLnRvZGF5
KCkKICAgIGJhc2UgPSBtYXgoZGF0ZS50b2RheSgpLCBjdXIpCiAgICByZWNbImV4cGlyZXMiXSA9
IChiYXNlICsgdGltZWRlbHRhKGRheXM9ZGF5cykpLmlzb2Zvcm1hdCgpCiAgICBzYXZlKFVTRVJT
X1BBVEgsIHVzZXJzKQogICAgcHJpbnQoIiVzOiBleHBpcmVzIG5vdyAlcyIgJSAoYXJnc1swXSwg
cmVjWyJleHBpcmVzIl0pKQoKCmRlZiBjbWRfc2V0cGFzcyhhcmdzKToKICAgIGlmIGxlbihhcmdz
KSAhPSAxOgogICAgICAgIGZhaWwoInVzYWdlOiB2aXAtYWRtaW4gc2V0cGFzcyA8dXNlcj4iKQog
ICAgdXNlcnMgPSBsb2FkKFVTRVJTX1BBVEgpCiAgICByZWMgPSBnZXRfdXNlcih1c2VycywgYXJn
c1swXSkKICAgIHBhc3N3b3JkID0gZ2VuX3Bhc3N3b3JkKCkKICAgIHNhbHQsIGggPSBoYXNoX3Bh
c3N3b3JkKHBhc3N3b3JkKQogICAgcmVjWyJzYWx0Il0sIHJlY1siaGFzaCJdLCByZWNbIml0ZXJh
dGlvbnMiXSA9IHNhbHQsIGgsIFBCS0RGMl9JVEVSQVRJT05TCiAgICBzYXZlKFVTRVJTX1BBVEgs
IHVzZXJzKQogICAgZHJvcF90b2tlbnMoYXJnc1swXSkKICAgIHByaW50KCJOZXcgcGFzc3dvcmQg
Zm9yICVzIiAlIGFyZ3NbMF0pCiAgICBwcmludCgiVVNFUk5BTUUgJXMiICUgYXJnc1swXSkKICAg
IHByaW50KCJQQVNTV09SRCAlcyIgJSBwYXNzd29yZCkKICAgIHByaW50KCJPbGQgc2Vzc2lvbnMg
d2VyZSBsb2dnZWQgb3V0LiBHaXZlIHRoZSBwYXNzd29yZCB0byB0aGUgY3VzdG9tZXIgTk9XIikK
ICAgIHByaW50KCItIGl0IGNhbm5vdCBiZSBzaG93biBhZ2Fpbi4iKQoKCmRlZiBjbWRfZGVsKGFy
Z3MpOgogICAgaWYgbGVuKGFyZ3MpICE9IDE6CiAgICAgICAgZmFpbCgidXNhZ2U6IHZpcC1hZG1p
biBkZWwgPHVzZXI+IikKICAgIHVzZXJzID0gbG9hZChVU0VSU19QQVRIKQogICAgZ2V0X3VzZXIo
dXNlcnMsIGFyZ3NbMF0pCiAgICBkZWwgdXNlcnNbYXJnc1swXV0KICAgIHNhdmUoVVNFUlNfUEFU
SCwgdXNlcnMpCiAgICBkcm9wX3Rva2VucyhhcmdzWzBdKQogICAgcHJpbnQoIiVzOiBkZWxldGVk
IiAlIGFyZ3NbMF0pCgoKZGVmIG1haW4oKToKICAgIGFyZ3MgPSBzeXMuYXJndlsxOl0KICAgIGlm
IG5vdCBhcmdzOgogICAgICAgIHByaW50KF9fZG9jX18uc3RyaXAoKS5zcGxpdCgiXG5cbiIpWzBd
IGlmIF9fZG9jX18gZWxzZSAiIikKICAgICAgICBwcmludCgidXNhZ2U6IHZpcC1hZG1pbiBhZGR8
bGlzdHxkaXNhYmxlfGVuYWJsZXxleHRlbmR8c2V0cGFzc3xkZWwgLi4uIikKICAgICAgICByZXR1
cm4gMQogICAgY21kLCByZXN0ID0gYXJnc1swXSwgYXJnc1sxOl0KICAgIGlmIGNtZCA9PSAiYWRk
IjoKICAgICAgICBjbWRfYWRkKHJlc3QpCiAgICBlbGlmIGNtZCA9PSAibGlzdCI6CiAgICAgICAg
Y21kX2xpc3QocmVzdCkKICAgIGVsaWYgY21kID09ICJkaXNhYmxlIjoKICAgICAgICBjbWRfZGlz
YWJsZShyZXN0LCBUcnVlKQogICAgZWxpZiBjbWQgPT0gImVuYWJsZSI6CiAgICAgICAgY21kX2Rp
c2FibGUocmVzdCwgRmFsc2UpCiAgICBlbGlmIGNtZCA9PSAiZXh0ZW5kIjoKICAgICAgICBjbWRf
ZXh0ZW5kKHJlc3QpCiAgICBlbGlmIGNtZCA9PSAic2V0cGFzcyI6CiAgICAgICAgY21kX3NldHBh
c3MocmVzdCkKICAgIGVsaWYgY21kID09ICJkZWwiOgogICAgICAgIGNtZF9kZWwocmVzdCkKICAg
IGVsc2U6CiAgICAgICAgZmFpbCgidW5rbm93biBjb21tYW5kICVyIC0gdXNlIGFkZHxsaXN0fGRp
c2FibGV8ZW5hYmxlfGV4dGVuZHxzZXRwYXNzfGRlbCIgJSBjbWQpCiAgICByZXR1cm4gMAoKCmlm
IF9fbmFtZV9fID09ICJfX21haW5fXyI6CiAgICBzeXMuZXhpdChtYWluKCkpCg==
GSVG_EOF_ADMIN
chmod 755 /usr/local/bin/gs-vipgate.py /usr/local/bin/vip-admin
"$PY3" -m py_compile /usr/local/bin/gs-vipgate.py || fail "gs-vipgate.py does not compile"
"$PY3" -m py_compile /usr/local/bin/vip-admin || fail "vip-admin does not compile"
echo "payloads installed + compile OK"

step "Data dir $DATA_DIR"
mkdir -p "$DATA_DIR" || fail "cannot create $DATA_DIR"
chmod 700 "$DATA_DIR"
[ -f "$DATA_DIR/users.json" ] || printf '{}' > "$DATA_DIR/users.json"
[ -f "$DATA_DIR/tokens.json" ] || printf '{}' > "$DATA_DIR/tokens.json"
chmod 600 "$DATA_DIR/users.json" "$DATA_DIR/tokens.json"
echo "data dir ready"

step "systemd unit gs-vipgate"
cat > /etc/systemd/system/gs-vipgate.service <<EOF_UNIT
[Unit]
Description=GOLDENSKY VIP login gateway
After=network.target

[Service]
Type=simple
User=root
ExecStart=$PY3 /usr/local/bin/gs-vipgate.py
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF_UNIT
systemctl daemon-reload || fail "daemon-reload failed"
systemctl enable gs-vipgate >/dev/null 2>&1 || true
# enable --now does NOT restart an already-running service - restart explicitly.
systemctl restart gs-vipgate || fail "gs-vipgate restart failed"
echo "service: $(systemctl is-active gs-vipgate 2>/dev/null)"

step "Health check: 127.0.0.1:8079"
ok=""
for i in $(seq 1 15); do
  if curl -sf --max-time 3 http://127.0.0.1:8079/api/vip/health >/dev/null 2>&1; then ok=1; break; fi
  sleep 1
done
if [ -z "$ok" ]; then
  journalctl -u gs-vipgate -n 20 --no-pager
  fail "gs-vipgate health check failed - see journal above"
fi
echo "gs-vipgate healthy on 127.0.0.1:8079"

step "Caddy: /api/vip/* route inside the $APP_HOST site block"
"$PY3" - "$CADDYFILE" <<'PYEOF_CADDY'
import re, sys
path = sys.argv[1]
src = open(path).read()
if "127.0.0.1:8079" in src:
    print("caddy: vipgate route already present - skip")
    sys.exit(10)
lines = src.split("\n")
idx = None
for i, ln in enumerate(lines):
    if re.match(r"^\s*marz\.gloriafreeproton\.io\b", ln):
        idx = i
        break
if idx is None:
    print("caddy: marz.gloriafreeproton.io site block not found - STOP", file=sys.stderr)
    sys.exit(2)
j = idx
while "{" not in lines[j]:
    j += 1
    if j >= len(lines):
        print("caddy: site block opening brace not found - STOP", file=sys.stderr)
        sys.exit(2)
depth = 0
api_idx = None
perpath = {}
perpath_seen = []
unexpected = []
k = j
while k < len(lines):
    ln = lines[k]
    depth_before = depth
    depth += ln.count("{") - ln.count("}")
    if k > j:
        m = re.match(r"^\s*handle\s+(\S+)", ln)
        if m:
            p = m.group(1)
            if p.startswith("/api/vip"):
                print("caddy: /api/vip handle already present - skip")
                sys.exit(10)
            if p == "/api/*":
                if api_idx is None:
                    api_idx = k
            elif p.startswith("/api"):
                d = depth
                e = k
                while d > depth_before and e + 1 < len(lines):
                    e += 1
                    d += lines[e].count("{") - lines[e].count("}")
                perpath[p] = e
                perpath_seen.append(p)
        if re.search(r"handle_path\s+/api", ln):
            unexpected.append("handle_path /api")
    k += 1
    if depth <= 0:
        break
block = ["\thandle /api/vip/* {", "\t\treverse_proxy 127.0.0.1:8079", "\t}"]
if api_idx is not None:
    unexpected += perpath_seen
    at = api_idx
    note = "ahead of /api/* handle"
elif set(perpath) == {"/api/me", "/api/claim", "/api/health"}:
    at = perpath["/api/health"] + 1
    note = "after /api/health handle (per-path /api shape)"
else:
    unexpected += perpath_seen
    at = j + 1
    note = "at top of site block (no /api routing found)"
if unexpected:
    print("caddy: unexpected /api routing %s - STOP, not guessing" % unexpected,
          file=sys.stderr)
    sys.exit(2)
lines[at:at] = block
open(path, "w").write("\n".join(lines))
print("caddy: /api/vip/* handle inserted before line %d (%s)" % (at + 1, note))
PYEOF_CADDY
rc=$?
if [ $rc -ne 0 ] && [ $rc -ne 10 ]; then
  cp "$CADDY_BAK" "$CADDYFILE"
  fail "Caddy edit failed - original Caddyfile restored. Send a screenshot."
fi
if command -v caddy >/dev/null; then
  if ! caddy validate --config "$CADDYFILE" >/dev/null; then
    cp "$CADDY_BAK" "$CADDYFILE"
    fail "caddy validate failed - original Caddyfile restored. Send a screenshot."
  fi
  echo "caddy validate OK"
fi
if ! systemctl reload caddy 2>/dev/null; then
  systemctl restart caddy || { cp "$CADDY_BAK" "$CADDYFILE"; systemctl reload caddy 2>/dev/null || systemctl restart caddy 2>/dev/null; fail "caddy reload/restart failed - original Caddyfile restored. Send a screenshot."; }
fi
echo "caddy reloaded"

step "Route verify (existing routes must still work)"
check200() {
  _url=$1; _code=""
  for _i in 1 2 3 4 5; do
    _code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 15 "$_url" || echo 000)
    [ "$_code" = "200" ] && return 0
    sleep 2
  done
  echo "verify FAILED: $_url -> HTTP $_code"
  return 1
}
bad=""
check200 "$APP_URL/app/" || bad=1
check200 "$APP_URL/api/health" || bad=1
if [ -n "$bad" ]; then
  cp "$CADDY_BAK" "$CADDYFILE"
  systemctl reload caddy 2>/dev/null || systemctl restart caddy || true
  fail "existing-route verify failed - Caddyfile restored from backup. Send a screenshot."
fi
echo "existing routes OK: /app/ 200, /api/health 200 (gs-webapp untouched)"

step "Self-test (throwaway account, deleted afterwards)"
STFAIL=""
st_ok() { if [ "$1" = "0" ]; then echo "  PASS: $2"; else echo "  FAIL: $2"; STFAIL=1; fi }
json_get() { "$PY3" -c 'import json,sys
try:
    d = json.load(sys.stdin)
    v = d.get(sys.argv[1], "")
    print("true" if v is True else ("" if v is None else v))
except Exception:
    print("")' "$1"; }
STUSER="selftest$RANDOM"
STLINK="ss://YWVzLTEyOC1nY206c2VsZnRlc3Q=@83.147.234.138:8401#GOLDENSKY-VIP-selftest"
OUT=$(/usr/local/bin/vip-admin add "$STUSER" 1 0 "$STLINK" 2>&1)
if [ $? -ne 0 ]; then
  echo "$OUT"
  fail "self-test: vip-admin add failed"
fi
STPASS=$(printf '%s\n' "$OUT" | sed -n 's/^PASSWORD //p')
[ -n "$STPASS" ] || fail "self-test: could not capture the throwaway password"

# 1. login against the local service
RESP=$(curl -s --max-time 10 -X POST http://127.0.0.1:8079/api/vip/login \
  -H 'Content-Type: application/json' \
  -d "{\"username\":\"$STUSER\",\"password\":\"$STPASS\"}")
TOKEN=$(printf '%s' "$RESP" | json_get token)
[ "${#TOKEN}" = "64" ]; st_ok $? "local login returns a 64-char token"
ME=$(curl -s --max-time 10 http://127.0.0.1:8079/api/vip/me -H "Authorization: Bearer $TOKEN")
[ "$(printf '%s' "$ME" | json_get username)" = "$STUSER" ]; st_ok $? "local /api/vip/me returns the account"
[ "$(printf '%s' "$ME" | json_get quota_gb)" = "" ]; st_ok $? "quota_gb is null for quota 0 (unlimited)"
OUT2=$(curl -s --max-time 10 -X POST http://127.0.0.1:8079/api/vip/logout -H "Authorization: Bearer $TOKEN")
[ "$(printf '%s' "$OUT2" | json_get ok)" = "true" ]; st_ok $? "local logout ok"
CODE=$(curl -s -o /dev/null -w "%{http_code}" --max-time 10 http://127.0.0.1:8079/api/vip/me -H "Authorization: Bearer $TOKEN")
[ "$CODE" = "401" ]; st_ok $? "/api/vip/me after logout is 401"

# 2. same flow through Caddy (the URL the app will use)
RESP2=$(curl -s --max-time 15 -X POST "$APP_URL/api/vip/login" \
  -H 'Content-Type: application/json' \
  -d "{\"username\":\"$STUSER\",\"password\":\"$STPASS\"}")
TOKEN2=$(printf '%s' "$RESP2" | json_get token)
[ "${#TOKEN2}" = "64" ]; st_ok $? "login through $APP_URL returns a token"
ME2=$(curl -s --max-time 15 "$APP_URL/api/vip/me" -H "Authorization: Bearer $TOKEN2")
[ "$(printf '%s' "$ME2" | json_get username)" = "$STUSER" ]; st_ok $? "/api/vip/me through Caddy returns the account"
curl -s --max-time 15 -X POST "$APP_URL/api/vip/logout" -H "Authorization: Bearer $TOKEN2" >/dev/null 2>&1

/usr/local/bin/vip-admin del "$STUSER" >/dev/null 2>&1
echo "throwaway account $STUSER deleted"
if [ -n "$STFAIL" ]; then
  echo ""
  echo "SELF-TEST: FAIL - the service is installed but a check above failed."
  echo "Send a screenshot of this log."
  exit 1
fi
echo "SELF-TEST: PASS (local 127.0.0.1:8079 + through Caddy)"

step "DONE - gs-vipgate is live"
echo "App endpoint: $APP_URL/api/vip/login"
echo ""
echo "Manage VIP accounts:"
echo "  vip-admin add <user> <days> <quota_gb|0> <link1> [link2 ...]"
echo "  vip-admin list"
echo "  vip-admin extend <user> <days>     vip-admin setpass <user>"
echo "  vip-admin disable <user>           vip-admin enable <user>"
echo "  vip-admin del <user>"
echo ""
echo "Backups from this run: $BK"
echo "VIPGATE INSTALL DONE"
