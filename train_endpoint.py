#!/usr/bin/env python3
"""One-tap training-label endpoint for the Facebook-events calendar sync.

Standard library only. Run behind Caddy (or any TLS reverse proxy).

Links in calendar event descriptions look like:
    https://train.example.ee/train?action=interested&id=<fb-event-id>&sig=<hmac>
    https://train.example.ee/train?action=ignore_organizer&id=<fb-event-id>&org=<venue>&sig=<hmac>

The signature is HMAC-SHA256 over "action:id:org" with TRAIN_SECRET, so a
leaked link can only ever repeat its own label, never forge others.

The sync job polls:
    GET  /labels        (Authorization: Bearer <TRAIN_API_TOKEN>)
    POST /labels/ack    {"upto": <seq>}   -> deletes acknowledged labels

Environment:
    TRAIN_SECRET     required, signs the training links
    TRAIN_API_TOKEN  required, bearer token for /labels
    TRAIN_BIND       default 127.0.0.1 (put Caddy in front)
    TRAIN_PORT       default 8787
    TRAIN_DB         default ./labels.db (SQLite)
"""
import hashlib
import hmac
import html
import json
import os
import sqlite3
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, quote, urlparse

ACTIONS = ("interested", "not_interested", "ignore_organizer")
LABELS = {"interested": "Interested", "not_interested": "Not interested",
          "ignore_organizer": "Ignore organizer"}

SECRET = os.environ.get("TRAIN_SECRET", "")
API_TOKEN = os.environ.get("TRAIN_API_TOKEN", "")
BIND = os.environ.get("TRAIN_BIND", "127.0.0.1")
PORT = int(os.environ.get("TRAIN_PORT", "8787"))
DB_PATH = os.environ.get("TRAIN_DB", "labels.db")

_db_lock = threading.Lock()
_hits = {}  # ip -> [timestamps], crude rate limit
_hits_lock = threading.Lock()


def sign(action, event_id, org=""):
    msg = f"{action}:{event_id}:{org}".encode()
    return hmac.new(SECRET.encode(), msg, hashlib.sha256).hexdigest()[:32]


def train_url(base, action, event_id, org=""):
    url = f"{base}/train?action={action}&id={quote(str(event_id))}"
    if org:
        url += f"&org={quote(org)}"
    return url + f"&sig={sign(action, event_id, org)}"


def db():
    conn = sqlite3.connect(DB_PATH)
    conn.execute(
        "CREATE TABLE IF NOT EXISTS labels ("
        " seq INTEGER PRIMARY KEY AUTOINCREMENT,"
        " action TEXT NOT NULL, event_id TEXT NOT NULL,"
        " organizer TEXT NOT NULL DEFAULT '', ts INTEGER NOT NULL)")
    return conn


def record(action, event_id, org):
    with _db_lock, db() as conn:
        conn.execute(
            "INSERT INTO labels (action, event_id, organizer, ts)"
            " VALUES (?, ?, ?, ?)",
            (action, event_id, org, int(time.time())))


def pending():
    with _db_lock, db() as conn:
        rows = conn.execute(
            "SELECT seq, action, event_id, organizer, ts FROM labels"
            " ORDER BY seq").fetchall()
    return [{"seq": r[0], "action": r[1], "event_id": r[2],
             "organizer": r[3], "ts": r[4]} for r in rows]


def ack(upto):
    with _db_lock, db() as conn:
        cur = conn.execute("DELETE FROM labels WHERE seq <= ?", (upto,))
        return cur.rowcount


def rate_limited(ip, limit=30, window=60):
    now = time.time()
    with _hits_lock:
        hits = [t for t in _hits.get(ip, []) if now - t < window]
        hits.append(now)
        _hits[ip] = hits
        return len(hits) > limit


class Handler(BaseHTTPRequestHandler):
    server_version = "train-endpoint/1.0"

    def log_message(self, fmt, *args):  # never log query strings (sigs)
        print(f"{self.client_address[0]} {self.command} "
              f"{urlparse(self.path).path}", flush=True)

    def _send(self, code, body, content_type="text/html; charset=utf-8"):
        data = body.encode() if isinstance(body, str) else body
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

    def _authed(self):
        return bool(API_TOKEN) and hmac.compare_digest(
            self.headers.get("Authorization", ""), f"Bearer {API_TOKEN}")

    def do_GET(self):
        parsed = urlparse(self.path)
        if rate_limited(self.client_address[0]):
            return self._send(429, "Slow down.")
        if parsed.path == "/healthz":
            return self._send(200, "ok", "text/plain")
        if parsed.path == "/labels":
            if not self._authed():
                return self._send(401, "unauthorized", "text/plain")
            return self._send(200, json.dumps({"labels": pending()}),
                              "application/json")
        if parsed.path == "/train":
            return self._train(parse_qs(parsed.query))
        return self._send(404, "not found", "text/plain")

    def do_POST(self):
        parsed = urlparse(self.path)
        if parsed.path != "/labels/ack":
            return self._send(404, "not found", "text/plain")
        if not self._authed():
            return self._send(401, "unauthorized", "text/plain")
        try:
            length = min(int(self.headers.get("Content-Length", 0)), 4096)
            upto = int(json.loads(self.rfile.read(length))["upto"])
        except Exception:
            return self._send(400, "bad request", "text/plain")
        return self._send(200, json.dumps({"deleted": ack(upto)}),
                          "application/json")

    def _train(self, query):
        action = (query.get("action") or [""])[0]
        event_id = (query.get("id") or [""])[0]
        org = (query.get("org") or [""])[0][:120]
        sig = (query.get("sig") or [""])[0]
        if action not in ACTIONS or not event_id.isdigit() or not SECRET \
                or not hmac.compare_digest(sig, sign(action, event_id, org)):
            return self._send(403, "Invalid or expired link.")
        record(action, event_id, org)
        base = f"https://{self.headers.get('Host', '')}"
        others = "".join(
            f'<p><a href="{html.escape(train_url(base, a, event_id, org))}">'
            f"Change to: {LABELS[a]}</a></p>"
            for a in ACTIONS if a != action)
        what = LABELS[action] + (f" ({html.escape(org)})" if org else "")
        return self._send(200, f"""<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Trained</title></head>
<body style="font-family:system-ui,sans-serif;margin:2rem;font-size:1.2rem">
<p>✓ Recorded: <strong>{what}</strong></p>
<p style="color:#666">It applies from the next sync run.</p>
{others}
</body></html>""")


def main():
    if not SECRET or not API_TOKEN:
        raise SystemExit("TRAIN_SECRET and TRAIN_API_TOKEN must be set")
    db().close()
    server = ThreadingHTTPServer((BIND, PORT), Handler)
    print(f"listening on {BIND}:{PORT}, db={DB_PATH}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
