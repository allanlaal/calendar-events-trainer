#!/usr/bin/env bash
# One-shot installer for Proxmox VE 9: run as root ON THE PVE HOST.
#
#   ./pve-install.sh train.example.ee
#
# Creates an unprivileged Debian 13 LXC (1 vCPU / 512 MB / 4 GB by
# default), starts it, copies this repo's endpoint + install.sh in, and
# runs install.sh inside, which sets up Python + Caddy + systemd and
# generates the secrets. You still point DNS at your public IP and
# forward 80/443 to the container yourself.
#
# Overrides via environment, e.g.:
#   CTID=210 IP=192.168.1.50/24 GW=192.168.1.1 ./pve-install.sh train.example.ee
#
#   CTID             container id            (default: next free id)
#   CT_HOSTNAME      container hostname      (default: event-train)
#   STORAGE          rootfs storage          (default: local-lvm if present, else local)
#   TEMPLATE_STORAGE template storage        (default: local)
#   BRIDGE           network bridge          (default: vmbr0)
#   IP               dhcp or CIDR            (default: dhcp)
#   GW               gateway for static IP   (required with static IP)
#   NAMESERVER       DNS server              (default: host's)
#   CORES/MEMORY/SWAP/DISK                   (default: 1 / 512 / 512 / 4)
#   SSH_KEY_FILE     public key file to authorize for root in the CT
#   ROOT_PASSWORD    CT root password        (default: generated, printed once)
#   DRY_RUN=1        print commands instead of running them
set -euo pipefail

DOMAIN="${1:-}"
if [ -z "$DOMAIN" ] || [ "$DOMAIN" = "-h" ] || [ "$DOMAIN" = "--help" ]; then
    sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'
    [ -n "$DOMAIN" ] && exit 0 || exit 1
fi
case "$DOMAIN" in
    *[!a-zA-Z0-9.-]*|.*|*..*|*-|*.) echo "error: '$DOMAIN' does not look like a domain name" >&2; exit 1 ;;
esac

CT_HOSTNAME="${CT_HOSTNAME:-event-train}"
TEMPLATE_STORAGE="${TEMPLATE_STORAGE:-local}"
BRIDGE="${BRIDGE:-vmbr0}"
IP="${IP:-dhcp}"
CORES="${CORES:-1}"; MEMORY="${MEMORY:-512}"; SWAP="${SWAP:-512}"; DISK="${DISK:-4}"
SRC_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPO_RAW="${REPO_RAW:-https://raw.githubusercontent.com/allanlaal/calendar-events-trainer/master}"

run() {
    if [ "${DRY_RUN:-0}" = "1" ]; then printf '+ %s\n' "$*"; else "$@"; fi
}

# --- sanity: are we on a PVE host? -------------------------------------------
if [ "${DRY_RUN:-0}" != "1" ]; then
    [ "$(id -u)" = "0" ] || { echo "error: run as root on the Proxmox host" >&2; exit 1; }
    command -v pct >/dev/null && command -v pveam >/dev/null || {
        echo "error: pct/pveam not found — this script runs on the Proxmox VE host, not in a container" >&2; exit 1; }
    pveversion 2>/dev/null | grep -q 'pve-manager/9' || \
        echo "warning: this does not look like Proxmox VE 9; continuing anyway" >&2
fi

# --- pick storage + id --------------------------------------------------------
if [ -z "${STORAGE:-}" ]; then
    if [ "${DRY_RUN:-0}" != "1" ] && pvesm status --content rootdir 2>/dev/null | awk 'NR>1{print $1}' | grep -qx local-lvm; then
        STORAGE=local-lvm
    else
        STORAGE=local
    fi
fi
CTID="${CTID:-$(pvesh get /cluster/nextid 2>/dev/null || echo 200)}"
if [ "${DRY_RUN:-0}" != "1" ] && pct status "$CTID" >/dev/null 2>&1; then
    echo "error: CT $CTID already exists; set CTID to a free id" >&2; exit 1
fi

# --- Debian 13 template -------------------------------------------------------
TEMPLATE=""
if [ "${DRY_RUN:-0}" = "1" ]; then
    TEMPLATE="debian-13-standard_<latest>_amd64.tar.zst"
else
    TEMPLATE=$(pveam list "$TEMPLATE_STORAGE" 2>/dev/null | awk '{print $1}' \
        | grep -o 'debian-13-standard[^ ]*\.tar\.[a-z]*' | sort | tail -1 || true)
fi
if [ -z "$TEMPLATE" ]; then
    echo "Downloading Debian 13 template to $TEMPLATE_STORAGE ..."
    run pveam update
    TEMPLATE=$(pveam available --section system | awk '$2 ~ /^debian-13-standard/ {print $2}' | sort | tail -1)
    [ -n "$TEMPLATE" ] || { echo "error: no debian-13-standard template available" >&2; exit 1; }
    run pveam download "$TEMPLATE_STORAGE" "$TEMPLATE"
fi
echo "Template: $TEMPLATE_STORAGE:vztmpl/$TEMPLATE"

# --- network + credentials ----------------------------------------------------
if [ "$IP" = "dhcp" ]; then
    NET0="name=eth0,bridge=$BRIDGE,ip=dhcp"
else
    [ -n "${GW:-}" ] || { echo "error: static IP needs GW=<gateway>" >&2; exit 1; }
    NET0="name=eth0,bridge=$BRIDGE,ip=$IP,gw=$GW"
fi
GENERATED_PW=""
if [ -z "${ROOT_PASSWORD:-}" ]; then
    if [ "${DRY_RUN:-0}" = "1" ]; then ROOT_PASSWORD='(generated)'; else
        ROOT_PASSWORD=$(openssl rand -base64 18 2>/dev/null || head -c 18 /dev/urandom | base64)
    fi
    GENERATED_PW=1
fi

# --- create + start -----------------------------------------------------------
echo "Creating CT $CTID ($CT_HOSTNAME): $CORES vCPU, ${MEMORY}MB RAM, ${DISK}GB on $STORAGE, net $NET0"
CREATE_ARGS=(
    "$CTID" "$TEMPLATE_STORAGE:vztmpl/$TEMPLATE"
    --hostname "$CT_HOSTNAME"
    --ostype debian
    --unprivileged 1
    --features nesting=0
    --cores "$CORES" --memory "$MEMORY" --swap "$SWAP"
    --rootfs "$STORAGE:$DISK"
    --net0 "$NET0"
    --onboot 1
    --password "$ROOT_PASSWORD"
)
[ -n "${NAMESERVER:-}" ] && CREATE_ARGS+=(--nameserver "$NAMESERVER")
[ -n "${SSH_KEY_FILE:-}" ] && CREATE_ARGS+=(--ssh-public-keys "$SSH_KEY_FILE")
run pct create "${CREATE_ARGS[@]}"
run pct start "$CTID"

# --- wait for network ---------------------------------------------------------
if [ "${DRY_RUN:-0}" != "1" ]; then
    printf 'Waiting for container network'
    for _ in $(seq 1 30); do
        if pct exec "$CTID" -- getent hosts deb.debian.org >/dev/null 2>&1; then break; fi
        printf '.'; sleep 2
    done
    echo
    pct exec "$CTID" -- getent hosts deb.debian.org >/dev/null 2>&1 || {
        echo "error: container has no outbound network; check bridge/DHCP, then finish manually:" >&2
        echo "  pct enter $CTID   # then run install.sh $DOMAIN from a copy of this repo" >&2
        exit 1; }
fi

# --- copy endpoint in and install ---------------------------------------------
# Prefer the files next to this script (cloned repo); fall back to GitHub raw.
TMPD=$(mktemp -d); trap 'rm -rf "$TMPD"' EXIT
for f in train_endpoint.py install.sh; do
    if [ -f "$SRC_DIR/$f" ]; then
        cp "$SRC_DIR/$f" "$TMPD/$f"
    else
        echo "Fetching $f from $REPO_RAW (local copy not found; repo must be public for this)"
        run curl -fsSL "$REPO_RAW/$f" -o "$TMPD/$f"
    fi
done
run pct exec "$CTID" -- mkdir -p /root/event-train
run pct push "$CTID" "$TMPD/train_endpoint.py" /root/event-train/train_endpoint.py
run pct push "$CTID" "$TMPD/install.sh" /root/event-train/install.sh
run pct exec "$CTID" -- chmod +x /root/event-train/install.sh
echo "Running install.sh inside CT $CTID for $DOMAIN ..."
run pct exec "$CTID" -- /root/event-train/install.sh "$DOMAIN"

# --- report -------------------------------------------------------------------
CT_IP=""
[ "${DRY_RUN:-0}" != "1" ] && CT_IP=$(pct exec "$CTID" -- hostname -I 2>/dev/null | awk '{print $1}')
cat <<EOF

Done. CT $CTID ($CT_HOSTNAME) is up${CT_IP:+ at $CT_IP}.
EOF
[ -n "$GENERATED_PW" ] && echo "Container root password (generated, shown once): $ROOT_PASSWORD"
cat <<EOF

Remaining steps (yours):
  1. Point DNS for $DOMAIN at your public IP.
  2. Forward ports 80/443 to the container${CT_IP:+ ($CT_IP)}.
     (DHCP? Reserve that address so it does not move.)
  3. Verify: curl https://$DOMAIN/healthz   ->   ok
     Caddy fetches the Let's Encrypt certificate on first hit.
  4. Read the generated secrets and hand them to the sync job securely:
       pct exec $CTID -- cat /etc/event-train.env
EOF
