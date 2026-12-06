#!/bin/bash
#
# Refresh Paint's desktop entry for existing installs so the launcher picks up
# the dedicated paintbrush icon. Fresh installs already copy
# applications/*.desktop in install/post-install/00-configs.sh.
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
source_entry="$VIBRANIUM/applications/paint.desktop"

if [[ ! -f $source_entry ]]; then
  echo "${GREEN}[MIGRATION|$SELF]${RESET} Missing $source_entry" >&2
  exit 1
fi

mkdir -p "$apps_dir" || exit 1
cp -a --no-preserve=ownership "$source_entry" "$apps_dir/paint.desktop" || exit 1

if command -v update-desktop-database > /dev/null 2>&1; then
  update-desktop-database "$apps_dir" || \
    echo "${GREEN}[MIGRATION|$SELF]${RESET} Could not refresh the desktop database" >&2
else
  echo "${GREEN}[MIGRATION|$SELF]${RESET} update-desktop-database is unavailable; the entry is installed but not indexed yet" >&2
fi

echo "${GREEN}[MIGRATION|$SELF]${RESET} Refreshed Paint's desktop entry"
