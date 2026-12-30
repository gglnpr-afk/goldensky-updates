#!/bin/bash
# fix-udpcustom-jp-v2.sh — JP UDP Custom v2: own Go server, static
# auth, NO PAM. Replaces the closed ePro binary (PAM rejects every
# password on this Alma box despite the fix kit PASS).
#
# What it does, in order:
#   1. Guards: root + JP box IP + x86_64. Nothing touched on mismatch.
#   2. Backs up unit/config/users/creds/old binaries to
#      /root/udpc-v2-backup-<ts>/ (old ePro binary itself is kept
#      untouched at /usr/local/bin/gs-udp-custom for rollback).
#   3. Builds gs-udpc-server from the embedded Go source (sha256
#      verified after extraction). Uses system Go >= 1.26 if present,
#      else downloads the pinned go1.26.0 tarball from go.dev
#      (sha256 verified) into /root/gs-go-1.26.0. Fetches
#      apernet/quic-go (same version as the GOLDENSKY client).
#      Build happens BEFORE the running service is touched.
#   4. Generates a NEW random password for gsudp, writes
#      /etc/gs-udpcustom/users.txt (600, other users preserved),
#      updates /root/zi-udpcustom.txt (ZI_PASS preserved).
#   5. New gs-udpcustom unit: /usr/local/bin/gs-udpc-server,
#      empty capability set, minimal sandbox (no PAM/shadow access
#      needed any more). Restart, listener + DNAT check.
#   6. Real on-box selftest: wrong password must reject, double-len
#      and single-len hellos must get Welcome, TCP + UDP relay echo
#      must round-trip. Neighbours gs-zivpn/gs-vipgate checked.
#   7. ANY failure after step 4 auto-rolls back to the old ePro
#      unit/binary/password and restarts it.
#
# Server accepts BOTH hello shapes (double-len UserLen+AuthLen and
# single-len "user:pass" / "user pass"), XPlus obfs, ALPN h3,
# UDP 36712 (existing DNAT 36000-36999 unchanged).
#
# Run DETACHED (SSH may drop): see instructions given with the kit.
set -u
BOX_IP="132.243.30.104"
UDP_PORT=36712
UDP_USER="gsudp"
OUT=/root/zi-udpcustom.txt
UNIT=/etc/systemd/system/gs-udpcustom.service
CONF_DIR=/etc/gs-udpcustom
CONF=$CONF_DIR/config.json
USERS=$CONF_DIR/users.txt
OLD_BIN=/usr/local/bin/gs-udp-custom
NEW_BIN=/usr/local/bin/gs-udpc-server
TS="$(date +%Y%m%d%H%M%S)"
BK="/root/udpc-v2-backup-$TS"
BUILD="/root/gs-udpc-build-$TS"
GO_TARBALL_URL="https://go.dev/dl/go1.26.0.linux-amd64.tar.gz"
GO_TARBALL_SHA="aac1b08a0fb0c4e0a7c1555beb7b59180b05dfc5a3d62e40e9de90cd42f88235"
GO_HOME=/root/gs-go-1.26.0
MAIN_SHA="5a2551cbfe56617a19be3de6310e6b696f2bbc17e0716000aaef3d5e2b9a7039"
GOMOD_SHA="5377434113812454406d1ed9374080783db26b2ae688699904dfbdf520ccea2a"
GOSUM_SHA="072d85b6c36c0098b8f1d5816f7e753777f54b09d12ad531b6380e6b1166fa8b"
IFACE="$(ip -4 route ls default 2>/dev/null | grep -Po '(?<=dev )(\S+)' | head -1)"

fail() { # failure before the service is touched: nothing to undo
  echo "UDPC-V2 FAIL: $1"
  echo "service untouched (still running the previous binary)"
  exit 1
}

# ---- guards ----
[ "$(id -u)" = 0 ] || { echo "UDPC-V2 FAIL: run as root"; exit 1; }
hostname -I | grep -qw "$BOX_IP" || { echo "UDPC-V2 FAIL: not JP box $BOX_IP ($(hostname -I))"; exit 1; }
[ "$(uname -m)" = x86_64 ] || { echo "UDPC-V2 FAIL: need x86_64, got $(uname -m)"; exit 1; }
for c in curl tar sha256sum systemctl ss grep sed tr head timeout install awk df wc date journalctl ip sort; do
  command -v "$c" >/dev/null || fail "missing $c"
done
[ -x "$OLD_BIN" ] || fail "$OLD_BIN missing (unexpected box state)"
# disk: Go toolchain + module cache need roughly 1.5 GB on /root
AVAIL_KB="$(df -Pk /root | awk 'NR==2 {print $4}')"
[ -n "$AVAIL_KB" ] && [ "$AVAIL_KB" -gt 1572864 ] || fail "less than 1.5GB free on /root (${AVAIL_KB}KB)"
echo "== box OK: $BOX_IP iface=${IFACE:-?} free=$((AVAIL_KB/1024))MB =="

# neighbours we must not break (record before, compare after)
ZI_BEFORE="$(systemctl is-active gs-zivpn 2>/dev/null || true)"
VIP_BEFORE="$(systemctl is-active gs-vipgate 2>/dev/null || true)"
echo "neighbours before: gs-zivpn=$ZI_BEFORE gs-vipgate=$VIP_BEFORE"
echo "gs-udpcustom before: $(systemctl is-active gs-udpcustom 2>/dev/null || true)"

udp_listening() { # port
  local hex
  if ss -uln 2>/dev/null | grep -qE "[:.]$1([[:space:]]|\$)"; then return 0; fi
  hex="$(printf '%04X' "$1")"
  grep -qiE "^[[:space:]]*[0-9]+: [0-9A-F]+:$hex " /proc/net/udp /proc/net/udp6 2>/dev/null
}
wait_udp() { # port seconds
  local i=0
  while [ "$i" -lt "$2" ]; do
    udp_listening "$1" && return 0
    sleep 1; i=$((i+1))
  done
  udp_listening "$1"
}

# ---- backup (unit/config/users/creds/binaries) ----
mkdir -p "$BK" && chmod 700 "$BK" || fail "cannot create backup dir $BK"
cp -a "$UNIT" "$BK/unit" 2>/dev/null || true
cp -a "$CONF" "$BK/config.json" 2>/dev/null || true
cp -a "$USERS" "$BK/users.txt" 2>/dev/null || true
cp -a "$OUT" "$BK/zi-udpcustom.txt" 2>/dev/null || true
cp -a "$OLD_BIN" "$BK/gs-udp-custom" 2>/dev/null || true
cp -a "$NEW_BIN" "$BK/gs-udpc-server" 2>/dev/null || true
chmod 600 "$BK/users.txt" "$BK/zi-udpcustom.txt" 2>/dev/null || true
echo "backup: $BK"

rollback() {
  echo "UDPC-V2 FAIL: $1 — rolling back to previous ePro server"
  if [ -f "$BK/unit" ]; then cp -a "$BK/unit" "$UNIT"; fi
  if [ -f "$BK/config.json" ]; then cp -a "$BK/config.json" "$CONF"; fi
  if [ -f "$BK/users.txt" ]; then cp -a "$BK/users.txt" "$USERS"; else rm -f "$USERS"; fi
  if [ -f "$BK/zi-udpcustom.txt" ]; then cp -a "$BK/zi-udpcustom.txt" "$OUT"; fi
  if [ -f "$BK/gs-udpc-server" ]; then cp -a "$BK/gs-udpc-server" "$NEW_BIN"; else rm -f "$NEW_BIN"; fi
  systemctl daemon-reload 2>/dev/null
  systemctl restart gs-udpcustom 2>/dev/null
  sleep 2
  echo "rollback state: gs-udpcustom=$(systemctl is-active gs-udpcustom 2>/dev/null) listener36712=$(udp_listening $UDP_PORT && echo yes || echo no)"
  echo "backup kept at $BK; build dir kept at $BUILD"
  exit 1
}

# ---- embedded Go source (sha256-verified) ----
mkdir -p "$BUILD" && chmod 700 "$BUILD" || fail "cannot create build dir $BUILD"
cat > "$BUILD/main.go" <<'GS_UDPC_MAIN_EOF'
// gs-udpc-server — GOLDENSKY UDP Custom server (static auth, no PAM).
//
// Replaces the closed ePro udp-custom binary on JP (UDP 36712,
// DNAT 36000-36999). Same wire protocol as the GOLDENSKY client
// (udpc-core): QUIC v1, TLS 1.3, ALPN "h3", self-signed cert
// regenerated per start, XPlus obfs on every packet with the
// fixed ePro key, Hysteria v1 control hello / TCP streams /
// UDP datagram sessions.
//
// Auth is a static user:pass file (/etc/gs-udpcustom/users.txt,
// one "user:pass" per line) instead of PAM, which rejected
// every password on the JP Alma box. The control hello parser
// accepts BOTH shapes seen in the field:
//   - double-len: 0x03 SendBPS RecvBPS UserLen u16 AuthLen u16
//     User Auth                     (GOLDENSKY build 509+ shape)
//   - single-len: 0x03 SendBPS RecvBPS AuthLen u16 "user:pass"
//     or "user pass"                (stock Hysteria v1 shape)
// so GOLDENSKY and stock UDP Custom apps both connect with the
// same account.
//
// Modes:
//   gs-udpc-server [-listen :36712] [-users /etc/gs-udpcustom/users.txt]
//   gs-udpc-server -selftest [-addr 127.0.0.1:36712] [-users ...]
// Selftest dials the running server with the first config
// credential: wrong password must reject, correct double-len
// and single-len hellos must get "Welcome", and TCP + UDP
// relay echo through local echo listeners must round-trip.
// Prints UDPC-SELFTEST PASS/FAIL, exit 0/1.
package main

import (
	"bufio"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/binary"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"math/big"
	mrand "math/rand"
	"net"
	"os"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/apernet/quic-go"
)

const (
	protocolVersion = 0x03
	// XPlus obfs key hardcoded in the ePro udp-custom server;
	// every UDP Custom client uses it, so we must too.
	obfsKey = "2023@ePro.Dev.Team"
	// Advertised rates (bytes/s): 100 Mbps each way, matching
	// the client. Non-zero or clients treat it as no rate.
	rateBPS = 12_500_000

	maxAuthLen   = 1024 // cap for user/pass/auth fields
	maxSessions  = 64   // UDP sessions per QUIC connection
	helloTimeout = 15 * time.Second
)

// ----------------------------------------------------------------
// XPlus obfuscation: wire = salt[16] || (packet XOR keystream),
// keystream = SHA256(key || salt) repeated every 32 bytes.
// ----------------------------------------------------------------

const xpSaltLen = 16

func xplusXOR(key, salt, in, out []byte) {
	h := sha256.New()
	h.Write(key)
	h.Write(salt)
	ks := h.Sum(nil)
	for i, c := range in {
		out[i] = c ^ ks[i%sha256.Size]
	}
}

func xplusObfuscate(key, in []byte) []byte {
	out := make([]byte, xpSaltLen+len(in))
	_, _ = rand.Read(out[:xpSaltLen])
	xplusXOR(key, out[:xpSaltLen], in, out[xpSaltLen:])
	return out
}

// xplusDeobfuscate returns nil for packets of <=16 bytes.
func xplusDeobfuscate(key, in []byte) []byte {
	if len(in) <= xpSaltLen {
		return nil
	}
	out := make([]byte, len(in)-xpSaltLen)
	xplusXOR(key, in[:xpSaltLen], in[xpSaltLen:], out)
	return out
}

type xplusPacketConn struct {
	conn net.PacketConn
	key  []byte
}

type udpLikePacketConn interface {
	net.PacketConn
	SyscallConn() (syscall.RawConn, error)
	SetReadBuffer(int) error
	SetWriteBuffer(int) error
}

type xplusPacketConnUDP struct {
	*xplusPacketConn
	udpConn udpLikePacketConn
}

func wrapXPlus(conn net.PacketConn, key []byte) net.PacketConn {
	xc := &xplusPacketConn{conn: conn, key: key}
	if udpConn, ok := conn.(udpLikePacketConn); ok {
		return &xplusPacketConnUDP{xplusPacketConn: xc, udpConn: udpConn}
	}
	return xc
}

func (c *xplusPacketConn) ReadFrom(p []byte) (int, net.Addr, error) {
	// Per-call buffer: quic-go may read concurrently, and the
	// obfuscated packet is 16 bytes longer than the plain one.
	buf := make([]byte, len(p)+xpSaltLen)
	for {
		n, addr, err := c.conn.ReadFrom(buf)
		if n <= 0 {
			return n, addr, err
		}
		plain := xplusDeobfuscate(c.key, buf[:n])
		if plain != nil {
			return copy(p, plain), addr, err
		}
		if err != nil {
			return 0, addr, err
		}
		// <=16B junk packet: skip, like the ePro server.
	}
}

func (c *xplusPacketConn) WriteTo(p []byte, addr net.Addr) (int, error) {
	if _, err := c.conn.WriteTo(xplusObfuscate(c.key, p), addr); err != nil {
		return 0, err
	}
	return len(p), nil
}

func (c *xplusPacketConn) Close() error         { return c.conn.Close() }
func (c *xplusPacketConn) LocalAddr() net.Addr  { return c.conn.LocalAddr() }
func (c *xplusPacketConn) SetDeadline(t time.Time) error {
	return c.conn.SetDeadline(t)
}
func (c *xplusPacketConn) SetReadDeadline(t time.Time) error {
	return c.conn.SetReadDeadline(t)
}
func (c *xplusPacketConn) SetWriteDeadline(t time.Time) error {
	return c.conn.SetWriteDeadline(t)
}
func (c *xplusPacketConnUDP) SetReadBuffer(bytes int) error {
	return c.udpConn.SetReadBuffer(bytes)
}
func (c *xplusPacketConnUDP) SetWriteBuffer(bytes int) error {
	return c.udpConn.SetWriteBuffer(bytes)
}
func (c *xplusPacketConnUDP) SyscallConn() (syscall.RawConn, error) {
	return c.udpConn.SyscallConn()
}

// ----------------------------------------------------------------
// Control stream: clientHello / serverHello.
// ----------------------------------------------------------------

// parseClientHello reads one clientHello in either shape.
// Disambiguation: after 0x03+SendBPS+RecvBPS we read L1 u16
// then the next 2 bytes X. Double-len has X=AuthLen (small,
// <=maxAuthLen). Single-len has X = first two bytes of the
// auth data, i.e. two printable username characters, which is
// always >= 0x2121 > maxAuthLen. So X<=maxAuthLen means
// double-len, anything larger means single-len.
func parseClientHello(r io.Reader) (user, pass, shape string, sendBPS, recvBPS uint64, err error) {
	head := make([]byte, 1+8+8)
	if _, err = io.ReadFull(r, head); err != nil {
		return "", "", "", 0, 0, err
	}
	if head[0] != protocolVersion {
		return "", "", "", 0, 0, fmt.Errorf("bad protocol version 0x%02x", head[0])
	}
	sendBPS = binary.BigEndian.Uint64(head[1:9])
	recvBPS = binary.BigEndian.Uint64(head[9:17])
	if sendBPS == 0 || recvBPS == 0 {
		return "", "", "", 0, 0, errors.New("zero BPS in hello")
	}
	var two [2]byte
	if _, err = io.ReadFull(r, two[:]); err != nil {
		return "", "", "", 0, 0, err
	}
	l1 := int(binary.BigEndian.Uint16(two[:]))
	if l1 == 0 || l1 > maxAuthLen {
		return "", "", "", 0, 0, fmt.Errorf("bad hello length %d", l1)
	}
	if _, err = io.ReadFull(r, two[:]); err != nil {
		return "", "", "", 0, 0, err
	}
	x := int(binary.BigEndian.Uint16(two[:]))
	if x <= maxAuthLen {
		// Double-len: l1=UserLen, x=AuthLen.
		if x == 0 {
			return "", "", "", 0, 0, errors.New("empty auth in hello")
		}
		payload := make([]byte, l1+x)
		if _, err = io.ReadFull(r, payload); err != nil {
			return "", "", "", 0, 0, err
		}
		return string(payload[:l1]), string(payload[l1:]),
			"double-len", sendBPS, recvBPS, nil
	}
	// Single-len: l1=AuthLen, two bytes already read are the
	// first two auth-data bytes.
	if l1 < 3 {
		return "", "", "", 0, 0, fmt.Errorf("auth data too short %d", l1)
	}
	data := make([]byte, l1)
	copy(data, two[:])
	if _, err = io.ReadFull(r, data[2:]); err != nil {
		return "", "", "", 0, 0, err
	}
	s := string(data)
	// Split at the first ':' or ' ', whichever comes first.
	idx := strings.IndexAny(s, ": ")
	if idx <= 0 || idx == len(s)-1 {
		return "", "", "", 0, 0, errors.New("auth data has no user/pass separator")
	}
	return s[:idx], s[idx+1:], "single-len", sendBPS, recvBPS, nil
}

// encodeClientHello is the selftest client side. Variant 0 is
// single-len "user:pass", 1 is single-len "user pass", 2 is
// double-len — same numbering as the GOLDENSKY client.
func encodeClientHello(user, auth string, variant int) []byte {
	buf := []byte{protocolVersion}
	var tmp [8]byte
	binary.BigEndian.PutUint64(tmp[:], rateBPS)
	buf = append(buf, tmp[:]...)
	binary.BigEndian.PutUint64(tmp[:], rateBPS)
	buf = append(buf, tmp[:]...)
	switch variant {
	case 1:
		data := user + " " + auth
		binary.BigEndian.PutUint16(tmp[:2], uint16(len(data)))
		buf = append(buf, tmp[:2]...)
		buf = append(buf, data...)
	case 2:
		binary.BigEndian.PutUint16(tmp[:2], uint16(len(user)))
		buf = append(buf, tmp[:2]...)
		binary.BigEndian.PutUint16(tmp[:2], uint16(len(auth)))
		buf = append(buf, tmp[:2]...)
		buf = append(buf, user...)
		buf = append(buf, auth...)
	default:
		data := user + ":" + auth
		binary.BigEndian.PutUint16(tmp[:2], uint16(len(data)))
		buf = append(buf, tmp[:2]...)
		buf = append(buf, data...)
	}
	return buf
}

// serverHello: OK 1B || SendBPS u64 || RecvBPS u64 ||
// MessageLen u16 || Message (big-endian, no version byte).
func encodeServerHello(ok bool, msg string) []byte {
	buf := []byte{0}
	if ok {
		buf[0] = 1
	}
	var tmp [8]byte
	binary.BigEndian.PutUint64(tmp[:], rateBPS)
	buf = append(buf, tmp[:]...)
	binary.BigEndian.PutUint64(tmp[:], rateBPS)
	buf = append(buf, tmp[:]...)
	binary.BigEndian.PutUint16(tmp[:2], uint16(len(msg)))
	buf = append(buf, tmp[:2]...)
	return append(buf, msg...)
}

type serverHello struct {
	OK      bool
	SendBPS uint64
	RecvBPS uint64
	Message string
}

func readServerHello(r io.Reader) (*serverHello, error) {
	head := make([]byte, 1+8+8+2)
	if _, err := io.ReadFull(r, head); err != nil {
		return nil, err
	}
	if head[0] > 1 {
		return nil, fmt.Errorf("serverHello framing: OK byte %d", head[0])
	}
	sh := &serverHello{
		OK:      head[0] != 0,
		SendBPS: binary.BigEndian.Uint64(head[1:9]),
		RecvBPS: binary.BigEndian.Uint64(head[9:17]),
	}
	msgLen := int(binary.BigEndian.Uint16(head[17:19]))
	if msgLen > 1024 {
		return nil, fmt.Errorf("serverHello framing: msgLen %d", msgLen)
	}
	if msgLen > 0 {
		msg := make([]byte, msgLen)
		if _, err := io.ReadFull(r, msg); err != nil {
			return nil, err
		}
		sh.Message = string(msg)
	}
	return sh, nil
}

// ----------------------------------------------------------------
// Data streams: clientRequest / serverResponse (stock v1).
// ----------------------------------------------------------------

type clientRequest struct {
	UDP  bool
	Host string
	Port uint16
}

// clientRequest: UDP bool 1B || HostLen u16 || Host || Port u16.
func readClientRequest(r io.Reader) (*clientRequest, error) {
	head := make([]byte, 3)
	if _, err := io.ReadFull(r, head); err != nil {
		return nil, err
	}
	hostLen := int(binary.BigEndian.Uint16(head[1:3]))
	if hostLen > 1024 {
		return nil, fmt.Errorf("host too long %d", hostLen)
	}
	rest := make([]byte, hostLen+2)
	if _, err := io.ReadFull(r, rest); err != nil {
		return nil, err
	}
	return &clientRequest{
		UDP:  head[0] != 0,
		Host: string(rest[:hostLen]),
		Port: binary.BigEndian.Uint16(rest[hostLen:]),
	}, nil
}

func encodeClientRequest(udp bool, host string, port uint16) []byte {
	buf := []byte{0}
	if udp {
		buf[0] = 1
	}
	var tmp [2]byte
	binary.BigEndian.PutUint16(tmp[:], uint16(len(host)))
	buf = append(buf, tmp[:]...)
	buf = append(buf, host...)
	binary.BigEndian.PutUint16(tmp[:], port)
	return append(buf, tmp[:]...)
}

// serverResponse: OK 1B || UDPSessionID u32 || MessageLen u16 || Message.
func encodeServerResponse(ok bool, sessionID uint32, msg string) []byte {
	if len(msg) > 512 {
		msg = msg[:512]
	}
	buf := []byte{0}
	if ok {
		buf[0] = 1
	}
	var tmp [4]byte
	binary.BigEndian.PutUint32(tmp[:], sessionID)
	buf = append(buf, tmp[:]...)
	binary.BigEndian.PutUint16(tmp[:2], uint16(len(msg)))
	buf = append(buf, tmp[:2]...)
	return append(buf, msg...)
}

type serverResponse struct {
	OK           bool
	UDPSessionID uint32
	Message      string
}

func readServerResponse(r io.Reader) (*serverResponse, error) {
	head := make([]byte, 1+4+2)
	if _, err := io.ReadFull(r, head); err != nil {
		return nil, err
	}
	sr := &serverResponse{
		OK:           head[0] != 0,
		UDPSessionID: binary.BigEndian.Uint32(head[1:5]),
	}
	msgLen := int(binary.BigEndian.Uint16(head[5:7]))
	if msgLen > 1024 {
		return nil, fmt.Errorf("serverResponse msgLen %d", msgLen)
	}
	if msgLen > 0 {
		msg := make([]byte, msgLen)
		if _, err := io.ReadFull(r, msg); err != nil {
			return nil, err
		}
		sr.Message = string(msg)
	}
	return sr, nil
}

// ----------------------------------------------------------------
// UDP datagrams: udpMessage + fragmentation (stock v1).
// ----------------------------------------------------------------

type udpMessage struct {
	SessionID uint32
	Host      string
	Port      uint16
	MsgID     uint16 // non-zero when fragmented
	FragID    uint8
	FragCount uint8 // 1 when not fragmented
	Data      []byte
}

func (m *udpMessage) headerSize() int {
	return 4 + 2 + len(m.Host) + 2 + 2 + 1 + 1 + 2
}
func (m *udpMessage) size() int { return m.headerSize() + len(m.Data) }

// encode: SessionID u32 || HostLen u16 || Host || Port u16 ||
// MsgID u16 || FragID u8 || FragCount u8 || DataLen u16 || Data.
func (m *udpMessage) encode() []byte {
	buf := make([]byte, 0, m.size())
	var tmp [4]byte
	binary.BigEndian.PutUint32(tmp[:], m.SessionID)
	buf = append(buf, tmp[:]...)
	binary.BigEndian.PutUint16(tmp[:2], uint16(len(m.Host)))
	buf = append(buf, tmp[:2]...)
	buf = append(buf, m.Host...)
	binary.BigEndian.PutUint16(tmp[:2], m.Port)
	buf = append(buf, tmp[:2]...)
	binary.BigEndian.PutUint16(tmp[:2], m.MsgID)
	buf = append(buf, tmp[:2]...)
	buf = append(buf, m.FragID, m.FragCount)
	binary.BigEndian.PutUint16(tmp[:2], uint16(len(m.Data)))
	buf = append(buf, tmp[:2]...)
	return append(buf, m.Data...)
}

func decodeUDPMessage(b []byte) (*udpMessage, error) {
	if len(b) < 4+2 {
		return nil, errors.New("udpMessage too short")
	}
	m := &udpMessage{SessionID: binary.BigEndian.Uint32(b[:4])}
	hostLen := int(binary.BigEndian.Uint16(b[4:6]))
	rest := b[6:]
	if len(rest) < hostLen+8 {
		return nil, errors.New("udpMessage truncated")
	}
	m.Host = string(rest[:hostLen])
	rest = rest[hostLen:]
	m.Port = binary.BigEndian.Uint16(rest[:2])
	m.MsgID = binary.BigEndian.Uint16(rest[2:4])
	m.FragID = rest[4]
	m.FragCount = rest[5]
	dataLen := int(binary.BigEndian.Uint16(rest[6:8]))
	rest = rest[8:]
	if len(rest) < dataLen {
		return nil, errors.New("udpMessage data truncated")
	}
	m.Data = append([]byte(nil), rest[:dataLen]...)
	return m, nil
}

func fragUDPMessage(m *udpMessage, maxSize int) []*udpMessage {
	if m.size() <= maxSize {
		return []*udpMessage{m}
	}
	maxPayload := maxSize - m.headerSize()
	if maxPayload <= 0 {
		return nil
	}
	fragCount := (len(m.Data) + maxPayload - 1) / maxPayload
	if fragCount > 255 {
		return nil
	}
	var frags []*udpMessage
	for off, id := 0, 0; off < len(m.Data); id++ {
		end := off + maxPayload
		if end > len(m.Data) {
			end = len(m.Data)
		}
		f := *m
		f.FragID = uint8(id)
		f.FragCount = uint8(fragCount)
		f.Data = m.Data[off:end]
		frags = append(frags, &f)
		off = end
	}
	return frags
}

type defragger struct {
	pending map[uint64]*fragSet
}

type fragSet struct {
	frags []*udpMessage
	count int
}

func newDefragger() *defragger {
	return &defragger{pending: make(map[uint64]*fragSet)}
}

func (d *defragger) feed(m *udpMessage) *udpMessage {
	if m.FragCount <= 1 {
		return m
	}
	if m.FragID >= m.FragCount {
		return nil
	}
	key := uint64(m.SessionID)<<16 | uint64(m.MsgID)
	set, ok := d.pending[key]
	if !ok || len(set.frags) != int(m.FragCount) {
		if len(d.pending) > 64 {
			d.pending = make(map[uint64]*fragSet)
		}
		set = &fragSet{frags: make([]*udpMessage, m.FragCount)}
		d.pending[key] = set
	}
	if set.frags[m.FragID] == nil {
		set.frags[m.FragID] = m
		set.count++
	}
	if set.count != len(set.frags) {
		return nil
	}
	delete(d.pending, key)
	out := *m
	out.FragID = 0
	out.FragCount = 1
	out.Data = nil
	for _, f := range set.frags {
		out.Data = append(out.Data, f.Data...)
	}
	return &out
}

// ----------------------------------------------------------------
// Static users file: "user:pass" per line, # comments, blanks.
// ----------------------------------------------------------------

func loadUsers(path string) (map[string]string, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	users := make(map[string]string)
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		idx := strings.Index(line, ":")
		if idx <= 0 || idx == len(line)-1 {
			continue
		}
		users[line[:idx]] = line[idx+1:]
	}
	if err := sc.Err(); err != nil {
		return nil, err
	}
	if len(users) == 0 {
		return nil, fmt.Errorf("no users in %s", path)
	}
	return users, nil
}

func checkAuth(users map[string]string, user, pass string) bool {
	want, ok := users[user]
	if !ok {
		// Compare against a dummy so unknown users take the
		// same path as wrong passwords.
		want = "dummy-password-for-timing"
	}
	match := subtle.ConstantTimeCompare([]byte(pass), []byte(want)) == 1
	return ok && match
}

// ----------------------------------------------------------------
// Server.
// ----------------------------------------------------------------

type server struct {
	usersPath string
	mu        sync.Mutex
	users     map[string]string
	nextSess  atomic.Uint32
}

func (s *server) auth(user, pass string) bool {
	// Re-read the file per attempt so accounts can be added
	// without a restart; fall back to the cached copy if the
	// file is briefly unreadable.
	if fresh, err := loadUsers(s.usersPath); err == nil {
		s.mu.Lock()
		s.users = fresh
		s.mu.Unlock()
	}
	s.mu.Lock()
	users := s.users
	s.mu.Unlock()
	return checkAuth(users, user, pass)
}

// Cloud metadata endpoints are never a legitimate relay target
// for this account; block them even though loopback stays open
// (the selftest echoes through 127.0.0.1, and only authenticated
// users can relay at all).
func blockedHost(host string) bool {
	switch strings.ToLower(strings.TrimSpace(host)) {
	case "169.254.169.254", "fd00:ec2::254", "metadata.google.internal":
		return true
	}
	return false
}

type clientConn struct {
	conn     *quic.Conn
	user     string
	mu       sync.Mutex
	sessions map[uint32]*udpSession
	sendMu   sync.Mutex // serializes SendDatagram
	defrag   *defragger
	nextMsg  atomic.Uint32
}

type udpSession struct {
	id    uint32
	sock  net.PacketConn
	owner *clientConn
	mu    sync.Mutex
	cache map[string]*net.UDPAddr
}

func (c *clientConn) sendDatagram(m *udpMessage) error {
	c.sendMu.Lock()
	defer c.sendMu.Unlock()
	err := c.conn.SendDatagram(m.encode())
	if err == nil {
		return nil
	}
	var tooLarge *quic.DatagramTooLargeError
	if !errors.As(err, &tooLarge) {
		return err
	}
	m.MsgID = uint16(c.nextMsg.Add(1)%0xFFFF) + 1
	frags := fragUDPMessage(m, int(tooLarge.MaxDatagramPayloadSize))
	if frags == nil {
		return err
	}
	for _, f := range frags {
		if err := c.conn.SendDatagram(f.encode()); err != nil {
			return err
		}
	}
	return nil
}

func (s *server) handleConn(conn *quic.Conn) {
	remote := conn.RemoteAddr().String()
	ctx, cancel := context.WithTimeout(context.Background(), helloTimeout)
	ctrl, err := conn.AcceptStream(ctx)
	cancel()
	if err != nil {
		log.Printf("conn %s: no control stream: %v", remote, err)
		_ = conn.CloseWithError(1, "protocol error")
		return
	}
	_ = ctrl.SetDeadline(time.Now().Add(helloTimeout))
	user, pass, shape, _, _, err := parseClientHello(ctrl)
	if err != nil {
		log.Printf("conn %s: bad hello: %v", remote, err)
		_ = conn.CloseWithError(1, "protocol error")
		return
	}
	if !s.auth(user, pass) {
		log.Printf("auth FAIL user=%q shape=%s remote=%s", user, shape, remote)
		_, _ = ctrl.Write(encodeServerHello(false, "Wrong password"))
		_ = ctrl.Close() // FIN so the client reads the hello first
		// Give the client a moment to read + close itself
		// before we close with the auth error code.
		select {
		case <-conn.Context().Done():
		case <-time.After(3 * time.Second):
		}
		_ = conn.CloseWithError(2, "auth error")
		return
	}
	if _, err := ctrl.Write(encodeServerHello(true, "Welcome")); err != nil {
		_ = conn.CloseWithError(1, "protocol error")
		return
	}
	_ = ctrl.SetDeadline(time.Time{})
	log.Printf("auth OK user=%q shape=%s remote=%s", user, shape, remote)
	// Hold the control stream open; drain anything sent on it.
	go func() { _, _ = io.Copy(io.Discard, ctrl) }()

	cc := &clientConn{
		conn:     conn,
		user:     user,
		sessions: make(map[uint32]*udpSession),
		defrag:   newDefragger(),
	}
	go cc.datagramLoop()
	for {
		stream, err := conn.AcceptStream(context.Background())
		if err != nil {
			cc.closeAllSessions()
			return
		}
		go s.handleStream(cc, stream)
	}
}

func (c *clientConn) closeAllSessions() {
	c.mu.Lock()
	sessions := c.sessions
	c.sessions = make(map[uint32]*udpSession)
	c.mu.Unlock()
	for _, sess := range sessions {
		_ = sess.sock.Close()
	}
}

func (s *server) handleStream(cc *clientConn, stream *quic.Stream) {
	_ = stream.SetDeadline(time.Now().Add(helloTimeout))
	req, err := readClientRequest(stream)
	if err != nil {
		stream.CancelRead(0)
		_ = stream.Close()
		return
	}
	_ = stream.SetDeadline(time.Time{})
	if req.UDP {
		s.handleUDPSession(cc, stream)
		return
	}
	s.handleTCP(cc, stream, req)
}

func (s *server) handleTCP(cc *clientConn, stream *quic.Stream, req *clientRequest) {
	fail := func(msg string) {
		_, _ = stream.Write(encodeServerResponse(false, 0, msg))
		stream.CancelRead(0)
		_ = stream.Close()
	}
	if req.Host == "" || req.Port == 0 {
		fail("bad target")
		return
	}
	if blockedHost(req.Host) {
		fail("blocked target")
		return
	}
	dialer := net.Dialer{Timeout: 10 * time.Second, KeepAlive: 30 * time.Second}
	target, err := dialer.Dial("tcp", net.JoinHostPort(req.Host, strconv.Itoa(int(req.Port))))
	if err != nil {
		fail("dial failed: " + err.Error())
		return
	}
	if _, err := stream.Write(encodeServerResponse(true, 0, "")); err != nil {
		_ = target.Close()
		stream.CancelRead(0)
		_ = stream.Close()
		return
	}
	var wg sync.WaitGroup
	wg.Add(2)
	go func() { // client -> target
		defer wg.Done()
		_, _ = io.Copy(target, stream)
		if tc, ok := target.(*net.TCPConn); ok {
			_ = tc.CloseWrite()
		} else {
			_ = target.Close()
		}
	}()
	go func() { // target -> client
		defer wg.Done()
		_, _ = io.Copy(stream, target)
		_ = stream.Close() // FIN to client
	}()
	wg.Wait()
	stream.CancelRead(0)
	_ = target.Close()
}

func (s *server) handleUDPSession(cc *clientConn, stream *quic.Stream) {
	cc.mu.Lock()
	full := len(cc.sessions) >= maxSessions
	cc.mu.Unlock()
	if full {
		_, _ = stream.Write(encodeServerResponse(false, 0, "too many udp sessions"))
		stream.CancelRead(0)
		_ = stream.Close()
		return
	}
	sock, err := net.ListenPacket("udp", ":0")
	if err != nil {
		_, _ = stream.Write(encodeServerResponse(false, 0, "udp socket failed"))
		stream.CancelRead(0)
		_ = stream.Close()
		return
	}
	sess := &udpSession{
		id:    s.nextSess.Add(1),
		sock:  sock,
		owner: cc,
		cache: make(map[string]*net.UDPAddr),
	}
	cc.mu.Lock()
	cc.sessions[sess.id] = sess
	cc.mu.Unlock()
	if _, err := stream.Write(encodeServerResponse(true, sess.id, "")); err != nil {
		cc.mu.Lock()
		delete(cc.sessions, sess.id)
		cc.mu.Unlock()
		_ = sock.Close()
		stream.CancelRead(0)
		_ = stream.Close()
		return
	}
	go sess.readLoop()
	// Hold the session stream: client closing it (or the QUIC
	// conn dying) ends the session, stock v1 behaviour.
	_, _ = io.Copy(io.Discard, stream)
	cc.mu.Lock()
	delete(cc.sessions, sess.id)
	cc.mu.Unlock()
	_ = sock.Close()
	stream.CancelRead(0)
	_ = stream.Close()
}

// readLoop relays internet -> client datagrams for one session.
func (sess *udpSession) readLoop() {
	buf := make([]byte, 65535)
	for {
		n, addr, err := sess.sock.ReadFrom(buf)
		if err != nil {
			return
		}
		udpAddr, ok := addr.(*net.UDPAddr)
		if !ok {
			continue
		}
		msg := &udpMessage{
			SessionID: sess.id,
			Host:      udpAddr.IP.String(),
			Port:      uint16(udpAddr.Port),
			FragCount: 1,
			Data:      append([]byte(nil), buf[:n]...),
		}
		_ = sess.owner.sendDatagram(msg)
	}
}

// resolve turns a datagram target into a UDPAddr, cached per
// session so DNS is not hit per packet.
func (sess *udpSession) resolve(host string, port uint16) (*net.UDPAddr, error) {
	key := net.JoinHostPort(host, strconv.Itoa(int(port)))
	sess.mu.Lock()
	if addr, ok := sess.cache[key]; ok {
		sess.mu.Unlock()
		return addr, nil
	}
	sess.mu.Unlock()
	var ip net.IP
	if parsed := net.ParseIP(host); parsed != nil {
		ip = parsed
	} else {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		ips, err := net.DefaultResolver.LookupIP(ctx, "ip", host)
		cancel()
		if err != nil || len(ips) == 0 {
			return nil, fmt.Errorf("resolve %s: %v", host, err)
		}
		ip = ips[0]
		for _, cand := range ips {
			if cand.To4() != nil {
				ip = cand
				break
			}
		}
	}
	addr := &net.UDPAddr{IP: ip, Port: int(port)}
	sess.mu.Lock()
	if len(sess.cache) > 256 {
		sess.cache = make(map[string]*net.UDPAddr)
	}
	sess.cache[key] = addr
	sess.mu.Unlock()
	return addr, nil
}

// datagramLoop relays client -> internet datagrams.
func (c *clientConn) datagramLoop() {
	for {
		data, err := c.conn.ReceiveDatagram(context.Background())
		if err != nil {
			return
		}
		msg, err := decodeUDPMessage(data)
		if err != nil {
			continue
		}
		full := c.defrag.feed(msg)
		if full == nil {
			continue
		}
		c.mu.Lock()
		sess, ok := c.sessions[full.SessionID]
		c.mu.Unlock()
		if !ok || full.Port == 0 || blockedHost(full.Host) {
			continue
		}
		addr, err := sess.resolve(full.Host, full.Port)
		if err != nil {
			continue
		}
		_, _ = sess.sock.WriteTo(full.Data, addr)
	}
}

func selfSignedCert() (tls.Certificate, error) {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return tls.Certificate{}, err
	}
	serial, err := rand.Int(rand.Reader, new(big.Int).Lsh(big.NewInt(1), 128))
	if err != nil {
		return tls.Certificate{}, err
	}
	tmpl := &x509.Certificate{
		SerialNumber: serial,
		Subject:      pkix.Name{CommonName: "localhost"},
		NotBefore:    time.Now().Add(-time.Hour),
		NotAfter:     time.Now().Add(10 * 365 * 24 * time.Hour),
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		return tls.Certificate{}, err
	}
	return tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key}, nil
}

func runServer(listen, usersPath string) error {
	users, err := loadUsers(usersPath)
	if err != nil {
		return fmt.Errorf("users: %w", err)
	}
	cert, err := selfSignedCert()
	if err != nil {
		return fmt.Errorf("cert: %w", err)
	}
	raw, err := net.ListenPacket("udp", listen)
	if err != nil {
		return fmt.Errorf("listen %s: %w", listen, err)
	}
	ln, err := quic.Listen(wrapXPlus(raw, []byte(obfsKey)),
		&tls.Config{
			Certificates: []tls.Certificate{cert},
			NextProtos:   []string{"h3"},
			MinVersion:   tls.VersionTLS13,
		},
		&quic.Config{
			Versions:                        []quic.Version{quic.Version1},
			HandshakeIdleTimeout:            10 * time.Second,
			MaxIdleTimeout:                  60 * time.Second,
			KeepAlivePeriod:                 15 * time.Second,
			EnableDatagrams:                 true,
			MaxIncomingStreams:              1024,
			MaxIncomingUniStreams:           16,
			InitialStreamReceiveWindow:      1 << 20,
			MaxStreamReceiveWindow:          16 << 20,
			InitialConnectionReceiveWindow:  4 << 20,
			MaxConnectionReceiveWindow:      32 << 20,
		})
	if err != nil {
		_ = raw.Close()
		return fmt.Errorf("quic listen: %w", err)
	}
	srv := &server{usersPath: usersPath, users: users}
	srv.nextSess.Store(uint32(mrand.Intn(1 << 30)))
	log.Printf("gs-udpc-server listening udp %s users=%d file=%s",
		raw.LocalAddr(), len(users), usersPath)
	for {
		conn, err := ln.Accept(context.Background())
		if err != nil {
			return fmt.Errorf("accept: %w", err)
		}
		go srv.handleConn(conn)
	}
}

// ----------------------------------------------------------------
// Selftest client.
// ----------------------------------------------------------------

func selftestDial(addr, user, pass string, variant int) (*quic.Conn, net.PacketConn, *serverHello, error) {
	host, portStr, err := net.SplitHostPort(addr)
	if err != nil {
		return nil, nil, nil, err
	}
	port, err := strconv.Atoi(portStr)
	if err != nil {
		return nil, nil, nil, err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	ips, err := net.DefaultResolver.LookupIP(ctx, "ip", host)
	if err != nil || len(ips) == 0 {
		return nil, nil, nil, fmt.Errorf("resolve %s: %v", host, err)
	}
	ip := ips[0]
	for _, cand := range ips {
		if cand.To4() != nil {
			ip = cand
			break
		}
	}
	raw, err := net.ListenPacket("udp", ":0")
	if err != nil {
		return nil, nil, nil, err
	}
	pktConn := wrapXPlus(raw, []byte(obfsKey))
	conn, err := quic.Dial(ctx, pktConn, &net.UDPAddr{IP: ip, Port: port},
		&tls.Config{
			InsecureSkipVerify: true, // self-signed, no SAN
			NextProtos:         []string{"h3"},
			MinVersion:         tls.VersionTLS13,
		},
		&quic.Config{
			Versions:             []quic.Version{quic.Version1},
			HandshakeIdleTimeout: 10 * time.Second,
			MaxIdleTimeout:       30 * time.Second,
			KeepAlivePeriod:      10 * time.Second,
			EnableDatagrams:      true,
		})
	if err != nil {
		_ = pktConn.Close()
		return nil, nil, nil, err
	}
	stream, err := conn.OpenStreamSync(ctx)
	if err != nil {
		_ = conn.CloseWithError(1, "protocol error")
		_ = pktConn.Close()
		return nil, nil, nil, err
	}
	_ = stream.SetDeadline(time.Now().Add(10 * time.Second))
	if _, err := stream.Write(encodeClientHello(user, pass, variant)); err != nil {
		_ = conn.CloseWithError(1, "protocol error")
		_ = pktConn.Close()
		return nil, nil, nil, err
	}
	sh, err := readServerHello(stream)
	if err != nil {
		_ = conn.CloseWithError(1, "protocol error")
		_ = pktConn.Close()
		return nil, nil, nil, err
	}
	_ = stream.SetDeadline(time.Time{})
	return conn, pktConn, sh, nil
}

func closeSelftestConn(conn *quic.Conn, pktConn net.PacketConn) {
	if conn != nil {
		_ = conn.CloseWithError(0, "")
	}
	if pktConn != nil {
		_ = pktConn.Close()
	}
}

func runSelftest(addr, usersPath string) int {
	fail := func(format string, args ...any) int {
		fmt.Printf("UDPC-SELFTEST FAIL: "+format+"\n", args...)
		return 1
	}
	users, err := loadUsers(usersPath)
	if err != nil {
		return fail("users: %v", err)
	}
	names := make([]string, 0, len(users))
	for name := range users {
		names = append(names, name)
	}
	sort.Strings(names)
	user, pass := names[0], users[names[0]]

	// Local echo targets for the relay checks.
	tcpEcho, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return fail("tcp echo listen: %v", err)
	}
	defer tcpEcho.Close()
	go func() {
		for {
			c, err := tcpEcho.Accept()
			if err != nil {
				return
			}
			go func() { _, _ = io.Copy(c, c); _ = c.Close() }()
		}
	}()
	udpEcho, err := net.ListenPacket("udp", "127.0.0.1:0")
	if err != nil {
		return fail("udp echo listen: %v", err)
	}
	defer udpEcho.Close()
	go func() {
		buf := make([]byte, 65535)
		for {
			n, from, err := udpEcho.ReadFrom(buf)
			if err != nil {
				return
			}
			_, _ = udpEcho.WriteTo(buf[:n], from)
		}
	}()

	// 1. Wrong password must reject (double-len shape).
	conn, pkt, sh, err := selftestDial(addr, user, pass+"-wrong", 2)
	if err == nil && sh.OK {
		closeSelftestConn(conn, pkt)
		return fail("wrong password was accepted")
	}
	if err == nil {
		fmt.Printf("selftest: wrong password rejected (%q)\n", sh.Message)
	} else {
		fmt.Printf("selftest: wrong password rejected (%v)\n", err)
	}
	closeSelftestConn(conn, pkt)

	// 2. Correct double-len hello -> Welcome.
	conn, pkt, sh, err = selftestDial(addr, user, pass, 2)
	if err != nil {
		return fail("double-len dial: %v", err)
	}
	defer closeSelftestConn(conn, pkt)
	if !sh.OK || !strings.Contains(sh.Message, "Welcome") {
		return fail("double-len hello ok=%v msg=%q", sh.OK, sh.Message)
	}
	fmt.Printf("selftest: double-len auth OK (%q)\n", sh.Message)

	// 3. TCP relay echo.
	tcpHost, tcpPortStr, _ := net.SplitHostPort(tcpEcho.Addr().String())
	tcpPort, _ := strconv.Atoi(tcpPortStr)
	stream, err := conn.OpenStream()
	if err != nil {
		return fail("tcp stream: %v", err)
	}
	_ = stream.SetDeadline(time.Now().Add(10 * time.Second))
	if _, err := stream.Write(encodeClientRequest(false, tcpHost, uint16(tcpPort))); err != nil {
		return fail("tcp request: %v", err)
	}
	sr, err := readServerResponse(stream)
	if err != nil || !sr.OK {
		return fail("tcp response ok=%v msg=%q err=%v", sr != nil && sr.OK, srMsg(sr), err)
	}
	payload := []byte("gs-udpc-tcp-echo-ping")
	if _, err := stream.Write(payload); err != nil {
		return fail("tcp write: %v", err)
	}
	got := make([]byte, len(payload))
	if _, err := io.ReadFull(stream, got); err != nil || string(got) != string(payload) {
		return fail("tcp echo got %q err=%v", got, err)
	}
	_ = stream.Close()
	fmt.Println("selftest: TCP relay echo OK")

	// 4. UDP datagram session echo.
	udpHost, udpPortStr, _ := net.SplitHostPort(udpEcho.LocalAddr().String())
	udpPort, _ := strconv.Atoi(udpPortStr)
	ustream, err := conn.OpenStream()
	if err != nil {
		return fail("udp stream: %v", err)
	}
	_ = ustream.SetDeadline(time.Now().Add(10 * time.Second))
	if _, err := ustream.Write(encodeClientRequest(true, "", 0)); err != nil {
		return fail("udp request: %v", err)
	}
	sr, err = readServerResponse(ustream)
	if err != nil || !sr.OK {
		return fail("udp response ok=%v msg=%q err=%v", sr != nil && sr.OK, srMsg(sr), err)
	}
	_ = ustream.SetDeadline(time.Time{})
	udpPayload := []byte("gs-udpc-udp-echo-ping")
	msg := &udpMessage{
		SessionID: sr.UDPSessionID,
		Host:      udpHost,
		Port:      uint16(udpPort),
		FragCount: 1,
		Data:      udpPayload,
	}
	if err := conn.SendDatagram(msg.encode()); err != nil {
		return fail("udp send datagram: %v", err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	data, err := conn.ReceiveDatagram(ctx)
	cancel()
	if err != nil {
		return fail("udp receive datagram: %v", err)
	}
	back, err := decodeUDPMessage(data)
	if err != nil || back.SessionID != sr.UDPSessionID ||
		string(back.Data) != string(udpPayload) ||
		back.Host != udpHost || int(back.Port) != udpPort {
		return fail("udp echo mismatch %+v err=%v", back, err)
	}
	_ = ustream.Close()
	fmt.Println("selftest: UDP relay echo OK")
	closeSelftestConn(conn, pkt)
	conn, pkt = nil, nil

	// 5. Correct single-len hellos ("user:pass" and "user pass").
	for _, variant := range []int{0, 1} {
		c2, p2, sh2, err := selftestDial(addr, user, pass, variant)
		if err != nil {
			return fail("single-len variant %d dial: %v", variant, err)
		}
		ok := sh2.OK && strings.Contains(sh2.Message, "Welcome")
		closeSelftestConn(c2, p2)
		if !ok {
			return fail("single-len variant %d ok=%v msg=%q", variant, sh2.OK, sh2.Message)
		}
		fmt.Printf("selftest: single-len variant %d auth OK\n", variant)
	}

	fmt.Println("UDPC-SELFTEST PASS")
	return 0
}

func srMsg(sr *serverResponse) string {
	if sr == nil {
		return ""
	}
	return sr.Message
}

func main() {
	log.SetFlags(log.LstdFlags)
	listen := flag.String("listen", ":36712", "UDP listen address")
	usersPath := flag.String("users", "/etc/gs-udpcustom/users.txt", "static users file (user:pass lines)")
	selftest := flag.Bool("selftest", false, "run selftest against a running server and exit")
	addr := flag.String("addr", "127.0.0.1:36712", "selftest target address")
	flag.Parse()
	if *selftest {
		os.Exit(runSelftest(*addr, *usersPath))
	}
	if err := runServer(*listen, *usersPath); err != nil {
		log.Fatalf("gs-udpc-server: %v", err)
	}
}
GS_UDPC_MAIN_EOF
cat > "$BUILD/go.mod" <<'GS_UDPC_GOMOD_EOF'
module goldensky/udpc-server

go 1.26.0

require github.com/apernet/quic-go v0.63.1-0.20261004180939-a10df75c260c

require (
	github.com/andybalholm/brotli v1.0.6 // indirect
	github.com/klauspost/compress v1.17.4 // indirect
	github.com/refraction-networking/utls v1.8.2 // indirect
	golang.org/x/crypto v0.54.0 // indirect
	golang.org/x/net v0.56.0 // indirect
	golang.org/x/sys v0.47.0 // indirect
)
GS_UDPC_GOMOD_EOF
cat > "$BUILD/go.sum" <<'GS_UDPC_GOSUM_EOF'
github.com/andybalholm/brotli v1.0.6 h1:Yf9fFpf49Zrxb9NlQaluyE92/+X7UVHlhMNJN2sxfOI=
github.com/andybalholm/brotli v1.0.6/go.mod h1:fO7iG3H7G2nSZ7m0zPUDn85XEX2GTukHGRSepvi9Eig=
github.com/apernet/quic-go v0.63.1-0.20261004180939-a10df75c260c h1:cxK8qTA0YCsj68A7zLYDCfPgMTOyt3ePkHh+oXEmYU0=
github.com/apernet/quic-go v0.63.1-0.20261004180939-a10df75c260c/go.mod h1:J7UZVOMF2M1LiE3iiUZWPuy8YCPAcLJOwVURrfJCvc0=
github.com/klauspost/compress v1.17.4 h1:Ej5ixsIri7BrIjBkRZLTo6ghwrEtHFk7ijlczPW4fZ4=
github.com/klauspost/compress v1.17.4/go.mod h1:/dCuZOvVtNoHsyb+cuJD3itjs3NbnF6KH9zAO4BDxPM=
github.com/quic-go/go-ossfuzz-seeds v0.1.0 h1:APacT+iIaNF6fd8AGEiN3bT/Jtkd2jz4v4TzM7MFjy0=
github.com/quic-go/go-ossfuzz-seeds v0.1.0/go.mod h1:3IOHRbJIc+L6YKMwfDtJAM9Vj9k0YY4muhuyUYk5tbk=
github.com/refraction-networking/utls v1.8.2 h1:j4Q1gJj0xngdeH+Ox/qND11aEfhpgoEvV+S9iJ2IdQo=
github.com/refraction-networking/utls v1.8.2/go.mod h1:jkSOEkLqn+S/jtpEHPOsVv/4V4EVnelwbMQl4vCWXAM=
github.com/stretchr/testify v1.12.1 h1:EuwCh5fleGS7H32xRwO3wRGT7DxrDhLAT6FF8MpWDWE=
github.com/stretchr/testify v1.12.1/go.mod h1:MDEgiDPPsNp5cuIrHPPCyornHKgEVbtFUmoNlxoYthg=
go.uber.org/mock v0.5.2 h1:LbtPTcP8A5k9WPXj54PPPbjcI4Y6lhyOZXn+VS7wNko=
go.uber.org/mock v0.5.2/go.mod h1:wLlUxC2vVTPTaE3UD51E0BGOAElKrILxhVSDYQLld5o=
go.yaml.in/yaml/v3 v3.0.5 h1:N6y/pJk8buWs9NY5ERU2HSMfm+IuD/OtfdAnq6kESPw=
go.yaml.in/yaml/v3 v3.0.5/go.mod h1:HVTZu1O7/Vkt2N+BFy8Zza+lnLsABggaTM2ZpNIGuKg=
golang.org/x/crypto v0.54.0 h1:YLIA59K4fiNzHzjnZt2tUJQjQtUWfWbeHBqKtk3eScw=
golang.org/x/crypto v0.54.0/go.mod h1:KWL8ny2AZdGR2cWmzeHrp2azQPGogOv+HeQaVEXC2dk=
golang.org/x/net v0.56.0 h1:Rw8j/hFzGvJUZwNBXnAtf5sVDVt+65SK2C7IxCxZt5o=
golang.org/x/net v0.56.0/go.mod h1:D3Ku6r+V6JROoZK144D2XfMHFcMq/0zSfLelVTCFKec=
golang.org/x/sys v0.47.0 h1:o7XGOvZQCADBQQ4Y7VNq2dRWQR7JmOUW8Kxx4ZsNgWs=
golang.org/x/sys v0.47.0/go.mod h1:4GL1E5IUh+htKOUEOaiffhrAeqysfVGipDYzABqnCmw=
GS_UDPC_GOSUM_EOF
echo "$MAIN_SHA  $BUILD/main.go" | sha256sum -c - >/dev/null 2>&1 || fail "embedded main.go sha256 mismatch (kit corrupted)"
echo "$GOMOD_SHA  $BUILD/go.mod" | sha256sum -c - >/dev/null 2>&1 || fail "embedded go.mod sha256 mismatch (kit corrupted)"
echo "$GOSUM_SHA  $BUILD/go.sum" | sha256sum -c - >/dev/null 2>&1 || fail "embedded go.sum sha256 mismatch (kit corrupted)"
echo "embedded source OK: main.go $(wc -c < "$BUILD/main.go") bytes"

# ---- Go toolchain: system >= 1.26, else pinned download ----
go_ok() { # path-to-go: version >= 1.26.0 ?
  local v
  v="$("$1" version 2>/dev/null | sed -n 's/.*go\([0-9][0-9.]*\).*/\1/p')"
  [ -n "$v" ] || return 1
  [ "$(printf '1.26.0\n%s\n' "$v" | sort -V | head -1)" = "1.26.0" ]
}
GO=""
if command -v go >/dev/null && go_ok "$(command -v go)"; then
  GO="$(command -v go)"
elif [ -x "$GO_HOME/go/bin/go" ] && go_ok "$GO_HOME/go/bin/go"; then
  GO="$GO_HOME/go/bin/go"
elif [ -x /usr/local/go/bin/go ] && go_ok /usr/local/go/bin/go; then
  GO=/usr/local/go/bin/go
else
  echo "no Go >= 1.26 found — downloading pinned go1.26.0 tarball..."
  TARBALL="$BUILD/go1.26.0.linux-amd64.tar.gz"
  curl -fsSL --max-time 600 -o "$TARBALL" "$GO_TARBALL_URL" || fail "Go tarball download"
  TSIZE="$(wc -c < "$TARBALL")"
  [ "$TSIZE" -gt 50000000 ] || fail "Go tarball too small: $TSIZE bytes"
  echo "$GO_TARBALL_SHA  $TARBALL" | sha256sum -c - >/dev/null 2>&1 || fail "Go tarball sha256 mismatch"
  echo "Go tarball OK: $TSIZE bytes, sha256 verified"
  mkdir -p "$GO_HOME" || fail "mkdir $GO_HOME"
  tar -xzf "$TARBALL" -C "$GO_HOME" || fail "Go tarball extract"
  rm -f "$TARBALL"
  GO="$GO_HOME/go/bin/go"
  go_ok "$GO" || fail "downloaded Go is not >= 1.26"
fi
echo "using Go: $GO ($($GO version))"

# ---- build (service still untouched) ----
export GOPATH=/root/gs-gopath
export GOMODCACHE=/root/gs-gopath/pkg/mod
export GOCACHE=/root/gs-gocache
export GOFLAGS=-mod=mod
export GOPROXY="https://proxy.golang.org,direct"
export CGO_ENABLED=0
export GOTOOLCHAIN=local
mkdir -p "$GOPATH" "$GOCACHE"
cd "$BUILD" || fail "cd $BUILD"
echo "fetching modules + vet (apernet/quic-go pinned in go.mod/go.sum)..."
"$GO" vet ./... || fail "go vet"
"$GO" build -trimpath -ldflags='-s -w' -o gs-udpc-server . || fail "go build"
[ -x "$BUILD/gs-udpc-server" ] || fail "built binary missing"
echo "built: $BUILD/gs-udpc-server ($(wc -c < "$BUILD/gs-udpc-server") bytes)"
install -m 0755 "$BUILD/gs-udpc-server" "$NEW_BIN" || fail "install $NEW_BIN"
echo "installed $NEW_BIN (old $OLD_BIN untouched)"

# ==== mutation point: failures below roll back ====

# ---- new password + users.txt + creds file ----
NEW_PASS="$(tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 16)"
[ "${#NEW_PASS}" = 16 ] || rollback "password generation"
mkdir -p "$CONF_DIR" && chmod 700 "$CONF_DIR"
USERS_TMP="$BUILD/users.txt.new"
: > "$USERS_TMP"
if [ -f "$USERS" ]; then
  grep -v "^${UDP_USER}:" "$USERS" >> "$USERS_TMP" 2>/dev/null || true
fi
printf '%s:%s\n' "$UDP_USER" "$NEW_PASS" >> "$USERS_TMP"
( umask 077; cat "$USERS_TMP" > "$USERS" ) || rollback "write $USERS"
chmod 600 "$USERS"
ZI_PASS=""
[ -f "$OUT" ] && ZI_PASS="$(sed -n 's/^ZI_PASS=//p' "$OUT" | head -1)"
( umask 077; printf 'ZI_PASS=%s\nUDP_USER=%s\nUDP_PASS=%s\n' "$ZI_PASS" "$UDP_USER" "$NEW_PASS" > "$OUT" ) || rollback "write $OUT"
chmod 600 "$OUT"
echo "new password generated; $USERS + $OUT updated (ZI_PASS preserved)"

# ---- unit: static-auth server, empty caps, minimal sandbox ----
# Root only so it can read the 600 users.txt; no PAM, no shadow,
# no NET_ADMIN (bounded DNAT unit already handles 36000-36999).
cat > "$UNIT" <<'GS_UDPC_UNIT_EOF'
[Unit]
Description=GOLDENSKY UDP Custom server (static auth, no PAM)
After=network-online.target gs-zi-udp-fw.service
Wants=network-online.target
[Service]
Type=simple
User=root
WorkingDirectory=/etc/gs-udpcustom
ExecStart=/usr/local/bin/gs-udpc-server -listen :36712 -users /etc/gs-udpcustom/users.txt
Restart=on-failure
RestartSec=3
CapabilityBoundingSet=
AmbientCapabilities=
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
PrivateDevices=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictSUIDSGID=true
LockPersonality=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
LimitNOFILE=65535
[Install]
WantedBy=multi-user.target
GS_UDPC_UNIT_EOF
systemctl daemon-reload || rollback "daemon-reload"
systemctl enable gs-udpcustom >/dev/null 2>&1
systemctl restart gs-udpcustom || rollback "restart gs-udpcustom"

# ---- checks: active, listener, DNAT, real selftest, neighbours ----
sleep 2
systemctl is-active --quiet gs-udpcustom || { journalctl -u gs-udpcustom -n 20 --no-pager; rollback "service not active"; }
wait_udp "$UDP_PORT" 10 || { ss -uln; journalctl -u gs-udpcustom -n 20 --no-pager; rollback "no UDP listener $UDP_PORT"; }
echo "listener UDP $UDP_PORT OK"
if [ -n "$IFACE" ] && command -v iptables >/dev/null; then
  if ! iptables -t nat -C PREROUTING -i "$IFACE" -p udp --dport 36000:36999 -j DNAT --to-destination ":$UDP_PORT" 2>/dev/null; then
    echo "DNAT 36000:36999 missing — restarting gs-zi-udp-fw"
    systemctl restart gs-zi-udp-fw 2>/dev/null
    sleep 1
    iptables -t nat -C PREROUTING -i "$IFACE" -p udp --dport 36000:36999 -j DNAT --to-destination ":$UDP_PORT" 2>/dev/null \
      || rollback "DNAT 36000:36999 -> $UDP_PORT still missing"
  fi
  echo "DNAT 36000:36999 -> $UDP_PORT OK"
else
  echo "WARN: iptables/iface unavailable, DNAT not verified"
fi
echo "running on-box selftest (real QUIC handshake + TCP/UDP relay)..."
SELFTEST_OUT="$(timeout 60 "$NEW_BIN" -selftest -addr "127.0.0.1:$UDP_PORT" -users "$USERS" 2>&1)"
SELFTEST_RC=$?
echo "$SELFTEST_OUT"
[ "$SELFTEST_RC" = 0 ] || { journalctl -u gs-udpcustom -n 20 --no-pager; rollback "selftest exit $SELFTEST_RC"; }
printf '%s\n' "$SELFTEST_OUT" | grep -q "UDPC-SELFTEST PASS" || rollback "selftest PASS line missing"
ZI_AFTER="$(systemctl is-active gs-zivpn 2>/dev/null || true)"
VIP_AFTER="$(systemctl is-active gs-vipgate 2>/dev/null || true)"
echo "neighbours after: gs-zivpn=$ZI_AFTER gs-vipgate=$VIP_AFTER"
[ "$ZI_BEFORE" != "active" ] || [ "$ZI_AFTER" = "active" ] || rollback "gs-zivpn was active, now $ZI_AFTER"
[ "$VIP_BEFORE" != "active" ] || [ "$VIP_AFTER" = "active" ] || rollback "gs-vipgate was active, now $VIP_AFTER"

echo ""
echo "=== UDP Custom v2 (static auth, new password) ==="
echo "Server    : $BOX_IP:36000-36999"
echo "Username  : $UDP_USER"
echo "Password  : $NEW_PASS"
echo "Account   : $BOX_IP:36000-36999@$UDP_USER:$NEW_PASS"
echo "saved: $OUT + $USERS (chmod 600) — do not screenshot/share"
echo "old ePro binary kept: $OLD_BIN (rollback backup: $BK)"
echo "UDPC-V2 PASS"
