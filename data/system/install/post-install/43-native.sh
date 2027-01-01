#!/bin/bash

if [[ "${VB_INSTALL_MODE:-checkout}" == package ]]; then
  exit 0
fi


helpers::log::info "Building native components"

if ! "$VIBRANIUM/src/commands/vb-native" reconcile HEAD; then
  helpers::log::warn "Native component build failed. Install clang, make, pkgconf and qt6-base, then run: vb-native reconcile HEAD"
  exit 1
fi

"$VIBRANIUM/src/commands/vb-native" verify --required HEAD

# The clipboard unit is produced by the native generation, so 20-systemd runs
# before it exists. Enable it now that vb-native linked the unit and its D-Bus
# activation file; fall back to the wants link when no user manager is running.
systemctl --user daemon-reload >/dev/null 2>&1 || true
if ! systemctl --user enable vibranium-clipboard.service >/dev/null 2>&1; then
  unit_dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
  wants_dir="$unit_dir/graphical-session.target.wants"
  if [[ -e "$unit_dir/vibranium-clipboard.service" ]]; then
    mkdir -p "$wants_dir"
    ln -sf "$unit_dir/vibranium-clipboard.service" "$wants_dir/vibranium-clipboard.service"
  fi
fi
