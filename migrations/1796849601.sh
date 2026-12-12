#!/bin/bash
#
# Install the native components for existing installs. A fresh install builds
# them during setup; an existing user's runtime directory is still empty.
#
# This migration can run under the updater that predates native components, so
# it must build and install the runtime itself instead of trusting a later
# verification step. If the toolchain is missing it exits nonzero, which lets
# the old runner show its retry/skip prompt; the message names the manual repair.
#
# It also owns the one-time PATH configuration. That is deliberately not part of
# the native lifecycle: UWSM is the single source for a session PATH, and this
# migration gives the running manager the same value without a logout.
#
# Idempotent: safe to re-run after the migrate runner retries a failed script.

set -u

GREEN=$'\e[0;32m'
RESET=$'\e[0m'
SELF="${0##*/}"
SELF="${SELF/.sh/}"

: "${VIBRANIUM:=$HOME/.local/share/vibranium}"

# This migration can run inside the old updater, before the new UWSM
# environment is loaded. The native paths are new additions to that
# environment, so define them here from the XDG bases the session already has.
# The root is deliberately not under the checkout: installing there breaks as
# soon as the checkout moves and a refreshed session would not read it.
VIBRANIUM_NATIVE_ROOT="$HOME/.local/lib/vibranium"
VIBRANIUM_NATIVE_CACHE="${XDG_CACHE_HOME:-$HOME/.cache}/vibranium/build"
VIBRANIUM_NATIVE_STATE="${VIBRANIUM_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/vibranium}/native"
export VIBRANIUM_NATIVE_ROOT VIBRANIUM_NATIVE_CACHE VIBRANIUM_NATIVE_STATE

data_home="${XDG_DATA_HOME:-$HOME/.local/share}"
native_bin="$HOME/.local/bin/vibranium"
pacman_conf=${PACMAN_CONF:-/etc/pacman.conf}

# The native file manager replaces the Thunar stack and xarchiver, and its
# archive service uses libarchive/libzip instead of external compressors.
# Remove those once. A migration must never block the update waiting for a
# password, so only cached sudo credentials are used; otherwise name the
# manual command and continue. -Rns keeps pacman's dependency protections:
# it refuses a transaction another installed package still requires.
retired=(thunar thunar-archive-plugin thunar-volman xarchiver
	lrzip unrar unzip lhasa lzip lzop 7zip arj zip)
installed=()

for package in "${retired[@]}"; do
	pacman -Qq "$package" > /dev/null 2>&1 && installed+=("$package")
done

if ((${#installed[@]} > 0)); then
	# shellcheck disable=SC2068
	if sudo -n pacman -Rns --noconfirm ${installed[@]} > /dev/null 2>&1; then
		echo "${GREEN}[MIGRATION|$SELF]${RESET} Removed the retired file-manager packages"
	else
		echo "${GREEN}[MIGRATION|$SELF]${RESET} Could not remove the retired file-manager packages; run: sudo pacman -Rns ${installed[*]}" >&2
	fi
fi

# The old installer kept the Thunar wallpaper plugin out of the package so its
# own copy could win. The native file manager retires that stack, so drop the
# stale rule. Only cached sudo credentials are used, like the removal above.
if [[ -f "$pacman_conf" ]] &&
	grep -qF 'usr/lib/thunarx-3/thunar-wallpaper-plugin.so' "$pacman_conf"; then
	if sudo -n sed -i -e 's| *usr/lib/thunarx-3/thunar-wallpaper-plugin\.so||' \
		-e '/^#\?NoExtract[[:space:]]*=[[:space:]]*$/d' "$pacman_conf"; then
		echo "${GREEN}[MIGRATION|$SELF]${RESET} Removed the retired pacman NoExtract rule"
	else
		echo "${GREEN}[MIGRATION|$SELF]${RESET} Could not remove the retired pacman NoExtract rule; edit $pacman_conf and drop usr/lib/thunarx-3/thunar-wallpaper-plugin.so" >&2
	fi
fi

# The installer used to copy the hidden Thunar launcher into the user's
# applications directory. The native file manager owns directories now.
rm -f "$data_home/applications/thunar.desktop"

# The superseded installer wrote a shell drop-in that prepended the native
# bin directory. UWSM owns PATH now and the mechanism is gone, so the file
# only adds a stale entry. Only a file carrying the managed marker is removed:
# a user file that happens to share the name stays.
config_home="${XDG_CONFIG_HOME:-$HOME/.config}"
for dropin in "$config_home/bash/conf.d/99-vibranium-native-path.sh" \
	"$config_home/zsh/conf.d/99-vibranium-native-path.zsh" \
	"$config_home/fish/conf.d/99-vibranium-native-path.fish"; do
	if [[ -f "$dropin" ]] &&
		head -n 1 "$dropin" | grep -qF 'Managed by Vibranium native PATH'; then
		rm -f "$dropin"
	fi
done

# Give running processes the same PATH without waiting for a logout. Only the
# real home is touched: the test harness runs this migration with a temporary
# HOME and must not change the user manager it inherits.
if [[ "$HOME" == "$(getent passwd "$(id -u)" | cut -d: -f6)" ]] &&
	command -v systemctl > /dev/null 2>&1 &&
	systemctl --user show-environment > /dev/null 2>&1; then
	session_path=$(systemctl --user show-environment | sed -n 's/^PATH=//p' | head -n 1)
	session_path=${session_path:-$PATH}

	case ":$session_path:" in
		*":$native_bin:"*) ;;
		*)
			session_path="$session_path:$native_bin"
			systemctl --user set-environment PATH="$session_path" || true
			PATH="$session_path" dbus-update-activation-environment PATH 2> /dev/null || true
			# A running Quickshell keeps the environment it was started with.
			if systemctl --user is-active --quiet vibranium-shell 2> /dev/null; then
				"$VIBRANIUM/bin/vb-cmd-reload" --quiet || true
			fi
			;;
	esac
fi

# The native File Manager links its archive, thumbnail and print lanes and
# talks to GVfs at runtime. A fresh install gets these from vb-base.pkgs; an
# existing install would otherwise build without them, so install whatever is
# missing in one transaction. Like the removal above, only cached sudo
# credentials are used: a migration must never block the update on a password.
required=(gcc make pkgconf qt6-base libarchive libzip xz libvips
	ffmpegthumbnailer cups gvfs gvfs-smb gvfs-mtp gvfs-gphoto2 gvfs-afc
	gvfs-nfs gvfs-dnssd)
missing=()

for package in "${required[@]}"; do
	pacman -Qq "$package" > /dev/null 2>&1 || missing+=("$package")
done

if ((${#missing[@]} > 0)); then
	if sudo -n pacman -S --needed --noconfirm "${missing[@]}" > /dev/null 2>&1; then
		echo "${GREEN}[MIGRATION|$SELF]${RESET} Installed the native runtime packages"
		missing=()
	fi
fi

missing_tools=()
for tool in gcc make pkg-config; do
	command -v "$tool" > /dev/null 2>&1 || missing_tools+=("$tool")
done

if ! pkg-config --exists Qt6Core 2> /dev/null; then
	missing_tools+=("Qt6Core")
fi

if ((${#missing[@]} > 0 || ${#missing_tools[@]} > 0)); then
	missing_list="${missing[*]:-} ${missing_tools[*]:-}"
	missing_list="${missing_list# }"
	missing_list="${missing_list% }"
	cat >&2 << EOF
${GREEN}[MIGRATION|$SELF]${RESET} Native components need:
  ${required[*]}

Missing: $missing_list

Install them with:
  sudo pacman -S --needed $missing_list

Then build the runtime with:
  vb-native reconcile HEAD

Skipping this migration leaves the File Manager backend unavailable.
EOF
	exit 1
fi

if ! "$VIBRANIUM/bin/vb-native" reconcile HEAD; then
	echo "${GREEN}[MIGRATION|$SELF]${RESET} Could not build the native components; the next update retries this migration" >&2
	exit 1
fi

echo "${GREEN}[MIGRATION|$SELF]${RESET} Installed the native components"
