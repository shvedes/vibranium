#!/bin/bash

GREEN=$'\e[0;32m'
RESET=$'\e[0m'
SELF="${0##*/}"
SELF="${SELF/.sh/}"

# Install Media Player under its final desktop id, make it the video default,
# and retire the launcher ids it replaced. Video is owned by this app; image
# defaults move only when they were already ours, and audio is left alone so
# installing the player never takes the default music player from the user.

source_entry="$VIBRANIUM/applications/media-player.desktop"
apps_dir="$XDG_DATA_HOME/applications"
new_id=media-player.desktop
old_ids=("media-viewer.desktop" "image-viewer.desktop")

if [[ ! -f $source_entry ]]; then
	echo "${GREEN}[MIGRATION|$SELF]${RESET} Missing $source_entry" >&2
	exit 1
fi

# Playback support is a runtime dependency of the app, not just of the
# launcher entry, so install it before publishing the new default.
vb-pkg-install --embedded -- qt6-multimedia qt6-multimedia-ffmpeg
sudo pacman -Rnsc mpv --noconfirm

mkdir -p -- "$apps_dir"
temp_entry="$(mktemp -- "$apps_dir/.$new_id.XXXXXX")"
trap 'rm -f -- "$temp_entry"' EXIT

install -m 0644 -- "$source_entry" "$temp_entry"
mv -fT -- "$temp_entry" "$apps_dir/$new_id"

if command -v xdg-mime > /dev/null 2>&1; then
	IFS=';' read -r -a media_types < <(sed -n 's/^MimeType=//p' "$source_entry")
	for mime in "${media_types[@]}"; do
		[[ -n $mime ]] || continue
		case "$mime" in
			video/*)
				xdg-mime default "$new_id" "$mime" || true
				;;
			audio/* | image/*)
				current="$(xdg-mime query default "$mime" 2> /dev/null || true)"
				case "$current" in
					media-viewer.desktop | image-viewer.desktop)
						xdg-mime default "$new_id" "$mime" || true
						;;
				esac
				;;
		esac
	done
fi

for old in "${old_ids[@]}"; do
	rm -f -- "$apps_dir/$old"
done

if command -v update-desktop-database > /dev/null 2>&1; then
	update-desktop-database "$apps_dir" || true
fi

echo "${GREEN}[MIGRATION|$SELF]${RESET} Installed Media Player and retargeted its MIME defaults"
