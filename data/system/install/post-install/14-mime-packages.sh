#!/bin/bash

if [[ "${VB_INSTALL_MODE:-checkout}" == package ]]; then
  exit 0
fi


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
