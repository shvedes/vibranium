#!/bin/bash
# Suite: audio-coordinator - headless audio coordinator, adopt and observe only.
#
# Proves the coordinator modes on a private bus and isolated state:
#   * vb-audio-coordinator --needed exits 0 only for saved EQ enabled with an output
#     or a manifest-verified shell.audio.loopback=true publication.
#   * vb-audio-coordinator claims org.vibranium.Audio, exports org.vibranium.Audio1
#     at /org/vibranium/Audio1, answers GetState/Reconcile and emits
#     StateChanged.
#   * With the writer lock the coordinator serves Audio1 EQ/preset calls and
#     writes .state.json and eq-chain.conf; without the lock it reports
#     writer=other and refuses EQ mutations as read-only.
#   * It exits about 5 s after the last reason, hold and writer work settle.
#   * The ordered switch migration is exercised with PATH shims.
#   * The private PipeWire playback check runs when its tools exist; otherwise
#     it reports an explicit skip and remains a hardware check.

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"

t_init "audio-coordinator" "Headless audio coordinator: read-only adopt/observe, D-Bus Audio1, exit timer"

require_tools python3 dbus-daemon busctl dbus-monitor timeout sha256sum

NATIVE="$VIBRANIUM_DIR/src/apps/audio-settings"
FIX="$TESTS_SHELL_DIR/suites/cli/fixtures/audio-coordinator.py"
PW_FIX="$TESTS_SHELL_DIR/suites/cli/fixtures/audio-coordinator-pipewire.py"
UNIT="$VIBRANIUM_DIR/config/systemd/user/vibranium-audio.service"
PATH_UNIT="$VIBRANIUM_DIR/config/systemd/user/vibranium-audio.path"
DBUS_SVC="$NATIVE/share/org.vibranium.Audio.service"

if [[ -n ${VB_TEST_RUN_ID:-} ]]; then
  BIN="${VIBRANIUM_AUDIO_SETTINGS_BACKEND:-}"
  BUILD_ROOT="${VB_TEST_ARTIFACT_AUDIO_SETTINGS:-}"
  if [[ -z $BIN || -z $BUILD_ROOT ]]; then
    t_block "audio-settings artifact envs unset under runner"
  fi
else
  BIN="${VIBRANIUM_AUDIO_SETTINGS_BACKEND:-$NATIVE/build/bin/vb-app-audio-settings}"
  BUILD_ROOT="${VB_TEST_ARTIFACT_AUDIO_SETTINGS:-$NATIVE/build}"
fi
if [[ ! -x $BIN ]]; then
  t_block "vb-app-audio-settings not prepared: $BIN"
fi

COORDINATOR="$(dirname "$BIN")/vb-audio-coordinator"
if [[ ! -x $COORDINATOR ]]; then
  t_block "vb-audio-coordinator not prepared: $COORDINATOR"
fi
COORDINATOR_ABS="$(readlink -f "$COORDINATOR")"

t_section "the prepared artifacts and unit files"
t_file "the coordinator binary exists" "$COORDINATOR"
t_file "the systemd user unit exists" "$UNIT"
t_file "the systemd path unit exists" "$PATH_UNIT"
t_file "the D-Bus activation file exists" "$DBUS_SVC"
t_contains "the unit is Type=dbus" "Type=dbus" "$(<"$UNIT")"
t_contains "the unit claims org.vibranium.Audio" "BusName=org.vibranium.Audio" "$(<"$UNIT")"
t_not_contains "the unit has no ExecCondition" "ExecCondition" "$(<"$UNIT")"
t_contains "the unit runs the coordinator" "ExecStart=%h/.local/bin/vibranium/vb-audio-coordinator" "$(<"$UNIT")"
t_contains "fresh install enables the audio service" "vibranium-audio" "$(<"$VIBRANIUM_DIR/install/post-install/20-systemd.sh")"
t_contains "fresh install enables the audio path unit" '"vibranium-audio.path"' "$(<"$VIBRANIUM_DIR/install/post-install/20-systemd.sh")"
t_contains "the unit is part of the graphical session" "PartOf=graphical-session.target" "$(<"$UNIT")"
t_contains "the unit starts after PipeWire and WirePlumber" "After=pipewire.service wireplumber.service" "$(<"$UNIT")"
t_contains "the path unit watches the publication manifest" "PathChanged=%t/vibranium/pub/manifest.json" "$(<"$PATH_UNIT")"
t_contains "the path unit starts the audio service" "Unit=vibranium-audio.service" "$(<"$PATH_UNIT")"
t_contains "the path unit belongs to the graphical session" "WantedBy=graphical-session.target" "$(<"$PATH_UNIT")"
t_contains "the D-Bus file names org.vibranium.Audio" "Name=org.vibranium.Audio" "$(<"$DBUS_SVC")"
t_contains "the D-Bus file runs the coordinator" "Exec=@BINDIR@/vb-audio-coordinator" "$(<"$DBUS_SVC")"
t_contains "the D-Bus file names the systemd unit" "SystemdService=vibranium-audio.service" "$(<"$DBUS_SVC")"
t_not_contains "the coordinator source has no QtGui include" "QtGui" "$(<"$NATIVE/src/coordinator.cpp")"
t_not_contains "the coordinator adaptor has no QtGui include" "QtGui" "$(<"$NATIVE/src/coordinatoradaptor.cpp")"
t_not_contains "the coordinator source has no QtQuick include" "QtQuick" "$(<"$NATIVE/src/coordinator.cpp")"
t_not_contains "the coordinator adaptor has no QtQuick include" "QtQuick" "$(<"$NATIVE/src/coordinatoradaptor.cpp")"

ROOT="$(mktemp -d "${TMPDIR:-/tmp}/vb-audio-coordinator.XXXXXX")"
BUS_PID=""
ACT_BUS_PID=""
MAIN_BUS_ADDR=""
COORD_PID=""
MON_PID=""
SYS_PID=""
SYS_BUS_PID=""
SYS_RT=""
SYS_ADDR=""
SYS_CFG=""
CFG="$ROOT/cfg"
RT="$ROOT/rt"
PUB="$RT/pub"
STATE="$CFG/.state.json"

pid_alive() {
  local pid="$1" state=""
  [[ -n $pid && -d /proc/$pid ]] || return 1
  state="$(cat "/proc/$pid/stat" 2>/dev/null)"
  state="${state##*) }"
  [[ ${state%% *} != "Z" ]]
}

cleanup_procs() {
  local pid
  for pid in "$COORD_PID" "$MON_PID" "$SYS_PID" "$SYS_BUS_PID" "$ACT_BUS_PID" "$BUS_PID"; do
    [[ -n $pid ]] || continue
    if pid_alive "$pid"; then
      kill "$pid" 2>/dev/null || true
    fi
    wait "$pid" 2>/dev/null || true
  done
  if [[ -n "$SYS_RT" && -d "$SYS_RT" ]]; then
    chmod -R u+rwX "$SYS_RT" 2>/dev/null || true
    rm -rf "$SYS_RT" 2>/dev/null || true
  fi
}
trap_add cleanup_procs
trap_add 'rm -rf "$ROOT"'

export HOME="$ROOT/home"
export XDG_CONFIG_HOME="$ROOT/config"
export XDG_DATA_HOME="$ROOT/data"
export XDG_RUNTIME_DIR="$ROOT/runtime"
export XDG_STATE_HOME="$ROOT/state-home"
export XDG_CACHE_HOME="$ROOT/cache"
export VIBRANIUM_STATE="$ROOT/state"
export VIBRANIUM_RUNTIME="$RT"
export VIBRANIUM_CACHE="$ROOT/cache/vibranium"
export PIPEWIRE_RUNTIME_DIR="$XDG_RUNTIME_DIR"
export PIPEWIRE_REMOTE="pipewire-0"
export PULSE_RUNTIME_PATH="$XDG_RUNTIME_DIR/pulse"
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_RUNTIME_DIR" \
         "$XDG_STATE_HOME" "$XDG_CACHE_HOME" "$VIBRANIUM_STATE" "$CFG" "$PUB"
chmod 700 "$XDG_RUNTIME_DIR"

write_state() { python3 "$FIX" write-state "$STATE" "$1" "$2"; }
write_pub() { python3 "$FIX" write-publication "$PUB" "$1"; }
write_torn() { python3 "$FIX" write-torn "$PUB" "$1"; }
get_state_json() {
  local raw
  raw="$(busctl --user --json=short call org.vibranium.Audio /org/vibranium/Audio1 org.vibranium.Audio1 GetState 2>/dev/null)" || return 1
  printf '%s' "$raw" | python3 "$FIX" parse-getstate 2>/dev/null
}
state_observed() {
  local json
  json="$(get_state_json)" || return 1
  printf '%s' "$json" | python3 "$FIX" check-observed "$1" "$2" "$3" 2>/dev/null
}
wait_observed() {
  local i
  for i in $(seq 1 120); do
    state_observed "$1" "$2" "$3" && return 0
    sleep 0.05
  done
  return 1
}
needed_rc() {
  "$COORDINATOR" --needed --state-dir "$CFG" --runtime-dir "$RT" >/dev/null 2>&1
  printf '%s' "$?"
}
snapshot_trees() {
  python3 "$FIX" snapshot "$CFG"
  python3 "$FIX" snapshot "$RT"
}
wait_name() {
  local i
  for i in $(seq 1 100); do
    if busctl --user status org.vibranium.Audio >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.05
  done
  return 1
}
wait_exit() {
  local pid="$1" limit="$2" i=0
  while (( i < limit )) && pid_alive "$pid"; do
    sleep 0.05
    i=$((i + 1))
  done
  ! pid_alive "$pid"
}
dbus_string() {
  local method="$1"; shift
  local raw
  raw="$(busctl --user --json=short call org.vibranium.Audio /org/vibranium/Audio1 org.vibranium.Audio1 "$method" "$@" 2>/dev/null)" || return 1
  printf '%s' "$raw" | python3 "$FIX" parse-getstate 2>/dev/null
}
BIN_ABS="$(readlink -f "$BIN")"

t_section "coordinator-needed exit codes"
rm -f "$STATE"
rm -rf "$PUB"
mkdir -p "$PUB"
t_eq "no state and no publication skips the unit" "1" "$(needed_rc)"
write_state true test_sink
t_eq "saved EQ enabled with an output needs the coordinator" "0" "$(needed_rc)"
write_state false test_sink
t_eq "saved EQ disabled does not need the coordinator" "1" "$(needed_rc)"
rm -f "$STATE"
write_pub true
t_eq "published loopback intent needs the coordinator" "0" "$(needed_rc)"
write_pub false
t_eq "published loopback false does not need the coordinator" "1" "$(needed_rc)"
rm -rf "$PUB"
mkdir -p "$PUB"
t_eq "missing publication does not need the coordinator" "1" "$(needed_rc)"
write_state true test_sink
write_pub false
BEFORE="$(snapshot_trees)"
t_eq "coordinator-needed returns 0 for saved EQ" "0" "$(needed_rc)"
AFTER="$(snapshot_trees)"
t_eq "coordinator-needed writes nothing" "$BEFORE" "$AFTER"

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
MAIN_BUS_ADDR="$DBUS_SESSION_BUS_ADDRESS"
t_ok "private session bus started" "pid $BUS_PID"

t_section "org.vibranium.Audio1 and read-only behavior"
write_state true test_sink
write_pub false
BEFORE="$(snapshot_trees)"
"$COORDINATOR" --state-dir "$CFG" --runtime-dir "$RT" >"$ROOT/coord.log" 2>&1 &
COORD_PID=$!
if wait_name; then
  t_ok "coordinator claims org.vibranium.Audio" "pid $COORD_PID"
else
  t_no "coordinator claims org.vibranium.Audio" "$(tail -10 "$ROOT/coord.log")"
fi
INTRO="$(busctl --user introspect org.vibranium.Audio /org/vibranium/Audio1 org.vibranium.Audio1 2>&1)"
if printf '%s' "$INTRO" | python3 "$FIX" check-introspect 2>"$ROOT/introspect.err"; then
  t_ok "Audio1 exports GetState, Reconcile and StateChanged" ""
else
  t_no "Audio1 exports GetState, Reconcile and StateChanged" "$(cat "$ROOT/introspect.err")"
fi
RAW="$(busctl --user --json=short call org.vibranium.Audio /org/vibranium/Audio1 org.vibranium.Audio1 GetState 2>"$ROOT/getstate.err")"
STATE_JSON="$(printf '%s' "$RAW" | python3 "$FIX" parse-getstate 2>>"$ROOT/getstate.err")"
if printf '%s' "$STATE_JSON" | python3 "$FIX" check-state test_sink true false false 2>"$ROOT/checkstate.err"; then
  t_ok "GetState reports saved parameters, live=false, loopback=false and writer=self" ""
else
  t_no "GetState reports saved parameters, live=false, loopback=false and writer=self" "$(cat "$ROOT/checkstate.err")"
fi
if printf '%s' "$STATE_JSON" | python3 "$FIX" check-writer self 2>"$ROOT/checkwriter.err"; then
  t_ok "GetState reports writer=self" ""
else
  t_no "GetState reports writer=self" "$(cat "$ROOT/checkwriter.err")"
fi
if busctl --user call org.vibranium.Audio /org/vibranium/Audio1 org.vibranium.Audio1 Reconcile >/dev/null 2>&1; then
  t_ok "Reconcile returns without error" ""
else
  t_no "Reconcile returns without error" "$(tail -5 "$ROOT/coord.log")"
fi
sleep 0.3
AFTER="$(snapshot_trees)"
t_eq "GetState and Reconcile write no EQ files (writer lock excluded)" "$BEFORE" "$AFTER"
t_file "the coordinator created the writer lock" "$CFG/.writer.lock"
if [[ -n ${COORD_PID:-} ]] && pid_alive "$COORD_PID"; then
  PSS_KB="$(awk '/^Pss:/ {print $2}' "/proc/$COORD_PID/smaps_rollup" 2>/dev/null)"
  if [[ $PSS_KB =~ ^[0-9]+$ ]]; then
    t_note "coordinator PSS ${PSS_KB} kB"
  else
    t_note "coordinator PSS unavailable"
  fi
fi

EQ_REQ="$(python3 "$FIX" eq-request 2 -3 1.5 true test_sink)"
SETEQ_REPLY="$(dbus_string SetEq s "$EQ_REQ" 2>/dev/null)" || SETEQ_REPLY=""
if printf '%s' "$SETEQ_REPLY" | python3 "$FIX" check-envelope ok 2>"$ROOT/seteq.err"; then
  t_ok "SetEq returns an ok envelope" ""
else
  t_no "SetEq returns an ok envelope" "$(cat "$ROOT/seteq.err")"
fi
SAVED=0
for _ in $(seq 1 40); do
  if python3 "$FIX" check-saved "$STATE" 2 -3 1.5 true test_sink 2>/dev/null; then SAVED=1; break; fi
  sleep 0.05
done
t_eq "SetEq persists the edited curve" "1" "$SAVED"
STATE_EQ="$(get_state_json)" || STATE_EQ=""
if printf '%s' "$STATE_EQ" | python3 "$FIX" check-eq 2 -3 1.5 true test_sink 2>"$ROOT/checkeq.err"; then
  t_ok "GetState reports the SetEq desired curve" ""
else
  t_no "GetState reports the SetEq desired curve" "$(cat "$ROOT/checkeq.err")"
fi
ENABLED_REPLY="$(dbus_string SetEqEnabled b false 2>/dev/null)" || ENABLED_REPLY=""
if printf '%s' "$ENABLED_REPLY" | python3 "$FIX" check-envelope ok 2>/dev/null; then
  t_ok "SetEqEnabled changes the power state" ""
else
  t_no "SetEqEnabled changes the power state" "$ENABLED_REPLY"
fi
STATE_OFF="$(get_state_json)" || STATE_OFF=""
if printf '%s' "$STATE_OFF" | python3 "$FIX" check-eq 2 -3 1.5 false test_sink 2>/dev/null; then
  t_ok "GetState reports enabled=false after SetEqEnabled" ""
else
  t_no "GetState reports enabled=false after SetEqEnabled" "$STATE_OFF"
fi
OUTPUT_REPLY="$(dbus_string SetEqOutput ss writer_sink "Writer Output" 2>/dev/null)" || OUTPUT_REPLY=""
if printf '%s' "$OUTPUT_REPLY" | python3 "$FIX" check-envelope ok 2>"$ROOT/setoutput.err"; then
  t_ok "SetEqOutput returns an ok envelope" ""
else
  t_no "SetEqOutput returns an ok envelope" "$(cat "$ROOT/setoutput.err")"
fi
SAVED_OUT=0
for _ in $(seq 1 40); do
  if python3 "$FIX" check-saved "$STATE" 2 -3 1.5 true writer_sink 2>/dev/null; then SAVED_OUT=1; break; fi
  sleep 0.05
done
t_eq "SetEqOutput persists the new output" "1" "$SAVED_OUT"
RESTART_REPLY="$(dbus_string RestartEq 2>/dev/null)" || RESTART_REPLY=""
if printf '%s' "$RESTART_REPLY" | python3 "$FIX" check-envelope ok 2>/dev/null; then
  t_ok "RestartEq returns an ok envelope" ""
else
  t_no "RestartEq returns an ok envelope" "$RESTART_REPLY"
fi
SAVE_REPLY="$(dbus_string PresetSave s "Writer Curve" 2>/dev/null)" || SAVE_REPLY=""
if printf '%s' "$SAVE_REPLY" | python3 "$FIX" check-envelope ok 2>"$ROOT/presetsave.err"; then
  t_ok "PresetSave returns an ok envelope" ""
else
  t_no "PresetSave returns an ok envelope" "$(cat "$ROOT/presetsave.err")"
fi
t_file "PresetSave writes the preset file" "$CFG/Writer Curve.json"
LIST_REPLY="$(dbus_string PresetList 2>/dev/null)" || LIST_REPLY=""
if printf '%s' "$LIST_REPLY" | python3 "$FIX" result-field presets 2>/dev/null | grep -q "Writer Curve"; then
  t_ok "PresetList includes the saved preset" ""
else
  t_no "PresetList includes the saved preset" "$LIST_REPLY"
fi
LOAD_REPLY="$(dbus_string PresetLoad s "Writer Curve" 2>/dev/null)" || LOAD_REPLY=""
if printf '%s' "$LOAD_REPLY" | python3 "$FIX" check-envelope ok 2>/dev/null; then
  t_ok "PresetLoad returns an ok envelope" ""
else
  t_no "PresetLoad returns an ok envelope" "$LOAD_REPLY"
fi
EXPORT_REPLY="$(dbus_string PresetExport s "Writer Curve" 2>/dev/null)" || EXPORT_REPLY=""
if printf '%s' "$EXPORT_REPLY" | python3 "$FIX" check-envelope ok 2>/dev/null; then
  t_ok "PresetExport returns an ok envelope" ""
else
  t_no "PresetExport returns an ok envelope" "$EXPORT_REPLY"
fi
EXPORT_TEXT="$(printf '%s' "$EXPORT_REPLY" | python3 "$FIX" result-field text 2>/dev/null)"
IMPORT_REPLY="$(dbus_string PresetImport ss "Imported" "$EXPORT_TEXT" 2>/dev/null)" || IMPORT_REPLY=""
if printf '%s' "$IMPORT_REPLY" | python3 "$FIX" check-envelope ok 2>/dev/null; then
  t_ok "PresetImport returns an ok envelope" ""
else
  t_no "PresetImport returns an ok envelope" "$IMPORT_REPLY"
fi
t_file "PresetImport writes the preset file" "$CFG/Imported.json"
for preset in "Imported" "Writer Curve"; do
  DELETE_REPLY="$(dbus_string PresetDelete s "$preset" 2>/dev/null)" || DELETE_REPLY=""
  if printf '%s' "$DELETE_REPLY" | python3 "$FIX" check-envelope ok 2>/dev/null; then
    t_ok "PresetDelete removes $preset" ""
  else
    t_no "PresetDelete removes $preset" "$DELETE_REPLY"
  fi
done
BAD_SAVE="$(dbus_string PresetSave s "../evil" 2>/dev/null)" || BAD_SAVE=""
if printf '%s' "$BAD_SAVE" | python3 "$FIX" check-envelope invalid-argument 2>/dev/null; then
  t_ok "PresetSave refuses a path name" ""
else
  t_no "PresetSave refuses a path name" "$BAD_SAVE"
fi
BAD_IMPORT="$(dbus_string PresetImport ss "Bad" '{"version":9}' 2>/dev/null)" || BAD_IMPORT=""
if printf '%s' "$BAD_IMPORT" | python3 "$FIX" check-envelope invalid-preset 2>/dev/null; then
  t_ok "PresetImport refuses an unsupported version" ""
else
  t_no "PresetImport refuses an unsupported version" "$BAD_IMPORT"
fi
BAD_JSON="$(dbus_string SetEq s 'not json' 2>/dev/null)" || BAD_JSON=""
if printf '%s' "$BAD_JSON" | python3 "$FIX" check-envelope invalid-argument 2>/dev/null; then
  t_ok "SetEq refuses invalid JSON" ""
else
  t_no "SetEq refuses invalid JSON" "$BAD_JSON"
fi
BURST_OK=1
for i in 1 2 3 4 5; do
  BURST_REQ="$(python3 "$FIX" eq-request "$i" -3 1.5 true writer_sink)"
  BURST_REPLY="$(dbus_string SetEq s "$BURST_REQ" 2>/dev/null)" || BURST_OK=0
  printf '%s' "$BURST_REPLY" | python3 "$FIX" check-envelope ok 2>/dev/null || BURST_OK=0
  sleep 0.42
done
sleep 0.6
BURST_STATE="$(get_state_json)" || BURST_STATE=""
if (( BURST_OK )) && printf '%s' "$BURST_STATE" | python3 "$FIX" check-eq 5 -3 1.5 true writer_sink 2>"$ROOT/burst.err"; then
  t_ok "rapid SetEq edits survive the coordinator self-write watcher" ""
else
  t_no "rapid SetEq edits survive the coordinator self-write watcher" "$(cat "$ROOT/burst.err" 2>/dev/null) $BURST_STATE"
fi

busctl --user call org.vibranium.Audio /org/vibranium/Audio1 org.vibranium.Audio1 Attach
dbus-monitor --session "type='signal',interface='org.vibranium.Audio1',member='StateChanged'" \
  >"$ROOT/statechanged.log" 2>&1 &
MON_PID=$!
sleep 0.3
write_state false test_sink
for _ in $(seq 1 60); do
  grep -q 'member=StateChanged' "$ROOT/statechanged.log" 2>/dev/null && break
  sleep 0.05
done
if python3 "$FIX" check-statechanged "$ROOT/statechanged.log" 2>"$ROOT/statechanged.err"; then
  t_ok "StateChanged carries the state JSON" ""
else
  t_no "StateChanged carries the state JSON" "$(cat "$ROOT/statechanged.err")"
fi
T0="$(date +%s%N)"
busctl --user call org.vibranium.Audio /org/vibranium/Audio1 org.vibranium.Audio1 Detach
if wait_exit "$COORD_PID" 180; then
  T1="$(date +%s%N)"
  wait "$COORD_PID" 2>/dev/null
  RC=$?
  ELAPSED_MS=$(( (T1 - T0) / 1000000 ))
  t_eq "coordinator exits cleanly after the last reason disappears" "0" "$RC"
  if (( ELAPSED_MS >= 4500 && ELAPSED_MS <= 8000 )); then
    t_ok "coordinator exits about 5 s after the reason disappears" "${ELAPSED_MS} ms"
  else
    t_no "coordinator exits about 5 s after the reason disappears" "${ELAPSED_MS} ms"
  fi
else
  t_no "coordinator exits after the last reason disappears" "still alive"
  kill "$COORD_PID" 2>/dev/null || true
  wait "$COORD_PID" 2>/dev/null || true
fi
COORD_PID=""
if [[ -n $MON_PID ]]; then
  kill "$MON_PID" 2>/dev/null || true
  wait "$MON_PID" 2>/dev/null || true
  MON_PID=""
fi

t_section "lockless coordinator: writer=other and read-only EQ"
write_state true test_sink
write_pub false
rm -f "$CFG/.writer.lock" "$ROOT/lock-ready"
python3 "$FIX" hold-lock "$CFG/.writer.lock" "$ROOT/lock-ready" >"$ROOT/lockholder.log" 2>&1 &
LOCK_PID=$!
for _ in $(seq 1 100); do
  [[ -f "$ROOT/lock-ready" ]] && break
  sleep 0.05
done
BEFORE_CFG="$(python3 "$FIX" snapshot "$CFG")"
"$COORDINATOR" --state-dir "$CFG" --runtime-dir "$RT" >"$ROOT/coord-lockless.log" 2>&1 &
COORD_PID=$!
if wait_name; then
  t_ok "lockless coordinator claims org.vibranium.Audio" "pid $COORD_PID"
else
  t_no "lockless coordinator claims org.vibranium.Audio" "$(tail -10 "$ROOT/coord-lockless.log")"
fi
LOCKLESS_STATE="$(get_state_json)" || LOCKLESS_STATE=""
if printf '%s' "$LOCKLESS_STATE" | python3 "$FIX" check-writer other 2>"$ROOT/lockless-writer.err"; then
  t_ok "lockless coordinator reports writer=other" ""
else
  t_no "lockless coordinator reports writer=other" "$(cat "$ROOT/lockless-writer.err")"
fi
LOCKLESS_REPLY="$(dbus_string SetEq s '{"preamp":-1}' 2>/dev/null)" || LOCKLESS_REPLY=""
if printf '%s' "$LOCKLESS_REPLY" | python3 "$FIX" check-envelope read-only 2>"$ROOT/lockless-set.err"; then
  t_ok "lockless coordinator refuses SetEq as read-only" ""
else
  t_no "lockless coordinator refuses SetEq as read-only" "$(cat "$ROOT/lockless-set.err")"
fi
write_pub true
if wait_observed true false 0; then
  t_ok "lockless coordinator still reconciles loopback" ""
else
  t_no "lockless coordinator still reconciles loopback" "$(get_state_json)"
fi
write_pub false
sleep 0.3
AFTER_CFG="$(python3 "$FIX" snapshot "$CFG")"
t_eq "lockless coordinator writes no EQ files" "$BEFORE_CFG" "$AFTER_CFG"
kill "$COORD_PID" 2>/dev/null || true
wait "$COORD_PID" 2>/dev/null || true
COORD_PID=""
kill "$LOCK_PID" 2>/dev/null || true
wait "$LOCK_PID" 2>/dev/null || true
rm -f "$CFG/.writer.lock"

t_section "D-Bus activation, Attach and Detach"
ACT_DATA="$ROOT/activation-data"
mkdir -p "$ACT_DATA/dbus-1/services"
sed "s|@BINDIR@|${COORDINATOR_ABS%/*}|g" "$DBUS_SVC" > "$ACT_DATA/dbus-1/services/org.vibranium.Audio.service"
ACT_OUT="$(XDG_DATA_HOME="$ACT_DATA" dbus-daemon --session --fork --print-address=1 --print-pid=1 2>>"$ROOT/actbus.log")"
ACT_ADDR="$(printf '%s\n' "$ACT_OUT" | head -n 1)"
ACT_BUS_PID="$(printf '%s\n' "$ACT_OUT" | tail -n 1)"
rm -f "$STATE"
rm -rf "$PUB"
mkdir -p "$PUB"
if [[ -n $ACT_ADDR && -n $ACT_BUS_PID ]]; then
  RAW="$(DBUS_SESSION_BUS_ADDRESS="$ACT_ADDR" busctl --user --json=short call org.vibranium.Audio /org/vibranium/Audio1 org.vibranium.Audio1 GetState 2>"$ROOT/activation.err")" || RAW=""
  STATE_JSON="$(printf '%s' "$RAW" | python3 "$FIX" parse-getstate 2>/dev/null)"
  if printf '%s' "$STATE_JSON" | python3 "$FIX" check-writer self 2>"$ROOT/activation-writer.err"; then
    t_ok "D-Bus activation starts the coordinator with writer=self" ""
  else
    t_no "D-Bus activation starts the coordinator with writer=self" "$(cat "$ROOT/activation.err") $(cat "$ROOT/activation-writer.err")"
  fi
  if DBUS_SESSION_BUS_ADDRESS="$ACT_ADDR" busctl --user call org.vibranium.Audio /org/vibranium/Audio1 org.vibranium.Audio1 Attach >/dev/null 2>&1; then
    t_ok "Attach returns without error" ""
  else
    t_no "Attach returns without error" "$(cat "$ROOT/activation.err")"
  fi
  sleep 5.3
  if DBUS_SESSION_BUS_ADDRESS="$ACT_ADDR" busctl --user --auto-start=no status org.vibranium.Audio >/dev/null 2>&1; then
    t_ok "Attach keeps the coordinator alive past 5 s" ""
  else
    t_no "Attach keeps the coordinator alive past 5 s" "bus name gone"
  fi
  if DBUS_SESSION_BUS_ADDRESS="$ACT_ADDR" busctl --user call org.vibranium.Audio /org/vibranium/Audio1 org.vibranium.Audio1 Detach >/dev/null 2>&1; then
    t_ok "Detach returns without error" ""
  else
    t_no "Detach returns without error" "$(cat "$ROOT/activation.err")"
  fi
  ACT_GONE=0
  for _ in $(seq 1 180); do
    if ! DBUS_SESSION_BUS_ADDRESS="$ACT_ADDR" busctl --user --auto-start=no status org.vibranium.Audio >/dev/null 2>&1; then
      ACT_GONE=1
      break
    fi
    sleep 0.05
  done
  if (( ACT_GONE )); then
    t_ok "Detach lets the coordinator exit after about 5 s" ""
  else
    t_no "Detach lets the coordinator exit after about 5 s" "still owned"
  fi
else
  t_no "D-Bus activation private bus started" "$(tail -5 "$ROOT/actbus.log" 2>/dev/null)"
fi
kill "$ACT_BUS_PID" 2>/dev/null || true
wait "$ACT_BUS_PID" 2>/dev/null || true
ACT_BUS_PID=""

t_section "ordered switch migration"
MIGRATION="$VIBRANIUM_DIR/migrations/1798900000.sh"
MIG_ROOT="$ROOT/migration"
MIG_BIN="$MIG_ROOT/bin"
MIG_STATE="$MIG_ROOT/state"
MIG_HOME="$MIG_ROOT/home"
MIG_CFG="$MIG_HOME/.config"
MIG_DATA="$MIG_HOME/.local/share"
MIG_RT="$MIG_ROOT/rt"
mkdir -p "$MIG_BIN" "$MIG_STATE" "$MIG_CFG/systemd/user" "$MIG_DATA/dbus-1/services" \
  "$MIG_HOME/.local/bin/vibranium" "$MIG_CFG/vibranium/equalizer" "$MIG_RT"
ln -s "$BIN_ABS" "$MIG_HOME/.local/bin/vibranium/vb-app-audio-settings"
ln -s "$(readlink -f "$UNIT")" "$MIG_CFG/systemd/user/vibranium-audio.service"
ln -s "$(readlink -f "$PATH_UNIT")" "$MIG_CFG/systemd/user/vibranium-audio.path"
ln -s "$(readlink -f "$DBUS_SVC")" "$MIG_DATA/dbus-1/services/org.vibranium.Audio.service"
printf '%s\n' '{"bands":[1,0,0,0,0],"preamp":0,"enabled":true,"output":"keep_sink"}' > "$MIG_CFG/vibranium/equalizer/.state.json"
printf '{}\n' > "$MIG_CFG/vibranium/equalizer/Keep.json"
printf 'keep-chain\n' > "$MIG_RT/eq-chain.conf"
MIG_SNAPSHOT="$(cat "$MIG_CFG/vibranium/equalizer/.state.json" "$MIG_CFG/vibranium/equalizer/Keep.json" "$MIG_RT/eq-chain.conf" | sha256sum | awk '{print $1}')"
cat > "$MIG_BIN/busctl" <<'SH'
#!/bin/bash
echo "busctl $*" >> "$MIG_STATE/calls.log"
args="$*"
if [[ "$args" == *"NameHasOwner"* && "$args" == *"org.vibranium.AudioSettings"* ]]; then
  if [[ -f "$MIG_STATE/mixer_owned" ]]; then echo "b true"; else echo "b false"; fi
  exit 0
fi
if [[ "$args" == *"GracefulClose"* ]]; then
  reply="$(cat "$MIG_STATE/close_reply" 2>/dev/null || echo closed)"
  printf 's "%s"\n' "$reply"
  if [[ "$reply" == "closed" ]]; then
    ( sleep 0.3; rm -f "$MIG_STATE/mixer_owned" ) >/dev/null 2>&1 &
  fi
  exit 0
fi
if [[ "$args" == *"status org.vibranium.Audio"* ]]; then
  [[ -f "$MIG_STATE/coord_owned" ]] && exit 0 || exit 1
fi
if [[ "$args" == *"GetState"* ]]; then
  if [[ "$args" == *"--auto-start=yes"* ]]; then touch "$MIG_STATE/coord_owned"; fi
  if [[ -f "$MIG_STATE/coord_owned" ]]; then printf 's "{}"\n'; exit 0; fi
  exit 1
fi
exit 0
SH
cat > "$MIG_BIN/systemctl" <<'SH'
#!/bin/bash
echo "systemctl $*" >> "$MIG_STATE/calls.log"
args="$*"
if [[ "$args" == *"show-environment"* ]]; then
  [[ -f "$MIG_STATE/manager" ]] && exit 0 || exit 1
fi
if [[ "$args" == *"daemon-reload"* ]]; then exit 0; fi
if [[ "$args" == *"is-active"* ]]; then
  if [[ "$args" == *"dbus-broker.service"* || "$args" == *"dbus.service"* ]]; then
    [[ -f "$MIG_STATE/bus_active" ]] && exit 0 || exit 1
  fi
  exit 1
fi
if [[ "$args" == *"reload dbus-"* ]]; then exit 0; fi
if [[ "$args" == *"enable"* ]]; then
  [[ -f "$MIG_STATE/enable_fail" ]] && exit 1 || exit 0
fi
if [[ "$args" == *"start vibranium-audio.service"* ]]; then
  [[ -f "$MIG_STATE/start_fail" ]] && exit 1
  touch "$MIG_STATE/coord_owned"
  exit 0
fi
exit 0
SH
cat > "$MIG_BIN/gdbus" <<'SH'
#!/bin/bash
echo "gdbus $*" >> "$MIG_STATE/calls.log"
args="$*"
if [[ "$args" == *"ListActivatableNames"* ]]; then
  if [[ -f "$MIG_STATE/not_activatable" ]]; then echo "([],)"; else echo "(['org.vibranium.Audio'],)"; fi
  exit 0
fi
if [[ "$args" == *"Audio1.GetState"* ]]; then
  [[ -f "$MIG_STATE/coord_owned" ]] || exit 1
  writer="$(cat "$MIG_STATE/writer" 2>/dev/null || echo self)"
  printf "('{\"writer\":\"%s\",\"desired\":{},\"live\":false}',)\n" "$writer"
  exit 0
fi
exit 0
SH
chmod +x "$MIG_BIN/busctl" "$MIG_BIN/systemctl" "$MIG_BIN/gdbus"
mig_reset_state() {
  rm -rf "$MIG_STATE"
  mkdir -p "$MIG_STATE"
  touch "$MIG_STATE/manager" "$MIG_STATE/bus_active"
  echo closed > "$MIG_STATE/close_reply"
  echo self > "$MIG_STATE/writer"
  rm -f "$MIG_STATE/coord_owned" "$MIG_STATE/mixer_owned" "$MIG_STATE/enable_fail" \
    "$MIG_STATE/not_activatable" "$MIG_STATE/start_fail"
}
mig_run() {
  env HOME="$MIG_HOME" XDG_CONFIG_HOME="$MIG_CFG" XDG_DATA_HOME="$MIG_DATA" \
    VIBRANIUM="$MIG_ROOT/vibranium" MIG_STATE="$MIG_STATE" \
    PATH="$MIG_BIN:$PATH" bash "$MIGRATION" audio-coordinator >"$MIG_ROOT/last.out" 2>&1
}
mig_calls_has() { grep -q -- "$1" "$MIG_STATE/calls.log" 2>/dev/null; }
mig_state_unchanged() {
  local now
  now="$(cat "$MIG_CFG/vibranium/equalizer/.state.json" "$MIG_CFG/vibranium/equalizer/Keep.json" "$MIG_RT/eq-chain.conf" | sha256sum | awk '{print $1}')"
  [[ "$now" == "$MIG_SNAPSHOT" ]]
}

mig_reset_state
if mig_run; then
  t_ok "migration succeeds with no running mixer" ""
else
  t_no "migration succeeds with no running mixer" "$(cat "$MIG_ROOT/last.out")"
fi
t_true "migration enables the audio service" mig_calls_has "enable vibranium-audio.service"
t_true "migration enables the audio path unit" mig_calls_has "enable vibranium-audio.path"
t_true "migration starts the audio service" mig_calls_has "start vibranium-audio.service"
t_false "migration never restarts the equalizer service" grep -q "restart vibranium-equalizer" "$MIG_STATE/calls.log"
t_true "migration preserves equalizer files" mig_state_unchanged
t_file "migration activated the coordinator" "$MIG_STATE/coord_owned"

mig_reset_state
touch "$MIG_STATE/mixer_owned"
MIG_T0="$(date +%s%N)"
if mig_run; then
  t_ok "migration closes a running mixer and succeeds" ""
else
  t_no "migration closes a running mixer and succeeds" "$(cat "$MIG_ROOT/last.out")"
fi
MIG_T1="$(date +%s%N)"
MIG_ELAPSED=$(( (MIG_T1 - MIG_T0) / 1000000 ))
t_true "closed reply waits for the mixer owner to disappear" test ! -e "$MIG_STATE/mixer_owned"
t_true "migration called GracefulClose" mig_calls_has "GracefulClose"
if (( MIG_ELAPSED >= 250 )); then
  t_ok "migration waited for the closing mixer" "${MIG_ELAPSED} ms"
else
  t_no "migration waited for the closing mixer" "${MIG_ELAPSED} ms"
fi

mig_reset_state
touch "$MIG_STATE/mixer_owned"
echo refused-busy > "$MIG_STATE/close_reply"
if mig_run; then
  t_no "refused-busy stops the migration" "exit 0"
else
  t_ok "refused-busy stops the migration" ""
fi
t_contains "refused-busy error names the refusal" "refused to close" "$(cat "$MIG_ROOT/last.out")"
t_false "refused-busy does not start the service" mig_calls_has "start vibranium-audio.service"

mig_reset_state
rm -f "$MIG_CFG/systemd/user/vibranium-audio.path"
if mig_run; then
  t_no "missing unit link fails loudly" "exit 0"
else
  t_ok "missing unit link fails loudly" ""
fi
t_contains "missing link error names the path" "vibranium-audio.path" "$(cat "$MIG_ROOT/last.out")"
ln -s "$(readlink -f "$PATH_UNIT")" "$MIG_CFG/systemd/user/vibranium-audio.path"

mig_reset_state
echo other > "$MIG_STATE/writer"
if mig_run; then
  t_no "writer=other fails the migration" "exit 0"
else
  t_ok "writer=other fails the migration" ""
fi
t_contains "writer=other error includes the response" "writer" "$(cat "$MIG_ROOT/last.out")"

mig_reset_state
if mig_run; then
  t_ok "first migration run succeeds" ""
else
  t_no "first migration run succeeds" "$(cat "$MIG_ROOT/last.out")"
fi
if mig_run; then
  t_ok "second migration run succeeds" ""
else
  t_no "second migration run succeeds" "$(cat "$MIG_ROOT/last.out")"
fi
t_false "migration never restarts the equalizer service" grep -q "restart vibranium-equalizer" "$MIG_STATE/calls.log"
t_true "repeated migration preserves equalizer files" mig_state_unchanged

mig_reset_state
rm -f "$MIG_STATE/manager"
touch "$MIG_STATE/enable_fail"
if mig_run; then
  t_ok "migration enables units with .wants fallback when systemctl enable fails" ""
else
  t_no "migration enables units with .wants fallback when systemctl enable fails" "$(cat "$MIG_ROOT/last.out")"
fi
t_file "fallback links the audio service" "$MIG_CFG/systemd/user/graphical-session.target.wants/vibranium-audio.service"
t_file "fallback links the audio path unit" "$MIG_CFG/systemd/user/graphical-session.target.wants/vibranium-audio.path"
t_true "no-manager migration wakes the coordinator by D-Bus activation" mig_calls_has "--auto-start=yes"

t_section "exit timer with no reason"
rm -f "$STATE"
rm -rf "$PUB"
mkdir -p "$PUB"
T0="$(date +%s%N)"
"$COORDINATOR" --state-dir "$CFG" --runtime-dir "$RT" >"$ROOT/coord-empty.log" 2>&1 &
COORD_PID=$!
if wait_name; then
  t_ok "coordinator starts with no reason" "pid $COORD_PID"
else
  t_no "coordinator starts with no reason" "$(tail -10 "$ROOT/coord-empty.log")"
fi
if wait_exit "$COORD_PID" 180; then
  T1="$(date +%s%N)"
  wait "$COORD_PID" 2>/dev/null
  RC=$?
  ELAPSED_MS=$(( (T1 - T0) / 1000000 ))
  t_eq "coordinator exits cleanly with no reason" "0" "$RC"
  if (( ELAPSED_MS >= 4500 && ELAPSED_MS <= 8000 )); then
    t_ok "coordinator exits about 5 s after startup with no reason" "${ELAPSED_MS} ms"
  else
    t_no "coordinator exits about 5 s after startup with no reason" "${ELAPSED_MS} ms"
  fi
else
  t_no "coordinator exits with no reason" "still alive"
  kill "$COORD_PID" 2>/dev/null || true
  wait "$COORD_PID" 2>/dev/null || true
fi
COORD_PID=""

t_section "loopback reason"
rm -f "$STATE"
rm -rf "$PUB"
mkdir -p "$PUB"
write_pub true
"$COORDINATOR" --state-dir "$CFG" --runtime-dir "$RT" >"$ROOT/coord-loopback.log" 2>&1 &
COORD_PID=$!
if wait_name; then
  t_ok "coordinator starts for published loopback intent" "pid $COORD_PID"
else
  t_no "coordinator starts for published loopback intent" "$(tail -10 "$ROOT/coord-loopback.log")"
fi
RAW="$(busctl --user --json=short call org.vibranium.Audio /org/vibranium/Audio1 org.vibranium.Audio1 GetState 2>>"$ROOT/getstate.err")"
STATE_JSON="$(printf '%s' "$RAW" | python3 "$FIX" parse-getstate 2>>"$ROOT/getstate.err")"
if printf '%s' "$STATE_JSON" | python3 "$FIX" check-observed true false 0 2>"$ROOT/checkloopback.err"; then
  t_ok "GetState reports desired loopback=true with observed fields" ""
else
  t_no "GetState reports desired loopback=true with observed fields" "$(cat "$ROOT/checkloopback.err")"
fi
# A torn publication keeps the last coherent intent instead of adopting false.
write_torn false
sleep 0.3
if state_observed true false 0; then
  t_ok "a torn publication keeps the last coherent loopback intent" ""
else
  t_no "a torn publication keeps the last coherent loopback intent" "$(get_state_json)"
fi
rm -f "$PUB/manifest.json"
sleep 0.3
if state_observed true false 0; then
  t_ok "a missing manifest keeps the last coherent loopback intent" ""
else
  t_no "a missing manifest keeps the last coherent loopback intent" "$(get_state_json)"
fi
# The clock starts at the write: the poll below can notice the change late,
# which would make the 5 s idle exit look short.
T0="$(date +%s%N)"
write_pub false
if wait_observed false false 0; then
  t_ok "a valid publication updates the desired loopback state" ""
else
  t_no "a valid publication updates the desired loopback state" "$(get_state_json)"
fi
if wait_exit "$COORD_PID" 180; then
  T1="$(date +%s%N)"
  wait "$COORD_PID" 2>/dev/null
  RC=$?
  ELAPSED_MS=$(( (T1 - T0) / 1000000 ))
  t_eq "coordinator exits cleanly after loopback intent turns off" "0" "$RC"
  if (( ELAPSED_MS >= 4500 && ELAPSED_MS <= 8000 )); then
    t_ok "coordinator exits about 5 s after loopback intent turns off" "${ELAPSED_MS} ms"
  else
    t_no "coordinator exits about 5 s after loopback intent turns off" "${ELAPSED_MS} ms"
  fi
else
  t_no "coordinator exits after loopback intent turns off" "still alive"
  kill "$COORD_PID" 2>/dev/null || true
  wait "$COORD_PID" 2>/dev/null || true
fi
COORD_PID=""

t_section "publication watch, Reconcile and rapid toggles"
rm -f "$STATE"
rm -rf "$PUB"
mkdir -p "$PUB"
# Fresh start with no valid publication waits; then a valid one enables intent.
"$COORDINATOR" --state-dir "$CFG" >"$ROOT/coord-watch.log" 2>&1 &
COORD_PID=$!
if wait_name; then
  t_ok "coordinator starts before the first valid publication" "pid $COORD_PID"
else
  t_no "coordinator starts before the first valid publication" "$(tail -10 "$ROOT/coord-watch.log")"
fi
if state_observed false false 0; then
  t_ok "fresh start waits with loopback=false until a valid publication" ""
else
  t_no "fresh start waits with loopback=false until a valid publication" "$(get_state_json)"
fi
write_pub true
if wait_observed true false 0; then
  t_ok "the manifest watch adopts the first valid publication" ""
else
  t_no "the manifest watch adopts the first valid publication" "$(get_state_json)"
fi
write_torn false
if busctl --user call org.vibranium.Audio /org/vibranium/Audio1 org.vibranium.Audio1 Reconcile >/dev/null 2>&1; then
  t_ok "Reconcile returns without waiting for the async operation" ""
else
  t_no "Reconcile returns without waiting for the async operation" ""
fi
sleep 0.3
if state_observed true false 0; then
  t_ok "Reconcile ignores a torn publication" ""
else
  t_no "Reconcile ignores a torn publication" "$(get_state_json)"
fi
write_pub false
if wait_observed false false 0; then
  t_ok "Reconcile and the watcher adopt a valid changed publication" ""
else
  t_no "Reconcile and the watcher adopt a valid changed publication" "$(get_state_json)"
fi
# 50 rapid replacements inside 2 s; the last valid intent wins.
TOGGLE_START="$(date +%s%N)"
# One writer process: a Python start per write would make this measure the
# test host's process start time instead of the publications.
python3 "$FIX" toggle-publication "$PUB" 50
TOGGLE_END="$(date +%s%N)"
if (( (TOGGLE_END - TOGGLE_START) < 2000000000 )); then
  t_ok "50 rapid publication replacements complete within 2 s" ""
else
  t_no "50 rapid publication replacements complete within 2 s" "$(( (TOGGLE_END - TOGGLE_START) / 1000000 )) ms"
fi
if wait_observed true false 0; then
  t_ok "rapid toggles settle on the final desired loopback state" ""
else
  t_no "rapid toggles settle on the final desired loopback state" "$(get_state_json)"
fi
# VIBRANIUM_RUNTIME without --runtime-dir selects the watched publication.
kill "$COORD_PID" 2>/dev/null || true
wait "$COORD_PID" 2>/dev/null || true
COORD_PID=""
RT2="$ROOT/rt2"
PUB2="$RT2/pub"
RT_WRONG="$ROOT/rt-wrong"
mkdir -p "$PUB2" "$RT_WRONG"
python3 "$FIX" write-publication "$PUB2" true
VIBRANIUM_RUNTIME="$RT2" "$COORDINATOR" --state-dir "$CFG" >"$ROOT/coord-env.log" 2>&1 &
COORD_PID=$!
if wait_name && wait_observed true false 0; then
  t_ok "VIBRANIUM_RUNTIME override selects the publication directory" ""
else
  t_no "VIBRANIUM_RUNTIME override selects the publication directory" "$(tail -10 "$ROOT/coord-env.log")"
fi
python3 "$FIX" write-publication "$PUB2" false
if wait_observed false false 0; then
  t_ok "the override publication drives changes without --runtime-dir" ""
else
  t_no "the override publication drives changes without --runtime-dir" "$(get_state_json)"
fi
kill "$COORD_PID" 2>/dev/null || true
wait "$COORD_PID" 2>/dev/null || true
COORD_PID=""
# A wrong override keeps waiting even when the default runtime gets a manifest.
mkdir -p "$RT_WRONG/pub"
write_pub true
VIBRANIUM_RUNTIME="$RT_WRONG" "$COORDINATOR" --state-dir "$CFG" >"$ROOT/coord-wrong.log" 2>&1 &
COORD_PID=$!
if wait_name; then
  sleep 0.4
  if state_observed false false 0; then
    t_ok "a wrong VIBRANIUM_RUNTIME override waits on its own directory" ""
  else
    t_no "a wrong VIBRANIUM_RUNTIME override waits on its own directory" "$(get_state_json)"
  fi
  python3 "$FIX" write-publication "$RT_WRONG/pub" true
  if wait_observed true false 0; then
    t_ok "the wrong override adopts its own valid publication" ""
  else
    t_no "the wrong override adopts its own valid publication" "$(get_state_json)"
  fi
else
  t_no "coordinator starts with wrong VIBRANIUM_RUNTIME override" "$(tail -10 "$ROOT/coord-wrong.log")"
  t_no "a wrong VIBRANIUM_RUNTIME override waits on its own directory" "not started"
  t_no "the wrong override adopts its own valid publication" "not started"
fi
kill "$COORD_PID" 2>/dev/null || true
wait "$COORD_PID" 2>/dev/null || true
COORD_PID=""
# Empty publication directory again for the PipeWire fixture and exit checks.
rm -rf "$PUB"
mkdir -p "$PUB"

t_section "private PipeWire playback"
PW_OUT="$ROOT/pipewire.out"
timeout 180 python3 "$PW_FIX" "$BIN" "$COORDINATOR" "$ROOT/pw" >"$PW_OUT" 2>&1
PW_RC=$?
if [[ $PW_RC -ne 0 ]]; then
  t_no "private PipeWire playback fixture completed" "exit $PW_RC: $(tail -3 "$PW_OUT" | tr '\n' ' ')"
fi
while IFS=$'\t' read -r status label detail; do
  case "$status" in
    PASS) t_ok "$label" "$detail" ;;
    FAIL) t_no "$label" "$detail" ;;
    SKIP) t_skip "$label" "$detail" ;;
  esac
done <"$PW_OUT"

t_section "systemd path-unit wake-up (private user manager)"
if [[ ! -x /usr/lib/systemd/systemd ]] || ! command -v systemctl >/dev/null 2>&1; then
  t_skip "private systemd user manager" "systemd --user or systemctl unavailable; login wake-up remains owed"
else
  SYS_RT="$ROOT/systemd-runtime"
  SYS_CFG="$ROOT/systemd-config"
  SYS_ADDR="unix:path=$SYS_RT/bus"
  mkdir -p "$SYS_RT/vibranium/pub" "$SYS_CFG/systemd/user" \
    "$ROOT/systemd-data" "$ROOT/systemd-state" "$ROOT/systemd-cache"
  chmod 700 "$SYS_RT"
  ln -sfn "$UNIT" "$SYS_CFG/systemd/user/vibranium-audio.service"
  ln -sfn "$PATH_UNIT" "$SYS_CFG/systemd/user/vibranium-audio.path"
  mkdir -p "$HOME/.local/bin/vibranium"
  ln -sfn "$BIN_ABS" "$HOME/.local/bin/vibranium/vb-app-audio-settings"
  ln -sfn "$COORDINATOR_ABS" "$HOME/.local/bin/vibranium/vb-audio-coordinator"
  python3 "$FIX" write-publication "$SYS_RT/vibranium/pub" false
  if dbus-daemon --session --fork --address="$SYS_ADDR" --print-pid=1 \
      >"$ROOT/sysbus.pid" 2>"$ROOT/sysbus.err"; then
    SYS_BUS_PID="$(cat "$ROOT/sysbus.pid")"
    env -i PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
      HOME="$HOME" XDG_RUNTIME_DIR="$SYS_RT" XDG_CONFIG_HOME="$SYS_CFG" \
      XDG_DATA_HOME="$ROOT/systemd-data" XDG_STATE_HOME="$ROOT/systemd-state" \
      XDG_CACHE_HOME="$ROOT/systemd-cache" DBUS_SESSION_BUS_ADDRESS="$SYS_ADDR" \
      VIBRANIUM_RUNTIME="$SYS_RT/vibranium" VIBRANIUM_STATE="$ROOT/systemd-state" \
      VIBRANIUM_CACHE="$ROOT/systemd-cache" \
      /usr/lib/systemd/systemd --user --log-target=console \
      >"$ROOT/systemd.log" 2>&1 &
    SYS_PID=$!
    systemd_user() {
      env DBUS_SESSION_BUS_ADDRESS="$SYS_ADDR" XDG_RUNTIME_DIR="$SYS_RT" \
        XDG_CONFIG_HOME="$SYS_CFG" HOME="$HOME" \
        XDG_DATA_HOME="$ROOT/systemd-data" XDG_STATE_HOME="$ROOT/systemd-state" \
        XDG_CACHE_HOME="$ROOT/systemd-cache" \
        VIBRANIUM_RUNTIME="$SYS_RT/vibranium" VIBRANIUM_STATE="$ROOT/systemd-state" \
        VIBRANIUM_CACHE="$ROOT/systemd-cache" \
        PATH="$PATH:/usr/sbin" systemctl --user "$@"
    }
    sys_state_json() {
      local raw
      raw="$(env DBUS_SESSION_BUS_ADDRESS="$SYS_ADDR" busctl --user --json=short call \
        org.vibranium.Audio /org/vibranium/Audio1 org.vibranium.Audio1 GetState 2>/dev/null)" || return 1
      printf '%s' "$raw" | python3 "$FIX" parse-getstate 2>/dev/null
    }
    SYS_READY=0
    for _ in $(seq 1 80); do
      if systemd_user show-environment >/dev/null 2>&1; then SYS_READY=1; break; fi
      sleep 0.1
    done
    if (( SYS_READY )); then
      t_ok "private systemd user manager started without touching the live manager" ""
      if systemd_user daemon-reload; then
        t_ok "private user manager reloads the staged unit files" ""
      else
        t_no "private user manager reloads the staged unit files" "$(tail -5 "$ROOT/systemd.log")"
      fi
      if systemd_user start vibranium-audio.path; then
        t_ok "the path unit starts in the private user manager" ""
      else
        t_no "the path unit starts in the private user manager" "$(systemd_user status vibranium-audio.path 2>&1 | tail -5)"
      fi
      if systemd_user is-active --quiet vibranium-audio.path; then
        t_ok "the path unit is active while the coordinator is stopped" ""
      else
        t_no "the path unit is active while the coordinator is stopped" "$(systemd_user is-active vibranium-audio.path 2>&1)"
      fi
      if ! systemd_user is-active --quiet vibranium-audio.service; then
        t_ok "the service waits for a publication change" ""
      else
        t_no "the service waits for a publication change" "service already active"
      fi
      SYS_OK=0
      python3 "$FIX" write-publication "$SYS_RT/vibranium/pub" true
      for _ in $(seq 1 160); do
        if env DBUS_SESSION_BUS_ADDRESS="$SYS_ADDR" busctl --user status org.vibranium.Audio >/dev/null 2>&1; then
          SYS_OK=1; break
        fi
        sleep 0.05
      done
      if (( SYS_OK )); then
        t_ok "a manifest change wakes the coordinator through the path unit" ""
      else
        t_no "a manifest change wakes the coordinator through the path unit" "$(tail -8 "$ROOT/systemd.log")"
      fi
      if systemd_user is-active --quiet vibranium-audio.service; then
        t_ok "the woken vibranium-audio.service is active" ""
      else
        t_no "the woken vibranium-audio.service is active" "$(systemd_user is-active vibranium-audio.service 2>&1)"
      fi
      if (( SYS_OK )); then
        SYS_STATE="$(sys_state_json)"
        if printf '%s' "$SYS_STATE" | python3 "$FIX" check-observed true false 0 2>"$ROOT/sysstate.err"; then
          t_ok "the woken coordinator reports the published loopback intent" ""
        else
          t_no "the woken coordinator reports the published loopback intent" "$(cat "$ROOT/sysstate.err")"
        fi
      fi
      python3 "$FIX" write-publication "$SYS_RT/vibranium/pub" false
      if (( SYS_OK )); then
        SYS_WAIT=0
        for _ in $(seq 1 160); do
          if ! systemd_user is-active --quiet vibranium-audio.service; then SYS_WAIT=1; break; fi
          sleep 0.05
        done
        if (( SYS_WAIT )); then
          t_ok "the coordinator exits after the loopback reason disappears" ""
        else
          t_no "the coordinator exits after the loopback reason disappears" "service still active"
        fi
        SYS_OK2=0
        python3 "$FIX" write-publication "$SYS_RT/vibranium/pub" true
        for _ in $(seq 1 160); do
          if env DBUS_SESSION_BUS_ADDRESS="$SYS_ADDR" busctl --user status org.vibranium.Audio >/dev/null 2>&1; then
            SYS_OK2=1; break
          fi
          sleep 0.05
        done
        if (( SYS_OK2 )); then
          t_ok "the path unit wakes a stopped coordinator again" ""
        else
          t_no "the path unit wakes a stopped coordinator again" "$(tail -8 "$ROOT/systemd.log")"
        fi
      else
        t_no "the coordinator exits after the loopback reason disappears" "not started"
        t_no "the path unit wakes a stopped coordinator again" "not started"
      fi
      systemd_user stop vibranium-audio.path vibranium-audio.service >/dev/null 2>&1 || true
      if command -v pipewire >/dev/null 2>&1; then
        t_section "equalizer startup through the graphical session target"
        ln -s "$VIBRANIUM_DIR/config/systemd/user/vibranium-equalizer.service" \
          "$SYS_CFG/systemd/user/vibranium-equalizer.service"
        cat > "$SYS_CFG/systemd/user/test-session.target" <<'UNIT'
[Unit]
BindsTo=graphical-session.target
Before=graphical-session.target
UNIT
        mkdir -p "$SYS_CFG/vibranium/equalizer"
        python3 "$FIX" write-state "$SYS_CFG/vibranium/equalizer/.state.json" true test_sink
        t_false "the session starts with no runtime EQ config" test -e "$SYS_RT/vibranium/eq-chain.conf"
        t_true "enable the equalizer for the graphical session" systemd_user enable vibranium-equalizer.service
        t_true "start the graphical session target" systemd_user start test-session.target
        for _ in $(seq 1 80); do
          if systemd_user is-active --quiet vibranium-equalizer.service; then break; fi
          sleep 0.1
        done
        t_file "the equalizer unit regenerates its config at login" "$SYS_RT/vibranium/eq-chain.conf"
        if systemd_user is-active --quiet vibranium-equalizer.service; then
          t_ok "the standalone DSP unit runs at login" ""
        else
          t_no "the standalone DSP unit runs at login" "$(tail -12 "$ROOT/systemd.log")"
        fi
        t_false "the audio coordinator stays stopped" systemd_user is-active --quiet vibranium-audio.service
      fi
    else
      t_skip "private systemd user manager" "private systemd --user did not start: $(tail -2 "$ROOT/systemd.log" 2>/dev/null); login check owed"
      t_skip "path unit wake-up" "private systemd user manager unavailable; login check owed"
    fi
    if pid_alive "$SYS_PID"; then
      kill "$SYS_PID" 2>/dev/null || true
    fi
    wait "$SYS_PID" 2>/dev/null || true
    SYS_PID=""
    if [[ -n $SYS_BUS_PID ]] && pid_alive "$SYS_BUS_PID"; then
      kill "$SYS_BUS_PID" 2>/dev/null || true
    fi
    wait "$SYS_BUS_PID" 2>/dev/null || true
    SYS_BUS_PID=""
    chmod -R u+rwX "$SYS_RT" 2>/dev/null || true
    rm -rf "$SYS_RT" 2>/dev/null || true
  else
    t_skip "private systemd user manager" "private bus failed: $(cat "$ROOT/sysbus.err"); login check owed"
    t_skip "path unit wake-up" "private bus failed"
  fi
fi

t_summary
