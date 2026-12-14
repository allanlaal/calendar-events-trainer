# event-train-endpoint

One-tap training labels for the Facebook-events → Google Calendar sync.
Calendar event descriptions carry three signed links — **Interested**,
**Not interested**, **Ignore organizer** — tapping one records the label
here; the daily sync polls for labels, applies them to its ranking model,
and acknowledges them.

Python standard library only, SQLite storage, Caddy in front for HTTPS.

## Deploy (Proxmox VE 9)

1. Create an **unprivileged Debian 13 (trixie) LXC**: 1 vCPU, 512 MB RAM,
   4 GB disk, nesting off, static IP or DHCP reservation.
2. Point a DNS name (e.g. `train.example.ee`) at your public IP and forward
   ports **80/443** to the container. (Already have a reverse proxy doing
   TLS? Then skip Caddy, set `TRAIN_BIND=0.0.0.0`, and proxy to port 8787.)
3. Copy this repo into the container and run, as root:

   ```sh
   ./install.sh train.example.ee
   ```

   This installs `python3` + `caddy`, creates a `train` system user,
   generates `TRAIN_SECRET` and `TRAIN_API_TOKEN` into
   `/etc/event-train.env` (mode 600), installs the systemd unit, and starts
   both services. Caddy fetches the Let's Encrypt certificate on first hit.
4. Verify: `curl https://train.example.ee/healthz` → `ok`.
5. Give the sync job the base URL plus `TRAIN_SECRET` and `TRAIN_API_TOKEN`
   through a secure channel. The secret signs links; the token authorizes
   polling/acking. Rotating either is just editing the env file and
   `systemctl restart event-train` (old links stop working if the secret
   changes).

## API

| Route | Auth | Purpose |
|---|---|---|
| `GET /train?action=interested\|not_interested\|ignore_organizer&id=<fb-id>[&org=<venue>]&sig=<hmac>` | HMAC signature | Record a label; shows a confirmation page with change-my-mind links |
| `GET /labels` | `Authorization: Bearer <TRAIN_API_TOKEN>` | Pending labels, oldest first: `{"labels":[{"seq":1,"action":"interested","event_id":"123","organizer":"","ts":…}]}` |
| `POST /labels/ack` `{"upto": <seq>}` | Bearer | Delete labels up to `seq` after applying them |
| `GET /healthz` | — | `ok` |

Signatures are `HMAC-SHA256(TRAIN_SECRET, "action:id:org")`, truncated to
32 hex chars — see `sign()` / `train_url()` in `train_endpoint.py` and the
reference `client.py`:

```sh
TRAIN_BASE=https://train.example.ee TRAIN_SECRET=… python3 client.py link interested 123456789
TRAIN_BASE=https://train.example.ee TRAIN_API_TOKEN=… python3 client.py poll
```

## Security notes

- A leaked link can only repeat its own label; it cannot forge labels for
  other events or read the label store.
- Query strings (signatures) are never written to the service log.
- Crude per-IP rate limit (30 req/min) on top of signature checks.
- The endpoint binds to localhost; only Caddy faces the internet.
- Labels contain Facebook event IDs and venue names — nothing personal —
  but treat the token/secret as credentials anyway.

## Tests

```sh
python3 -m unittest discover tests
```
