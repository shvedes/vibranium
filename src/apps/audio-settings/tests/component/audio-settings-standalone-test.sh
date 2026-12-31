#!/bin/bash
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../../.. && pwd)"
  export VB_REPO_ROOT
fi
# Suite: qml/audio-settings-standalone.
#
# Exercises the standalone window, session activation, runtime EQ config
# recovery, crash checkpoint and bundle import pinning.

# Warning gate: the two Ui teardown TypeErrors are the known
# Settings-app teardown noise and the SlideSwap member-override
# note comes from the shared Common copy. Anything else fails.

source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"
source "$VB_REPO_ROOT/tests/shell/lib/nativebuild.sh"

t_init "audio-settings-standalone" "standalone app: import, activation, EQ restore, checkpoint, pinning"

require_tools bash python3 grep sed awk timeout dbus-daemon busctl

TMP="$(mktemp -d "${TMPDIR:-/tmp}/vb-audio-settings-standalone.XXXXXX")"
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
  APP_BIN="${VB_AUDIO_SETTINGS_APP_BIN:-}"
  if [[ -z "$APP_BIN" || ! -x "$APP_BIN" ]]; then
    ROOT="${VB_TEST_ARTIFACT_AUDIO_SETTINGS:-}"
    [[ -n "$ROOT" && -x "$ROOT/bin/vb-app-audio-settings" ]] && APP_BIN="$ROOT/bin/vb-app-audio-settings"
  fi
  if [[ -z "$APP_BIN" || ! -x "$APP_BIN" ]]; then
    t_block "Audio Settings app artifact unset under runner (VB_AUDIO_SETTINGS_APP_BIN=$APP_BIN)"
  fi
  t_ok "the app artifact is prepared" "$APP_BIN"
else
  DEST="$TMP/appbuild"
  if native_build "$VIBRANIUM_DIR/src/apps/audio-settings" "$DEST" >/dev/null 2>&1 &&
    [[ -x "$DEST/bin/vb-app-audio-settings" ]]; then
    APP_BIN="$DEST/bin/vb-app-audio-settings"
    t_ok "the app artifact is prepared" "native_build"
  else
    APP_BIN="$VIBRANIUM_DIR/src/apps/audio-settings/build/bin/vb-app-audio-settings"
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
t_true "the app artifact carries its bundled QML" test -f "$APP_ROOT/qml/AudioSettings/AudioSettingsWindow.qml"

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
unset WAYLAND_DISPLAY

run_app() {
  local log="$1"; shift
  timeout 60 "$APP_BIN" "$@" < /dev/null > "$log" 2>&1
}

t_section "private session bus"
APP_BIN_ABS="$(readlink -f "$APP_BIN")"
t_file "the app's build includes the separate coordinator" "${APP_BIN_ABS%/*}/vb-audio-coordinator"
mkdir -p "$FIX/data/dbus-1/services"
sed "s|@EXECUTABLE@|$APP_BIN_ABS|g" \
  "$VIBRANIUM_DIR/src/apps/audio-settings/share/org.vibranium.AudioSettings.service" \
  > "$FIX/data/dbus-1/services/org.vibranium.AudioSettings.service"
sed "s|@BINDIR@|${APP_BIN_ABS%/*}|g" \
  "$VIBRANIUM_DIR/src/apps/audio-settings/share/org.vibranium.Audio.service" \
  > "$FIX/data/dbus-1/services/org.vibranium.Audio.service"
BUS_OUT="$(dbus-daemon --session --fork --print-address=1 --print-pid=1 2>>"$TMP/bus.log" || true)"
if [[ -z "$BUS_OUT" ]]; then
  t_no "private bus started" "dbus-daemon failed"
  t_summary
  exit 1
fi
export DBUS_SESSION_BUS_ADDRESS="$(printf '%s\n' "$BUS_OUT" | head -n 1)"
BUS_PID="$(printf '%s\n' "$BUS_OUT" | tail -n 1)"
OWN_PIDS+=("$BUS_PID")
t_ok "private bus started" "pid $BUS_PID"

t_section "component probe and state import"
cat > "$FIX/state/shell.jsonc" <<EOF
{
  "audioSettings": {"tab": "devices"},
  "unrelatedSection": {"keep": "out"}
}
EOF
run_app "$TMP/probe.log" --probe
t_eq "component probe exits 0" "0" "$?"
t_eq "component probe handshake is exact" '{"event": "ready", "protocol": 1}' "$(cat "$TMP/probe.log")"

run_app "$TMP/import.log" --import-only
t_eq "import-only exits 0" "0" "$?"
STATE_JSON="$FIX/state/apps/org.vibranium.AudioSettings/state.json"
t_file "state.json imported" "$STATE_JSON"
t_file "import marker written" "$FIX/state/apps/org.vibranium.AudioSettings/imported"
IMPORT_OUT="$(python3 - "$STATE_JSON" <<'PYEOF'
import json, sys
doc = json.load(open(sys.argv[1]))
assert doc["audioSettings"]["tab"] == "devices", doc
assert "unrelatedSection" not in doc, doc
print("import-ok")
PYEOF
)"
t_eq "imported section lands under the app key (foreign dropped)" "import-ok" "$IMPORT_OUT"
run_app "$TMP/import2.log" --import-only
t_eq "second import exits 0 (marker-guarded)" "0" "$?"

t_section "probe-open: window with a connected backend"
eq_config="$FIX/config/vibranium/equalizer"
mkdir -p "$eq_config"
printf '%s\n' '{"enabled":false,"preamp":-4}' > "$eq_config/.state.json"
run_app "$TMP/open.log" --probe-open x
t_eq "probe-open exits 0" "0" "$?"
t_eq "probe-open finished" "open" "$(kv "$TMP/open.log" DONE)"
OPEN_OUT="$(python3 - "$(kvjson "$TMP/open.log" open)" <<'PYEOF'
import json, sys
doc = json.loads(sys.argv[1])
assert doc["backend_ready"] is True, doc
assert doc["windows"] == 1 and doc["visible"] is True, doc
assert doc["connected"] is True, doc
assert doc["equalizerPreamp"] == -4 and doc["equalizerEnabled"] is False, doc
assert doc["equalizerError"] == "", doc
print("open-ok")
PYEOF
)"
t_eq "window presents and loads saved EQ values through the coordinator" "open-ok" "$OPEN_OUT"
warn_gate "$TMP/open.log" "probe-open"

t_section "equalizer power toggle"
cat > "$TMP/toggle-eq.json" <<'JSON'
[
  {"do":"waitEq","enabled":false},
  {"do":"toggleEq"},
  {"do":"waitEq","enabled":true},
  {"do":"toggleEq"},
  {"do":"waitEq","enabled":false},
  {"do":"quit"}
]
JSON
run_app "$TMP/toggle-eq.log" --probe-drive "$TMP/toggle-eq.json"
t_eq "power toggle drive exits 0" "0" "$?"
t_eq "the window observes both power changes" "drive-quit" "$(kv "$TMP/toggle-eq.log" DONE)"
warn_gate "$TMP/toggle-eq.log" "power toggle drive"

t_section "missing coordinator keeps graph controls"
mkdir -p "$FIX/data-missing"
BUS2_OUT="$(XDG_DATA_HOME="$FIX/data-missing" dbus-daemon --session --fork --print-address=1 --print-pid=1 2>>"$TMP/bus2.log" || true)"
if [[ -z "$BUS2_OUT" ]]; then
  t_no "missing-coordinator private bus started" "dbus-daemon failed"
else
  BUS2_ADDR="$(printf '%s\n' "$BUS2_OUT" | head -n 1)"
  BUS2_PID="$(printf '%s\n' "$BUS2_OUT" | tail -n 1)"
  OWN_PIDS+=("$BUS2_PID")
  DBUS_SESSION_BUS_ADDRESS="$BUS2_ADDR" XDG_DATA_HOME="$FIX/data-missing" run_app "$TMP/missing.log" --probe-open x
  t_eq "probe-open without a coordinator exits 0" "0" "$?"
  t_eq "probe-open without a coordinator finished" "open" "$(kv "$TMP/missing.log" DONE)"
  MISSING_OUT="$(python3 - "$(kvjson "$TMP/missing.log" open)" <<'PYEOF'
import json, sys
doc = json.loads(sys.argv[1])
assert doc["backend_ready"] is True, doc
assert doc["connected"] is True, doc
assert doc["equalizerError"] == "Equalizer service unavailable", doc
print("missing-ok")
PYEOF
)"
  t_eq "missing coordinator reports Equalizer service unavailable and keeps graph connected" "missing-ok" "$MISSING_OUT"
  warn_gate "$TMP/missing.log" "probe-open without coordinator"
fi

t_section "bundle import pinning"
QML_IMPORT_PATH="$TMP/broken-common" run_app "$TMP/pinned.log" --probe-open x
t_eq "pinned imports still exit 0" "0" "$?"
t_eq "pinned imports still finish" "open" "$(kv "$TMP/pinned.log" DONE)"

t_section "equalizer preparation on a fresh runtime"
eq_chain="$FIX/run/vibranium/eq-chain.conf"
run_app "$TMP/prepare-empty.log" --prepare-equalizer
t_eq "no saved output skips the EQ service" "1" "$?"
t_true "no chain is generated without a saved output" test ! -e "$eq_chain"
printf '%s\n' '{"enabled":true,"output":"fixture_sink","preamp":-4}' > "$eq_config/.state.json"
run_app "$TMP/prepare-saved.log" --prepare-equalizer
t_eq "saved EQ prepares without a UI or PipeWire graph" "0" "$?"
t_file "the runtime EQ chain was regenerated" "$eq_chain"
t_contains "the chain targets the saved sink" 'fixture_sink' "$(cat "$eq_chain")"
cp "$eq_chain" "$TMP/prepared-chain"
printf '%s\n' '{"enabled":true,"output":"another_sink"}' > "$eq_config/.state.json"
run_app "$TMP/prepare-existing.log" --prepare-equalizer
t_eq "an existing runtime chain can start" "0" "$?"
t_true "the prepared chain is preserved on restart" cmp -s "$eq_chain" "$TMP/prepared-chain"

t_section "a route visit leaves equalizer state with the mixer"
cp "$eq_config/.state.json" "$TMP/saved-eq"
printf '%s\n' '{"id":1,"cmd":"eqGet"}' '{"id":2,"cmd":"shutdown"}' \
  | timeout 10 "$APP_BIN" --vb-backend --route-only > "$TMP/route.log" 2>&1
t_eq "headless route visit shuts down cleanly" "0" "$?"
t_contains "route visit refuses EQ commands" 'unknown-command' "$(cat "$TMP/route.log")"
t_true "route visit does not rewrite saved settings" cmp -s "$eq_config/.state.json" "$TMP/saved-eq"
t_true "route visit does not rewrite the running DSP config" cmp -s "$eq_chain" "$TMP/prepared-chain"

t_section "D-Bus activation and foreground lifecycle"
name_owned() {
  busctl --user --auto-start=no call org.freedesktop.DBus /org/freedesktop/DBus \
    org.freedesktop.DBus NameHasOwner s org.vibranium.AudioSettings 2>/dev/null || true
}

app_control() {
  busctl --user --timeout=10 call org.vibranium.AudioSettings /org/vibranium/AudioSettings \
    org.vibranium.AppControl1 "$1"
}

t_match "the app name is unowned before launch" 'false' "$(name_owned)"
t_match "cold toggle activates and opens the mixer" 'created' "$(app_control Toggle)"
t_match "the running app owns its bus name" 'true' "$(name_owned)"
SESSION_JSON="$FIX/state/apps/org.vibranium.AudioSettings/session.json"
READY=0
for _ in $(seq 1 200); do
  if [[ -f "$SESSION_JSON" ]] && grep -aq '"clean": false' "$SESSION_JSON" 2>/dev/null; then
    READY=1
    break
  fi
  sleep 0.1
done
t_eq "cold start runs and checkpoints" "1" "$READY"

run_app "$TMP/second.log" --tab equalizer
t_eq "second launch forwards the requested tab" "0" "$?"
t_contains "running mixer selected the equalizer tab" "equalizer" "$(app_control Status)"

MIXER_PID="$(busctl --user call org.freedesktop.DBus /org/freedesktop/DBus \
  org.freedesktop.DBus GetConnectionUnixProcessID s org.vibranium.AudioSettings | awk '{print $2}')"
t_match "second toggle closes the mixer" 'hidden' "$(app_control Toggle)"
for _ in $(seq 1 50); do
  [[ ! -e "/proc/$MIXER_PID/exe" ]] && break
  sleep 0.1
done
t_true "the mixer PID was obtained from D-Bus" test -n "$MIXER_PID"
t_false "the mixer process exits after the toggle" test -e "/proc/$MIXER_PID/exe"
t_match "the bus name is released after the toggle" 'false' "$(name_owned)"
t_match "the next toggle activates a fresh mixer" 'created' "$(app_control Toggle)"
run_app "$TMP/close-toggle.log" --graceful-close
t_eq "graceful close reaches the reopened instance" "0" "$?"
t_eq "direct close reports the closed outcome" "closed" \
  "$(kv "$TMP/close-toggle.log" graceful_close)"
for _ in $(seq 1 50); do
  [[ "$(name_owned)" == *false ]] && break
  sleep 0.1
done
t_match "the bus name is released after close" 'false' "$(name_owned)"

t_section "kill -9 checkpoint"
rm -f "$SESSION_JSON"
"$APP_BIN" --tab graph < /dev/null > "$TMP/kill.log" 2>&1 &
APP_PID=$!
OWN_PIDS+=("$APP_PID")
CP_READY=0
for _ in $(seq 1 150); do
  if [[ -f "$SESSION_JSON" ]] && grep -aq '"clean": false' "$SESSION_JSON" && grep -aq '"tab": "graph"' "$SESSION_JSON"; then
    CP_READY=1
    break
  fi
  sleep 0.1
done
t_eq "checkpoint written before the kill" "1" "$CP_READY"
kill -9 "$APP_PID" 2>/dev/null || true
wait "$APP_PID" 2>/dev/null || true
CP_CLEAN="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["clean"])' "$SESSION_JSON" 2>/dev/null || echo missing)"
t_eq "unclean exit left clean=false" "False" "$CP_CLEAN"
t_match "cold toggle restores without toggling the mixer shut" 'created' "$(app_control Toggle)"
RESTORED=""
for _ in $(seq 1 50); do
  RESTORED="$(app_control Status)"
  [[ "$RESTORED" == *graph* ]] && break
  sleep 0.1
done
t_contains "D-Bus activation restores the previous graph tab" "graph" "$RESTORED"
run_app "$TMP/close.log" --graceful-close
t_eq "direct close reaches the activated instance" "0" "$?"
t_eq "direct close reports the closed outcome" "closed" \
  "$(kv "$TMP/close.log" graceful_close)"

t_summary
