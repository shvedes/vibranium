#!/bin/bash
# Run one package lifecycle scenario in a disposable, network-isolated
# container with a writable rootfs (pacman needs to write /usr and
# /var/lib/pacman). The host is never modified.
# Usage: container.sh <packages-dir> <scenario>
set -euo pipefail
packages_dir="${1:?packages directory required}"
scenario="${2:?scenario required}"
image="${VB_PACKAGE_CONTAINER_IMAGE:-vibranium-ci-deps:ci}"
runtime=""
for candidate in podman docker; do
  command -v "$candidate" >/dev/null 2>&1 || continue
  "$candidate" image inspect "$image" >/dev/null 2>&1 || continue
  runtime="$candidate"; break
done
if [[ -z $runtime ]]; then
  if ! command -v podman >/dev/null 2>&1 && ! command -v docker >/dev/null 2>&1; then
    echo "package container runtime unavailable" >&2
    exit 77
  fi
  echo "container image missing: $image (load it into podman or docker)" >&2
  exit 1
fi
if [[ ! -d $packages_dir ]]; then
  echo "packages directory missing: $packages_dir" >&2
  exit 77
fi
case "$scenario" in fresh|upgrade|from-generation|remove|migrate|first-login|rollback)
  ;;
  *) echo "unknown package scenario: $scenario" >&2; exit 2 ;;
esac
script="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/scenario.sh"
# --user 0:0 maps to the rootless container root. A small capability set is
# needed for pacman's chown/dac operations; the container is still networkless,
# no-new-privileges and private from the host package database.
exec "$runtime" run --rm --pull=never --user 0:0 --network none \
  --cap-drop ALL --cap-add CHOWN --cap-add DAC_OVERRIDE --cap-add FOWNER \
  --cap-add SETUID --cap-add SETGID --security-opt no-new-privileges:true \
  --tmpfs /run --tmpfs /tmp \
  -v "$(cd "$packages_dir" && pwd):/packages:ro" \
  -v "$script:/scenario.sh:ro" \
  -e "VB_SCENARIO=$scenario" "$image" /bin/bash /scenario.sh
