#!/bin/bash
#
# Install the Vibranium FileChooser portal backend registration.
#
# xdg-desktop-portal stays the frontend; this only adds our backend
# (vb-file-picker-portal, built by the native lifecycle) as the preferred
# FileChooser implementation, with the GTK backend kept as fallback, and
# leaves every other portal interface exactly as the existing
# configuration resolves it. Nothing is removed.
#
# The D-Bus service file points at the native generation's stable
# current/bin path, so generation switches need no migration re-run.
# The preferred-backend configuration is edited in place when the user
# already has one (preserving their other choices); when they have none,
# the effective system default is copied first so no other interface
# silently changes hands. Re-running is a no-op after the first run.

set -u

GREEN=$'\e[0;32m'
RESET=$'\e[0m'
SELF="${0##*/}"
SELF="${SELF/.sh/}"

: "${VIBRANIUM:=$HOME/.local/share/vibranium}"

config_home="${XDG_CONFIG_HOME:-$HOME/.config}"
data_home="${XDG_DATA_HOME:-$HOME/.local/share}"
native_root="${VIBRANIUM_NATIVE_ROOT:-$HOME/.local/lib/vibranium}"
executable="$native_root/current/bin/vb-file-picker-portal"
share_dir="$VIBRANIUM/native/apps/file-picker/share"

portal_dir="$data_home/xdg-desktop-portal/portals"
service_dir="$data_home/dbus-1/services"
conf_dir="$config_home/xdg-desktop-portal"

changed=0
note() { echo "${GREEN}[MIGRATION|$SELF]${RESET} $*"; }

mkdir -p "$portal_dir" "$service_dir" "$conf_dir"

# Portal backend descriptor.
if [[ -f "$share_dir/vibranium.portal" ]]; then
	if ! cmp -s "$share_dir/vibranium.portal" "$portal_dir/vibranium.portal" 2> /dev/null; then
		cp "$share_dir/vibranium.portal" "$portal_dir/vibranium.portal"
		changed=1
	fi
fi

# D-Bus activation service. The executable path is the stable generation
# link, substituted here because the file must name an absolute path.
service_template="$share_dir/org.freedesktop.impl.portal.desktop.vibranium.service"
service_target="$service_dir/org.freedesktop.impl.portal.desktop.vibranium.service"
if [[ -f "$service_template" ]]; then
	tmp="$(mktemp)" || tmp=""
	if [[ -n "$tmp" ]]; then
		sed "s|@EXECUTABLE@|$executable|g" "$service_template" > "$tmp"
		if ! cmp -s "$tmp" "$service_target" 2> /dev/null; then
			mv "$tmp" "$service_target"
			changed=1
		else
			rm -f "$tmp"
		fi
	fi
fi
if [[ ! -x "$executable" ]]; then
	echo "${GREEN}[MIGRATION|$SELF]${RESET} Note: $executable is not installed yet; the GTK FileChooser backend remains the fallback until vb-native installs it."
fi

# Preferred backend configuration. The frontend reads at most one file:
# a desktop-specific user file wins over portals.conf, which wins over
# the system defaults. Edit whichever user file would be read first.
desktop_names="${XDG_CURRENT_DESKTOP:-Hyprland}"
IFS=':' read -ra _desktops <<< "$desktop_names"
conf_target=""
for _desktop in "${_desktops[@]}"; do
	_lower="$(printf '%s' "$_desktop" | tr '[:upper:]' '[:lower:]')"
	if [[ -f "$conf_dir/$_lower-portals.conf" ]]; then
		conf_target="$conf_dir/$_lower-portals.conf"
		break
	fi
done
[[ -n "$conf_target" ]] || conf_target="$conf_dir/portals.conf"

if [[ ! -f "$conf_target" ]]; then
	# Seed from the effective system default so other interfaces keep
	# resolving exactly as before; fall back to the Vibranium desktop's
	# known default when no system file is found.
	seeded=""
	IFS=':' read -ra _data_dirs <<< "${XDG_DATA_DIRS:-/usr/local/share:/usr/share}"
	for _desktop in "${_desktops[@]}"; do
		_lower="$(printf '%s' "$_desktop" | tr '[:upper:]' '[:lower:]')"
		for _dir in "${_data_dirs[@]}"; do
			if [[ -f "$_dir/xdg-desktop-portal/$_lower-portals.conf" ]]; then
				cp "$_dir/xdg-desktop-portal/$_lower-portals.conf" "$conf_target"
				seeded=1
				break
			fi
		done
		[[ -n "$seeded" ]] && break
	done
	if [[ -z "$seeded" ]]; then
		printf '[preferred]\ndefault=hyprland;gtk\n' > "$conf_target"
	fi
	changed=1
fi

# Set the FileChooser preference: vibranium first, then whatever backends
# were already listed (gtk when the list was empty), preserving fallbacks.
preferred_line() {
	local current=""
	if [[ -f "$conf_target" ]]; then
		current="$(grep -E '^org\.freedesktop\.impl\.portal\.FileChooser=' "$conf_target" 2> /dev/null | head -n 1 | cut -d= -f2-)"
	fi
	local rest="" entry
	local _old="$IFS"
	IFS=';'
	for entry in $current; do
		IFS="$_old"
		IFS=';'
		[[ -z "$entry" || "$entry" == "vibranium" || "$entry" == "none" ]] && continue
		rest="${rest:+$rest;}$entry"
	done
	IFS="$_old"
	[[ -n "$rest" ]] || rest="gtk"
	printf 'org.freedesktop.impl.portal.FileChooser=vibranium;%s' "$rest"
}

desired="$(preferred_line)"
if grep -qE '^org\.freedesktop\.impl\.portal\.FileChooser=' "$conf_target"; then
	if ! grep -qxF "$desired" "$conf_target"; then
		sed -i "s|^org\.freedesktop\.impl\.portal\.FileChooser=.*|$desired|" "$conf_target"
		changed=1
	fi
else
	if ! grep -q '^\[preferred\]' "$conf_target"; then
		printf '[preferred]\n' >> "$conf_target"
	fi
	# A seeded system file may lack a trailing newline; never glue onto it.
	if [[ -s "$conf_target" && -n "$(tail -c 1 "$conf_target")" ]]; then
		printf '\n' >> "$conf_target"
	fi
	printf '%s\n' "$desired" >> "$conf_target"
	changed=1
fi

# --- session-bus registration -------------------------------------------
# The session dbus-broker only watches service directories that existed at
# its startup. When this migration created the services directory, the
# broker has never registered the new name (activation returns "The name
# is not activatable" and every portal call fails instantly). A reload
# (SIGUSR1 via the unit's Type=notify-reload) rescans service dirs
# without dropping the bus. This runs even when the descriptor files were
# already correct, because a previous run may have installed them into a
# broker that still cannot see them. Registration is verified when the
# bus is running; if it cannot be made activatable, fail loudly instead
# of reporting a registration that does not exist.
bus_active=0
if systemctl --user is-active --quiet dbus-broker.service 2> /dev/null 	|| systemctl --user is-active --quiet dbus.service 2> /dev/null; then
	bus_active=1
fi

service_activatable() {
	command -v gdbus > /dev/null 2>&1 || return 2
	gdbus call --session --dest org.freedesktop.DBus \
		--object-path /org/freedesktop/DBus \
		--method org.freedesktop.DBus.ListActivatableNames 2> /dev/null \
		| grep -q "org.freedesktop.impl.portal.desktop.vibranium"
}

registration_fixed=0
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
			echo "${GREEN}[MIGRATION|$SELF]${RESET} Error: installed the portal service file, but the session bus still cannot activate org.freedesktop.impl.portal.desktop.vibranium. Reload or restart the user session bus (systemctl --user reload dbus-broker) and re-run this migration." >&2
			exit 1
		fi
	fi
else
	note "No session bus running; portal registration applies at next login"
fi

if ((changed || registration_fixed)); then
	note "Registered the Vibranium FileChooser portal backend"
	# The frontend reads its configuration at startup. Restart it when it
	# is running so the new backend is picked up without a logout; a
	# failure here only delays that to the next session.
	if systemctl --user is-active --quiet xdg-desktop-portal.service 2> /dev/null; then
		systemctl --user restart xdg-desktop-portal.service 2> /dev/null || true
	fi
fi
