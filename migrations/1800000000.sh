#!/bin/bash
# vb-needs-root: true
#
# Switch document MIME defaults to the native Document Viewer and remove the
# Zathura packages it replaces. Fresh installs get the same associations from
# data/system/install/first-run/11-mimetype.sh and no longer install Zathura because
# data/system/install/vb-base.pkgs dropped it.
#
# Idempotent: safe to re-run after the migrate runner retries a failed script.

set -u

GREEN=$'\e[0;32m'
RESET=$'\e[0m'
SELF="${0##*/}"
SELF="${SELF/.sh/}"

note() { echo "${GREEN}[MIGRATION|$SELF]${RESET} $*"; }

sudo_available=0

# The updater disables terminal echo before running migrations and exports
# term_original_settings with the saved state. Restore it around the password
# prompt only; every sudo command below runs with -n, so no later step can
# stop mid-transaction on a prompt the user cannot see.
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

# Prime the sudo timestamp once for the package removal. Cached credentials
# are reused silently. Without them the interactive updater asks once; without
# a controlling terminal sudo cannot prompt, so the manual command is named
# instead of blocking or failing blind.
prime_sudo() {
	command -v sudo > /dev/null 2>&1 || return 1

	if sudo -n true 2> /dev/null; then
		sudo_available=1
		return 0
	fi

	: 2> /dev/null <> /dev/tty || return 1

	echo "${GREEN}[MIGRATION|$SELF]${RESET} sudo is needed to remove the Zathura packages"
	tty_restore
	if sudo -v; then
		sudo_available=1
		tty_silence
		return 0
	fi
	tty_silence
	return 1
}

# Document formats declared by org.vibranium.DocumentViewer.desktop. Image
# formats stay with Media Player, matching data/system/install/first-run/11-mimetype.sh;
# Document Viewer remains available for them through its desktop entry.
document_mimes=(
	application/pdf
	application/epub+zip
	application/x-mobipocket-ebook
	application/vnd.amazon.ebook
	application/vnd.comicbook+zip
	application/vnd.ms-xpsdocument
	application/oxps
	application/x-fictionbook+xml
)

if command -v xdg-mime > /dev/null 2>&1; then
	for mime in "${document_mimes[@]}"; do
		xdg-mime default org.vibranium.DocumentViewer.desktop "$mime" || \
			echo "${GREEN}[MIGRATION|$SELF]${RESET} Could not default $mime to Document Viewer" >&2
	done
	note "Registered document MIME defaults with Document Viewer"
else
	echo "${GREEN}[MIGRATION|$SELF]${RESET} xdg-mime is unavailable; set org.vibranium.DocumentViewer.desktop as the document handler manually" >&2
fi

zathura_packages=(zathura zathura-ps zathura-cb zathura-djvu zathura-pdf-mupdf)
installed=()
seen_zathura=" "

for package in "${zathura_packages[@]}"; do
	if pacman -Qq "$package" > /dev/null 2>&1; then
		installed+=("$package")
		seen_zathura+="$package "
	fi
done

# Catch any zathura plugin outside the base list as well.
while IFS= read -r package; do
	[[ -n "$package" ]] || continue
	case "$seen_zathura" in
		*" $package "*) ;;
		*) installed+=("$package") ;;
	esac
done < <(pacman -Qq 2> /dev/null | grep -E '^zathura($|-)' || true)

if ((${#installed[@]} > 0)); then
	prime_sudo || true
	if ((sudo_available)) && sudo -n pacman -Rns --noconfirm "${installed[@]}"; then
		note "Removed the Zathura packages"
	else
		echo "${GREEN}[MIGRATION|$SELF]${RESET} Could not remove the Zathura packages; run: sudo pacman -Rns ${installed[*]}" >&2
	fi
fi

exit 0
