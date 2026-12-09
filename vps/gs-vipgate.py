#!/usr/bin/env python3
# gs-vipgate.py - GOLDENSKY VIP login gateway (404-style VIP Login, server side).
#
# Stdlib-only HTTP service. Listens on 127.0.0.1:8079 (behind Caddy, which
# routes /api/vip/* here). Accounts are managed on-box with vip-admin.
#
# Data (in /root/vipgate/, override with VIPGATE_DIR):
#   users.json  {username: {salt, hash, iterations, expires "YYYY-MM-DD",
#                           quota_gb|null, disabled, profiles [{name, link}],
#                           hwid|null}}
#   tokens.json {token: {username, expires_ts}}
#   notify.json {bot_token, chat_id} - OPTIONAL Telegram admin notifications;
#               notify_state.json is the throttle bookkeeping for them.
# Passwords are pbkdf2_hmac(sha256) hashes - never stored or logged in plain
# text, and never included in any response.
#
# API:
#   POST /api/vip/login   {username, password[, hwid]}
#       -> 200 {ok, token, username, expires, quota_gb, profiles}
#          401 wrong credentials / 403 disabled or expired / 429 rate-limited
#       hwid (newer apps): the first hwid seen binds the account to that
#       device; a different hwid is rejected 403 device_mismatch. No hwid
#       (legacy app) is always allowed and never binds or checks. Every
#       successful login ROTATES the token: all previous tokens for the
#       user are deleted and exactly one new token is issued.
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
import urllib.request
from datetime import datetime, time as dtime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

DATA_DIR = os.environ.get("VIPGATE_DIR", "/root/vipgate")
HOST = os.environ.get("VIPGATE_HOST", "127.0.0.1")
PORT = int(os.environ.get("VIPGATE_PORT", "8079"))
USERS_PATH = os.path.join(DATA_DIR, "users.json")
TOKENS_PATH = os.path.join(DATA_DIR, "tokens.json")
NOTIFY_PATH = os.path.join(DATA_DIR, "notify.json")
NOTIFY_STATE_PATH = os.path.join(DATA_DIR, "notify_state.json")
TG_API_BASE = os.environ.get("VIPGATE_TG_API", "https://api.telegram.org")

PBKDF2_ITERATIONS = 200000
TOKEN_TTL = 30 * 86400          # 30 days max; also capped at account expiry
RATE_WINDOW = 15 * 60           # 15 minutes
RATE_MAX_FAILS = 5              # failed logins per (username, IP) in window
MAX_BODY = 16384
NOTIFY_THROTTLE = 10 * 60       # at most 1 notify per (user, event) per 10 min
MAX_HWID = 128                  # max accepted hwid length

_lock = threading.RLock()  # RLock: notify() re-enters it from inside _login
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


def save_users(users):
    _save(USERS_PATH, users)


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


# ---------------------------------------------------------------- telegram notify
# Optional: if notify.json exists in the data dir ({bot_token, chat_id}),
# login events are reported to the admin on Telegram. Strictly
# fire-and-forget: the send runs on a daemon thread, every failure is
# swallowed, and a notification problem can never block or fail a login.
# Messages only ever contain the username and the event - never passwords,
# tokens or hwids.
_notify_cfg_cache = [0.0, None]  # [notify.json mtime, (bot_token, chat_id)|None]


def _notify_cfg():
    try:
        mt = os.path.getmtime(NOTIFY_PATH)
    except Exception:
        _notify_cfg_cache[0], _notify_cfg_cache[1] = 0.0, None
        return None
    if _notify_cfg_cache[0] == mt and _notify_cfg_cache[1] is not None:
        return _notify_cfg_cache[1]
    cfg = None
    try:
        with open(NOTIFY_PATH) as fh:
            raw = json.load(fh)
        tok, chat = raw.get("bot_token"), raw.get("chat_id")
        if isinstance(tok, str) and tok and isinstance(chat, (str, int)) and chat != "":
            cfg = (tok, str(chat))
    except Exception:
        cfg = None
    _notify_cfg_cache[0], _notify_cfg_cache[1] = mt, cfg
    return cfg


def _tg_send(token, chat_id, text):
    data = json.dumps({"chat_id": chat_id, "text": text}).encode("utf-8")
    req = urllib.request.Request(
        "%s/bot%s/sendMessage" % (TG_API_BASE, token),
        data=data, headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=5) as resp:
        resp.read()


def _tg_send_quietly(token, chat_id, text):
    try:
        _tg_send(token, chat_id, text)
    except Exception:
        pass


def notify(event, username, text):
    cfg = _notify_cfg()
    if cfg is None:
        return
    now = time.time()
    with _lock:
        state = _load(NOTIFY_STATE_PATH)
        skey = "%s|%s" % (username, event)
        try:
            last = float(state.get(skey, 0))
        except Exception:
            last = 0
        if now - last < NOTIFY_THROTTLE:
            return
        state[skey] = now
        _save(NOTIFY_STATE_PATH, state)
    threading.Thread(target=_tg_send_quietly, args=(cfg[0], cfg[1], text),
                     daemon=True).start()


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
        hwid = data.get("hwid")
        if hwid is not None:
            if not isinstance(hwid, str) or len(hwid) > MAX_HWID:
                self._send(400, {"ok": False, "error": "bad request"})
                return
            hwid = hwid.strip() or None
        key = (username, self.client_address[0])
        with _lock:
            if _rate_limited(key):
                self._send(429, {"ok": False,
                                 "error": "too many failed attempts - try again later"})
                return
            users = load_users()
            rec = users.get(username)
            if rec is None or not verify_password(password, rec):
                _record_fail(key)
                notify("login_fail", username,
                       "⚠️ VIP login failed: %s" % username)
                self._send(401, {"ok": False,
                                 "error": "invalid username or password"})
                return
            if rec.get("disabled"):
                self._send(403, {"ok": False, "error": "account disabled"})
                return
            if account_expired(rec):
                self._send(403, {"ok": False, "error": "account expired"})
                return
            bound_now = False
            if hwid is not None:
                stored_hwid = rec.get("hwid")
                if stored_hwid is None:
                    rec["hwid"] = hwid
                    save_users(users)
                    bound_now = True
                elif stored_hwid != hwid:
                    notify("device_mismatch", username,
                           "⛔ VIP device mismatch: %s"
                           " — account is bound to another device" % username)
                    self._send(403, {"ok": False,
                                     "error": "device_mismatch",
                                     "message": "This account is bound to another device"})
                    return
            _clear_fails(key)
            token = secrets.token_hex(32)
            exp_ts = min(time.time() + TOKEN_TTL, expiry_end_ts(rec))
            tokens = load_tokens()
            now = time.time()
            # Rotation: drop expired tokens AND every previous token of
            # this user - a successful login leaves exactly one live token.
            tokens = {t: e for t, e in tokens.items()
                      if float(e.get("expires_ts", 0)) >= now
                      and e.get("username") != username}
            tokens[token] = {"username": username, "expires_ts": exp_ts}
            save_tokens(tokens)
            notify("login_ok", username,
                   "🔐 VIP login: %s%s" % (
                       username, " (new device bound)" if bound_now else ""))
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
