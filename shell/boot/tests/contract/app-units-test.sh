#!/bin/bash
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../.. && pwd)"
  export VB_REPO_ROOT
fi
# Suite: app-units - every D-Bus activation service that names a
# SystemdService= unit ships that unit under data/system/systemd/user, with
# Type=dbus, a BusName matching the unit's app name, ExecStart at the
# stable vb-<app> link, and no [Install] section (activated on demand,
# never started at login). dbus-broker activation fails with "unknown
# unit" when the named unit is missing; the FileChooser impl works
# without SystemdService because the broker execs it directly.
#
# Also guards the SUPER+E bind: the file manager is standalone, so the
# bind execs the vb-shell app gateway directly and works with the shell
# process stopped (js/keybind-spellings allows exactly this spawn).
# The shell router keeps its fileManager.open forwarder for any
# remaining BindShell spellings in user configs.

source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"

t_init "app-units" "app activation units ship with their D-Bus service files"

require_tools grep sed

for svc in "$VIBRANIUM_DIR"/src/apps/*/share/*.service; do
  unit="$(sed -n 's/^SystemdService=//p' "$svc" | head -n 1)"
  [[ -n "$unit" ]] || continue
  unit_file="$VIBRANIUM_DIR/data/system/systemd/user/$unit"
  if [[ "$unit" != app-*.service ]]; then
    # Login-started coordinators such as vibranium-audio.service also own a
    # D-Bus name, but are unlike on-demand per-app units: they start with the
    # graphical session and their BusName is the D-Bus service name.
    label="${unit%.service}"
    bus_name="$(sed -n 's/^Name=//p' "$svc" | head -n 1)"
    t_file "activation unit exists for $label" "$unit_file"
    [[ -f "$unit_file" ]] || continue
    t_contains "$label unit is a dbus service" "Type=dbus" "$(<"$unit_file")"
    t_contains "$label unit owns its bus name" "BusName=$bus_name" "$(<"$unit_file")"
    t_contains "$label unit execs the stable link" "ExecStart=%h/.local/bin/vibranium/vb-" "$(<"$unit_file")"
    t_contains "$label unit starts with the graphical session" \
      'WantedBy=graphical-session.target' "$(<"$unit_file")"
    continue
  fi
  app_name="${unit#app-}"
  app_name="${app_name%.service}"
  t_file "activation unit exists for $app_name" "$unit_file"
  [[ -f "$unit_file" ]] || continue
  t_contains "$app_name unit is a dbus service" "Type=dbus" "$(<"$unit_file")"
  t_contains "$app_name unit owns its bus name" "BusName=$app_name" "$(<"$unit_file")"
  t_contains "$app_name unit execs the stable link" "ExecStart=%h/.local/bin/vibranium/vb-" "$(<"$unit_file")"
  if grep -q '^\[Install\]' "$unit_file"; then
    t_no "$app_name unit is on-demand only (no [Install])" "found [Install] in $unit_file"
  else
    t_ok "$app_name unit is on-demand only (no [Install])" ""
  fi
done

BINDS="$VIBRANIUM_DIR/data/hypr/binds.lua"
t_file "the shipped binds exist" "$BINDS"
t_true "SUPER+E execs the standalone app gateway" \
  grep -q 'exec_raw("vb-shell app open fileManager")' "$BINDS"
t_true "router keeps the fileManager.open forwarder for BindShell spellings" \
  grep -q 'Exec.detached(\["vb-shell", "app", "open", "fileManager"\])' \
  "$VIBRANIUM_DIR/shell/common/bus/IpcRouter.qml"

t_summary
