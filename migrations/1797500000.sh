#!/bin/bash
# vb-needs-root: true
#
# Install the packages the newer native components link directly:
# ffmpeg and libmediainfo (media player), libpipewire (audio settings).
#
# Fresh installs get them from data/system/install/vb-base.pkgs, but vb-update never
# installs packages, so an existing install would keep building those
# components in their degraded, dependency-absent mode (previews and graph
# operations reporting unavailable) until something installed them.
#
# Ordering: migrations run after the native generation is committed, so a
# component built without these packages is only rebuilt with them on the
# next vb-update reconcile. That is safe: the degraded build stays usable
# in the meantime. Idempotent: safe to re-run.

set -u

GREEN=$'\e[0;32m'
RESET=$'\e[0m'
SELF="${0##*/}"
SELF="${SELF/.sh/}"

required=(ffmpeg libmediainfo libpipewire)

tty_restore() {
	if [[ -n "${term_original_settings:-}" ]]; then
		stty "$term_original_settings" 2> /dev/null < /dev/tty || true
		printf '\e[?25h' 2> /dev/null > /dev/tty || true
	fi
}

tty_silence() {
	if [[ -n "${term_original_settings:-}" ]]; then
		stty -echo 2> /dev/null < /dev/tty || true
		printf '\e[?25l' 2> /dev/null > /dev/tty || true
	fi
}

# Prime the sudo timestamp once. Every sudo below runs with -n; without a
# controlling terminal sudo cannot prompt, so failure names the manual
# command instead of blocking.
prime_sudo() {
	command -v sudo > /dev/null 2>&1 || return 1

	if sudo -n true 2> /dev/null; then
		return 0
	fi

	: 2> /dev/null <> /dev/tty || return 1

	echo "${GREEN}[MIGRATION|$SELF]${RESET} sudo is needed for the native media packages"
	tty_restore
	if sudo -v; then
		tty_silence
		return 0
	fi
	tty_silence
	return 1
}

missing=()
for package in "${required[@]}"; do
	pacman -Qq "$package" > /dev/null 2>&1 || missing+=("$package")
done

if ((${#missing[@]} > 0)); then
	if prime_sudo && sudo -n pacman -S --needed --noconfirm "${missing[@]}"; then
		echo "${GREEN}[MIGRATION|$SELF]${RESET} Installed the native media packages"
	else
		echo "${GREEN}[MIGRATION|$SELF]${RESET} Could not install them automatically; run:" >&2
		echo "  sudo pacman -S --needed ${missing[*]}" >&2
	fi
fi

# Recompute instead of trusting the transaction exit status.
missing=()
for package in "${required[@]}"; do
	pacman -Qq "$package" > /dev/null 2>&1 || missing+=("$package")
done

if ((${#missing[@]} > 0)); then
	echo "${GREEN}[MIGRATION|$SELF]${RESET} Native media packages still missing: ${missing[*]}. Install them with:" >&2
	echo "  sudo pacman -S --needed ${missing[*]}" >&2
	echo "Then run: vb-update" >&2
	exit 1
fi
