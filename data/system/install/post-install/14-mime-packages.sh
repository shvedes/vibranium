#!/bin/bash

helpers::log::info "Installing file type packages"

data_dir="${XDG_DATA_HOME:-$HOME/.local/share}"
mkdir -p "$data_dir/mime/packages"

for pkg in "$VIBRANIUM"/data/skel/applications/*.xml; do
  [[ -e "$pkg" ]] || continue
  helpers::copy "$pkg" "$data_dir/mime/packages/${pkg##*/}"
done

if command -v update-mime-database >/dev/null 2>&1; then
  update-mime-database "$data_dir/mime"
fi

if command -v update-desktop-database >/dev/null 2>&1; then
  update-desktop-database "$data_dir/applications"
fi

if command -v xdg-mime >/dev/null 2>&1; then
  xdg-mime default canvas.desktop application/x-vibranium-canvas
fi
