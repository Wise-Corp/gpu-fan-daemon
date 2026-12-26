#!/usr/bin/env bash
#
# Install gpu-fan-daemon on a Proxmox host. Run as root.
#
# This script installs the two daemons + systemd units, creates the (secret)
# iLO credentials file, and loads the vhost_vsock kernel module the decider
# needs. It contains NO credentials — it reads them from the environment:
#
#   ILO_ADDR=... ILO_USER=... ILO_PASS=... ./install.sh
#
# (If you already have /etc/gpu-fan/ilo.env, that file is left untouched.)
#
# NOTE: this only sets up the HOST side. Each passthrough guest still needs
# its vsock device added before the decider can read its temperature — see
# the docs (README.md), "Per-guest vsock device".

set -euo pipefail

[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 1; }

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SBIN=/usr/local/sbin
ENVDIR=/etc/gpu-fan

# 1. daemons
install -m 0755 "$HERE/gpu-fan-setter"  "$SBIN/gpu-fan-setter"
install -m 0755 "$HERE/gpu-fan-decider" "$SBIN/gpu-fan-decider"

# 2. systemd units
install -m 0644 "$HERE/gpu-fan-setter.service"  /etc/systemd/system/
install -m 0644 "$HERE/gpu-fan-decider.service" /etc/systemd/system/

# 3. iLO credentials (only if not already present, and only if provided)
mkdir -p "$ENVDIR"
if [ ! -f "$ENVDIR/ilo.env" ]; then
    if [ -n "${ILO_ADDR:-}" ] && [ -n "${ILO_USER:-}" ] && [ -n "${ILO_PASS:-}" ]; then
        umask 077
        printf 'ILO_ADDR=%s\nILO_USER=%s\nILO_PASS=%s\n' \
            "$ILO_ADDR" "$ILO_USER" "$ILO_PASS" > "$ENVDIR/ilo.env"
        echo "wrote $ENVDIR/ilo.env (from env)"
    else
        echo "NOTE: no ILO_* in env — create $ENVDIR/ilo.env yourself (chmod 600)." >&2
    fi
fi
chmod 600 "$ENVDIR/ilo.env" 2>/dev/null || true

# 4. vhost_vsock module (host side of the vsock channel), persistent
modprobe vhost_vsock
echo vhost_vsock > /etc/modules-load.d/gpu-fan-vsock.conf

# 5. go
systemctl daemon-reload
systemctl enable --now gpu-fan-setter
systemctl enable --now gpu-fan-decider

echo "done. status:"
systemctl --no-pager --lines=0 status gpu-fan-setter gpu-fan-decider || true
