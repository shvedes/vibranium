#!/bin/bash
#
# Move existing installs to wshift: the night light engine is now a daemon
# reached over its own control socket, the temperature key lives under
# shell.nightLight, and the day/night schedule is part of the settings.
#
# Idempotent: safe to re-run after the migrate runner retries a failed script.

set -u

GREEN=$'\e[0;32m'
RESET=$'\e[0m'
SELF="${0##*/}"
SELF="${SELF/.sh/}"

: "${VIBRANIUM:=$HOME/.local/share/vibranium}"

# Migrations run outside the installer, where the XDG variables are not
# exported. Use the spec defaults so a path never collapses to "/...".
config_dir="${XDG_CONFIG_HOME:-$HOME/.config}"
state_dir="${XDG_STATE_HOME:-$HOME/.local/state}/vibranium"
settings="$config_dir/vibranium/settings.json"

note() {
  echo "${GREEN}[MIGRATION|$SELF]${RESET} $*" >&2
}

# The temperature moved from the statusbar namespace to shell.nightLight, and
# the other filter fields belong there now too. The rename keeps a custom
# temperature; a missing key leaves the schema default in place.
if [[ -f "$settings" ]] && command -v jq > /dev/null 2>&1; then
  if jq -e '(.shell.statusbar // {}) | has("nightLightTemperature")' \
    "$settings" > /dev/null 2>&1; then
    tmp="$(mktemp "$settings.XXXXXX")" || exit 1
    if jq '
      .shell.nightLight = ((.shell.nightLight // {})
        + {temperature: ((.shell.nightLight.temperature)
          // .shell.statusbar.nightLightTemperature // 3000)})
      | .shell.statusbar |= del(.nightLightTemperature)
    ' "$settings" > "$tmp"; then
      mv -f "$tmp" "$settings" || {
        rm -f "$tmp"
        exit 1
      }
      note "Moved the night light temperature to shell.nightLight"
    else
      rm -f "$tmp"
      exit 1
    fi
  fi
fi

# The old filter is gone: stop its unit before removing the config, so a
# live daemon cannot rewrite the file afterwards.
if command -v systemctl > /dev/null 2>&1; then
  systemctl --user disable --now hyprsunset > /dev/null 2>&1 || true
fi

rm -f "$config_dir/hypr/hyprsunset.conf"
rm -f "$state_dir/nightshift"

# The package is no longer used. Drop it only when sudo can run without a
# prompt: a migration must never block the update waiting for a password.
if pacman -Q hyprsunset > /dev/null 2>&1 && sudo -n true > /dev/null 2>&1; then
  sudo -n pacman -Rns --noconfirm hyprsunset > /dev/null 2>&1 || true
fi

# wshift is built from source because it is not packaged. A VM never had the
# filter, and the unit and binary only matter on a real GPU.
chassis=""
[[ -f "$HOME/.local/state/vibranium/chassis-type" ]] &&
  chassis="$(< "$HOME/.local/state/vibranium/chassis-type")"

# The helper lives in the checkout, which is not on PATH outside a uwsm
# session; the commands it needs (git, make, jq) still come from PATH.
PATH="$VIBRANIUM/src/commands:$PATH"
export PATH

if [[ "$chassis" != vm ]]; then
  # wshift ships its own user unit. The setup step installs the binary and
  # the unit together, so an older install without the unit is refreshed.
  if [[ ! -x "$HOME/.local/bin/wshift" || ! -f "$HOME/.local/share/systemd/user/wshift.service" ]]; then
    "$VIBRANIUM/src/commands/vb-setup-wshift" || {
      note "Could not build wshift; run vb-setup-wshift after installing base-devel, git, json-c and wayland"
      exit 1
    }
  fi

  systemctl --user daemon-reload || true
  systemctl --user enable --now wshift > /dev/null 2>&1 || true

  # The daemon starts from defaults; converge it on the stored settings so
  # the filter state survives the switch even when the shell is not running.
  if [[ -x "$VIBRANIUM/src/commands/vb-cmd-nightshift" ]]; then
    "$VIBRANIUM/src/commands/vb-cmd-nightshift" --apply > /dev/null 2>&1 || \
      note "Could not apply the night light settings; the shell will converge on its next write"
  fi
fi

note "Night light now runs on wshift"
