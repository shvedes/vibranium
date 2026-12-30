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

explicit_mime_default() {
  local mime=$1 config_home data_home file
  config_home="${XDG_CONFIG_HOME:-$HOME/.config}"
  data_home="${XDG_DATA_HOME:-$HOME/.local/share}"
  for file in "$config_home/mimeapps.list" "$data_home/applications/mimeapps.list"; do
    [[ -f "$file" ]] || continue
    if awk -v mime="$mime" '
      /^[[:space:]]*\[/ {
        section = $0
        sub(/^[[:space:]]*/, "", section)
        sub(/[[:space:]]*$/, "", section)
        next
      }
      section == "[Default Applications]" {
        line = $0
        sub(/^[[:space:]]*/, "", line)
        if (line ~ /^[#;]/) next
        eq = index(line, "=")
        if (eq > 0) {
          key = substr(line, 1, eq - 1)
          sub(/[[:space:]]+$/, "", key)
          if (key == mime) { found = 1; exit }
        }
      }
      END { exit !found }
    ' "$file"; then
      return 0
    fi
  done
  return 1
}

if command -v xdg-mime >/dev/null 2>&1; then
  explicit_mime_default text/plain \
    || xdg-mime default org.vibranium.TextEditor.desktop text/plain || true
  explicit_mime_default inode/x-empty \
    || xdg-mime default org.vibranium.TextEditor.desktop inode/x-empty || true
  explicit_mime_default inode/directory \
    || xdg-mime default org.vibranium.FileManager.desktop inode/directory || true
fi
exit 0
