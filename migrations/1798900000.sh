#!/bin/bash
# vb-needs-root: true
#
# Consolidated data migration for the standalone apps, generation-linked
# activation files and retired QML caches.
#
# The desktop entries, D-Bus activation files, portal descriptor and packaged
# systemd units ship with each native generation and are linked by vb-native.
# This migration changes user data only: MIME associations, portal backend
# preference, the equalizer's legacy user unit and presets, unit enablement
# links, the audio coordinator switch and stale QML cache removal.
#
# Idempotent: safe to re-run after the migrate runner retries a failed script.
# Each section can be selected by name for isolated tests; normal updates run
# the whole migration.

set -u

GREEN=$'\e[0;32m'
RESET=$'\e[0m'
SELF="${0##*/}"
SELF="${SELF/.sh/}"

: "${VIBRANIUM:=$HOME/.local/share/vibranium}"
if ! declare -F vb::asset >/dev/null 2>&1; then
  for _vb_asset_lib in "${VIBRANIUM:-/usr/share/vibranium}/bin/vb-lib-asset" "${VIBRANIUM:-/usr/share/vibranium}/src/commands/vb-lib-asset"; do
    if [[ -r $_vb_asset_lib ]]; then source "$_vb_asset_lib"; break; fi
  done
  if ! declare -F vb::asset >/dev/null 2>&1 && command -v vb-lib-asset >/dev/null 2>&1; then
    source vb-lib-asset
  fi
  unset _vb_asset_lib
  if ! declare -F vb::asset >/dev/null 2>&1; then
    vb::asset() { local key=$1 root=${2:-${VIBRANIUM:-/usr/share/vibranium}}; printf '%s' "$root/$key"; }
  fi
fi


config_home="${XDG_CONFIG_HOME:-$HOME/.config}"
data_home="${XDG_DATA_HOME:-$HOME/.local/share}"

# vb-lib-core reads these unguarded at source time. The defaults mirror its own
# so the portal section also works under an isolated test environment.
: "${VIBRANIUM_RUNTIME:=${XDG_RUNTIME_DIR:-/tmp}/vibranium}"
: "${VIBRANIUM_STATE:=${XDG_STATE_HOME:-$HOME/.local/state}/vibranium}"
: "${USER:=${LOGNAME:-vibranium}}"

note() { echo "${GREEN}[MIGRATION|$SELF]${RESET} $*"; }
fail() {
	echo "${GREEN}[MIGRATION|$SELF]${RESET} Error: $*" >&2
	exit 1
}

run_equalizer() {
	local source_unit="$(vb::asset config/systemd/user)/vibranium-equalizer.service"
	local source_presets="$(vb::asset config)/vibranium/equalizer"
	local preset_dir="$config_home/vibranium/equalizer"
	local unit_dir="$config_home/systemd/user"
	local enable_output wants_dir

	# The installer copies the whole config tree on a fresh install. Existing
	# installs reach the same directory through this migration; -n keeps a
	# curve the user has already saved under a bundled preset's name.
	if [[ -d "$source_presets" ]]; then
		mkdir -p "$preset_dir" || exit 1
		cp -an --no-preserve=ownership "$source_presets"/. "$preset_dir"/ || exit 1
	fi

	if [[ ! -f "$source_unit" ]]; then
		fail "Missing $source_unit"
	fi

	mkdir -p "$unit_dir" || exit 1
	cp -a --no-preserve=ownership \
		"$source_unit" \
		"$unit_dir/vibranium-equalizer.service" || exit 1

	systemctl --user daemon-reload || true
	if enable_output="$(systemctl -q --user enable vibranium-equalizer.service 2>&1)"; then
		note "Installed and enabled vibranium-equalizer.service"
	else
		# A shell from before this migration still owns a transient unit with
		# the same name, so systemd refuses to enable the installed file while
		# that unit is loaded. Write the enablement link directly.
		wants_dir="$unit_dir/graphical-session.target.wants"
		mkdir -p "$wants_dir" || exit 1
		if ! ln -sf "$unit_dir/vibranium-equalizer.service" \
			"$wants_dir/vibranium-equalizer.service"; then
			fail "Could not enable vibranium-equalizer.service: $enable_output"
		fi
		systemctl -q --user daemon-reload || true
		note "Installed vibranium-equalizer.service and linked it into graphical-session.target"
	fi
}

run_media_player() {
	local source_entry="$VIBRANIUM/src/apps/media-player/share/org.vibranium.MediaPlayer.desktop"
	local new_id=org.vibranium.MediaPlayer.desktop
	local old_ids=("media-player.desktop" "media-viewer.desktop" "image-viewer.desktop")
	local mime current old

	if [[ ! -f "$source_entry" ]]; then
		fail "Missing $source_entry"
	fi

	# Playback support is a runtime dependency of the app, not just of the
	# launcher entry, so install it before publishing the new default.
	vb-pkg-install --embedded -- qt6-multimedia qt6-multimedia-ffmpeg
	sudo pacman -Rnsc mpv --noconfirm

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
					for old in "${old_ids[@]}"; do
						if [[ "$current" == "$old" ]]; then
							xdg-mime default "$new_id" "$mime" || true
							break
						fi
					done
					;;
			esac
		done
	fi

	note "Retargeted Media Player MIME defaults"
}

run_canvas_mime() {
	local mime_dir="$data_home/mime"
	local mime_packages="$mime_dir/packages"
	local source_mime="$(vb::asset applications)/x-vibranium-canvas.xml"

	if [[ ! -f "$source_mime" ]]; then
		fail "Missing $source_mime"
	fi

	mkdir -p "$mime_packages" || exit 1
	cp -a --no-preserve=ownership "$source_mime" "$mime_packages/x-vibranium-canvas.xml" || exit 1

	if command -v update-mime-database > /dev/null 2>&1; then
		update-mime-database "$mime_dir" || \
			echo "${GREEN}[MIGRATION|$SELF]${RESET} Could not refresh the MIME database" >&2
	else
		echo "${GREEN}[MIGRATION|$SELF]${RESET} update-mime-database is unavailable; the .canvas type is not registered yet" >&2
	fi

	if command -v xdg-mime > /dev/null 2>&1; then
		if xdg-mime default canvas.desktop application/x-vibranium-canvas; then
			note "Registered application/x-vibranium-canvas"
		else
			echo "${GREEN}[MIGRATION|$SELF]${RESET} Could not set the default handler; set it manually with xdg-mime" >&2
		fi
	else
		echo "${GREEN}[MIGRATION|$SELF]${RESET} xdg-mime is unavailable; set canvas.desktop as the default handler manually" >&2
	fi
}

run_text_editor() {
	local mime

	if command -v xdg-mime > /dev/null 2>&1; then
		for mime in text/plain inode/x-empty; do
			xdg-mime default text-editor.desktop "$mime" || \
				echo "${GREEN}[MIGRATION|$SELF]${RESET} Could not default $mime to the Text Editor" >&2
		done
	else
		echo "${GREEN}[MIGRATION|$SELF]${RESET} xdg-mime is unavailable; set text-editor.desktop as the default handler manually" >&2
	fi
}

run_yt_music() {
	if command -v xdg-mime > /dev/null 2>&1; then
		xdg-mime default yt-music.desktop x-scheme-handler/ytmusic
	else
		echo "${GREEN}[MIGRATION|$SELF]${RESET} xdg-mime is unavailable; set yt-music.desktop as the ytmusic URI handler manually" >&2
		exit 1
	fi
}

run_portal() {
	local native_root="${VIBRANIUM_NATIVE_ROOT:-$HOME/.local/lib/vibranium}"
	local executable="$native_root/current/bin/vb-core-file-picker-portal"
	local changed=0 bus_active=0 registration_fixed=0 service_output
	local _lib_core

	if [[ ! -x "$executable" ]]; then
		echo "${GREEN}[MIGRATION|$SELF]${RESET} Note: $executable is not installed yet; the GTK FileChooser backend remains the fallback until vb-native installs it."
	fi

	# Preferred backend configuration. The frontend reads at most one file:
	# a desktop-specific user file wins over portals.conf, which wins over
	# the system defaults. Edit whichever user file would be read first.
	# The edit itself lives in vb-lib-core so the migration and the
	# portal-selection probe cannot drift; the generation links and the
	# broker reload below stay local to this section.
	_lib_core="$VIBRANIUM/src/commands/vb-lib-core"
	if [[ ! -f "$_lib_core" ]]; then
		_lib_core="$(dirname -- "$0")/../src/commands/vb-lib-core"
	fi
	if [[ ! -f "$_lib_core" ]]; then
		fail "cannot find vb-lib-core ($VIBRANIUM/src/commands/vb-lib-core); cannot register the FileChooser backend."
	fi
	# shellcheck source=/dev/null
	source "$_lib_core"
	if vb::portal_backend_enable; then
		if [[ "${VB_PORTAL_BACKEND_CHANGED:-0}" == "1" ]]; then
			changed=1
		fi
	fi

	# --- session-bus registration -------------------------------------------
	# The session dbus-broker only watches service directories that existed at
	# its startup. A reload (SIGUSR1 via the unit's Type=notify-reload) rescans
	# service dirs without dropping the bus. Registration is verified when the
	# bus is running; if it cannot be made activatable, fail loudly.
	if systemctl --user is-active --quiet dbus-broker.service 2> /dev/null \
		|| systemctl --user is-active --quiet dbus.service 2> /dev/null; then
		bus_active=1
	fi

	service_activatable() {
		command -v gdbus > /dev/null 2>&1 || return 2
		gdbus call --session --dest org.freedesktop.DBus \
			--object-path /org/freedesktop/DBus \
			--method org.freedesktop.DBus.ListActivatableNames 2> /dev/null \
			| grep -q "org.freedesktop.impl.portal.desktop.vibranium"
	}

	if ((bus_active)); then
		if service_activatable; then
			registration_fixed=0
		elif [[ $? -eq 2 ]]; then
			# Cannot verify without gdbus; reload best-effort.
			systemctl --user reload dbus-broker.service 2> /dev/null \
				|| systemctl --user reload dbus.service 2> /dev/null || true
			registration_fixed=1
		else
			systemctl --user reload dbus-broker.service 2> /dev/null \
				|| systemctl --user reload dbus.service 2> /dev/null || true
			registration_fixed=1
			if ! service_activatable; then
				fail "the session bus still cannot activate org.freedesktop.impl.portal.desktop.vibranium. Ensure vb-native linked the current generation's service file, reload or restart the user session bus (systemctl --user reload dbus-broker) and re-run this migration."
			fi
		fi
	else
		note "No session bus running; portal registration applies at next login"
	fi

	if ((changed || registration_fixed)); then
		note "Registered the Vibranium FileChooser portal backend"
		# The frontend reads its configuration at startup. Restart it when it
		# is running so the new backend is picked up without a logout.
		if systemctl --user is-active --quiet xdg-desktop-portal.service 2> /dev/null; then
			systemctl --user restart xdg-desktop-portal.service 2> /dev/null || true
		fi
	fi
}

run_file_manager() {
	local apps_dir="$data_home/applications"
	local default_desktop="org.vibranium.FileManager.desktop"
	local fm1_unverified=0 current recorded mimeapps dir base

	# 1. Make sure the session bus can see the generation-linked activation file.
	service_activatable() {
		command -v gdbus > /dev/null 2>&1 || return 2
		gdbus call --session --dest org.freedesktop.DBus \
			--object-path /org/freedesktop/DBus \
			--method org.freedesktop.DBus.ListActivatableNames 2> /dev/null \
			| grep -q "org.freedesktop.FileManager1"
	}
	if systemctl --user is-active --quiet dbus-broker.service 2> /dev/null \
		|| systemctl --user is-active --quiet dbus.service 2> /dev/null; then
		if service_activatable; then
			:
		elif [[ $? -eq 2 ]]; then
			# Cannot verify without gdbus; reload best-effort.
			systemctl --user reload dbus-broker.service 2> /dev/null \
				|| systemctl --user reload dbus.service 2> /dev/null || true
		else
			systemctl --user reload dbus-broker.service 2> /dev/null \
				|| systemctl --user reload dbus.service 2> /dev/null || true
			service_activatable || fm1_unverified=1
		fi
	fi

	# 2. Repair a dangling default only. xdg-mime query reads mimeapps.list;
	# if the recorded application's desktop file does not exist in any
	# applications directory, opening a folder currently fails or falls
	# back to an unrelated viewer, so the native manager takes the slot.
	desktop_exists() {
		local base="$1"
		[[ -f "$apps_dir/$base" ]] && return 0
		local IFS=':'
		for dir in ${XDG_DATA_DIRS:-/usr/local/share:/usr/share}; do
			[[ -f "$dir/applications/$base" ]] && return 0
		done
		return 1
	}

	if command -v xdg-mime > /dev/null 2>&1; then
		# xdg-mime query masks a dangling recorded default by falling back to
		# a registered application, so read the recorded default straight
		# from mimeapps.list as well: a recorded entry whose desktop file is
		# gone is exactly the case to repair.
		current="$(xdg-mime query default inode/directory 2> /dev/null || true)"
		recorded=""
		mimeapps="$config_home/mimeapps.list"
		if [[ -f "$mimeapps" ]]; then
			recorded="$(sed -n '/^\[Default Applications\]/,/^\[/{s/^inode\/directory=//p}' "$mimeapps" | head -n 1 | cut -d';' -f1)"
		fi
		if [[ -n "$recorded" ]] && ! desktop_exists "$recorded"; then
			current="$recorded"
		fi
		if [[ -z "$current" ]] || ! desktop_exists "$current"; then
			if desktop_exists "$default_desktop"; then
				xdg-mime default "$default_desktop" inode/directory
				note "Set $default_desktop as the inode/directory default (previous: ${current:-none})"
			fi
		fi
	fi

	if ((fm1_unverified)); then
		fail "the session bus still cannot activate org.freedesktop.FileManager1. Ensure vb-native linked the current generation's service file, reload or restart the user session bus (systemctl --user reload dbus-broker) and re-run this migration."
	fi
}

run_clipboard() {
	local executable="$HOME/.local/bin/vibranium/vb-core-clipboard"
	local unit_dir="$config_home/systemd/user"
	local bus_active=0 registration_fixed=0 enable_output wants_dir

	if [[ ! -x "$executable" ]]; then
		fail "$executable is not installed; cannot enable vibranium-clipboard.service. Run vb-native reconcile so the clipboard service is staged, then re-run this migration."
	fi

	# 1. Enable the unit for graphical-session.target. The unit file is a link
	# into the current generation; only the enablement state is written here.
	systemctl --user daemon-reload || true
	if enable_output="$(systemctl -q --user enable vibranium-clipboard.service 2>&1)"; then
		note "Enabled vibranium-clipboard.service"
	else
		wants_dir="$unit_dir/graphical-session.target.wants"
		mkdir -p "$wants_dir" || exit 1
		if ! ln -sf "$unit_dir/vibranium-clipboard.service" "$wants_dir/vibranium-clipboard.service"; then
			fail "Could not enable vibranium-clipboard.service: $enable_output"
		fi
		systemctl -q --user daemon-reload || true
		note "Linked vibranium-clipboard.service into graphical-session.target"
	fi

	# 2. Make the generation-linked D-Bus service visible to a running bus.
	if systemctl --user is-active --quiet dbus-broker.service 2> /dev/null \
		|| systemctl --user is-active --quiet dbus.service 2> /dev/null; then
		bus_active=1
	fi

	service_activatable() {
		command -v gdbus > /dev/null 2>&1 || return 2
		gdbus call --session --dest org.freedesktop.DBus \
			--object-path /org/freedesktop/DBus \
			--method org.freedesktop.DBus.ListActivatableNames 2> /dev/null \
			| grep -q "org.vibranium.Clipboard"
	}

	if ((bus_active)); then
		if service_activatable; then
			registration_fixed=0
		elif [[ $? -eq 2 ]]; then
			systemctl --user reload dbus-broker.service 2> /dev/null \
				|| systemctl --user reload dbus.service 2> /dev/null || true
			registration_fixed=1
		else
			systemctl --user reload dbus-broker.service 2> /dev/null \
				|| systemctl --user reload dbus.service 2> /dev/null || true
			registration_fixed=1
			if ! service_activatable; then
				fail "the session bus still cannot activate org.vibranium.Clipboard. Ensure vb-native linked the current generation's service file, reload or restart the user session bus (systemctl --user reload dbus-broker) and re-run this migration."
			fi
		fi
	else
		note "No session bus running; clipboard registration applies at next login"
	fi

	if ((registration_fixed)); then
		note "org.vibranium.Clipboard is activatable on the session bus"
	fi
}

run_app_mimeapps() {
	local mimeapps="$config_home/mimeapps.list"
	local bus_active=0
	local mapping old new label service backup tmp old_pattern
	local mappings=(
		"media-player.desktop|org.vibranium.MediaPlayer.desktop|media-player|org.vibranium.MediaPlayer"
		"text-editor.desktop|org.vibranium.TextEditor.desktop|text-editor|org.vibranium.TextEditor"
		"canvas.desktop|org.vibranium.Canvas.desktop|canvas|org.vibranium.Canvas"
		"paint.desktop|org.vibranium.Paint.desktop|paint|org.vibranium.Paint"
		"file-manager.desktop|org.vibranium.FileManager.desktop|file-manager|org.vibranium.FileManager"
		"mpd-player.desktop|org.vibranium.MpdPlayer.desktop|mpd-player|org.vibranium.MpdPlayer"
		"yt-music.desktop|org.vibranium.YtMusic.desktop|yt-music|org.vibranium.YtMusic"
		"audio-settings.desktop|org.vibranium.AudioSettings.desktop|audio-settings|org.vibranium.AudioSettings"
	)

	# 1. Rewrite mimeapps associations from the old desktop ids to the
	# standalone ids. Each app's original file is backed up once beside itself.
	for mapping in "${mappings[@]}"; do
		IFS='|' read -r old new label service <<< "$mapping"
		if [[ -f "$mimeapps" ]] && grep -qF "$old" "$mimeapps"; then
			backup="$mimeapps.pre-${label}.bak"
			if [[ ! -e "$backup" ]]; then
				cp "$mimeapps" "$backup" || exit 1
			fi
			tmp="$(mktemp)" || exit 1
			old_pattern="${old//./\\.}"
			if ! sed "s/${old_pattern}/${new}/g" "$mimeapps" > "$tmp"; then
				echo "${GREEN}[MIGRATION|$SELF]${RESET} Error: could not rewrite $mimeapps" >&2
				rm -f "$tmp"
				exit 1
			fi
			if ! cmp -s "$tmp" "$mimeapps"; then
				mv "$tmp" "$mimeapps" || { rm -f "$tmp"; exit 1; }
				note "Rewrote mimeapps associations to $new (backup: $backup)"
			else
				rm -f "$tmp"
			fi
		fi
	done

	# 2. Make sure a running bus sees the generation-linked services.
	if systemctl --user is-active --quiet dbus-broker.service 2> /dev/null \
		|| systemctl --user is-active --quiet dbus.service 2> /dev/null; then
		bus_active=1
	fi

	app_service_activatable() {
		local name="$1"
		command -v gdbus > /dev/null 2>&1 || return 2
		gdbus call --session --dest org.freedesktop.DBus \
			--object-path /org/freedesktop/DBus \
			--method org.freedesktop.DBus.ListActivatableNames 2> /dev/null \
			| grep -q "$name"
	}

	if ((bus_active)); then
		for mapping in "${mappings[@]}"; do
			IFS='|' read -r old new label service <<< "$mapping"
			if app_service_activatable "$service"; then
				:
			elif [[ $? -eq 2 ]]; then
				systemctl --user reload dbus-broker.service 2> /dev/null \
					|| systemctl --user reload dbus.service 2> /dev/null || true
			else
				systemctl --user reload dbus-broker.service 2> /dev/null \
					|| systemctl --user reload dbus.service 2> /dev/null || true
				if ! app_service_activatable "$service"; then
					fail "the session bus still cannot activate $service. Ensure vb-native linked the current generation's service file, reload or restart the user session bus (systemctl --user reload dbus-broker) and re-run this migration."
				fi
			fi
		done
		note "Standalone app activation is registered on the session bus"
	fi
}

run_audio_coordinator() {
	local executable="$HOME/.local/bin/vibranium/vb-app-audio-settings"
	local unit_dir="$config_home/systemd/user"
	local service_dir="$data_home/dbus-1/services"
	local audio_unit="$unit_dir/vibranium-audio.service"
	local audio_path="$unit_dir/vibranium-audio.path"
	local audio_dbus="$service_dir/org.vibranium.Audio.service"
	local mixer_state=0 reply waited owner_state path manager=0 bus_active=0
	local enable_output name_ready=0 state

	mixer_owned() {
		local out
		out="$(busctl --user --auto-start=no call org.freedesktop.DBus \
			/org/freedesktop/DBus org.freedesktop.DBus NameHasOwner s \
			org.vibranium.AudioSettings 2>/dev/null)" || return 2
		[[ "$out" == *true* ]]
	}

	# 1. Close the running mixer. GracefulClose can return prompted or refused-*;
	# wait for the owner to disappear and refuse to continue while it remains.
	mixer_owned || mixer_state=$?
	if (( mixer_state == 0 )); then
		reply="$(busctl --user --auto-start=no call org.vibranium.AudioSettings \
			/org/vibranium/AudioSettings org.vibranium.AppControl1 GracefulClose 2>/dev/null)" || reply=""
		case "$reply" in
			*closed*)
				waited=0
				while (( waited < 100 )); do
					if ! mixer_owned; then
						break
					fi
					sleep 0.1
					waited=$((waited + 1))
				done
				if mixer_owned; then
					fail "Audio Settings did not close within 10 s"
				fi
				note "Closed the running Audio Settings mixer"
				;;
			*)
				owner_state=0
				mixer_owned || owner_state=$?
				if (( owner_state == 0 )); then
					fail "Audio Settings refused to close: ${reply:-no reply}"
				fi
				;;
		esac
	elif (( mixer_state == 2 )); then
		note "No session bus; skipping Audio Settings close"
	fi

	# 2. Verify the generation links and enable the coordinator unit.
	if [[ ! -x "$executable" ]]; then
		fail "$executable is not installed or not executable; run vb-native reconcile or install the current generation, then re-run this migration"
	fi
	for path in "$audio_unit" "$audio_path" "$audio_dbus"; do
		if [[ ! -e "$path" ]]; then
			fail "missing $path; the current generation links are incomplete. Run vb-native reconcile/install, then re-run this migration"
		fi
	done

	if systemctl --user show-environment >/dev/null 2>&1; then
		manager=1
		systemctl --user daemon-reload || fail "could not reload the systemd user manager"
	fi

	if systemctl --user is-active --quiet dbus-broker.service 2>/dev/null \
		|| systemctl --user is-active --quiet dbus.service 2>/dev/null; then
		bus_active=1
	fi

	service_activatable() {
		command -v gdbus >/dev/null 2>&1 || return 2
		gdbus call --session --dest org.freedesktop.DBus \
			--object-path /org/freedesktop/DBus \
			--method org.freedesktop.DBus.ListActivatableNames 2>/dev/null \
			| grep -q "org.vibranium.Audio"
	}

	if (( bus_active )); then
		if ! service_activatable; then
			systemctl --user reload dbus-broker.service 2>/dev/null \
				|| systemctl --user reload dbus.service 2>/dev/null || true
			if ! service_activatable; then
				fail "org.vibranium.Audio is not activatable on the session bus; reload or restart the user bus and re-run this migration"
			fi
		fi
		note "org.vibranium.Audio is activatable on the session bus"
	fi

	enable_unit() {
		local unit="$1" target="$unit_dir/$1" wants_dir="$unit_dir/graphical-session.target.wants"
		if systemctl --user enable "$unit" >/dev/null 2>&1; then
			return 0
		fi
		mkdir -p "$wants_dir" || return 1
		ln -sf "$target" "$wants_dir/$unit" || return 1
		if (( manager )); then
			systemctl --user daemon-reload >/dev/null 2>&1 || true
		fi
		return 0
	}

	enable_unit vibranium-audio.service || fail "could not enable vibranium-audio.service"
	enable_unit vibranium-audio.path || fail "could not enable vibranium-audio.path"

	# 3. Start the coordinator and verify that it owns the writer lock.
	if (( manager )); then
		systemctl --user start vibranium-audio.service || fail "could not start vibranium-audio.service"
	elif (( bus_active )); then
		busctl --user --auto-start=yes call org.vibranium.Audio /org/vibranium/Audio1 \
			org.vibranium.Audio1 GetState >/dev/null 2>&1 \
			|| fail "could not activate org.vibranium.Audio through the session bus"
	else
		fail "no systemd user manager or active session bus; cannot start the audio coordinator"
	fi

	for _ in $(seq 1 100); do
		if busctl --user --auto-start=no status org.vibranium.Audio >/dev/null 2>&1; then
			name_ready=1
			break
		fi
		sleep 0.1
	done
	if (( ! name_ready )); then
		fail "org.vibranium.Audio did not appear within 10 s"
	fi

	state="$(gdbus call --session --dest org.vibranium.Audio \
		--object-path /org/vibranium/Audio1 \
		--method org.vibranium.Audio1.GetState 2>/dev/null)" || state=""
	if [[ "$state" != *'"writer":"self"'* ]]; then
		fail "the audio coordinator did not take the equalizer writer lock: ${state:-GetState failed}"
	fi
	if [[ "$state" != *'"desired"'* ]]; then
		fail "GetState returned no desired equalizer state: $state"
	fi

	note "Audio coordinator is the equalizer writer (writer=self)"
}

run_qml_cache_cleanup() {
	local cache_home="${XDG_CACHE_HOME:-$HOME/.cache}"
	local removed=0 cache

	shopt -s nullglob
	for cache in "$cache_home"/vb-app-*/qmlcache \
		"$cache_home/vb-core-file-picker-portal/qmlcache"; do
		if [[ -d "$cache" && ! -L "$cache" ]]; then
			if rm -rf -- "$cache"; then
				removed=1
			else
				fail "could not remove $cache"
			fi
		fi
	done

	if ((removed)); then
		note "Removed retired per-path QML caches"
	fi
}

case "${1:-all}" in
	all)
		run_equalizer
		run_media_player
		run_canvas_mime
		run_text_editor
		run_yt_music
		run_portal
		run_file_manager
		run_clipboard
		run_app_mimeapps
		run_audio_coordinator
		run_qml_cache_cleanup
		;;
	equalizer) run_equalizer ;;
	media-player) run_media_player ;;
	canvas) run_canvas_mime ;;
	text-editor) run_text_editor ;;
	yt-music) run_yt_music ;;
	portal) run_portal ;;
	file-manager) run_file_manager ;;
	clipboard) run_clipboard ;;
	apps) run_app_mimeapps ;;
	audio-coordinator) run_audio_coordinator ;;
	qml-cache-cleanup) run_qml_cache_cleanup ;;
	*)
		echo "Unknown migration section: $1" >&2
		exit 2
		;;
esac

exit 0
