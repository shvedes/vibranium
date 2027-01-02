#!/bin/bash

helpers::log::info "Applying default theme"

THEME_DIR="$HOME/.local/state/vibranium/theme"
mkdir -p "$THEME_DIR"

mkdir -p "$HOME/.config/btop/themes"
helpers::symlink "$HOME/.local/state/vibranium/theme/btop.theme" \
	"$HOME/.config/btop/themes/vibranium.theme"

_apply_gsettings() {
	local key=$1 value=$2
	if [[ -n ${DBUS_SESSION_BUS_ADDRESS:-} ]]; then
		gsettings set org.gnome.desktop.interface "$key" "$value"
	elif command -v dbus-run-session > /dev/null 2>&1; then
		# In a TTY install there is no session bus: plain gsettings silently
		# writes to the memory backend and loses the value. Run it against a
		# temporary bus so dconf stores it for the graphical session.
		GIO_USE_VFS=local dbus-run-session -- gsettings set org.gnome.desktop.interface "$key" "$value" \
			> /dev/null 2>&1 || helpers::log::warn "Could not apply gsettings $key"
	else
		gsettings set org.gnome.desktop.interface "$key" "$value" ||
			helpers::log::warn "Could not apply gsettings $key"
	fi
}

_apply_gsettings icon-theme "Papirus-Dark"
_apply_gsettings font-name "JetBrains Mono 10"

mkdir -p ~/.config/gtk-3.0
printf '* {\n\tborder-radius: 0;\n}\n\n@import "colors.css";' |
	helpers::write_file ~/.config/gtk-3.0/gtk.css

helpers::sed "$HOME/.config/qt5ct/qt5ct.conf" "s/user/$USER/"
helpers::sed "$HOME/.config/qt6ct/qt6ct.conf" "s/user/$USER/"

if [[ "${VB_INSTALL_MODE:-checkout}" == package ]]; then
	hypr_animation="/usr/share/vibranium/default/hypr/animations/fast.lua"
else
	hypr_animation="$VIBRANIUM/data/hypr/animations/fast.lua"
fi
helpers::symlink "$hypr_animation" \
	"$HOME/.config/hypr/hyprland.conf.d/animations.lua"

CHROME_FOLDER="/etc/chromium/policies/managed"
CHROME_COLORS="$CHROME_FOLDER/color.json"
BROWSER_COLORS_FILES=("$CHROME_COLORS")

sudo mkdir -p "$CHROME_FOLDER"
sudo chown -R "$USER:$USER" "$CHROME_FOLDER"

if command -v brave > /dev/null; then
	BRAVE_FOLDER="/etc/brave/policies/managed"
	BRAVE_COLORS="$BRAVE_FOLDER/color.json"

	sudo mkdir -p "$BRAVE_FOLDER"
	sudo chown -R "$USER:$USER" "$BRAVE_FOLDER"

	BROWSER_COLORS_FILES+=("$BRAVE_COLORS")
fi

for file in "${BROWSER_COLORS_FILES[@]}"; do
	helpers::backup_path "$file"
	printf '{ "BrowserThemeColor": "#141414" }\n' | sudo tee "$file"
	sudo chown "$USER:$USER" "$file"
done

mkdir -p "$HOME/.local/state/vibranium"
printf '{"theme": "Adwaita", "size": 24}\n' > "$HOME/.local/state/vibranium/cursor-theme.json"
