#!/usr/bin/env python3
"""Reference client: how the calendar sync talks to the endpoint.

    TRAIN_BASE=https://train.example.ee TRAIN_SECRET=... TRAIN_API_TOKEN=... \
        python3 client.py link interested 123456789
    TRAIN_BASE=... TRAIN_API_TOKEN=... python3 client.py poll
    TRAIN_BASE=... TRAIN_API_TOKEN=... python3 client.py ack 42

The sync job imports sign()/train_url() logic (same HMAC scheme) to build
the links it puts in calendar descriptions, and polls /labels each run.
"""
import json
import os
import sys
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import train_endpoint as ep  # noqa: E402

BASE = os.environ.get("TRAIN_BASE", "").rstrip("/")
TOKEN = os.environ.get("TRAIN_API_TOKEN", "")


def call(method, path, body=None):
    req = urllib.request.Request(
        BASE + path, method=method,
        data=json.dumps(body).encode() if body is not None else None,
        headers={"Authorization": f"Bearer {TOKEN}",
                 "Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=15) as resp:
        return json.loads(resp.read())


if __name__ == "__main__":
    cmd = sys.argv[1] if len(sys.argv) > 1 else ""
    if cmd == "link":
        action, event_id = sys.argv[2], sys.argv[3]
        org = sys.argv[4] if len(sys.argv) > 4 else ""
        print(ep.train_url(BASE, action, event_id, org))
    elif cmd == "poll":
        print(json.dumps(call("GET", "/labels"), indent=1))
    elif cmd == "ack":
        print(call("POST", "/labels/ack", {"upto": int(sys.argv[2])}))
    else:
        raise SystemExit(__doc__)
