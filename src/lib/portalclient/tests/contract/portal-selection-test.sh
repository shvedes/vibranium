#!/bin/bash
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../../.. && pwd)"
  export VB_REPO_ROOT
fi
# Suite: portal-selection - backend selection: enabling the FileChooser
# backend through vb-lib-core makes the real xdg-desktop-portal frontend
# resolve vibranium for FileChooser with Settings/OpenURI resolution
# unchanged, and disabling it restores the previous backend with portals.conf
# byte-identical (sha256) to its pre-enable state.
#
# Harness shape (adapted from the portal-impl suite): the suite starts
# its own private bus with VB_PICKER_PRESENTATION=window,
# VB_PICKER_TEST_DRIVER, QT_QPA_PLATFORM=offscreen in the bus daemon's
# environment (D-Bus-activated services inherit it), installs the
# vibranium impl service file + portal descriptor into the temp
# XDG_DATA_HOME, and pre-seeds a deterministic <desktop>-portals.conf
# (previous FileChooser=gtk). XDG_CURRENT_DESKTOP=Hyprland: vb-lib-core
# (vb::portal_backend_conf) resolves the first existing
# $XDG_CONFIG_HOME/xdg-desktop-portal/<lower(desktop)>-portals.conf,
# and the frontend loads that same hyprland-portals.conf for desktop
# 'hyprland', so tool and frontend agree on the file.
#
# The frontend is started manually (not via D-Bus activation) with
# --verbose (its XDP: debug stream) and restarted between phases: it
# resolves backends and creates their proxies at startup, so a conf
# change takes effect on the restarted frontend (the migration
# restarts the frontend for the same reason). Manual start also gives
# this suite the frontend pid/log for deterministic kill/restart.
# Nothing here touches the host session bus; cleanup kills only the
# owners of the frontend/impl/gtk names on *this* bus (via
# GetConnectionUnixProcessID) and this suite's bus pid, zombie-aware.

source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"

t_init "portal-selection" "portals.conf backend selection: enable reaches vibranium, disable restores previous backend byte-identical"

require_tools python3 dbus-daemon timeout sha256sum

FRONTEND_BIN="${VB_PORTAL_SELECTION_FRONTEND:-/usr/lib/xdg-desktop-portal}"
if [[ ! -x $FRONTEND_BIN ]]; then
  t_block "real xdg-desktop-portal frontend not present at $FRONTEND_BIN (required)"
fi

t_section "the prepared artifacts"
# Runner resolves these only via the declared file-picker-portal
# artifact (fail-closed below if unset); VB_TEST_RUN_ID is set only by
# the runner. Direct runs keep the legacy dev-build fallback (the
# portal-impl pattern).
if [[ -z ${VB_TEST_RUN_ID:-} ]]; then
  HOOKS_BIN="${VB_FILE_PICKER_PORTAL_HOOKS_BIN:-$VIBRANIUM_DIR/src/tools/file-picker-portal/build/tests/vb-file-picker-portal-hooks}"
elif [[ -z ${VB_FILE_PICKER_PORTAL_HOOKS_BIN:-} ]]; then
  t_block "file-picker-portal: declared artifact env VB_FILE_PICKER_PORTAL_HOOKS_BIN unset under runner"
else
  HOOKS_BIN="$VB_FILE_PICKER_PORTAL_HOOKS_BIN"
fi
if [[ ! -x $HOOKS_BIN ]]; then
  t_block "vb-core-file-picker-portal-hooks not prepared (runner artifact or dev build missing): $HOOKS_BIN"
fi
t_ok "portal artifacts and real frontend are prepared" "hooks=$HOOKS_BIN frontend=$FRONTEND_BIN"

ROOT="$(mktemp -d "${TMPDIR:-/tmp}/vb-portal-selection.XXXXXX")"
BUS_PID=""
CLEANUP_FRONTEND_DEAD=""
CLEANUP_IMPL_DEAD=""
CLEANUP_STUB_DEAD=""
CLEANUP_BUS_DEAD=""
CLEANUP_DETAIL=""

_pid_dead() {
  local pid="$1" state=""
  [[ -n $pid ]] || return 0
  [[ -d /proc/$pid ]] || return 0
  state="$(cat "/proc/$pid/stat" 2>/dev/null)"
  state="${state##*) }"
  [[ ${state%% *} == "Z" ]]
}

_kill_pid_poll() {
  # _kill_pid_poll <pid> - TERM, poll up to ~5 s (zombie-aware), KILL.
  local pid="$1" i=0 state=""
  [[ -n $pid && -d /proc/$pid ]] || return 0
  _pid_dead "$pid" && return 0
  kill -TERM "$pid" 2>/dev/null
  while [[ -d /proc/$pid && $i -lt 250 ]]; do
    state="$(cat "/proc/$pid/stat" 2>/dev/null)"
    state="${state##*) }"
    [[ ${state%% *} == "Z" ]] && break
    sleep 0.02
    i=$((i + 1))
  done
  if [[ -d /proc/$pid ]] && ! _pid_dead "$pid"; then
    kill -KILL "$pid" 2>/dev/null
    sleep 0.2
  fi
}

_owner_pid() {
  # _owner_pid <bus-name> - pid owning the name on OUR bus, or empty.
  [[ -n ${DBUS_SESSION_BUS_ADDRESS:-} ]] || return 0
  python3 -c '
import gi, sys
gi.require_version("Gio", "2.0")
from gi.repository import Gio, GLib
addr, name = sys.argv[1], sys.argv[2]
try:
    conn = Gio.DBusConnection.new_for_address_sync(
        addr,
        Gio.DBusConnectionFlags.AUTHENTICATION_CLIENT
        | Gio.DBusConnectionFlags.MESSAGE_BUS_CONNECTION, None, None)
    v = conn.call_sync("org.freedesktop.DBus", "/org/freedesktop/DBus",
                       "org.freedesktop.DBus", "GetNameOwner",
                       GLib.Variant("(s)", (name,)),
                       GLib.VariantType("(s)"), Gio.DBusCallFlags.NONE, 5000, None)
    owner = v.get_child_value(0).get_string()
    v = conn.call_sync("org.freedesktop.DBus", "/org/freedesktop/DBus",
                       "org.freedesktop.DBus", "GetConnectionUnixProcessID",
                       GLib.Variant("(s)", (owner,)),
                       GLib.VariantType("(u)"), Gio.DBusCallFlags.NONE, 5000, None)
    print(v.get_child_value(0).get_uint32())
except Exception:
    pass
' "$DBUS_SESSION_BUS_ADDRESS" "$1" 2>/dev/null
}

cleanup_selection() {
  # Kill only owners of names on OUR bus, then OUR bus. Idempotent;
  # also the EXIT safety net (covers a fixture killed by timeout,
  # which would otherwise orphan its manually-started frontend).
  local pid=""
  pid="$(_owner_pid org.freedesktop.portal.Desktop)"
  if [[ -n $pid && $pid =~ ^[0-9]+$ ]]; then
    _kill_pid_poll "$pid"
    _pid_dead "$pid" && CLEANUP_FRONTEND_DEAD="True" || CLEANUP_FRONTEND_DEAD="False"
    CLEANUP_DETAIL="frontend-pid=$pid"
  else
    CLEANUP_FRONTEND_DEAD="True"
  fi
  pid="$(_owner_pid org.freedesktop.impl.portal.desktop.vibranium)"
  if [[ -n $pid && $pid =~ ^[0-9]+$ ]]; then
    _kill_pid_poll "$pid"
    _pid_dead "$pid" && CLEANUP_IMPL_DEAD="True" || CLEANUP_IMPL_DEAD="False"
    CLEANUP_DETAIL="$CLEANUP_DETAIL impl-pid=$pid"
  else
    CLEANUP_IMPL_DEAD="True"
  fi
  pid="$(_owner_pid org.freedesktop.impl.portal.desktop.gtk)"
  if [[ -n $pid && $pid =~ ^[0-9]+$ ]]; then
    _kill_pid_poll "$pid"
    _pid_dead "$pid" && CLEANUP_STUB_DEAD="True" || CLEANUP_STUB_DEAD="False"
    CLEANUP_DETAIL="$CLEANUP_DETAIL gtk-pid=$pid"
  else
    # No gtk owner: the stub lived in the (now exited) fixture process.
    CLEANUP_STUB_DEAD="True"
  fi
  if [[ -n ${BUS_PID:-} ]]; then
    _kill_pid_poll "$BUS_PID"
    _pid_dead "$BUS_PID" && CLEANUP_BUS_DEAD="True" || CLEANUP_BUS_DEAD="False"
    CLEANUP_DETAIL="$CLEANUP_DETAIL bus-pid=$BUS_PID"
  else
    CLEANUP_BUS_DEAD="True"
  fi
}
trap_add cleanup_selection
trap_add 'rm -rf "$ROOT"'

# Fixed roots and the bus-daemon environment the activated impl inherits.
DESKTOP="Hyprland"
DESKTOP_LOWER="$(printf '%s' "$DESKTOP" | tr '[:upper:]' '[:lower:]')"
export HOME="$ROOT/home"
export XDG_CONFIG_HOME="$ROOT/config"
export XDG_DATA_HOME="$ROOT/data"
export XDG_RUNTIME_DIR="$ROOT/runtime"
export XDG_STATE_HOME="$ROOT/state-home"
export XDG_DATA_DIRS="/usr/share"
export XDG_CURRENT_DESKTOP="$DESKTOP"
export VIBRANIUM_STATE="$ROOT/state"
export VIBRANIUM_RUNTIME="$ROOT/runtime/vibranium"
export VIBRANIUM="$VIBRANIUM_DIR"
export VB_PICKER_PRESENTATION="window"
export QT_QPA_PLATFORM="offscreen"
export VB_PICKER_TEST_DRIVER="$ROOT/driver.sock"
export VB_FILE_PICKER_PORTAL_IDLE_MS=60000
export VB_PICKER_FIXTURE="$ROOT/fixture"
export VB_PORTAL_SELECTION_ROOT="$ROOT"
export VB_PORTAL_SELECTION_FRONTEND="$FRONTEND_BIN"
export XDP_DEBUG="1"
export PATH="$VIBRANIUM_DIR/src/commands:$PATH"
mkdir -p "$HOME" "$XDG_CONFIG_HOME/xdg-desktop-portal" \
         "$XDG_DATA_HOME/dbus-1/services" \
         "$XDG_DATA_HOME/xdg-desktop-portal/portals" \
         "$XDG_RUNTIME_DIR" "$VIBRANIUM_RUNTIME" "$VIBRANIUM_STATE" \
         "$XDG_STATE_HOME" "$VB_PICKER_FIXTURE"
chmod 700 "$XDG_RUNTIME_DIR"
printf 'hello\n' > "$VB_PICKER_FIXTURE/hello.txt"
printf 'stub\n' > "$VB_PICKER_FIXTURE/stub.txt"

CONF="$XDG_CONFIG_HOME/xdg-desktop-portal/$DESKTOP_LOWER-portals.conf"
export VB_PORTAL_SELECTION_CONF="$CONF"
cat > "$CONF" <<'EOF'
[preferred]
default=gtk
org.freedesktop.impl.portal.FileChooser=gtk
org.freedesktop.impl.portal.Settings=gtk
org.freedesktop.impl.portal.OpenURI=gtk
org.freedesktop.impl.portal.ScreenCast=gtk
EOF
PRE_SHA="$(sha256sum "$CONF" | cut -d' ' -f1)"
t_note "pre-enable conf $CONF sha256=$PRE_SHA"

cp "$VIBRANIUM_DIR/src/tools/file-picker-portal/share/vibranium.portal" \
  "$XDG_DATA_HOME/xdg-desktop-portal/portals/vibranium.portal"
sed "s|@EXECUTABLE@|$HOOKS_BIN|" \
  "$VIBRANIUM_DIR/src/tools/file-picker-portal/share/org.freedesktop.impl.portal.desktop.vibranium.service" \
  > "$XDG_DATA_HOME/dbus-1/services/org.freedesktop.impl.portal.desktop.vibranium.service"

t_section "the private bus"
BUS_OUT="$(dbus-daemon --session --fork --print-address=1 --print-pid=1 2>>"$ROOT/bus.log")"
DBUS_SESSION_BUS_ADDRESS="$(printf '%s\n' "$BUS_OUT" | head -n 1)"
BUS_PID="$(printf '%s\n' "$BUS_OUT" | tail -n 1)"
export DBUS_SESSION_BUS_ADDRESS
if [[ -z $DBUS_SESSION_BUS_ADDRESS || -z $BUS_PID || ! $BUS_PID =~ ^[0-9]+$ ]]; then
  t_no "private session bus started" "$BUS_OUT $(tail -5 "$ROOT/bus.log" 2>/dev/null)"
  t_summary
  exit 1
fi
t_ok "private session bus started" "pid $BUS_PID"

t_section "selection phases (fixture drives frontend/enable/disable/stub)"
OUT="$ROOT/out.txt"
timeout 110 python3 "$TESTS_SHELL_DIR/fixtures/cli/fixtures/portal-selection.py" \
  > "$OUT" 2>&1
PY_RC=$?
if [[ $PY_RC -ne 0 ]]; then
  t_note "portal-selection.py exit code $PY_RC (assertions below use whatever ##KV## lines landed)"
fi

if ! grep -q '##DONE##' "$OUT"; then
  t_no "the portal-selection probe reached ##DONE##" "$(tail -30 "$OUT")"
  cleanup_selection
  t_eq "cleanup: frontend process dead" "True" "$CLEANUP_FRONTEND_DEAD"
  t_eq "cleanup: impl process dead" "True" "$CLEANUP_IMPL_DEAD"
  t_eq "cleanup: private bus process dead" "True" "$CLEANUP_BUS_DEAD"
  t_note "cleanup detail: $CLEANUP_DETAIL"
  t_summary
  exit 1
fi
kv() { sed -n "s/.*##KV## $1=//p" "$OUT" | head -1; }

t_section "pre-enable conf (deterministic previous=gtk)"
t_eq "fixture sees the bash-recorded pre-enable sha256" "$PRE_SHA" "$(kv confShaPre)"
t_eq "pre-enable FileChooser line is gtk" \
  "org.freedesktop.impl.portal.FileChooser=gtk" "$(kv confLinePre)"
t_eq "pre-enable unrelated ScreenCast line present" "True" "$(kv unrelatedPre)"
t_eq "no portal-backend state file before enable" "False" "$(kv statePreExists)"

t_section "Phase A: Settings/OpenURI selection lines before enable"
t_eq "Phase A frontend owns its bus name" "True" "$(kv aFrontendOwned)"
A_SEL_COUNT="$(kv aSelCount)"
if [[ $A_SEL_COUNT =~ ^[0-9]+$ && $A_SEL_COUNT -ge 1 ]]; then
  t_ok "Phase A captured Settings/OpenURI selection lines (count $A_SEL_COUNT)"
else
  t_no "Phase A captured Settings/OpenURI selection lines" "count=${A_SEL_COUNT:-empty}"
fi
if [[ $(kv aSelSettingsCount) =~ ^[0-9]+$ && $(kv aSelSettingsCount) -ge 1 ]]; then
  t_ok "Phase A has a Settings selection line"
else
  t_no "Phase A has a Settings selection line" "count=$(kv aSelSettingsCount)"
fi
if [[ $(kv aSelOpenURICount) =~ ^[0-9]+$ && $(kv aSelOpenURICount) -ge 1 ]]; then
  t_ok "Phase A has an OpenURI selection line"
else
  t_no "Phase A has an OpenURI selection line" "count=$(kv aSelOpenURICount)"
fi
if [[ -s $ROOT/selection-a.txt ]]; then
  t_note "Phase A Settings/OpenURI selection lines verbatim:
$(cat "$ROOT/selection-a.txt")"
fi

t_section "enable: vb-lib-core portal backend + status"
t_eq "enable exits 0" "0" "$(kv enableRc)"
t_eq "conf FileChooser line now vibranium first" \
  "org.freedesktop.impl.portal.FileChooser=vibranium;gtk" \
  "$(kv confLineAfterEnable)"
t_eq "state file exists after enable" "True" "$(kv stateAfterEnableExists)"
t_contains "state file records previous gtk line" \
  '"previous":"org.freedesktop.impl.portal.FileChooser=gtk"' \
  "$(kv stateAfterEnableContent)"
t_contains "state file records seeded false (conf pre-existed)" \
  '"seeded":false' "$(kv stateAfterEnableContent)"
t_note "portal-backend.json after enable: $(kv stateAfterEnableContent)"
t_eq "unrelated ScreenCast line untouched by enable" "True" "$(kv unrelatedAfterEnable)"
if [[ $(kv confShaAfterEnable) != "$PRE_SHA" && -n $(kv confShaAfterEnable) ]]; then
  t_ok "conf sha256 changed on enable"
else
  t_no "conf sha256 changed on enable" "sha=$(kv confShaAfterEnable) pre=$PRE_SHA"
fi
t_eq "status after enable exits 0" "0" "$(kv statusEnableRc)"
t_eq "status after enable reports enabled yes" "yes" "$(kv statusEnableEnabled)"
t_eq "status after enable reports the <desktop> conf" "$CONF" "$(kv statusEnableConf)"

t_section "Phase B: frontend resolves vibranium for FileChooser"
t_eq "Phase B frontend owns its bus name" "True" "$(kv bFrontendOwned)"
t_contains "Phase B frontend selected vibranium.portal for FileChooser" \
  "vibranium.portal for org.freedesktop.impl.portal.FileChooser" \
  "$(kv bFileChooserUsingLine)"
t_eq "Phase B vibranium impl name gained an owner" "True" "$(kv bImplOwnedDuring)"
t_eq "Phase B impl Request Created observed (delta 1)" "1" "$(kv bCreatedDelta)"
t_eq "Phase B window presented via test driver" "True" "$(kv bPresented)"
t_eq "Phase B frontend call got a Response" "True" "$(kv bResponded)"
t_eq "Phase B Response code is 0" "0" "$(kv bCode)"
t_eq "Phase B chosen URI is the driver-selected file" \
  "file://$VB_PICKER_FIXTURE/hello.txt" "$(kv bUris)"
t_eq "Phase B no frontend call error" "" "$(kv bError)"
t_eq "Phase B vibranium impl killed explicitly after completion" \
  "True" "$(kv bImplKilled)"
t_eq "Phase B vibranium impl name gone after kill" "True" "$(kv bImplGoneAfterKill)"
t_eq "Phase B Settings/OpenURI selection sha matches Phase A" \
  "$(kv aSelSha)" "$(kv bSelSha)"
if diff -u "$ROOT/selection-a.txt" "$ROOT/selection-b.txt" > "$ROOT/sel-diff-ab.txt" 2>&1; then
  t_ok "Phase B Settings/OpenURI selection lines identical to Phase A (diff empty)"
else
  t_no "Phase B Settings/OpenURI selection lines identical to Phase A" \
    "$(cat "$ROOT/sel-diff-ab.txt")"
fi
t_note "Phase B Settings/OpenURI selection lines verbatim:
$(cat "$ROOT/selection-b.txt" 2>/dev/null)"

t_section "disable: vb-lib-core portal backend + status"
t_eq "disable exits 0" "0" "$(kv disableRc)"
t_eq "conf sha256 after disable is byte-identical to pre-enable" \
  "$PRE_SHA" "$(kv confShaAfterDisable)"
t_note "conf sha256 pre-enable=$PRE_SHA after-enable=$(kv confShaAfterEnable) after-disable=$(kv confShaAfterDisable)"
t_eq "conf FileChooser line restored to gtk" \
  "org.freedesktop.impl.portal.FileChooser=gtk" \
  "$(kv confLineAfterDisable)"
t_eq "state file gone after disable" "False" "$(kv stateAfterDisableExists)"
t_eq "unrelated ScreenCast line untouched by disable" "True" "$(kv unrelatedAfterDisable)"
t_eq "status after disable exits 1" "1" "$(kv statusDisableRc)"
t_eq "status after disable reports enabled no" "no" "$(kv statusDisableEnabled)"
t_eq "status after disable line is the restored gtk line" \
  "org.freedesktop.impl.portal.FileChooser=gtk" \
  "$(kv statusDisableLine)"

t_section "Phase C: restored conf reaches the previous (gtk stub) backend"
t_eq "gtk stub owns its bus name before Phase C frontend starts" \
  "True" "$(kv stubOwnedBeforeFrontendC)"
t_eq "Phase C frontend owns its bus name" "True" "$(kv cFrontendOwned)"
t_eq "Phase C frontend call got a Response" "True" "$(kv cResponded)"
t_eq "Phase C Response code is 0" "0" "$(kv cCode)"
t_eq "Phase C chosen URI is the stub canned URI" \
  "file://$VB_PICKER_FIXTURE/stub.txt" "$(kv cUris)"
t_eq "Phase C no frontend call error" "" "$(kv cError)"
t_eq "gtk stub received exactly one OpenFile" "1" "$(kv stubCalls)"
t_eq "gtk stub registered its Request object without error" "" "$(kv stubErrors)"
t_eq "vibranium impl did not activate in Phase C" "False" "$(kv cVibraniumOwnedAfter)"
t_eq "Phase C Settings/OpenURI selection sha matches Phase A" \
  "$(kv aSelSha)" "$(kv cSelSha)"
if diff -u "$ROOT/selection-a.txt" "$ROOT/selection-c.txt" > "$ROOT/sel-diff-ac.txt" 2>&1; then
  t_ok "Phase C Settings/OpenURI selection lines identical to Phase A (diff empty)"
else
  t_no "Phase C Settings/OpenURI selection lines identical to Phase A" \
    "$(cat "$ROOT/sel-diff-ac.txt")"
fi
t_note "Phase C Settings/OpenURI selection lines verbatim:
$(cat "$ROOT/selection-c.txt" 2>/dev/null)"

t_section "cleanup"
cleanup_selection
t_eq "cleanup: frontend process dead" "True" "$CLEANUP_FRONTEND_DEAD"
t_eq "cleanup: impl process dead" "True" "$CLEANUP_IMPL_DEAD"
t_eq "cleanup: gtk stub process dead (fixture exited, name released)" \
  "True" "$CLEANUP_STUB_DEAD"
t_eq "cleanup: private bus process dead" "True" "$CLEANUP_BUS_DEAD"
t_note "cleanup detail: $CLEANUP_DETAIL"
# QLocalServer leaves its socket file behind on exit; it lives under
# ROOT (removed by the EXIT trap) and is unlinked here once the owning
# process is verified dead.
rm -f "$VB_PICKER_TEST_DRIVER"
if [[ ! -e $VB_PICKER_TEST_DRIVER ]]; then
  t_ok "cleanup: driver socket is gone with the impl"
else
  t_no "cleanup: driver socket is gone with the impl"
fi
if grep '##KV## .*Error=' "$OUT" | grep -v 'Error=$' | grep -q '.'; then
  t_note "probe-reported case errors: $(grep '##KV## .*Error=' "$OUT" | grep -v 'Error=$' | head -5)"
fi

t_summary
