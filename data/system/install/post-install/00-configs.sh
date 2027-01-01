#!/bin/bash

if [[ "${VB_INSTALL_MODE:-checkout}" == package ]]; then
  exit 0
fi


helpers::log::info "Copying configs"

# Earlier installs symlinked the generated theme spec here. The nvim config now
# ships a real theme.lua that reads the generated file, so drop the stale link
# before copying or cp -aT writes through it into the theme state directory.
if [[ -L "$HOME/.config/nvim/lua/plugins/theme.lua" ]]; then
	rm -f "$HOME/.config/nvim/lua/plugins/theme.lua"
fi

mkdir -p "$HOME/.local/bin"
mkdir -p "$HOME/.local/state/vibranium"
apps_dir="$HOME/.local/share/applications"
mkdir -p "$apps_dir"

for entry in "$VIBRANIUM"/data/skel/config/*; do
	[[ -e "$entry" ]] || continue
	helpers::copy "$entry" "$HOME/.config/${entry##*/}"
done

for entry in "$VIBRANIUM"/data/skel/config/.*; do
	base="${entry##*/}"
	[[ "$base" == "." || "$base" == ".." ]] && continue
	helpers::copy "$entry" "$HOME/$base"
done

mkdir -p "$HOME/.config/systemd/user"
for entry in "$VIBRANIUM"/data/system/systemd/user/*; do
	[[ -e "$entry" ]] || continue
	helpers::copy "$entry" "$HOME/.config/systemd/user/${entry##*/}"
done

for entry in "$VIBRANIUM"/data/system/extras/local/bin/*; do
	[[ -e "$entry" ]] || continue
	helpers::copy "$entry" "$HOME/.local/bin/${entry##*/}"
done

for entry in "$VIBRANIUM"/data/skel/applications/*.desktop; do
	[[ -e "$entry" ]] || continue
	helpers::copy "$entry" "$apps_dir/${entry##*/}"
done

# Custom entries install unconditionally; TryExec names the backing
# executable, so the entry is ready once the tool is installed and the
# launcher hides it until then.
for entry in "$VIBRANIUM"/data/skel/applications/custom/*.desktop; do
	[[ -e "$entry" ]] || continue
	helpers::copy "$entry" "$apps_dir/${entry##*/}"
done

for entry in "$VIBRANIUM"/data/skel/applications/hidden/*.desktop; do
	[[ -e "$entry" ]] || continue
	helpers::copy "$entry" "$apps_dir/${entry##*/}"
done
