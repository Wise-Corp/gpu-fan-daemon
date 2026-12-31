#!/usr/bin/env bash
#
# Build gpu-fan-daemon_<version>_all.deb with plain dpkg-deb --build.
# No debhelper / dpkg-dev needed. Sources are taken from this script's own
# directory (the two daemons, the two units, the env example, and debian/).
#
#   ./build-deb.sh [version] [output-dir]
#
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VERSION="${1:-1.0.0}"
OUT="${2:-$HERE}"
PKG="gpu-fan-daemon_${VERSION}_all"

command -v dpkg-deb >/dev/null 2>&1 || { echo "dpkg-deb not found" >&2; exit 1; }

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

mkdir -p "$STAGE/DEBIAN" \
         "$STAGE/usr/local/sbin" \
         "$STAGE/etc/systemd/system" \
         "$STAGE/etc/gpu-fan"

# scripts -> /usr/local/sbin (executable: systemd runs them directly)
install -m 0755 "$HERE/gpu-fan-decider" "$STAGE/usr/local/sbin/gpu-fan-decider"
install -m 0755 "$HERE/gpu-fan-setter"  "$STAGE/usr/local/sbin/gpu-fan-setter"

# systemd units -> /etc/systemd/system
install -m 0644 "$HERE/gpu-fan-decider.service" "$STAGE/etc/systemd/system/"
install -m 0644 "$HERE/gpu-fan-setter.service"  "$STAGE/etc/systemd/system/"

# example credentials template (the real ilo.env is created by postinst)
install -m 0644 "$HERE/ilo.env.example" "$STAGE/etc/gpu-fan/ilo.env.example"

# control + maintainer script
install -m 0644 "$HERE/debian/control"  "$STAGE/DEBIAN/control"
install -m 0755 "$HERE/debian/postinst" "$STAGE/DEBIAN/postinst"

mkdir -p "$OUT"
chmod 0755 "$STAGE"  # avoid a 0700 root-dir entry in the archive
dpkg-deb --build --root-owner-group "$STAGE" "$OUT/$PKG.deb"
echo "built $OUT/$PKG.deb"
