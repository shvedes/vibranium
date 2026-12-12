#!/bin/bash
#
# Register the native File Manager with the desktop: install its entry,
# refresh the MIME cache, add the org.freedesktop.FileManager1 D-Bus
# activation service, and repair a dangling inode/directory default.
#
# Existing installs copied the entry at some point but nothing refreshed
# mimeinfo.cache afterwards, so GIO never saw the MimeType declaration
# and xdg-open kept resolving directories to whatever stale default was
# already recorded (in one observed case, an uninstalled Thunar).
#
# Default policy: a working user choice is never replaced. The default
# is only set when there is none, or when the recorded default's
# desktop file no longer exists in any applications directory.
# Idempotent: safe to re-run.

set -u

GREEN=$'\e[0;32m'
RESET=$'\e[0m'
SELF="${0##*/}"
SELF="${SELF/.sh/}"

: "${VIBRANIUM:=$HOME/.local/share/vibranium}"

data_home="${XDG_DATA_HOME:-$HOME/.local/share}"
apps_dir="$data_home/applications"
service_dir="$data_home/dbus-1/services"

changed=0
note() { echo "${GREEN}[MIGRATION|$SELF]${RESET} $*"; }

mkdir -p "$apps_dir" "$service_dir"

# 1. The desktop entry itself.
entry_src="$VIBRANIUM/applications/file-manager.desktop"
entry_dst="$apps_dir/file-manager.desktop"
if [[ -f "$entry_src" ]] && ! cmp -s "$entry_src" "$entry_dst" 2> /dev/null; then
	cp "$entry_src" "$entry_dst"
	changed=1
fi

# 2. The MIME cache is what gio and xdg-mime read; a copied entry without
#    a refresh is invisible. Refresh when the entry changed or is newer
#    than the cache.
cache="$apps_dir/mimeinfo.cache"
if ((changed)) || [[ ! -f "$cache" ]] || [[ "$entry_dst" -nt "$cache" ]]; then
	if command -v update-desktop-database > /dev/null 2>&1; then
		update-desktop-database "$apps_dir" || \
			echo "${GREEN}[MIGRATION|$SELF]${RESET} update-desktop-database failed; the cache may be stale" >&2
	else
		note "update-desktop-database is unavailable; the entry is installed but not indexed yet"
	fi
fi

# 3. org.freedesktop.FileManager1 activation. The native service mode
#    of vb-file-manager owns the name on demand: the bus starts it on
#    the first ShowFolders/ShowItems call and it stays only while
#    active. The service file names the generation's stable current
#    symlink, so generation switches need no migration re-run.
native_root="${VIBRANIUM_NATIVE_ROOT:-$HOME/.local/lib/vibranium}"
executable="$native_root/current/bin/vb-file-manager"
service_template="$VIBRANIUM/native/apps/file-manager/share/org.freedesktop.FileManager1.service"
service_target="$service_dir/org.freedesktop.FileManager1.service"
if [[ -f "$service_template" ]]; then
	tmp="$(mktemp)"
	if sed "s|@EXECUTABLE@|$executable|g" "$service_template" > "$tmp" \
		&& ! cmp -s "$tmp" "$service_target" 2> /dev/null; then
		if mv "$tmp" "$service_target" 2> /dev/null; then
			changed=1
		else
			echo "${GREEN}[MIGRATION|$SELF]${RESET} Warning: could not install $service_target" >&2
			rm -f "$tmp"
		fi
	else
		rm -f "$tmp"
	fi
fi

# 4. Make the new service visible to a running bus. dbus-broker watches
#    only the service directories that existed at its startup, so a
#    freshly created directory needs a reload (the portal migration
#    follows the same pattern, including verifying afterwards: a reload
#    that still cannot activate the name fails loudly at the end of this
#    script so the runner retries it instead of marking it done).
fm1_unverified=0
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

# 5. Repair a dangling default only. xdg-mime query reads mimeapps.list;
#	if the recorded application's desktop file does not exist in any
#	applications directory, opening a folder currently fails or falls
#	back to an unrelated viewer, so the native manager takes the slot.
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
	mimeapps="${XDG_CONFIG_HOME:-$HOME/.config}/mimeapps.list"
	if [[ -f "$mimeapps" ]]; then
		recorded="$(sed -n '/^\[Default Applications\]/,/^\[/{s/^inode\/directory=//p}' "$mimeapps" | head -n 1 | cut -d';' -f1)"
	fi
	if [[ -n "$recorded" ]] && ! desktop_exists "$recorded"; then
		current="$recorded"
	fi
	if [[ -z "$current" ]] || ! desktop_exists "$current"; then
		if desktop_exists "file-manager.desktop"; then
			xdg-mime default file-manager.desktop inode/directory
			note "Set file-manager.desktop as the inode/directory default (previous: ${current:-none})"
		fi
	fi
fi

if ((changed)); then
	note "Registered the Vibranium File Manager desktop entry and FileManager1 service"
fi

if ((fm1_unverified)); then
	echo "${GREEN}[MIGRATION|$SELF]${RESET} Error: installed the FileManager1 service file, but the session bus still cannot activate org.freedesktop.FileManager1. Reload or restart the user session bus (systemctl --user reload dbus-broker) and re-run this migration." >&2
	exit 1
fi
