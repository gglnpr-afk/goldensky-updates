#!/usr/bin/env python3
# gs-vipgate.py - GOLDENSKY VIP login gateway (404-style VIP Login, server side).
#
# Stdlib-only HTTP service. Listens on 127.0.0.1:8079 (behind Caddy, which
# routes /api/vip/* here). Accounts are managed on-box with vip-admin.
#
# Data (in /root/vipgate/, override with VIPGATE_DIR):
#   users.json  {username: {salt, hash, iterations, expires "YYYY-MM-DD",
#                           quota_gb|null, disabled, profiles [{name, link}]}}
#   tokens.json {token: {username, expires_ts}}
# Passwords are pbkdf2_hmac(sha256) hashes - never stored or logged in plain
# text, and never included in any response.
#
# API:
#   POST /api/vip/login   {username, password}
#       -> 200 {ok, token, username, expires, quota_gb, profiles}
#          401 wrong credentials / 403 disabled or expired / 429 rate-limited
#   GET  /api/vip/me      Authorization: Bearer <token> -> same payload, no token
#   POST /api/vip/logout  Authorization: Bearer <token> -> {ok:true}
#   GET  /api/vip/health  -> {ok:true}
import hashlib
import hmac
import json
import os
import secrets
import sys
import threading
import time
from datetime import datetime, time as dtime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

DATA_DIR = os.environ.get("VIPGATE_DIR", "/root/vipgate")
HOST = os.environ.get("VIPGATE_HOST", "127.0.0.1")
PORT = int(os.environ.get("VIPGATE_PORT", "8079"))
USERS_PATH = os.path.join(DATA_DIR, "users.json")
TOKENS_PATH = os.path.join(DATA_DIR, "tokens.json")

PBKDF2_ITERATIONS = 200000
TOKEN_TTL = 30 * 86400          # 30 days max; also capped at account expiry
RATE_WINDOW = 15 * 60           # 15 minutes
RATE_MAX_FAILS = 5              # failed logins per (username, IP) in window
MAX_BODY = 16384

_lock = threading.Lock()
_fails = {}  # (username, ip) -> [timestamps]


# ---------------------------------------------------------------- storage
def _load(path):
    try:
        with open(path) as fh:
            data = json.load(fh)
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}


def _save(path, data):
    tmp = path + ".tmp"
    with open(tmp, "w") as fh:
        json.dump(data, fh, indent=1, sort_keys=True)
    try:
        os.chmod(tmp, 0o600)
    except Exception:
        pass
    os.replace(tmp, path)


def load_users():
    return _load(USERS_PATH)


def load_tokens():
    return _load(TOKENS_PATH)


def save_tokens(tokens):
    _save(TOKENS_PATH, tokens)


# ---------------------------------------------------------------- accounts
def verify_password(password, rec):
    try:
        salt = bytes.fromhex(rec["salt"])
        want = rec["hash"]
        iters = int(rec.get("iterations", PBKDF2_ITERATIONS))
    except Exception:
        return False
    got = hashlib.pbkdf2_hmac("sha256", password.encode("utf-8"), salt, iters).hex()
    return hmac.compare_digest(got, want)


def expiry_end_ts(rec):
    """End-of-day (local time) timestamp of the account's expiry date."""
    try:
        d = datetime.strptime(rec.get("expires", ""), "%Y-%m-%d").date()
    except Exception:
        return 0
    return datetime.combine(d, dtime(23, 59, 59)).timestamp()


def account_expired(rec):
    return time.time() > expiry_end_ts(rec)


def public_payload(username, rec):
    return {
        "ok": True,
        "username": username,
        "expires": rec.get("expires"),
        "quota_gb": rec.get("quota_gb"),
        "profiles": rec.get("profiles", []),
    }


# ---------------------------------------------------------------- rate limit
def _rate_limited(key):
    now = time.time()
    lst = [t for t in _fails.get(key, []) if now - t < RATE_WINDOW]
    _fails[key] = lst
    return len(lst) >= RATE_MAX_FAILS


def _record_fail(key):
    _fails.setdefault(key, []).append(time.time())


def _clear_fails(key):
    _fails.pop(key, None)


# ---------------------------------------------------------------- handler
class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        # Method + path only: never headers, bodies or tokens.
        sys.stderr.write("gs-vipgate: %s %s\n" % (self.command, self.path))

    def _send(self, code, obj):
        body = json.dumps(obj).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _read_json(self):
        try:
            n = int(self.headers.get("Content-Length") or 0)
        except Exception:
            n = 0
        if n <= 0 or n > MAX_BODY:
            return None
        try:
            data = json.loads(self.rfile.read(n).decode("utf-8"))
        except Exception:
            return None
        return data if isinstance(data, dict) else None

    def _bearer(self):
        auth = self.headers.get("Authorization") or ""
        if auth.startswith("Bearer "):
            return auth[7:].strip()
        return None

    # -- token session shared by /me and /logout --
    def _session(self):
        """Returns (token, username, rec) or sends an error and returns None."""
        token = self._bearer()
        if not token:
            self._send(401, {"ok": False, "error": "missing token"})
            return None
        with _lock:
            tokens = load_tokens()
            entry = tokens.get(token)
            if entry is None:
                self._send(401, {"ok": False, "error": "invalid token"})
                return None
            if float(entry.get("expires_ts", 0)) < time.time():
                tokens.pop(token, None)
                save_tokens(tokens)
                self._send(401, {"ok": False, "error": "token expired"})
                return None
            username = entry.get("username")
            rec = load_users().get(username)
            if rec is None:
                tokens.pop(token, None)
                save_tokens(tokens)
                self._send(401, {"ok": False, "error": "invalid token"})
                return None
        if rec.get("disabled"):
            self._send(403, {"ok": False, "error": "account disabled"})
            return None
        if account_expired(rec):
            self._send(403, {"ok": False, "error": "account expired"})
            return None
        return token, username, rec

    def do_GET(self):
        path = self.path.split("?")[0]
        if path == "/api/vip/health":
            self._send(200, {"ok": True})
        elif path == "/api/vip/me":
            s = self._session()
            if s is not None:
                _, username, rec = s
                self._send(200, public_payload(username, rec))
        else:
            self._send(404, {"ok": False, "error": "not found"})

    def do_POST(self):
        path = self.path.split("?")[0]
        if path == "/api/vip/login":
            self._login()
        elif path == "/api/vip/logout":
            token = self._bearer()
            if not token:
                self._send(401, {"ok": False, "error": "missing token"})
                return
            with _lock:
                tokens = load_tokens()
                tokens.pop(token, None)
                save_tokens(tokens)
            self._send(200, {"ok": True})
        else:
            self._send(404, {"ok": False, "error": "not found"})

    def _login(self):
        data = self._read_json()
        if data is None:
            self._send(400, {"ok": False, "error": "bad request"})
            return
        username = data.get("username")
        password = data.get("password")
        if not isinstance(username, str) or not isinstance(password, str) \
                or not username or not password:
            self._send(400, {"ok": False, "error": "bad request"})
            return
        key = (username, self.client_address[0])
        with _lock:
            if _rate_limited(key):
                self._send(429, {"ok": False,
                                 "error": "too many failed attempts - try again later"})
                return
            rec = load_users().get(username)
            if rec is None or not verify_password(password, rec):
                _record_fail(key)
                self._send(401, {"ok": False,
                                 "error": "invalid username or password"})
                return
            if rec.get("disabled"):
                self._send(403, {"ok": False, "error": "account disabled"})
                return
            if account_expired(rec):
                self._send(403, {"ok": False, "error": "account expired"})
                return
            _clear_fails(key)
            token = secrets.token_hex(32)
            exp_ts = min(time.time() + TOKEN_TTL, expiry_end_ts(rec))
            tokens = load_tokens()
            now = time.time()
            tokens = {t: e for t, e in tokens.items()
                      if float(e.get("expires_ts", 0)) >= now}
            tokens[token] = {"username": username, "expires_ts": exp_ts}
            save_tokens(tokens)
        payload = public_payload(username, rec)
        payload["token"] = token
        self._send(200, payload)


def main():
    os.makedirs(DATA_DIR, exist_ok=True)
    srv = ThreadingHTTPServer((HOST, PORT), Handler)
    sys.stderr.write("gs-vipgate listening on %s:%d (data dir %s)\n"
                     % (HOST, PORT, DATA_DIR))
    srv.serve_forever()


if __name__ == "__main__":
    main()
