#!/bin/bash

# wshift runs as a user unit. The unit is enabled at install time, so this hook
# reconciles it with the stored Night Light option: a disabled feature must not
# leave a daemon running, and an enabled one is started even if an earlier
# session restored the unit to disabled. The start is also a fallback for a
# session that came up without the unit.

if [[ "${CHASSIS_TYPE:-}" == vm ]]; then
  exit 0
fi

settings="${XDG_CONFIG_HOME:-$HOME/.config}/vibranium/settings.json"
enabled=false

if [[ -f "$settings" ]]; then
  enabled="$(jq -r 'if .shell.nightLight.enabled == true then "true" else "false" end' \
    "$settings" 2> /dev/null || printf 'false')"
fi

if [[ "$enabled" != true ]]; then
  systemctl --user disable --now wshift > /dev/null 2>&1 || true
  exit 0
fi

systemctl --user enable --now wshift > /dev/null 2>&1 || true
vb-cmd-nightshift --apply > /dev/null 2>&1 || true
