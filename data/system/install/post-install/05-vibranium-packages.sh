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
if ! sudo pacman -U --noconfirm "${built[@]}"; then
  helpers::log::error "pacman could not install the local Vibranium packages"
  exit 1
fi

cleanup_legacy_session_files() {
  local config_home="${XDG_CONFIG_HOME:-$HOME/.config}"
  local data_home="${XDG_DATA_HOME:-$HOME/.local/share}"
  local unit_dir="$config_home/systemd/user"
  local path target base dir unit dropin
  local -a legacy_units=()

  if [[ -d "$unit_dir" ]]; then
    while IFS= read -r -d '' path; do
      base="${path##*/}"
      if [[ -L "$path" ]]; then
        target="$(readlink -f "$path" 2>/dev/null || true)"
        [[ -n "$target" ]] || target="$(readlink "$path" 2>/dev/null || true)"
        case "$target" in
          "$HOME/.local/lib/vibranium"/*|"$HOME/.local/share/vibranium"/*)
            helpers::backup_path "$path" || true
            rm -f -- "$path"
            legacy_units+=("$base")
            ;;
        esac
      elif [[ -f "$path" ]] && grep -qF \
          -e "%h/.local/lib/vibranium" -e "%h/.local/share/vibranium" \
          -e "%h/.local/bin/vibranium" -e "$HOME/.local/lib/vibranium" \
          -e "$HOME/.local/share/vibranium" -e "$HOME/.local/bin/vibranium" \
          "$path" 2>/dev/null; then
        helpers::backup_path "$path" || true
        rm -f -- "$path"
        legacy_units+=("$base")
      fi
    done < <(find "$unit_dir" -maxdepth 1 \( -type f -o -type l \) -print0 2>/dev/null)

    dropin="$unit_dir/vibranium-shell.service.d/generation.conf"
    if [[ -f "$dropin" ]] && grep -qF ".local" "$dropin" 2>/dev/null; then
      helpers::backup_path "$dropin" || true
      rm -f -- "$dropin"
      rmdir -- "$unit_dir/vibranium-shell.service.d" 2>/dev/null || true
    fi

    if (( ${#legacy_units[@]} > 0 )); then
      while IFS= read -r -d '' path; do
        base="${path##*/}"
        for unit in "${legacy_units[@]}"; do
          if [[ "$base" == "$unit" ]]; then
            helpers::backup_path "$path" || true
            rm -f -- "$path"
            break
          fi
        done
      done < <(find "$unit_dir" -mindepth 2 -maxdepth 2 -type l \
        \( -path '*.wants/*' -o -path '*.requires/*' \) -print0 2>/dev/null)
    fi
  fi

  for dir in "$data_home/applications" "$data_home/dbus-1/services" \
    "$data_home/xdg-desktop-portal/portals"; do
    [[ -d "$dir" ]] || continue
    while IFS= read -r -d '' path; do
      target="$(readlink -f "$path" 2>/dev/null || true)"
      [[ -n "$target" ]] || target="$(readlink "$path" 2>/dev/null || true)"
      case "$target" in
        "$HOME/.local/lib/vibranium"/*|"$HOME/.local/share/vibranium"/*)
          helpers::backup_path "$path" || true
          rm -f -- "$path"
          ;;
      esac
    done < <(find "$dir" -maxdepth 1 -type l -print0 2>/dev/null)
  done

  if command -v systemctl >/dev/null 2>&1; then
    systemctl --user daemon-reload >/dev/null 2>&1 || true
  fi
}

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
    source_cache="${XDG_CACHE_HOME:-$HOME/.cache}/vibranium/source"
    mkdir -p "$source_cache"
    if [[ ! -d "$source_cache/.git" ]]; then
      git -C "$source_cache" init -q
    fi
    repo_url="${VB_INSTALL_REPO_URL:-https://github.com/shvedes/vibranium}"
    if git -C "$source_cache" remote get-url origin >/dev/null 2>&1; then
      git -C "$source_cache" remote set-url origin "$repo_url"
    else
      git -C "$source_cache" remote add origin "$repo_url"
    fi
    ;;
  branch)
    # Named branches are developer state, not package update channels.
    ;;
esac
