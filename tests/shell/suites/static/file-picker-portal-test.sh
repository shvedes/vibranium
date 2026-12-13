#!/bin/bash
# Suite: file-picker-portal - the native FileChooser backend exercised
# through the real xdg-desktop-portal frontend in a private D-Bus session.
# The shell is a fake bridge client (see the fixture), so this proves the
# frontend<->backend protocol (handle/Response/Close/shell-loss), while
# suites/qml/file-picker-test.sh covers the window. Isolated XDG dirs and
# a stubbed systemctl target: nothing here touches the host session.

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"

t_init "file-picker-portal" "FileChooser backend through the xdg-desktop-portal frontend"

require_tools python3 dbus-run-session
if [[ ! -x /usr/lib/xdg-desktop-portal ]]; then
  t_block "xdg-desktop-portal frontend not installed"
  t_summary
  exit 0
fi
# Runner resolves this backend only via the declared file-picker-portal
# artifact (fail-closed below if unset); VB_TEST_RUN_ID is set only by
# the runner. Direct runs keep the legacy dev-build fallback.
if [[ -z ${VB_TEST_RUN_ID:-} ]]; then
  PORTAL_BIN="${VB_FILE_PICKER_PORTAL_BIN:-$VIBRANIUM_DIR/native/apps/file-picker/build/bin/vb-file-picker-portal}"
elif [[ -z ${VB_FILE_PICKER_PORTAL_BIN:-} ]]; then
  t_block "vb-file-picker-portal: declared artifact env VB_FILE_PICKER_PORTAL_BIN unset under runner"
else
  PORTAL_BIN="$VB_FILE_PICKER_PORTAL_BIN"
fi
if [[ ! -x "$PORTAL_BIN" ]]; then
  t_block "vb-file-picker-portal not prepared (runner artifact or dev build missing)"
  t_summary
  exit 0
fi

ROOT="$(mktemp -d "${TMPDIR:-/tmp}/vb-portal.XXXXXX")"
trap_add 'rm -rf "$ROOT"'
export HOME="$ROOT/home"
export XDG_CONFIG_HOME="$ROOT/config"
export XDG_DATA_HOME="$ROOT/data"
export XDG_RUNTIME_DIR="$ROOT/runtime"
export XDG_CURRENT_DESKTOP="Hyprland"
export XDG_DATA_DIRS="/usr/share"
export VB_FILE_PICKER_PORTAL_SOCKET="$XDG_RUNTIME_DIR/file-picker-portal.sock"
export VB_FILE_PICKER_PORTAL_IDLE_MS=30000
export VB_FILE_PICKER_PORTAL_SHELL_WAIT_MS=3000
export VB_PICKER_FIXTURE="$ROOT/fixture"
mkdir -p "$HOME" "$XDG_RUNTIME_DIR" "$VB_PICKER_FIXTURE" \
  "$XDG_CONFIG_HOME/xdg-desktop-portal" \
  "$XDG_DATA_HOME/xdg-desktop-portal/portals" \
  "$XDG_DATA_HOME/dbus-1/services"
chmod 700 "$XDG_RUNTIME_DIR"
printf 'hello\n' > "$VB_PICKER_FIXTURE/hello.txt"
printf 'reserved\n' > "$VB_PICKER_FIXTURE/a b%c#.txt"
python3 -c "import os,sys; open(os.path.join(sys.argv[1].encode(), b'bad\xffname.txt'),'wb').write(b'x')" "$VB_PICKER_FIXTURE"
ln -s missing-target "$VB_PICKER_FIXTURE/broken-link"

cp "$VIBRANIUM_DIR/native/apps/file-picker/share/vibranium.portal" \
  "$XDG_DATA_HOME/xdg-desktop-portal/portals/vibranium.portal"
sed "s|@EXECUTABLE@|$PORTAL_BIN|" \
  "$VIBRANIUM_DIR/native/apps/file-picker/share/org.freedesktop.impl.portal.desktop.vibranium.service" \
  > "$XDG_DATA_HOME/dbus-1/services/org.freedesktop.impl.portal.desktop.vibranium.service"
cat > "$XDG_CONFIG_HOME/xdg-desktop-portal/portals.conf" <<'EOF'
[preferred]
default=hyprland;gtk
org.freedesktop.impl.portal.FileChooser=vibranium;gtk
EOF

OUT="$ROOT/out.txt"
dbus-run-session -- bash -c \
  'timeout 90 python3 "$1" "$2"' _ \
  "$TESTS_SHELL_DIR/suites/static/fixtures/file-picker-portal.py" "$OUT" \
  > "$OUT" 2>&1 || true

if ! grep -q '##DONE##' "$OUT"; then
  t_no "the portal probe reached ##DONE##" "$(tail -40 "$OUT")"
else
  kv() { sed -n "s/.*##KV## $1=//p" "$OUT" | head -1; }
  t_eq "the frontend owns its bus name" "True" "$(kv frontendOwned)"
  t_eq "the backend received the OpenFile" "True" "$(kv backendGotOpen)"
  t_eq "the filters survived the frontend" "True" "$(kv backendSawFilter)"
  t_eq "the frontend answered the call" "True" "$(kv openResponded)"
  t_eq "the response code is success" "0" "$(kv openResponseCode)"
  t_contains "the chosen URI came back" "hello.txt" "$(kv openUris)"
  t_contains "the choice came back" "utf8" "$(kv openChoices)"
  t_eq "the current filter came back" "Text" "$(kv openFilterName)"
  t_eq "the backend received the SaveFile" "True" "$(kv backendGotSave)"
  t_eq "Close was forwarded to the shell" "True" "$(kv closeForwarded)"
  t_eq "the backend received the third request" "True" "$(kv backendGotThird)"
  t_eq "shell loss did not hang the caller" "True" "$(kv shellLossResponded)"
  if [[ "$(kv shellLossResponseCode)" != "0" ]]; then
    t_ok "shell loss answered with a non-success response ($(kv shellLossResponseCode))"
  else
    t_no "shell loss answered with a non-success response" "got success"
  fi
fi

# Impl-level lifecycle: delayed shell handshake, queued cancellation,
# URI encoding incl. non-UTF-8 via pathKey, backend termination.
export VB_PICKER_PORTAL_BIN="$PORTAL_BIN"
rm -f "$VB_FILE_PICKER_PORTAL_SOCKET"
OUT2="$ROOT/out2.txt"
VB_PICKER_IDLE_MS="${VB_PICKER_IDLE_MS:-700}" dbus-run-session -- bash -c \
  'timeout 120 python3 "$1"' _ \
  "$TESTS_SHELL_DIR/suites/static/fixtures/file-picker-portal-impl.py" \
  > "$OUT2" 2>&1 || true
kv2() { sed -n "s/.*##KV## $1=//p" "$OUT2" | head -1; }
if ! grep -q '##DONE##' "$OUT2"; then
  t_no "the impl probe reached ##DONE##" "$(tail -30 "$OUT2")"
else
  t_eq "a request before the shell still presents" "True" "$(kv2 delayedShellPresented)"
  t_eq "the delayed-shell call completes" "True" "$(kv2 delayedShellCompleted)"
  t_eq "the second request presents" "True" "$(kv2 secondPresented)"
  t_eq "the third call waits queued" "True" "$(kv2 queuedNotPresented)"
  t_eq "closing a queued request completes it" "True" "$(kv2 queuedCancelCompleted)"
  t_eq "a cancelled queued request never presents" "True" "$(kv2 queuedCancelNotPresented)"
  t_eq "the presented call still completes" "True" "$(kv2 presentedCompletedAfterQueuedCancel)"
  t_eq "reserved characters percent-encode" \
    "file://$VB_PICKER_FIXTURE/a%20b%25c%23.txt" "$(kv2 reservedUri)"
  t_eq "non-UTF-8 names survive via pathKey" \
    "file://$VB_PICKER_FIXTURE/bad%FFname.txt" "$(kv2 nonUtf8Uri)"
  t_eq "the reconnect-test request presented" "True" "$(kv2 reconnectPresented)"
  t_eq "a reconnect re-presents the live request" "True" "$(kv2 reconnectRePresented)"
  t_eq "reconnect does not complete the request early" "True" "$(kv2 reconnectNotCompletedEarly)"
  t_eq "the reconnected request completes" "True" "$(kv2 reconnectCompletes)"
  t_eq "the owner shell presented the request" "True" "$(kv2 ownerPresented)"
  t_eq "a competing hello received nothing" "True" "$(kv2 rivalGotNothing)"
  t_eq "the competing hello did not complete the request" "True" "$(kv2 ownerKeptRequest)"
  t_eq "the owner shell completes normally" "True" "$(kv2 ownerCompletesNormally)"
  t_note "portal backend poll details: keptAlive=$(kv2 idleKeptAliveWhilePresentedDetail) resident=$(kv2 idleResidentWhileShellConnectedDetail)"
  t_eq "the idle-test request presented" "True" "$(kv2 idlePresented)"
  t_eq "a presented request survives the idle boundary" "True" "$(kv2 idleKeptAliveWhilePresented)"
  t_eq "the idle timer did not complete it early" "True" "$(kv2 idleDidNotCompleteEarly)"
  t_eq "the idle-survived request still completes" "True" "$(kv2 idleRequestStillCompletes)"
  t_eq "the service stays resident while the shell is connected" "True" "$(kv2 idleResidentWhileShellConnected)"
  t_eq "the service exits after shell loss" "True" "$(kv2 idleExitsAfterShellLoss)"
  t_eq "an untouched service exits on its own" "True" "$(kv2 idleExitsUntouched)"
  t_eq "interior-NUL folder input is rejected" "True" "$(kv2 malformedRejected)"
  t_eq "malformed input never reaches the shell" "True" "$(kv2 malformedNeverPresented)"
  t_eq "a broken symlink selection succeeds" "True" "$(kv2 brokenLinkAccepted)"
  t_eq "the kill-test request presented first" "True" "$(kv2 killPresented)"
  t_note "portal kill detail: $(kv2 killSurfacedDetail)"
  t_eq "backend death surfaces as a call error" "True" "$(kv2 killSurfacedError)"
  t_eq "backend death does not hang the caller" "True" "$(kv2 killDidNotHang)"
fi

# GTK fallback: with our service file absent the frontend must select the
# GTK backend for FileChooser (the configured fallback list at work).
mkdir -p "$ROOT/gtkdata/dbus-1/services" "$ROOT/gtkdata/xdg-desktop-portal/portals" \
  "$ROOT/gtkconfig/xdg-desktop-portal"
cp "$XDG_CONFIG_HOME/xdg-desktop-portal/portals.conf" \
  "$ROOT/gtkconfig/xdg-desktop-portal/portals.conf"
FLOG="$ROOT/frontend-fallback.log"
XDG_DATA_HOME="$ROOT/gtkdata" XDG_CONFIG_HOME="$ROOT/gtkconfig" \
dbus-run-session -- bash -c \
  '/usr/lib/xdg-desktop-portal --verbose > "$1" 2>&1 & pid=$!; sleep 6; kill $pid 2>/dev/null; wait $pid 2>/dev/null' \
  _ "$FLOG" >/dev/null 2>&1 || true
if grep -q "Using gtk.portal for org.freedesktop.impl.portal.FileChooser" "$FLOG"; then
  t_ok "the frontend falls back to gtk without our backend"
else
  t_no "the frontend falls back to gtk without our backend" "$(tail -20 "$FLOG")"
fi

# Runtime failure fallback: our service file exists but the executable
# dies immediately (/bin/false). The frontend must still fall back to
# GTK instead of wedging on a dead impl.
mkdir -p "$ROOT/faildata/dbus-1/services" "$ROOT/failconfig/xdg-desktop-portal"
cp "$XDG_CONFIG_HOME/xdg-desktop-portal/portals.conf"   "$ROOT/failconfig/xdg-desktop-portal/portals.conf"
printf '[D-BUS Service]\nName=org.freedesktop.impl.portal.desktop.vibranium\nExec=/bin/false\n'   > "$ROOT/faildata/dbus-1/services/org.freedesktop.impl.portal.desktop.vibranium.service"
FLOG2="$ROOT/frontend-failback.log"
XDG_DATA_HOME="$ROOT/faildata" XDG_CONFIG_HOME="$ROOT/failconfig" XDG_DATA_DIRS="/usr/share" dbus-run-session -- bash -c \
  '/usr/lib/xdg-desktop-portal --verbose > "$1" 2>&1 & pid=$!; sleep 6; kill $pid 2>/dev/null; wait $pid 2>/dev/null' \
  _ "$FLOG2" >/dev/null 2>&1 || true
if grep -q "Using gtk.portal for org.freedesktop.impl.portal.FileChooser" "$FLOG2"; then
  t_ok "the frontend falls back to gtk when our backend dies on activation"
else
  t_no "the frontend falls back to gtk when our backend dies on activation" "$(tail -15 "$FLOG2")"
fi

t_summary
