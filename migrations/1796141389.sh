#!/bin/bash
#
# Install the equalizer's persistent user unit, its bundled presets, and the
# shell's built-in app launcher entries. The filter used to be a child of
# vibranium-shell, so every shell restart tore vibranium_eq out of PipeWire and
# players such as Spotify paused when their streams moved back to hardware.
# Fresh installs copy and enable this unit from install/post-install; existing
# installs need the file in their user systemd directory and the enablement
# link. Presets are merged without replacing files the user already has.
# Idempotent: safe to re-run.

set -u

GREEN=$'\e[0;32m'
RESET=$'\e[0m'
SELF="${0##*/}"
SELF="${SELF/.sh/}"

: "${VIBRANIUM:=$HOME/.local/share/vibranium}"

config_home="${XDG_CONFIG_HOME:-$HOME/.config}"
unit_dir="$config_home/systemd/user"
source_unit="$VIBRANIUM/config/systemd/user/vibranium-equalizer.service"
source_presets="$VIBRANIUM/config/vibranium/equalizer"
preset_dir="$config_home/vibranium/equalizer"

# The installer copies the whole config tree on a fresh install. Existing
# installs reach the same directory through this migration; -n keeps a curve
# the user has already saved under a bundled preset's name.
if [[ -d $source_presets ]]; then
	mkdir -p "$preset_dir" || exit 1
	cp -an --no-preserve=ownership "$source_presets"/. "$preset_dir"/ || exit 1
fi

if [[ ! -f $source_unit ]]; then
	echo "${GREEN}[MIGRATION|$SELF]${RESET} Missing $source_unit" >&2
	exit 1
fi

mkdir -p "$unit_dir" || exit 1
cp -a --no-preserve=ownership \
	"$source_unit" \
	"$unit_dir/vibranium-equalizer.service" || exit 1

systemctl --user daemon-reload || true
if enable_output="$(systemctl -q --user enable vibranium-equalizer.service 2>&1)"; then
	echo "${GREEN}[MIGRATION|$SELF]${RESET} Installed and enabled vibranium-equalizer.service"
else
	# A shell from before this migration still owns a transient unit with the
	# same name, so systemd refuses to enable the installed file while that unit
	# is loaded. The session's enablement link is the same fact `enable` would
	# write, and it is picked up on the next login, when the transient unit is
	# gone. Write it directly instead of matching systemd's localized error text:
	# any other enable failure is reported by the link attempt itself.
	wants_dir="$unit_dir/graphical-session.target.wants"
	mkdir -p "$wants_dir" || exit 1
	if ! ln -sf "$unit_dir/vibranium-equalizer.service" \
		"$wants_dir/vibranium-equalizer.service"; then
		echo "${GREEN}[MIGRATION|$SELF]${RESET} Could not enable vibranium-equalizer.service: $enable_output" >&2
		exit 1
	fi
	systemctl -q --user daemon-reload || true
	echo "${GREEN}[MIGRATION|$SELF]${RESET} Installed vibranium-equalizer.service and linked it into graphical-session.target"
fi

# The media player and Audio Settings are shell apps, but their launcher
# entries still belong on disk: the media entry owns the MIME associations and
# both ids are used by the app launcher. Fresh installs copy
# applications/*.desktop; existing installs get the same files here. The old
# hand-installed copies used filenames with spaces, which made the desktop id
# "Image Viewer.desktop" and left the intended image-viewer.desktop MIME
# defaults pointing at no entry.
data_dir="${XDG_DATA_HOME:-$HOME/.local/share}"
apps_dir="$data_dir/applications"
source_apps="$VIBRANIUM/applications"
image_entry="$source_apps/image-viewer.desktop"
# Later migrations change the desktop ID. Keep this step runnable on upgrades
# that still have older migrations pending, including the current source name.
if [[ ! -f "$image_entry" ]]; then
	image_entry="$source_apps/media-viewer.desktop"
fi
if [[ ! -f "$image_entry" ]]; then
	image_entry="$source_apps/media-player.desktop"
fi

mkdir -p "$apps_dir" || exit 1

# Validate every source before removing anything: a partial install must not
# leave the user with neither the old entry nor the new one.
for entry in "$image_entry" "$source_apps/audio-settings.desktop"; do
	if [[ ! -f "$entry" ]]; then
		echo "${GREEN}[MIGRATION|$SELF]${RESET} Missing $entry" >&2
		exit 1
	fi
done

cp -a --no-preserve=ownership "$image_entry" "$apps_dir/image-viewer.desktop" || exit 1
cp -a --no-preserve=ownership "$source_apps/audio-settings.desktop" "$apps_dir/audio-settings.desktop" || exit 1

# The hand-installed copies used filenames with spaces, which made their
# desktop ids differ from the new entries. Remove them only after both new
# entries are on disk.
rm -f "$apps_dir/Image Viewer.desktop" "$apps_dir/Volume Mixer.desktop"

if command -v update-desktop-database &> /dev/null; then
	update-desktop-database "$apps_dir" || true
fi

# Reassert the image defaults now that image-viewer.desktop exists under the
# id the installer already writes.
if command -v xdg-mime &> /dev/null; then
	for mime in image/jpeg image/png image/tiff image/webp image/gif \
		image/avif image/heif image/heic image/svg+xml \
		image/vnd.adobe.photoshop image/x-psd \
		image/x-canon-cr2 image/x-nikon-nef; do
		xdg-mime default image-viewer.desktop "$mime" || true
	done
fi

echo "${GREEN}[MIGRATION|$SELF]${RESET} Installed the media viewer and Audio Settings desktop entries"
