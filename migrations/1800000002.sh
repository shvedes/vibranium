#!/bin/bash
# Retire the saved selection of the removed Tyrian theme.
# vb-side-effects: state-files
# vb-backup: ~/.local/state/vibranium/theme.name
set -u
state_dir="${VIBRANIUM_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/vibranium}"
name_file="$state_dir/theme.name"
[[ -f "$name_file" ]] || exit 0
IFS= read -r theme < "$name_file" || true
[ "${theme,,}" = "tyrian" ] || exit 0
user_themes="${XDG_CONFIG_HOME:-$HOME/.config}/vibranium/themes"
if [[ -d "$user_themes/$theme" && ! -e "$user_themes/$theme/.uninstalled" ]]; then
  exit 0
fi
printf 'vibranium\n' > "$name_file"
