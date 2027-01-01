#!/bin/bash

if [[ "${VB_INSTALL_MODE:-checkout}" == package ]]; then
  exit 0
fi


helpers::log::info "Selecting the FileChooser portal backend"

if [[ -f "$VIBRANIUM/src/commands/vb-lib-core" ]]; then
  # shellcheck source=/dev/null
  source "$VIBRANIUM/src/commands/vb-lib-core"
  if declare -F vb::portal_backend_enable >/dev/null 2>&1; then
    if vb::portal_backend_enable; then
      helpers::log::info "Configured the Vibranium FileChooser portal backend"
    else
      helpers::log::warn "Could not configure the FileChooser portal backend"
    fi
  fi
fi

if systemctl --user is-active --quiet xdg-desktop-portal.service 2>/dev/null; then
  systemctl --user restart xdg-desktop-portal.service 2>/dev/null || true
fi
