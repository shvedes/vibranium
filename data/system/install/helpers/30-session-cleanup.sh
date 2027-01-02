#!/bin/bash
# Remove legacy checkout session files after the package transaction. Backups
# preserve user edits; package units under /usr/lib/systemd/user then apply.

cleanup_legacy_session_files() {
  local config_home="${XDG_CONFIG_HOME:-$HOME/.config}"
  local data_home="${XDG_DATA_HOME:-$HOME/.local/share}"
  local unit_dir="$config_home/systemd/user"
  local path target base dir unit dropin
  local is_legacy_unit=0
  local -a legacy_units=()
  local -a legacy_unit_names=(
    alacritty.service
    app-org.vibranium.AudioSettings.service
    app-org.vibranium.Canvas.service
    app-org.vibranium.DocumentViewer.service
    app-org.vibranium.FileManager.service
    app-org.vibranium.MediaPlayer.service
    app-org.vibranium.MpdPlayer.service
    app-org.vibranium.Paint.service
    app-org.vibranium.TextEditor.service
    app-org.vibranium.YtMusic.service
    fetch-arch-updates.service
    fetch-arch-updates.timer
    vibranium-audio.path
    vibranium-audio.service
    vibranium-equalizer.service
    vibranium-shell.service
    vibranium-update.service
    vibranium-update.timer
  )

  if [[ -d "$unit_dir" ]]; then
    while IFS= read -r -d '' path; do
      base="${path##*/}"
      if [[ -L "$path" ]]; then
        target="$(readlink -f "$path" 2> /dev/null || true)"
        [[ -n "$target" ]] || target="$(readlink "$path" 2> /dev/null || true)"
        case "$target" in
          "$HOME/.local/lib/vibranium"/* | "$HOME/.local/share/vibranium"/*)
            helpers::backup_path "$path" || true
            rm -f -- "$path"
            legacy_units+=("$base")
            ;;
        esac
      elif [[ -f "$path" ]]; then
        is_legacy_unit=0
        for unit in "${legacy_unit_names[@]}"; do
          if [[ "$base" == "$unit" ]]; then
            is_legacy_unit=1
            break
          fi
        done
        if ((is_legacy_unit)) || grep -qF \
          -e "%h/.local/lib/vibranium" -e "%h/.local/share/vibranium" \
          -e "%h/.local/bin/vibranium" -e "$HOME/.local/lib/vibranium" \
          -e "$HOME/.local/share/vibranium" -e "$HOME/.local/bin/vibranium" \
          "$path" 2> /dev/null; then
          helpers::backup_path "$path" || true
          rm -f -- "$path"
          legacy_units+=("$base")
        fi
      fi
    done < <(find "$unit_dir" -maxdepth 1 \( -type f -o -type l \) -print0 2> /dev/null)

    dropin="$unit_dir/vibranium-shell.service.d/generation.conf"
    if [[ -f "$dropin" ]] && grep -qF ".local" "$dropin" 2> /dev/null; then
      helpers::backup_path "$dropin" || true
      rm -f -- "$dropin"
      rmdir -- "$unit_dir/vibranium-shell.service.d" 2> /dev/null || true
    fi

    if ((${#legacy_units[@]} > 0)); then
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
        \( -path '*.wants/*' -o -path '*.requires/*' \) -print0 2> /dev/null)
    fi
  fi

  for dir in "$data_home/applications" "$data_home/dbus-1/services" \
    "$data_home/xdg-desktop-portal/portals"; do
    [[ -d "$dir" ]] || continue
    while IFS= read -r -d '' path; do
      target="$(readlink -f "$path" 2> /dev/null || true)"
      [[ -n "$target" ]] || target="$(readlink "$path" 2> /dev/null || true)"
      case "$target" in
        "$HOME/.local/lib/vibranium"/* | "$HOME/.local/share/vibranium"/*)
          helpers::backup_path "$path" || true
          rm -f -- "$path"
          ;;
      esac
    done < <(find "$dir" -maxdepth 1 -type l -print0 2> /dev/null)
  done

  if command -v systemctl > /dev/null 2>&1; then
    systemctl --user daemon-reload > /dev/null 2>&1 || true
  fi
}
