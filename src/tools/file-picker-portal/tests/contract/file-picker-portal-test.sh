#!/bin/bash
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../../.. && pwd)"
  export VB_REPO_ROOT
fi
# Suite: file-picker-portal - the native FileChooser backend's admission
# policy, plus frontend fallback selection in a private D-Bus session.
# The live frontend<->backend protocol (handle/Response/Close) is proven
# by cli/portal-impl through the backend's test driver, and the window
# by qml/file-picker-window. Isolated XDG dirs: nothing here touches
# the host session.

source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"

t_init "file-picker-portal" "FileChooser backend through the xdg-desktop-portal frontend"

require_tools python3 dbus-run-session

t_section "the admission policy is pinned (11 section 3.6)"
PORTAL_SERVICE_H="$VIBRANIUM_DIR/src/tools/file-picker-portal/src/portalservice.h"
PORTAL_SERVICE_CPP="$VIBRANIUM_DIR/src/tools/file-picker-portal/src/portalservice.cpp"
t_file "the portal service header exists" "$PORTAL_SERVICE_H"
t_file "the portal service implementation exists" "$PORTAL_SERVICE_CPP"
t_contains "at most 31 requests queue" "static constexpr int kMaxQueued = 31;" "$(<"$PORTAL_SERVICE_H")"
t_contains "a full queue is rejected before export" "file-picker portal: queue full, rejecting request" \
  "$(grep -A6 '_queue.size() >= kMaxQueued' "$PORTAL_SERVICE_CPP")"
t_contains "the queue-full path replies immediately" "sendImmediateReply(request->call);" \
  "$(grep -A6 '_queue.size() >= kMaxQueued' "$PORTAL_SERVICE_CPP")"
t_contains "the queue-full path returns before admission" "return;" \
  "$(grep -A6 '_queue.size() >= kMaxQueued' "$PORTAL_SERVICE_CPP")"
QUEUE_FULL_LINE="$(grep -n '_queue.size() >= kMaxQueued' "$PORTAL_SERVICE_CPP" | head -1 | cut -d: -f1)"
REGISTER_OBJECT_LINE="$(grep -n 'bus.registerObject(path, object' "$PORTAL_SERVICE_CPP" | head -1 | cut -d: -f1)"
if [[ -n $QUEUE_FULL_LINE && -n $REGISTER_OBJECT_LINE && $QUEUE_FULL_LINE -lt $REGISTER_OBJECT_LINE ]]; then
  t_ok "the queue-full check precedes registerObject" \
    "queue-full line $QUEUE_FULL_LINE < registerObject line $REGISTER_OBJECT_LINE"
else
  t_no "the queue-full check precedes registerObject" \
    "queue-full=$QUEUE_FULL_LINE registerObject=$REGISTER_OBJECT_LINE"
fi
t_contains "a failed registerObject replies immediately" "sendImmediateReply(request->call);" \
  "$(grep -A6 'if (!bus.registerObject(path, object' "$PORTAL_SERVICE_CPP")"
t_contains "a failed registerObject deletes the request object" "delete object;" \
  "$(grep -A6 'if (!bus.registerObject(path, object' "$PORTAL_SERVICE_CPP")"
t_contains "a failed registerObject returns before admission" "return;" \
  "$(grep -A6 'if (!bus.registerObject(path, object' "$PORTAL_SERVICE_CPP")"

if [[ ! -x /usr/lib/xdg-desktop-portal ]]; then
  t_block "xdg-desktop-portal frontend not installed"
  t_summary
  exit 0
fi
# Runner resolves this backend only via the declared file-picker-portal
# artifact (fail-closed below if unset); VB_TEST_RUN_ID is set only by
# the runner. Direct runs keep the legacy dev-build fallback.
if [[ -z ${VB_TEST_RUN_ID:-} ]]; then
  PORTAL_BIN="${VB_FILE_PICKER_PORTAL_BIN:-$VIBRANIUM_DIR/src/tools/file-picker-portal/build/bin/vb-core-file-picker-portal}"
elif [[ -z ${VB_FILE_PICKER_PORTAL_BIN:-} ]]; then
  t_block "vb-core-file-picker-portal: declared artifact env VB_FILE_PICKER_PORTAL_BIN unset under runner"
else
  PORTAL_BIN="$VB_FILE_PICKER_PORTAL_BIN"
fi
if [[ ! -x "$PORTAL_BIN" ]]; then
  t_block "vb-core-file-picker-portal not prepared (runner artifact or dev build missing)"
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

cp "$VIBRANIUM_DIR/src/tools/file-picker-portal/share/vibranium.portal" \
  "$XDG_DATA_HOME/xdg-desktop-portal/portals/vibranium.portal"
sed "s|@EXECUTABLE@|$PORTAL_BIN|" \
  "$VIBRANIUM_DIR/src/tools/file-picker-portal/share/org.freedesktop.impl.portal.desktop.vibranium.service" \
  > "$XDG_DATA_HOME/dbus-1/services/org.freedesktop.impl.portal.desktop.vibranium.service"
cat > "$XDG_CONFIG_HOME/xdg-desktop-portal/portals.conf" <<'EOF'
[preferred]
default=hyprland;gtk
org.freedesktop.impl.portal.FileChooser=vibranium;gtk
EOF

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
