#!/bin/bash
#
# Install Canvas's desktop entry and shared-mime-info package for existing
# installs. Fresh installs already copy applications/*.desktop in
# install/post-install/00-configs.sh and applications/*.xml in
# install/post-install/14-mime-packages.sh; an updated checkout has those
# sources, but an existing user's XDG data directories do not.
#
# Idempotent: safe to re-run after the migrate runner retries a failed script.

set -u

GREEN=$'\e[0;32m'
RESET=$'\e[0m'
SELF="${0##*/}"
SELF="${SELF/.sh/}"

: "${VIBRANIUM:=$HOME/.local/share/vibranium}"

# Migrations run outside the installer, where the XDG variables are not
# exported. Use the spec defaults so the paths never collapse to "/applications".
data_dir="${XDG_DATA_HOME:-$HOME/.local/share}"
apps_dir="$data_dir/applications"
mime_dir="$data_dir/mime"
mime_packages="$mime_dir/packages"
source_entry="$VIBRANIUM/applications/canvas.desktop"
source_mime="$VIBRANIUM/applications/x-vibranium-canvas.xml"

for source in "$source_entry" "$source_mime"; do
  if [[ ! -f $source ]]; then
    echo "${GREEN}[MIGRATION|$SELF]${RESET} Missing $source" >&2
    exit 1
  fi
done

mkdir -p "$apps_dir" "$mime_packages" || exit 1
cp -a --no-preserve=ownership "$source_entry" "$apps_dir/canvas.desktop" || exit 1
cp -a --no-preserve=ownership "$source_mime" "$mime_packages/x-vibranium-canvas.xml" || exit 1

if command -v update-mime-database > /dev/null 2>&1; then
  update-mime-database "$mime_dir" || \
    echo "${GREEN}[MIGRATION|$SELF]${RESET} Could not refresh the MIME database" >&2
else
  echo "${GREEN}[MIGRATION|$SELF]${RESET} update-mime-database is unavailable; the .canvas type is not registered yet" >&2
fi

if command -v update-desktop-database > /dev/null 2>&1; then
  update-desktop-database "$apps_dir" || \
    echo "${GREEN}[MIGRATION|$SELF]${RESET} Could not refresh the desktop database" >&2
else
  echo "${GREEN}[MIGRATION|$SELF]${RESET} update-desktop-database is unavailable; the entry is installed but not indexed yet" >&2
fi

if command -v xdg-mime > /dev/null 2>&1; then
  if xdg-mime default canvas.desktop application/x-vibranium-canvas; then
    echo "${GREEN}[MIGRATION|$SELF]${RESET} Installed Canvas and registered application/x-vibranium-canvas"
  else
    echo "${GREEN}[MIGRATION|$SELF]${RESET} Installed Canvas, but could not set the default handler; set it manually with xdg-mime" >&2
  fi
else
  echo "${GREEN}[MIGRATION|$SELF]${RESET} xdg-mime is unavailable; set canvas.desktop as the default handler manually" >&2
fi
