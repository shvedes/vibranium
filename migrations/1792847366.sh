#!/bin/bash

GREEN=$'\e[0;32m'
RESET=$'\e[0m'
SELF="${0##*/}"
SELF="${SELF/.sh/}"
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


# Older installs copied custom entries unconditionally, so a tool that is
# not installed leaves a stale desktop file behind. The launcher honors
# TryExec and hides it, but the applications directory should not carry the
# dead copy either: reconcile each entry, removing it when the backing
# executable is missing and installing it when present. Fresh installs are
# gated in data/system/install/post-install/00-configs.sh; this covers installs that
# already copied them, and backfills entries for tools the user installed
# afterwards. Idempotent: safe to re-run.
data_dir="${XDG_DATA_HOME:-$HOME/.local/share}"
apps_source="$(vb::asset applications)"

_tryexec_present() {
  [[ -z "$1" ]] && return 0
  command -v "$1" > /dev/null && return 0
  [[ -x "$VIBRANIUM/src/commands/$1" ]] && return 0
  return 1
}

for entry in "$apps_source"/custom/*.desktop; do
  [[ -e "$entry" ]] || continue
  base="${entry##*/}"
  tryexec="$(sed -n 's/^TryExec=//p' "$entry" | head -n1)"
  if ! _tryexec_present "$tryexec"; then
    if [[ -e "$data_dir/applications/$base" ]]; then
      echo "${GREEN}[MIGRATION|$SELF]${RESET} Removing stale $base ($tryexec not installed)"
      rm -f "$data_dir/applications/$base"
    fi
    continue
  fi
  if [[ ! -e "$data_dir/applications/$base" ]] || [[ "$entry" -nt "$data_dir/applications/$base" ]]; then
    echo "${GREEN}[MIGRATION|$SELF]${RESET} Installing $base"
    mkdir -p "$data_dir/applications"
    cp -a --no-preserve=ownership "$entry" "$data_dir/applications/$base"
  fi
done

# Fresh clones always carry the xfce4-about NoDisplay override now; installs
# from before it was tracked still show the system entry.
if [[ ! -e "$data_dir/applications/xfce4-about.desktop" ]]; then
  echo "${GREEN}[MIGRATION|$SELF]${RESET} Hiding xfce4-about"
  mkdir -p "$data_dir/applications"
  cp -a --no-preserve=ownership \
    "$apps_source/hidden/xfce4-about.desktop" \
    "$data_dir/applications/xfce4-about.desktop"
fi
