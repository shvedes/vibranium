#!/bin/bash
# Package-mode first-run integration: register packaged defaults and the
# session unit drop-in without prompting. Idempotent; files restored by the
# migration runner on failure.
# vb-side-effects: mime-defaults, unit-enable
# vb-backup: ~/.config/mimeapps.list, ~/.config/systemd/user
set -u

config_home="${XDG_CONFIG_HOME:-$HOME/.config}"
unit_dir="$config_home/systemd/user"
wants="$unit_dir/graphical-session.target.wants"
unit_file=""

if [[ -f /usr/lib/systemd/user/vibranium-shell.service ]]; then
  unit_file=/usr/lib/systemd/user/vibranium-shell.service
elif [[ -f "${VIBRANIUM:-/usr/share/vibranium}/config/systemd/user/vibranium-shell.service" ]]; then
  unit_file="${VIBRANIUM}/config/systemd/user/vibranium-shell.service"
fi
if [[ -n "$unit_file" ]]; then
  mkdir -p "$wants"
  ln -sfn "$unit_file" "$wants/vibranium-shell.service"
fi

if command -v xdg-mime >/dev/null 2>&1; then
  xdg-mime default org.vibranium.TextEditor.desktop text/plain || true
  xdg-mime default org.vibranium.TextEditor.desktop inode/x-empty || true
  xdg-mime default org.vibranium.FileManager.desktop inode/directory || true
fi
exit 0
