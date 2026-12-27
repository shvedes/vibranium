#!/bin/bash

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

for entry in "$VIBRANIUM"/config/*; do
	[[ -e "$entry" ]] || continue
	helpers::copy "$entry" "$HOME/.config/${entry##*/}"
done

for entry in "$VIBRANIUM"/config/.*; do
	base="${entry##*/}"
	[[ "$base" == "." || "$base" == ".." ]] && continue
	helpers::copy "$entry" "$HOME/$base"
done

for entry in "$VIBRANIUM"/extras/local/bin/*; do
	[[ -e "$entry" ]] || continue
	helpers::copy "$entry" "$HOME/.local/bin/${entry##*/}"
done

for entry in "$VIBRANIUM"/applications/*.desktop; do
	[[ -e "$entry" ]] || continue
	helpers::copy "$entry" "$apps_dir/${entry##*/}"
done

# Custom entries install unconditionally; TryExec names the backing
# executable, so the entry is ready once the tool is installed and the
# launcher hides it until then.
for entry in "$VIBRANIUM"/applications/custom/*.desktop; do
	[[ -e "$entry" ]] || continue
	helpers::copy "$entry" "$apps_dir/${entry##*/}"
done

for entry in "$VIBRANIUM"/applications/hidden/*.desktop; do
	[[ -e "$entry" ]] || continue
	helpers::copy "$entry" "$apps_dir/${entry##*/}"
done

# Virtual GPUs are on Chromium's blocklist for a reason: forced onto vmwgfx it
# submits a buffer Hyprland rejects, and crashes at startup.
if [[ "$CHASSIS_TYPE" == vm ]]; then
	sed -i '/^--ignore-gpu-blocklist$/d' "$HOME/.config/chromium-flags.conf"
fi
