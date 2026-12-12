#!/bin/bash
#
# Retire the shell PATH drop-in that the earlier native installer wrote.
#
# The migration that installed the native components already performed this
# cleanup, but it can only run once. A user whose migration ran before that
# cleanup existed keeps a file that prepends the native bin directory to every
# interactive shell PATH, which duplicates the value UWSM now provides.
#
# Only a file carrying the managed marker is removed. A user file with the
# same name, or a different file in the same directory, survives. No command
# needs a privilege, and re-running the migration is a no-op.

set -u

GREEN=$'\e[0;32m'
RESET=$'\e[0m'
SELF="${0##*/}"
SELF="${SELF/.sh/}"

config_home="${XDG_CONFIG_HOME:-$HOME/.config}"
removed=0

for dropin in "$config_home/bash/conf.d/99-vibranium-native-path.sh" \
	"$config_home/zsh/conf.d/99-vibranium-native-path.zsh" \
	"$config_home/fish/conf.d/99-vibranium-native-path.fish"; do
	if [[ -f "$dropin" ]] &&
		head -n 1 "$dropin" | grep -qF 'Managed by Vibranium native PATH'; then
		rm -f "$dropin" && ((removed += 1))
	fi
done

if ((removed > 0)); then
	echo "${GREEN}[MIGRATION|$SELF]${RESET} Removed the superseded PATH drop-in"
fi
