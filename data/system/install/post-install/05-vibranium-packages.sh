#!/bin/bash

if [[ "${VB_INSTALL_MODE:-checkout}" != package ]]; then
  exit 0
fi

helpers::log::info "Building local Vibranium packages"

packages_dir="${XDG_CACHE_HOME:-$HOME/.cache}/vibranium/packages"
artifacts_cache="${XDG_CACHE_HOME:-$HOME/.cache}/vibranium/package-artifacts"
build_log="${XDG_CACHE_HOME:-$HOME/.cache}/vibranium/package-build.log"
mkdir -p "$packages_dir" "$artifacts_cache"
rm -rf -- "$packages_dir"
mkdir -p "$packages_dir"
export VB_THEMES_DIR="${VIBRANIUM:?}/themes"
export XDG_CACHE_HOME="${XDG_CACHE_HOME:-$HOME/.cache}"

if [[ ! -f "$VB_THEMES_DIR/THEME_FORMAT" ]]; then
  helpers::log::error "Pinned themes are missing under $VB_THEMES_DIR"
  exit 1
fi
if ! python3 "$VIBRANIUM/tools/package/build.py" \
    --root "$VIBRANIUM" --out "$packages_dir" \
    --artifacts-cache "$artifacts_cache" --prepare-artifacts \
    > "$build_log" 2>&1; then
  tail -100 "$build_log" >&2
  helpers::log::error "Vibranium package build failed; full log: $build_log"
  exit 1
fi

mapfile -t built < <(find "$packages_dir" -maxdepth 1 -type f -name 'vibranium*.pkg.tar.zst' | LC_ALL=C sort)
if (( ${#built[@]} == 0 )); then
  helpers::log::error "No Vibranium packages were produced; see $build_log"
  exit 1
fi

helpers::log::info "Installing ${#built[@]} local Vibranium packages with pacman"
pacman_args=(-U --noconfirm)
if pacman -Q vibranium-daemon >/dev/null 2>&1 || pacman -Q vibranium-shell >/dev/null 2>&1; then
  pacman_args+=(--ask=4)
fi
if ! sudo pacman "${pacman_args[@]}" "${built[@]}"; then
  helpers::log::error "pacman could not install the local Vibranium packages"
  exit 1
fi

helpers::log::info "Setting up the user session from package files"
cleanup_legacy_session_files
if ! env -u VIBRANIUM -u VIBRANIUM_PATH \
    -u VIBRANIUM_NATIVE_ROOT -u VIBRANIUM_NATIVE_CACHE -u VIBRANIUM_NATIVE_STATE \
    VB_SETUP_FRESH="${VB_INSTALL_FRESH:-}" VB_SETUP_TAKEOVER=1 \
    /usr/bin/vb-setup install; then
  helpers::log::error "vb-setup install failed after the package transaction"
  exit 1
fi

case "${VB_INSTALL_CHANNEL:-release}" in
  release|upstream)
    mkdir -p "$VIBRANIUM_STATE"
    printf '%s\n' "$VB_INSTALL_CHANNEL" > "$VIBRANIUM_STATE/.package-channel.$$"
    mv -f "$VIBRANIUM_STATE/.package-channel.$$" "$VIBRANIUM_STATE/package-channel"
    prepare_package_source_cache
    ;;
  branch)
    # Named branches are developer state, not package update channels.
    ;;
esac
