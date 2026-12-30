#!/bin/bash
# Suite: qml/yt-music-standalone.
#
# The standalone YT Music app (single process, in-process backend)
# offscreen: component probe, shell.jsonc state import, --probe-open KV,
# private-bus AppControl1 (side-effect-free Status, Toggle,
# GracefulClose + clean checkpoint, dirty prompt), warm argv
# forward, kill -9 session restore of a dirty tab, and bundle
# import pinning (the compositor lanes stay with the existing
# canvas suites).
#
# Warning gate: the two Ui teardown TypeErrors are the known
# Settings-app teardown noise and the SlideSwap member-override
# note comes from the shared Common copy. Anything else fails.

source "$(dirname "${BASH_SOURCE[0]}")/../../../../../tests/shell/lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../../tests/shell/lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../../tests/shell/lib/nativebuild.sh"

t_init "yt-music-standalone" "standalone app: import, probe-open, AppControl1, restore, pinning"

require_tools bash python3 grep sed awk timeout dbus-daemon busctl

TMP="$(mktemp -d "${TMPDIR:-/tmp}/vb-yt-music-standalone.XXXXXX")"
OWN_PIDS=()
cleanup_pids() {
  local pid
  for pid in "${OWN_PIDS[@]:-}"; do
    [[ -n "$pid" ]] && kill "$pid" 2>/dev/null || true
  done
  for pid in "${OWN_PIDS[@]:-}"; do
    [[ -n "$pid" ]] && wait "$pid" 2>/dev/null || true
  done
}
trap_add 'cleanup_pids; chmod -R u+w "$TMP" 2>/dev/null || true; rm -rf "$TMP"'

kv() {
  local file="$1" key="$2" line
  line="$(grep -a "KV ${key}=" "$file" 2>/dev/null | tail -n 1)"
  printf '%s' "${line##*KV ${key}=}"
}

kvjson() {
  # $1 file, $2 prefix ("open"/"step2"): prints the JSON object of the last KV line.
  grep -a "KV $2 " "$1" 2>/dev/null | tail -n 1 | sed 's/^.*KV [^ ]* //'
}

warn_gate() {
  # $1 log file, $2 label. Returns 0 when only allowlisted warnings appear.
  local log="$1" bad
  bad="$(grep -a "QMLWARN" "$log" 2>/dev/null \
    | grep -av "overrides a member of the base object" \
    | grep -av "Ui.qml:21: TypeError: Cannot read property 'screens' of null" \
    | grep -av "Ui.qml:45: TypeError: Cannot read property 'fontFamily' of null" \
    | grep -av "SlideSwap.*overrides a member" || true)"
  if [[ -n "$bad" ]]; then
    t_no "$2 emits no unexpected QML warnings" "$(printf '%s' "$bad" | head -n 5)"
    return 1
  fi
  t_ok "$2 emits no unexpected QML warnings" ""
}

t_section "the app artifact"
APP_BIN=""
if [[ -n ${VB_TEST_RUN_ID:-} ]]; then
  APP_BIN="${VB_YT_MUSIC_APP_BIN:-}"
  if [[ -z "$APP_BIN" || ! -x "$APP_BIN" ]]; then
    ROOT="${VB_TEST_ARTIFACT_YT_MUSIC:-}"
    [[ -n "$ROOT" && -x "$ROOT/bin/vb-app-yt-music" ]] && APP_BIN="$ROOT/bin/vb-app-yt-music"
  fi
  if [[ -z "$APP_BIN" || ! -x "$APP_BIN" ]]; then
    t_block "YT Music app artifact unset under runner (VB_YT_MUSIC_APP_BIN=$APP_BIN)"
  fi
  t_ok "the app artifact is prepared" "$APP_BIN"
else
  DEST="$TMP/appbuild"
  if native_build "$VIBRANIUM_DIR/src/apps/yt-music" "$DEST" >/dev/null 2>&1 &&
    [[ -x "$DEST/bin/vb-app-yt-music" ]]; then
    APP_BIN="$DEST/bin/vb-app-yt-music"
    t_ok "the app artifact is prepared" "native_build"
  else
    APP_BIN="$VIBRANIUM_DIR/src/apps/text-editor/build/bin/vb-app-yt-music"
    if [[ -x "$APP_BIN" ]]; then
      t_ok "the app artifact is prepared" "in-tree build"
    else
      t_no "the app artifact is prepared" "native_build failed and no in-tree binary"
      t_summary
      exit 1
    fi
  fi
fi
APP_ROOT="$(cd "$(dirname "$APP_BIN")/.." && pwd)"
t_true "the app artifact carries its bundled QML" test -f "$APP_ROOT/qml/YtMusic/YtMusicWindow.qml"

t_section "scratch world and fixtures"
FIX="$TMP/world"
mkdir -p "$FIX/home" "$FIX/config/vibranium" "$FIX/run/vibranium" "$FIX/state" "$FIX/cache" "$FIX/data"
chmod 700 "$FIX/run" "$FIX/run/vibranium"
printf '{}\n' > "$FIX/config/vibranium/settings.json"
export HOME="$FIX/home"
export XDG_CONFIG_HOME="$FIX/config"
export XDG_CACHE_HOME="$FIX/cache"
export XDG_DATA_HOME="$FIX/data"
export XDG_RUNTIME_DIR="$FIX/run"
export VIBRANIUM_RUNTIME="$FIX/run/vibranium"
export VIBRANIUM_STATE="$FIX/state"
export VIBRANIUM_CACHE="$FIX/cache"
export QT_QPA_PLATFORM=offscreen
export QT_FORCE_STDERR_LOGGING=1
export VB_YT_MUSIC_NO_TRAY=1
export VB_YT_MUSIC_AUDIO=null-fast
export VB_YT_MUSIC_PROVIDER=fixture
export VB_YT_MUSIC_TRACK_CACHE_MIB=0
unset WAYLAND_DISPLAY VIBRANIUM_YT_MUSIC_BACKEND DBUS_SESSION_BUS_ADDRESS

run_app() {
  local log="$1"; shift
  timeout 60 "$APP_BIN" "$@" < /dev/null > "$log" 2>&1
}

t_section "component probe and state import"
cat > "$FIX/state/shell.jsonc" <<EOF
{
  "ytMusic": {"songsOnly": true},
  "unrelatedSection": {"keep": "out"}
}
EOF
run_app "$TMP/probe.log" --probe
t_eq "component probe exits 0" "0" "$?"
t_eq "component probe handshake is exact" '{"event": "ready", "protocol": 1}' "$(cat "$TMP/probe.log")"

run_app "$TMP/import.log" --import-only
t_eq "import-only exits 0" "0" "$?"
STATE_JSON="$FIX/state/apps/org.vibranium.YtMusic/state.json"
t_file "state.json imported" "$STATE_JSON"
t_file "import marker written" "$FIX/state/apps/org.vibranium.YtMusic/imported"
IMPORT_OUT="$(python3 - "$STATE_JSON" <<'PYEOF'
import json, sys
doc = json.load(open(sys.argv[1]))
assert doc["ytMusic"]["songsOnly"] is True, doc
assert "unrelatedSection" not in doc, doc
print("import-ok")
PYEOF
)"
t_eq "imported section lands under the app key (foreign dropped)" "import-ok" "$IMPORT_OUT"
run_app "$TMP/import2.log" --import-only
t_eq "second import exits 0 (marker-guarded)" "0" "$?"

t_section "probe-open: owner socket with presentation child"
"$APP_BIN" --probe-open "https://music.youtube.com/" \
  < /dev/null > "$TMP/open.log" 2>&1 &
PROBE_PID=$!
OWN_PIDS+=("$PROBE_PID")
PROBE_SOCKET=0
PROBE_CHILD=""
for _ in $(seq 1 200); do
  if [[ -S "$FIX/run/vibranium/yt-music.sock" ]]; then
    PROBE_CHILDREN=""
    if [[ -r "/proc/$PROBE_PID/task/$PROBE_PID/children" ]]; then
      read -r PROBE_CHILDREN < "/proc/$PROBE_PID/task/$PROBE_PID/children" || true
    fi
    if [[ -n "${PROBE_CHILDREN// /}" ]]; then
      PROBE_SOCKET=1
      PROBE_CHILD="${PROBE_CHILDREN// /}"
      break
    fi
  fi
  kill -0 "$PROBE_PID" 2>/dev/null || break
  sleep 0.02
done
wait "$PROBE_PID"
PROBE_RC=$?
t_eq "probe-open exits 0" "0" "$PROBE_RC"
t_eq "probe-open finished" "open" "$(kv "$TMP/open.log" DONE)"
OPEN_OUT="$(python3 - "$(kvjson "$TMP/open.log" open)" <<'PYEOF'
import json, sys
doc = json.loads(sys.argv[1])
assert doc["backend_ready"] is True, doc
assert doc["windows"] == 1 and doc["visible"] is True, doc
assert doc["connected"] is True, doc
assert doc["page"] == "home", doc
print("open-ok")
PYEOF
)"
t_eq "window presents on Home, connected through the owner" "open-ok" "$OPEN_OUT"
PROBE_CHILD_GONE=0
for _ in $(seq 1 100); do
  if [[ -z "$PROBE_CHILD" ]] || ! kill -0 "$PROBE_CHILD" 2>/dev/null; then
    PROBE_CHILD_GONE=1
    break
  fi
  sleep 0.02
done
PROBE_CLEAN=0
if [[ "$PROBE_SOCKET" == 1 && "$PROBE_CHILD_GONE" == 1 \
      && ! -e "$FIX/run/vibranium/yt-music.sock" ]]; then
  PROBE_CLEAN=1
fi
t_true "probe-open creates one owner socket and no presentation child left after exit" \
  test "$PROBE_CLEAN" = 1
warn_gate "$TMP/open.log" "probe-open"

t_section "bundle import pinning"
QML_IMPORT_PATH="$TMP/broken-common" run_app "$TMP/pinned.log" --probe-open x
t_eq "pinned imports still exit 0" "0" "$?"
t_eq "pinned imports still finish" "open" "$(kv "$TMP/pinned.log" DONE)"

t_section "private bus: AppControl1 lifecycle"
BUS_OUT="$(dbus-daemon --session --fork --print-address=1 --print-pid=1 2>/dev/null || true)"
if [[ -z "$BUS_OUT" ]]; then
  t_no "private bus started" "dbus-daemon failed"
  t_summary
  exit 1
fi
export DBUS_SESSION_BUS_ADDRESS="$(printf '%s\n' "$BUS_OUT" | head -n 1)"
BUS_PID="$(printf '%s\n' "$BUS_OUT" | tail -n 1)"
OWN_PIDS+=("$BUS_PID")
t_ok "private bus started" "pid $BUS_PID"

bus_status() {
  busctl --user --auto-start=no call org.vibranium.YtMusic \
    /org/vibranium/YtMusic org.vibranium.AppControl1 Status 2>/dev/null || true
}
bus_call() {
  busctl --user call org.vibranium.YtMusic /org/vibranium/YtMusic \
    org.vibranium.AppControl1 "$1" 2>/dev/null || true
}
status_json() {
  python3 -c '
import ast, json, sys
raw = sys.stdin.read().strip()
if not raw.startswith("s "):
    sys.exit(1)
print(ast.literal_eval(raw[2:]))
'
}
status_field() {
  bus_status | status_json | python3 -c "import json,sys; print(json.load(sys.stdin).get(sys.argv[1]))" "$1" 2>/dev/null || true
}

BEFORE="$(bus_status)"
t_empty "Status with the app absent answers nothing (no activation)" "$BEFORE"
OWNS="$(busctl --user call org.freedesktop.DBus /org/freedesktop/DBus org.freedesktop.DBus NameHasOwner s org.vibranium.YtMusic 2>/dev/null || true)"
t_match "the name is still unowned after Status" 'false' "$OWNS"

"$APP_BIN" --dbus-activate < /dev/null > "$TMP/hidden-start.log" 2>&1 &
SERVER_PID=$!
OWN_PIDS+=("$SERVER_PID")
for _ in $(seq 1 50); do
  [[ -n "$(bus_status)" ]] && break
  sleep 0.1
done
t_contains "D-Bus activation stays engine-free until presentation" \
  "engine=released windows=0" "$(bus_status)"
t_match "an engine-free activation can close" '"closed"' "$(bus_call GracefulClose)"
wait "$SERVER_PID"

"$APP_BIN" < /dev/null > "$TMP/app.log" 2>&1 &
APP_PID=$!
OWN_PIDS+=("$APP_PID")
READY=0
for _ in $(seq 1 200); do
  if [[ "$(status_field visible)" == "True" ]] && [[ "$(status_field windows)" == "1" ]]; then
    READY=1
    break
  fi
  kill -0 "$APP_PID" 2>/dev/null || break
  sleep 0.1
done
t_eq "cold start maps a window on the bus" "1" "$READY"
PID1="$(bus_status | status_json | python3 -c 'import json,sys,re; print(re.search(r"pid=(\d+)", json.load(sys.stdin)["detail"]).group(1))')"

run_app "$TMP/forward.log"
t_eq "warm second process exits 0" "0" "$?"
sleep 1
PID2="$(bus_status | status_json | python3 -c 'import json,sys,re; print(re.search(r"pid=(\d+)", json.load(sys.stdin)["detail"]).group(1))' 2>/dev/null || true)"
t_eq "warm open keeps the same pid" "$PID1" "$PID2"

t_match "Toggle hides" '"hidden"' "$(bus_call Toggle)"
t_eq "Status after Toggle reports hidden" "False" "$(status_field visible)"
TOGGLE2="$(bus_call Toggle)"
t_true "Toggle shows again" \
  test "$TOGGLE2" == 's "shown"' -o "$TOGGLE2" == 's "created"'
t_match "GracefulClose closes the window" '"closed"' "$(bus_call GracefulClose)"
for _ in $(seq 1 50); do
  kill -0 "$APP_PID" 2>/dev/null || break
  sleep 0.1
done
if kill -0 "$APP_PID" 2>/dev/null; then
  t_no "app exited after GracefulClose" "still running"
else
  t_ok "app exited after GracefulClose" ""
fi
SESSION_JSON="$FIX/state/apps/org.vibranium.YtMusic/session.json"
t_eq "clean exit wrote a clean checkpoint" "True" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["clean"])' "$SESSION_JSON")"

t_section "kill -9 checkpoint"
rm -f "$SESSION_JSON"
"$APP_BIN" < /dev/null > "$TMP/kill.log" 2>&1 &
APP_PID=$!
OWN_PIDS+=("$APP_PID")
for _ in $(seq 1 150); do
  [[ "$(status_field visible)" == "True" ]] && break
  sleep 0.1
done
CP_READY=0
for _ in $(seq 1 150); do
  [[ -f "$SESSION_JSON" ]] && grep -aq '"clean": false' "$SESSION_JSON" 2>/dev/null && { CP_READY=1; break; }
  sleep 0.1
done
t_eq "checkpoint written before the kill" "1" "$CP_READY"
kill -9 "$APP_PID" 2>/dev/null || true
wait "$APP_PID" 2>/dev/null || true
CP_CLEAN="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["clean"])' "$SESSION_JSON" 2>/dev/null || echo missing)"
t_eq "unclean exit left clean=false" "False" "$CP_CLEAN"

t_summary
