#!/bin/bash
# Suite: qml/text-editor-standalone.
#
# The standalone Text Editor (vb-app-text-editor) against the
# real worker offscreen: component probe, shell.jsonc state
# import, --probe-open KV (backend ready, path, line count),
# private-bus AppControl1 (side-effect-free Status, Toggle,
# GracefulClose + clean checkpoint, dirty prompt), warm argv
# forward, kill -9 session restore of unsaved text, and bundle
# import pinning (the compositor lanes stay with the existing
# TE suites).
#
# Warning gate: the two Ui teardown TypeErrors are the known
# Settings-app teardown noise and the SlideSwap member-override
# note comes from the shared Common copy. Anything else fails.

source "$(dirname "${BASH_SOURCE[0]}")/../../../../../tests/shell/lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../../tests/shell/lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../../tests/shell/lib/nativebuild.sh"

t_init "text-editor-standalone" "standalone app: import, probe-open, AppControl1, restore, pinning"

require_tools bash python3 grep sed awk timeout dbus-daemon busctl

TMP="$(mktemp -d "${TMPDIR:-/tmp}/vb-te-standalone.XXXXXX")"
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
PRIMARY_BIN=""
if [[ -n ${VB_TEST_RUN_ID:-} ]]; then
  PRIMARY_BIN="${VB_TEXT_EDITOR_APP_BIN:-}"
  if [[ -z "$PRIMARY_BIN" || ! -x "$PRIMARY_BIN" ]]; then
    ROOT="${VB_TEST_ARTIFACT_TEXT_EDITOR:-}"
    [[ -n "$ROOT" && -x "$ROOT/bin/vb-app-text-editor" ]] && PRIMARY_BIN="$ROOT/bin/vb-app-text-editor"
  fi
  if [[ -z "$PRIMARY_BIN" || ! -x "$PRIMARY_BIN" ]]; then
    t_block "text editor app artifact unset under runner (VB_TEXT_EDITOR_APP_BIN=$PRIMARY_BIN)"
  fi
else
  DEST="$TMP/appbuild"
  if native_build "$VIBRANIUM_DIR/src/apps/text-editor" "$DEST" >/dev/null 2>&1 &&
    [[ -x "$DEST/bin/vb-app-text-editor" ]]; then
    PRIMARY_BIN="$DEST/bin/vb-app-text-editor"
  else
    PRIMARY_BIN="$VIBRANIUM_DIR/src/apps/text-editor/build/bin/vb-app-text-editor"
  fi
fi
if [[ -n "$PRIMARY_BIN" && -x "$PRIMARY_BIN" ]]; then
  t_ok "the CMake app artifact is prepared" "$PRIMARY_BIN"
else
  t_no "the CMake app artifact is prepared" "native_build failed and no in-tree binary"
  t_summary
  exit 1
fi

BUILD_LABELS=()
BUILD_BINS=()
BUILD_LABELS+=("cmake")
BUILD_BINS+=("$PRIMARY_BIN")

# The editor still installs from the retained Makefile in checkout mode until
# the Makefile is removed after packaging proves the CMake build; exercise the
# standalone suite against both builds so the dual path cannot drift.
LEGACY_DEST="$TMP/legacy-make"
if native_build_legacy_app "$VIBRANIUM_DIR/src/apps/text-editor" "$LEGACY_DEST" >"$TMP/legacy-build.log" 2>&1 &&
  [[ -x "$LEGACY_DEST/bin/vb-app-text-editor" ]]; then
  t_ok "the legacy Make app artifact is prepared" "$LEGACY_DEST/bin/vb-app-text-editor"
  BUILD_LABELS+=("make")
  BUILD_BINS+=("$LEGACY_DEST/bin/vb-app-text-editor")
else
  t_no "the legacy Make app artifact is prepared" "$(tail -20 "$TMP/legacy-build.log")"
fi
run_standalone_for() {
local APP_BIN="$1" BUILD_LABEL="$2" APP_ROOT
t_section "standalone suite ($BUILD_LABEL build)"
APP_ROOT="$(cd "$(dirname "$APP_BIN")/.." && pwd)"
t_true "the single app binary is produced" test -x "$APP_ROOT/bin/vb-app-text-editor"

t_section "scratch world and fixtures"
FIX="$TMP/world"
rm -rf "$FIX"
mkdir -p "$FIX/home" "$FIX/config/vibranium" "$FIX/run" "$FIX/run/vibranium" "$FIX/state" "$FIX/cache" "$FIX/data"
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

printf 'alpha\nbeta\ngamma\n' > "$FIX/note.txt"
printf 'second file\n' > "$FIX/other.txt"
t_ok "fixtures prepared" "$FIX"

run_app() {
  # $1 log, rest argv; stdin closed so no path reads the terminal.
  local log="$1"; shift
  timeout 60 "$APP_BIN" "$@" < /dev/null > "$log" 2>&1
}

t_section "component probe and state import"
# Seed first: every app start (including --probe) runs the
# marker-guarded import, so the probe below would otherwise
# import the not-yet-seeded empty state.
cat > "$FIX/state/shell.jsonc" <<EOF
{
  "textEditor": {"fontSize": 13},
  "textEditorFiles": {"note.txt": {"cursor": 3}},
  "unrelatedSection": {"keep": "out"}
}
EOF
run_app "$TMP/probe.log" --probe
t_eq "component probe exits 0" "0" "$?"
t_eq "component probe handshake is exact" '{"event": "ready", "protocol": 2}' "$(cat "$TMP/probe.log")"

run_app "$TMP/import.log" --import-only
t_eq "import-only exits 0" "0" "$?"
STATE_JSON="$FIX/state/apps/org.vibranium.TextEditor/state.json"
t_file "state.json imported" "$STATE_JSON"
t_file "import marker written" "$FIX/state/apps/org.vibranium.TextEditor/imported"
IMPORT_OUT="$(python3 - "$STATE_JSON" <<'PYEOF'
import json, sys
doc = json.load(open(sys.argv[1]))
assert doc["textEditor"]["fontSize"] == 13, doc
assert doc["textEditorFiles"]["note.txt"]["cursor"] == 3, doc
assert "unrelatedSection" not in doc, doc
print("import-ok")
PYEOF
)"
t_eq "imported sections land under the app keys (foreign dropped)" "import-ok" "$IMPORT_OUT"
run_app "$TMP/import2.log" --import-only
t_eq "second import exits 0 (marker-guarded)" "0" "$?"

t_section "probe-open: text file"
run_app "$TMP/open.log" --probe-open "$FIX/note.txt"
t_eq "probe-open exits 0" "0" "$?"
t_eq "probe-open finished" "open" "$(kv "$TMP/open.log" DONE)"
OPEN_OUT="$(python3 - "$(kvjson "$TMP/open.log" open)" "$FIX/note.txt" <<'PYEOF'
import json, sys
doc = json.loads(sys.argv[1])
assert doc["backend_ready"] is True, doc
assert doc["windows"] == 1 and doc["visible"] is True, doc
assert doc["path"] == sys.argv[2], doc
assert doc["dirty"] is False, doc
assert doc["lines"] >= 3, doc
print("open-ok")
PYEOF
)"
t_eq "file opens on the authoritative worker, clean" "open-ok" "$OPEN_OUT"
warn_gate "$TMP/open.log" "probe-open"

t_section "bundle import pinning"
QML_IMPORT_PATH="$TMP/broken-common" run_app "$TMP/pinned.log" --probe-open "$FIX/note.txt"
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
  busctl --user --auto-start=no call org.vibranium.TextEditor \
    /org/vibranium/TextEditor org.vibranium.AppControl1 Status 2>/dev/null || true
}
bus_call() {
  busctl --user call org.vibranium.TextEditor /org/vibranium/TextEditor \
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
OWNS="$(busctl --user call org.freedesktop.DBus /org/freedesktop/DBus org.freedesktop.DBus NameHasOwner s org.vibranium.TextEditor 2>/dev/null || true)"
t_match "the name is still unowned after Status" 'false' "$OWNS"

printf 'First startup tab\n' > "$FIX/first.txt"
"$APP_BIN" "$FIX/first.txt" "$FIX/note.txt" < /dev/null > "$TMP/app.log" 2>&1 &
APP_PID=$!
OWN_PIDS+=("$APP_PID")
READY=0
for _ in $(seq 1 100); do
  if [[ "$(status_field visible)" == "True" ]]; then
    READY=1
    break
  fi
  sleep 0.1
done
t_eq "cold start maps a window on the bus" "1" "$READY"
# The open completes on the worker asynchronously after the window
# maps, so poll Status for the reported path (bounded).
STATUS_PATH=""
for _ in $(seq 1 100); do
  STATUS_PATH="$(bus_status | status_json 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin)["detail"].split("path=",1)[1].split(" ",1)[0])' 2>/dev/null || true)"
  [[ "$STATUS_PATH" == "$FIX/note.txt" ]] && break
  sleep 0.1
done
t_eq "Status reports the open path" "$FIX/note.txt" "$STATUS_PATH"
SESSION_JSON="$FIX/state/apps/org.vibranium.TextEditor/session.json"
STARTUP_TABS=""
for _ in $(seq 1 50); do
  STARTUP_TABS="$(python3 - "$SESSION_JSON" 2>/dev/null <<'PYEOF'
import json, sys
with open(sys.argv[1]) as checkpoint:
    print("\n".join(tab["path"] for tab in json.load(checkpoint).get("tabs", [])))
PYEOF
)"
  [[ "$STARTUP_TABS" == "$FIX/first.txt"$'\n'"$FIX/note.txt" ]] && break
  sleep 0.1
done
t_eq "cold argv retains both files in order" "$FIX/first.txt"$'\n'"$FIX/note.txt" "$STARTUP_TABS"
PID1="$(bus_status | status_json | python3 -c 'import json,sys,re; print(re.search(r"pid=(\d+)", json.load(sys.stdin)["detail"]).group(1))')"

# Warm argv forward: a second process exits 0, same owner, new tab.
run_app "$TMP/forward.log" "$FIX/other.txt"
t_eq "warm second process exits 0" "0" "$?"
sleep 1
PID2="$(bus_status | status_json | python3 -c 'import json,sys,re; print(re.search(r"pid=(\d+)", json.load(sys.stdin)["detail"]).group(1))' 2>/dev/null || true)"
t_eq "warm open keeps the same pid" "$PID1" "$PID2"
t_eq "warm open switched the current file" "$FIX/other.txt" \
  "$(bus_status | status_json | python3 -c 'import json,sys; print(json.load(sys.stdin)["detail"].split("path=",1)[1].split(" ",1)[0])' 2>/dev/null || true)"

t_match "Toggle hides" '"hidden"' "$(bus_call Toggle)"
t_eq "Status after Toggle reports hidden" "False" "$(status_field visible)"
t_match "Toggle shows again" '"shown"' "$(bus_call Toggle)"
CLOSE_REPLY=""
for _ in $(seq 1 30); do
  CLOSE_REPLY="$(bus_call GracefulClose)"
  [[ "$CLOSE_REPLY" == *"refused-busy"* ]] || break
  sleep 0.1
done
t_match "GracefulClose closes clean" '"closed"' "$CLOSE_REPLY"
for _ in $(seq 1 50); do
  kill -0 "$APP_PID" 2>/dev/null || break
  sleep 0.1
done
if kill -0 "$APP_PID" 2>/dev/null; then
  t_no "app exited after GracefulClose" "still running"
  kill "$APP_PID" 2>/dev/null || true
  wait "$APP_PID" 2>/dev/null || true
else
  t_ok "app exited after GracefulClose" ""
fi
t_eq "clean exit wrote a clean checkpoint" "True" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["clean"])' "$SESSION_JSON")"

t_section "dirty documents prompt on GracefulClose"
printf '[{"do":"open","path":"%s/note.txt"},{"do":"waitBackend"},{"do":"replaceAll","text":"edited in drive\\n"},{"do":"wait","ms":9000},{"do":"quit"}]' "$FIX" > "$FIX/drive-dirty.json"
"$APP_BIN" --probe-drive "$FIX/drive-dirty.json" < /dev/null > "$TMP/dirty.log" 2>&1 &
DRIVE_PID=$!
OWN_PIDS+=("$DRIVE_PID")
DIRTY=0
for _ in $(seq 1 100); do
  grep -aq "_replace_all=true" "$TMP/dirty.log" 2>/dev/null && { DIRTY=1; break; }
  sleep 0.1
done
t_eq "drive edit applied" "1" "$DIRTY"
sleep 1
t_match "GracefulClose on a dirty editor prompts" '"prompted"' "$(bus_call GracefulClose)"
t_eq "status reports dirty while prompted" "True" "$(status_field dirty)"
kill -9 "$DRIVE_PID" 2>/dev/null || true
wait "$DRIVE_PID" 2>/dev/null || true

t_section "session restore after kill -9"
rm -f "$SESSION_JSON"
"$APP_BIN" --probe-drive "$FIX/drive-dirty.json" < /dev/null > "$TMP/restore1.log" 2>&1 &
APP_PID=$!
OWN_PIDS+=("$APP_PID")
DIRTY=0
for _ in $(seq 1 150); do
  if [[ -f "$SESSION_JSON" ]] && grep -aq '"dirty": true' "$SESSION_JSON" 2>/dev/null; then
    DIRTY=1
    break
  fi
  kill -0 "$APP_PID" 2>/dev/null || break
  sleep 0.1
done
t_eq "checkpoint records the dirtyunsaved text" "1" "$DIRTY"
kill -9 "$APP_PID" 2>/dev/null || true
wait "$APP_PID" 2>/dev/null || true
printf '[{"do":"waitBackend"},{"do":"wait","ms":1500},{"do":"kvStatus"},{"do":"quit"}]' > "$FIX/drive-restore.json"
run_app "$TMP/restore2.log" --probe-drive "$FIX/drive-restore.json"
t_eq "restore drive exits 0" "0" "$?"
RESTORE_OUT="$(python3 - "$(kvjson "$TMP/restore2.log" step2)" "$FIX/note.txt" <<'PYEOF'
import json, sys
doc = json.loads(sys.argv[1])
assert doc["windows"] == 1, doc
assert doc["path"] == sys.argv[2], doc
assert doc["dirty"] is True, doc
print("restore-ok")
PYEOF
)"
t_eq "restored session reopens the file with its unsaved edits" "restore-ok" "$RESTORE_OUT"

cleanup_pids
OWN_PIDS=()
}
for i in "${!BUILD_BINS[@]}"; do
  run_standalone_for "${BUILD_BINS[$i]}" "${BUILD_LABELS[$i]}"
done
t_summary
