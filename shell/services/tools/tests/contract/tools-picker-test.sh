#!/bin/bash
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../../.. && pwd)"
  export VB_REPO_ROOT
fi
# Suite: tools picker - the standalone region pick reports a rectangle, waits
# for a settled answer, and reports nothing but RC 1 when it is discarded.

source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"

t_init "tools-picker" "a standalone region pick via the public CLI"

CLIENT="$VIBRANIUM_DIR/src/commands/vb-shell"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/vb-tools-picker.XXXXXX")"
export PATH="$TESTS_SHELL_DIR/fixtures/cli/fixtures:$PATH"
export VIBRANIUM="$VIBRANIUM_DIR"
export PYTHONPYCACHEPREFIX="${TMPDIR:-/tmp}/vb-tools-picker-pycache"
export VIBRANIUM_RUNTIME="$WORK/runtime"
mkdir -p "$VIBRANIUM_RUNTIME"
export FAKE_QS_MODE_FILE="$WORK/mode"
export FAKE_QS_COUNTER_FILE="$WORK/counter_path"
export FAKE_QS_LOG="$WORK/qs.log"
: >"$FAKE_QS_LOG"
echo tools-picker >"$FAKE_QS_MODE_FILE"
: >"$FAKE_QS_COUNTER_FILE"
python3 -B "$TESTS_SHELL_DIR/fixtures/cli/fixtures/shell_socket.py" \
  "$VIBRANIUM_RUNTIME/shell.sock" "$FAKE_QS_MODE_FILE" "$FAKE_QS_LOG" \
  "$VIBRANIUM_DIR" "$FAKE_QS_COUNTER_FILE" &
SOCKET_PID=$!
trap_add 'kill "$SOCKET_PID" 2>/dev/null || true; wait "$SOCKET_PID" 2>/dev/null || true; rm -rf "$WORK"'
for _ in $(seq 1 100); do
  [[ -S "$VIBRANIUM_RUNTIME/shell.sock" ]] && break
  sleep 0.05
done

pick() {
  : >"$WORK/counter"
  echo tools-picker >"$FAKE_QS_MODE_FILE"
  printf '%s' "$WORK/counter" >"$FAKE_QS_COUNTER_FILE"
  FAKE_QS_MODE=tools-picker FAKE_QS_COUNTER="$WORK/counter" \
    python3 -B "$CLIENT" "$@" >"$WORK/out" 2>"$WORK/err"
  STATUS=$?
}

t_section "an accepted pick reports its rectangle"
pick tools picker pick
t_eq "the pick exits 0" "0" "$STATUS"
t_eq "the rectangle is rendered as a typed record" 'x: 12
y: 34
w: 640
h: 480' "$(cat "$WORK/out")"
t_empty "stderr stays clean" "$(cat "$WORK/err")"
t_eq "the picker result arrives without polling" "1" "$(cat "$WORK/counter")"

t_section "silent is forwarded as one literal word"
: >"$WORK/counter"
: >"$WORK/qs.log"
echo tools-picker >"$FAKE_QS_MODE_FILE"
printf '%s' "$WORK/counter" >"$FAKE_QS_COUNTER_FILE"
FAKE_QS_MODE=tools-picker FAKE_QS_COUNTER="$WORK/counter" \
  python3 -B "$CLIENT" tools picker pick silent >"$WORK/out" 2>"$WORK/err"
  STATUS=$?
t_eq "the silent pick exits 0" "0" "$STATUS"
t_eq "the modifier reaches the transport verbatim" "silent" \
  "$(python3 - "$WORK/qs.log" <<'PY'
import json, sys
lines = [json.loads(line) for line in open(sys.argv[1], encoding='utf-8')]
env = json.loads(lines[0]['argv'][6][3:])
print(env['argv'][-1])
PY
)"

t_section "a discarded selection is silent except for RC 1"
echo tools-picker-cancel >"$FAKE_QS_MODE_FILE"
FAKE_QS_MODE=tools-picker-cancel \
  python3 -B "$CLIENT" tools picker pick >"$WORK/out" 2>"$WORK/err"
  STATUS=$?
t_eq "Escape exits 1" "1" "$STATUS"
t_empty "no rectangle is printed" "$(cat "$WORK/out")"

t_section "stop is a silent action"
echo tools-stop >"$FAKE_QS_MODE_FILE"
FAKE_QS_MODE=tools-stop python3 -B "$CLIENT" tools picker stop >"$WORK/out" 2>"$WORK/err"
STATUS=$?
t_eq "stop exits 0" "0" "$STATUS"
t_empty "stop prints no stdout" "$(cat "$WORK/out")"
t_empty "stop prints no stderr" "$(cat "$WORK/err")"

t_section "a freeze-seeded region pick forwards its value words verbatim"
: >"$WORK/counter"
: >"$WORK/qs.log"
echo tools-picker >"$FAKE_QS_MODE_FILE"
printf '%s' "$WORK/counter" >"$FAKE_QS_COUNTER_FILE"
FAKE_QS_MODE=tools-picker FAKE_QS_COUNTER="$WORK/counter" \
  python3 -B "$CLIENT" tools picker pick \
    "--freeze=$WORK/full-eDP-1.png" \
    '--outputs=[{"name":"HDMI-A-1","modeWidth":2560,"modeHeight":1440,"scale":1,"transform":0,"x":0,"y":0},{"name":"eDP-1","modeWidth":1920,"modeHeight":1080,"scale":1,"transform":0,"x":2560,"y":0}]' \
    --mode=region >"$WORK/out" 2>"$WORK/err"
  STATUS=$?
t_eq "the freeze pick exits 0" "0" "$STATUS"
t_eq "the freeze rectangle is in PNG pixels" 'x: 12
y: 34
w: 640
h: 480' "$(cat "$WORK/out")"
t_eq "freeze, outputs and mode reach the transport verbatim" "--freeze=$WORK/full-eDP-1.png
--outputs=[{\"name\":\"HDMI-A-1\",\"modeWidth\":2560,\"modeHeight\":1440,\"scale\":1,\"transform\":0,\"x\":0,\"y\":0},{\"name\":\"eDP-1\",\"modeWidth\":1920,\"modeHeight\":1080,\"scale\":1,\"transform\":0,\"x\":2560,\"y\":0}]
--mode=region" \
  "$(python3 - "$WORK/qs.log" <<'PY'
import json, sys
lines = [json.loads(line) for line in open(sys.argv[1], encoding='utf-8')]
env = json.loads(lines[0]['argv'][6][3:])
print("\n".join(env['argv'][3:]))
PY
)"
# The seeded record itself is shell-internal (the fake transport cannot see
# it): pin the construction the seeded RegionSelection consumes.
TOOLS_QML="$SHELL_DIR/services/tools/Tools.qml"
t_file_contains "the freeze path becomes a file url" "Paths.toFileUrl(parsed.freeze)" "$TOOLS_QML"
t_file_contains "the seeded frame size comes from the decoded PNG" "freezeProbe.implicitWidth" "$TOOLS_QML"
t_file_contains "the seeded spec carries the probed frame size" "frameW: fw" "$TOOLS_QML"
t_file_contains "the seeded spec is not immediate" "immediate: false" "$TOOLS_QML"
t_file_contains "a pick registers a pending operation" "ctx.pending(function () { root._stop() })" "$TOOLS_QML"
t_file_contains "settlement uses the pending token" "entry.ctx.settle(entry.token, frame)" "$TOOLS_QML"

t_section "window mode reports the rectangle plus the toplevel address"
: >"$WORK/counter"
echo tools-picker-window >"$FAKE_QS_MODE_FILE"
printf '%s' "$WORK/counter" >"$FAKE_QS_COUNTER_FILE"
FAKE_QS_MODE=tools-picker-window FAKE_QS_COUNTER="$WORK/counter" \
  python3 -B "$CLIENT" tools picker pick --mode=window >"$WORK/out" 2>"$WORK/err"
  STATUS=$?
t_eq "the window pick exits 0" "0" "$STATUS"
t_eq "the window record carries the address" 'x: 10
y: 20
w: 300
h: 200
address: 0x1234abcd' "$(cat "$WORK/out")"
t_empty "stderr stays clean" "$(cat "$WORK/err")"

t_section "a discarded window selection is silent except for RC 1"
echo tools-picker-cancel >"$FAKE_QS_MODE_FILE"
FAKE_QS_MODE=tools-picker-cancel \
  python3 -B "$CLIENT" tools picker pick --mode=window >"$WORK/out" 2>"$WORK/err"
  STATUS=$?
t_eq "window Escape exits 1" "1" "$STATUS"
t_empty "no window record is printed" "$(cat "$WORK/out")"

t_section "output mode answers the named output"
echo tools-picker-output >"$FAKE_QS_MODE_FILE"
FAKE_QS_MODE=tools-picker-output \
  python3 -B "$CLIENT" tools picker pick --mode=output \
    '--outputs=[{"name":"HDMI-A-1"},{"name":"eDP-1"}]' >"$WORK/out" 2>"$WORK/err"
  STATUS=$?
t_eq "the output pick exits 0" "0" "$STATUS"
t_eq "the named output is answered, not the first entry" "name: eDP-1" "$(cat "$WORK/out")"
echo tools-picker-output >"$FAKE_QS_MODE_FILE"
FAKE_QS_MODE=tools-picker-output \
  python3 -B "$CLIENT" tools picker pick --mode=output \
    '--outputs=[{"name":"DP-1"}]' >"$WORK/out" 2>"$WORK/err"
  STATUS=$?
t_eq "the single-output pick exits 0" "0" "$STATUS"
t_eq "the single output is answered" "name: DP-1" "$(cat "$WORK/out")"

t_section "shell absent on the pick path exits 4, and only there"
echo unavailable >"$FAKE_QS_MODE_FILE"
FAKE_QS_MODE=unavailable \
  python3 -B "$CLIENT" tools picker pick >"$WORK/out" 2>"$WORK/err"
  STATUS=$?
t_eq "pick unavailable exits 4" "4" "$STATUS"
t_empty "no record is printed" "$(cat "$WORK/out")"
t_eq "the unavailable error is still rendered" \
  "vb-shell: unavailable: unavailable" "$(cat "$WORK/err")"
echo unavailable >"$FAKE_QS_MODE_FILE"
FAKE_QS_MODE=unavailable \
  python3 -B "$CLIENT" tools picker stop >"$WORK/out" 2>"$WORK/err"
  STATUS=$?
t_eq "stop unavailable keeps exit 1" "1" "$STATUS"
t_eq "the stop error is rendered unchanged" \
  "vb-shell: unavailable: unavailable" "$(cat "$WORK/err")"

