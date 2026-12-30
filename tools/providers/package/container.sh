#!/bin/bash
# Run one package lifecycle scenario in a disposable, network-isolated container.
# Usage: container.sh <packages-dir> <fresh|upgrade|from-generation|remove>
set -euo pipefail
packages_dir="$1"
scenario="$2"
image="${VB_PACKAGE_CONTAINER_IMAGE:-vibranium-ci-deps:ci}"
runtime=""
for candidate in podman docker; do
  if command -v "$candidate" >/dev/null 2>&1; then runtime="$candidate"; break; fi
done
if [[ -z $runtime ]]; then
  echo "package container runtime unavailable" >&2
  exit 77
fi
if [[ ! -d $packages_dir ]]; then
  echo "packages directory missing: $packages_dir" >&2
  exit 77
fi
case "$scenario" in fresh|upgrade|from-generation|remove) ;; *)
  echo "unknown package scenario: $scenario" >&2; exit 2 ;;
esac
exec "$runtime" run --rm --pull=never --network none --cap-drop ALL \
  --security-opt no-new-privileges --read-only --tmpfs /run --tmpfs /tmp \
  -v "$(cd "$packages_dir" && pwd):/packages:ro" \
  -e "VB_SCENARIO=$scenario" "$image" /bin/bash -euo pipefail -c '
pkgs=(/packages/*.pkg.tar.zst)
[[ -e "${pkgs[0]}" ]] || { echo "no packages mounted" >&2; exit 1; }
names=()
for p in "${pkgs[@]}"; do
  n=$(bsdtar -xOf "$p" .PKGINFO | sed -n "s/^pkgname = //p" | head -n1)
  [[ -n "$n" ]] || { echo "cannot read package name: $p" >&2; exit 1; }
  names+=("$n")
done
case "$VB_SCENARIO" in
  fresh|from-generation)
    pacman -U --noconfirm --needed "${pkgs[@]}"
    for n in "${names[@]}"; do pacman -Q "$n" >/dev/null; done
    if [[ "$VB_SCENARIO" == "from-generation" ]]; then
      command -v vb-shell >/dev/null
      pacman -Qkk "${names[@]}" >/dev/null
    fi
    ;;
  upgrade)
    pacman -U --noconfirm --needed "${pkgs[@]}"
    pacman -U --noconfirm "${pkgs[@]}"
    for n in "${names[@]}"; do pacman -Q "$n" >/dev/null; done
    ;;
  remove)
    pacman -U --noconfirm --needed "${pkgs[@]}"
    pacman -Rns --noconfirm "${names[@]}"
    for n in "${names[@]}"; do ! pacman -Q "$n" >/dev/null 2>&1; done
    ;;
esac
' "$@"
