#!/bin/bash
#
# Install the Text Editor's desktop entry for existing installs. A fresh
# install already copies applications/*.desktop in install/post-install/00-configs.sh;
# an updated checkout has the source, but an existing user's XDG applications
# directory does not.
#
# Idempotent: safe to re-run after the migrate runner retries a failed script.

set -u

GREEN=$'\e[0;32m'
RESET=$'\e[0m'
SELF="${0##*/}"
SELF="${SELF/.sh/}"

: "${VIBRANIUM:=$HOME/.local/share/vibranium}"

# Migrations run outside the installer, where the XDG variables are not
# exported. Use the spec defaults so the path never collapses to "/applications".
data_dir="${XDG_DATA_HOME:-$HOME/.local/share}"
apps_dir="$data_dir/applications"
source_entry="$VIBRANIUM/applications/text-editor.desktop"

if [[ ! -f $source_entry ]]; then
  echo "${GREEN}[MIGRATION|$SELF]${RESET} Missing $source_entry" >&2
  exit 1
fi

mkdir -p "$apps_dir" || exit 1
cp -a --no-preserve=ownership "$source_entry" "$apps_dir/text-editor.desktop" || exit 1

# A .txt file and the desktop's empty-file type are the two associations this
# editor claims by default. The broader MimeType list only makes it an offered
# handler for source and markup files, so an existing editor choice survives.
if command -v xdg-mime > /dev/null 2>&1; then
  for mime in text/plain inode/x-empty; do
    xdg-mime default text-editor.desktop "$mime" || \
      echo "${GREEN}[MIGRATION|$SELF]${RESET} Could not default $mime to the Text Editor" >&2
  done
else
  echo "${GREEN}[MIGRATION|$SELF]${RESET} xdg-mime is unavailable; set text-editor.desktop as the default handler manually" >&2
fi

if command -v update-desktop-database > /dev/null 2>&1; then
  update-desktop-database "$apps_dir" || \
    echo "${GREEN}[MIGRATION|$SELF]${RESET} Could not refresh the desktop database" >&2
else
  echo "${GREEN}[MIGRATION|$SELF]${RESET} update-desktop-database is unavailable; the entry is installed but not indexed yet" >&2
fi

echo "${GREEN}[MIGRATION|$SELF]${RESET} Installed Text Editor"
