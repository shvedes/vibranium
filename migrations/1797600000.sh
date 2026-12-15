#!/bin/bash

# Install the YouTube Music launcher on existing installs.
source_entry="${VIBRANIUM:-$HOME/.local/share/vibranium}/applications/yt-music.desktop"
apps_dir="${XDG_DATA_HOME:-$HOME/.local/share}/applications"

install -Dm644 -- "$source_entry" "$apps_dir/yt-music.desktop" || exit 1
if command -v update-desktop-database > /dev/null; then
  update-desktop-database "$apps_dir" || exit 1
fi
xdg-mime default yt-music.desktop x-scheme-handler/ytmusic
