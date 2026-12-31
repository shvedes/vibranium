#!/bin/bash
# Retire checkout paths left in user-home Hyprland/UWSM files after the data
# homes moved under data/. Existing installs keep the old default/... targets
# in ~/.config; rewrite only entries that still carry those generated paths.
# vb-side-effects: state-files
# vb-backup: ~/.config/uwsm/env, ~/.config/hypr/hyprland.lua, ~/.config/hypr/hyprland.conf.d/animations.lua, ~/.config/vibranium/environment
set -u

if ! declare -F vb::asset >/dev/null 2>&1; then
  for _vb_asset_lib in "${VIBRANIUM:-/usr/share/vibranium}/bin/vb-lib-asset" "${VIBRANIUM:-/usr/share/vibranium}/src/commands/vb-lib-asset"; do
    if [[ -r $_vb_asset_lib ]]; then source "$_vb_asset_lib"; break; fi
  done
  if ! declare -F vb::asset >/dev/null 2>&1 && command -v vb-lib-asset >/dev/null 2>&1; then
    source vb-lib-asset
  fi
  unset _vb_asset_lib
  if ! declare -F vb::asset >/dev/null 2>&1; then
    vb::asset() { local key=$1 root=${2:-${VIBRANIUM:-/usr/share/vibranium}}; printf '%s' "$root/$key"; }
  fi
fi

: "${VIBRANIUM:=$HOME/.local/share/vibranium}"
config_home="${XDG_CONFIG_HOME:-$HOME/.config}"

hypr_root="$(vb::asset default/hypr)"
uwsm_root="$(vb::asset default/uwsm)"
if [[ "$hypr_root" != "$VIBRANIUM/default/hypr" ]]; then
  link="$config_home/hypr/hyprland.conf.d/animations.lua"
  if [[ -L "$link" ]]; then
    target="$(readlink -- "$link" 2>/dev/null || true)"
    if [[ "$target" == *"/default/hypr/animations/"* ]]; then
      name="${target##*/}"
      ln -sfn "$hypr_root/animations/$name" "$link"
    fi
  fi

  hypr_file="$config_home/hypr/hyprland.lua"
  if [[ -f "$hypr_file" ]] && ! grep -q 'data/hypr' "$hypr_file" &&
     grep -q 'vibranium_install \.\. "/default/hypr"' "$hypr_file"; then
    python3 - "$hypr_file" <<'PY'
import sys
from pathlib import Path
path = Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
old = 'vibranium_install .. "/default/hypr"'
new = ('(function() local p = vibranium_install .. "/data/hypr"; '
       'local f = io.open(p .. "/init.lua", "r"); '
       'if f then f:close(); return p end; '
       'return vibranium_install .. "/default/hypr" end)()')
if old in text:
    path.write_text(text.replace(old, new), encoding="utf-8")
PY
  fi

  env_file="$config_home/vibranium/environment"
  if [[ -f "$env_file" ]] && ! grep -q 'data/system/uwsm/gpu-env' "$env_file" &&
     grep -q 'source "$VIBRANIUM/default/uwsm/gpu-env"' "$env_file"; then
    sed -i 's|source "$VIBRANIUM/default/uwsm/gpu-env"|if [[ -r "$VIBRANIUM/data/system/uwsm/gpu-env" ]]; then source "$VIBRANIUM/data/system/uwsm/gpu-env"; elif [[ -r "$VIBRANIUM/default/uwsm/gpu-env" ]]; then source "$VIBRANIUM/default/uwsm/gpu-env"; fi|' "$env_file"
  fi
fi

link="$config_home/uwsm/env"
if [[ -L "$link" ]]; then
  target="$(readlink -- "$link" 2>/dev/null || true)"
  if [[ "$target" == *"/default/uwsm/env" && "$uwsm_root" != "$VIBRANIUM/default/uwsm" ]]; then
    ln -sfn "$uwsm_root/env" "$link"
  fi
fi
exit 0
