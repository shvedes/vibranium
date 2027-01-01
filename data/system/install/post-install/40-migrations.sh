#!/bin/bash

if [[ "${VB_INSTALL_MODE:-checkout}" == package ]]; then
  exit 0
fi


VIBRANIUM="$HOME/.local/share/vibranium"
STATE_DIR="$HOME/.local/state/vibranium/migrations"
MIGRATIONS_DIR="$VIBRANIUM/migrations"

helpers::log::info "Setting up migrations"
mkdir -p "$STATE_DIR"

if [[ -x "$VIBRANIUM/src/commands/vb-update-migrate" ]]; then
  VIBRANIUM="$VIBRANIUM" VIBRANIUM_STATE="$HOME/.local/state/vibranium"     "$VIBRANIUM/src/commands/vb-update-migrate" --seed >/dev/null 2>&1 || true
else
  for file in "$MIGRATIONS_DIR"/*.sh; do
    : > "$STATE_DIR"/"${file##*/}"
  done
fi
