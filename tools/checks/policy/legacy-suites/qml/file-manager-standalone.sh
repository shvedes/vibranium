#!/bin/bash
# Suite: qml/file-manager-standalone.
#
# The standalone Canvas (vb-app-file-manager, backend-less) offscreen:
# component probe, shell.jsonc state import, --probe-open KV,
# private-bus AppControl1 (side-effect-free Status, Toggle,
# GracefulClose + clean checkpoint, dirty prompt), warm argv
# forward, kill -9 session restore of a dirty tab, and bundle
# import pinning (the compositor lanes stay with the existing
# canvas suites).
#
# Warning gate: the two Ui teardown TypeErrors are the known
# Settings-app teardown noise and the SlideSwap member-override
# note comes from the shared Common copy. Anything else fails.

source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"
source "$VB_REPO_ROOT/tests/shell/lib/nativebuild.sh"

t_init "file-manager-standalone" "standalone app: import, probe-open, AppControl1, restore, pinning"

require_tools bash python3 grep sed awk jq timeout dbus-daemon busctl

TMP="$(mktemp -d "${TMPDIR:-/tmp}/vb-file-manager-standalone.XXXXXX")"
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
  APP_BIN="${VB_FILE_MANAGER_APP_BIN:-}"
  if [[ -z "$APP_BIN" || ! -x "$APP_BIN" ]]; then
    ROOT="${VB_TEST_ARTIFACT_FILE_MANAGER:-}"
    [[ -n "$ROOT" && -x "$ROOT/bin/vb-app-file-manager" ]] && APP_BIN="$ROOT/bin/vb-app-file-manager"
  fi
  if [[ -z "$APP_BIN" || ! -x "$APP_BIN" ]]; then
    t_block "file manager app artifact unset under runner (VB_FILE_MANAGER_APP_BIN=$APP_BIN)"
  fi
  t_ok "the app artifact is prepared" "$APP_BIN"
else
  DEST="$TMP/appbuild"
  if native_build "$VIBRANIUM_DIR/src/apps/file-manager" "$DEST" >/dev/null 2>&1 &&
    [[ -x "$DEST/bin/vb-app-file-manager" ]]; then
    APP_BIN="$DEST/bin/vb-app-file-manager"
    t_ok "the app artifact is prepared" "native_build"
  else
    APP_BIN="$VIBRANIUM_DIR/src/apps/text-editor/build/bin/vb-app-file-manager"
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
t_true "the app artifact carries its bundled QML" test -f "$APP_ROOT/qml/FileManager/FileManagerWindow.qml"

t_section "scratch world and fixtures"
FIX="$TMP/world"
mkdir -p "$FIX/home" "$FIX/config/vibranium" "$FIX/run" "$FIX/run/vibranium" "$FIX/state" "$FIX/cache" "$FIX/data" \
  "$FIX/docs" "$FIX/other"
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

touch "$FIX/docs/a.txt" "$FIX/docs/b.txt" "$FIX/other/c.txt"
t_ok "fixtures prepared" "$FIX"

run_app() {
  local log="$1"; shift
  timeout 120 "$APP_BIN" "$@" < /dev/null > "$log" 2>&1
}

t_section "component probe and state import"
cat > "$FIX/state/shell.jsonc" <<EOF
{
  "fileManager": {"view": "icons"},
  "fileManagerSession": {"windows": []},
  "unrelatedSection": {"keep": "out"}
}
EOF
run_app "$TMP/probe.log" --probe
t_eq "component probe exits 0" "0" "$?"
t_eq "component probe handshake is exact" '{"event": "ready", "protocol": 1}' "$(cat "$TMP/probe.log")"

run_app "$TMP/import.log" --import-only
t_eq "import-only exits 0" "0" "$?"
STATE_JSON="$FIX/state/apps/org.vibranium.FileManager/state.json"
t_file "state.json imported" "$STATE_JSON"
t_file "import marker written" "$FIX/state/apps/org.vibranium.FileManager/imported"
IMPORT_OUT="$(python3 - "$STATE_JSON" <<'PYEOF'
import json, sys
doc = json.load(open(sys.argv[1]))
assert doc["fileManager"]["view"] == "icons", doc
assert doc["fileManagerSession"]["windows"] == [], doc
assert "unrelatedSection" not in doc, doc
print("import-ok")
PYEOF
)"
t_eq "imported sections land under the app keys (foreign dropped)" "import-ok" "$IMPORT_OUT"
run_app "$TMP/import2.log" --import-only
t_eq "second import exits 0 (marker-guarded)" "0" "$?"

t_section "probe-open: folder"
run_app "$TMP/open.log" --probe-open "$FIX/docs"
t_eq "probe-open exits 0" "0" "$?"
t_eq "probe-open finished" "open" "$(kv "$TMP/open.log" DONE)"
OPEN_OUT="$(python3 - "$(kvjson "$TMP/open.log" open)" "$FIX/docs" <<'PYEOF'
import json, sys
doc = json.loads(sys.argv[1])
assert doc["backend_ready"] is True, doc
assert doc["windows"] == 1 and doc["visible"] is True, doc
assert doc["path"] == sys.argv[2], doc
print("open-ok")
PYEOF
)"
t_eq "folder opens on the authoritative worker" "open-ok" "$OPEN_OUT"
warn_gate "$TMP/open.log" "probe-open"

t_section "settings dialog controls write preferences"
cat > "$TMP/settings-steps.json" <<EOF
[{"do":"waitBackend"},{"do":"open","path":"$FIX/docs"},
 {"do":"wait","ms":200},{"do":"settingsOpen"},{"do":"wait","ms":150},
 {"do":"settingsChoose","mode":"home"},{"do":"wait","ms":150},
 {"do":"settingsToggle","preference":"thumbnailImages","checked":false},
 {"do":"wait","ms":150},
 {"do":"settingsState","mode":"home","preference":"thumbnailImages"},
 {"do":"quit"}]
EOF
run_app "$TMP/settings.log" --probe-drive "$TMP/settings-steps.json"
t_eq "settings probe exits 0" "0" "$?"
t_eq "settings open step succeeds" "true" "$(kv "$TMP/settings.log" step3_settings_open)"
t_eq "startup choice step finds the control" "true" "$(kv "$TMP/settings.log" step5_settings_choice)"
t_eq "thumbnail toggle step finds the control" "true" "$(kv "$TMP/settings.log" step7_settings_toggle)"
SETTINGS_STATE="$(grep -a 'KV step9_settings_state=' "$TMP/settings.log" | tail -n1 | sed 's/^.*KV step9_settings_state=//')"
t_eq "startup choice and thumbnail toggle update preferences and controls" \
  "true home false true false" \
  "$(printf '%s' "$SETTINGS_STATE" | jq -r '"\(.open) \(.startupMode) \(.thumbnailImages) \(.choiceSelected) \(.toggleChecked)"')"
warn_gate "$TMP/settings.log" "settings probe"

t_section "bundle import pinning"
QML_IMPORT_PATH="$TMP/broken-common" run_app "$TMP/pinned.log" --probe-open "$FIX/docs"
t_eq "pinned imports still exit 0" "0" "$?"
t_eq "pinned imports still finish" "open" "$(kv "$TMP/pinned.log" DONE)"

t_section "private bus: AppControl1 + FileManager1 lifecycle"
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
  busctl --user --auto-start=no call org.vibranium.FileManager \
    /org/vibranium/FileManager org.vibranium.AppControl1 Status 2>/dev/null || true
}
bus_call() {
  busctl --user call org.vibranium.FileManager /org/vibranium/FileManager \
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
name_owned() {
  busctl --user call org.freedesktop.DBus /org/freedesktop/DBus \
    org.freedesktop.DBus NameHasOwner s "$1" 2>/dev/null | grep -q "true"
}

BEFORE="$(bus_status)"
t_empty "Status with the app absent answers nothing (no activation)" "$BEFORE"
if name_owned org.vibranium.FileManager; then
  t_no "the app name is still unowned after Status" "owned"
else
  t_ok "the app name is still unowned after Status" ""
fi

"$APP_BIN" "$FIX/docs" < /dev/null > "$TMP/app.log" 2>&1 &
APP_PID=$!
OWN_PIDS+=("$APP_PID")
READY=0
for _ in $(seq 1 150); do
  if [[ "$(status_field visible)" == "True" ]] \
    && [[ "$(bus_status | status_json 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin)["detail"].split("path=",1)[1].split(" ",1)[0])' 2>/dev/null || true)" == "$FIX/docs" ]]; then
    READY=1
    break
  fi
  kill -0 "$APP_PID" 2>/dev/null || break
  sleep 0.1
done
t_eq "cold start maps a window on the bus" "1" "$READY"
t_eq "Status reports one window" "1" "$(status_field windows)"
FORCE_OWN=""
if name_owned org.freedesktop.FileManager1; then
  FORCE_OWN="owned-by-gui"
fi
t_eq "the GUI hosts org.freedesktop.FileManager1" "owned-by-gui" "$FORCE_OWN"
PID1="$(bus_status | status_json | python3 -c 'import json,sys,re; print(re.search(r"pid=(\d+)", json.load(sys.stdin)["detail"]).group(1))')"

# Warm argv forward: same pid, active window adopts the new folder.
run_app "$TMP/forward.log" "$FIX/other"
t_eq "warm second process exits 0" "0" "$?"
sleep 1
PID2="$(bus_status | status_json | python3 -c 'import json,sys,re; print(re.search(r"pid=(\d+)", json.load(sys.stdin)["detail"]).group(1))' 2>/dev/null || true)"
t_eq "warm open keeps the same pid" "$PID1" "$PID2"
t_eq "warm open switched the current folder" "$FIX/other" \
  "$(bus_status | status_json | python3 -c 'import json,sys; print(json.load(sys.stdin)["detail"].split("path=",1)[1].split(" ",1)[0])' 2>/dev/null || true)"

# FileManager1: ShowFolders reuses/creates windows; ShowItems selects.
busctl --user call org.freedesktop.FileManager1 /org/freedesktop/FileManager1 \
  org.freedesktop.FileManager1 ShowFolders ass 1 "file://$FIX/docs" "" \
  > /dev/null 2>&1 || true
sleep 2
COUNT_AFTER_FOLDERS="$(status_field windows)"; t_true "ShowFolders keeps/opens windows" test "$COUNT_AFTER_FOLDERS" -ge 1
busctl --user call org.freedesktop.FileManager1 /org/freedesktop/FileManager1 \
  org.freedesktop.FileManager1 ShowItems ass 1 "file://$FIX/docs/a.txt" "" \
  > /dev/null 2>&1 || true
sleep 2
SHOW_PATH="$(bus_status | status_json 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin)["detail"].split("path=",1)[1].split(" ",1)[0])' 2>/dev/null || true)"
t_eq "ShowItems opens the parent folder" "$FIX/docs" "$SHOW_PATH"
busctl --user call org.freedesktop.FileManager1 /org/freedesktop/FileManager1 \
  org.freedesktop.FileManager1 ShowItemProperties ass 1 "file://$FIX/docs/a.txt" "" \
  > /dev/null 2>&1 || true
sleep 2
SHOW_PROPS_PATH="$(bus_status | status_json 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin)["detail"].split("path=",1)[1].split(" ",1)[0])' 2>/dev/null || true)"
t_eq "ShowItemProperties opens the parent folder" "$FIX/docs" "$SHOW_PROPS_PATH"
if kill -0 "$APP_PID" 2>/dev/null; then
  t_ok "ShowItemProperties keeps the GUI process alive" ""
else
  t_no "ShowItemProperties keeps the GUI process alive" "process exited"
fi

# Toggle always creates a window for the file manager.
BEFORE_TOGGLE="$(status_field windows)"
t_match "Toggle creates another window" '"created"' "$(bus_call Toggle)"
sleep 1
t_eq "one more window exists after Toggle" "$((BEFORE_TOGGLE + 1))" "$(status_field windows)"

t_match "GracefulClose closes all windows" '"closed"' "$(bus_call GracefulClose)"
for _ in $(seq 1 50); do
  kill -0 "$APP_PID" 2>/dev/null || break
  sleep 0.1
done
if kill -0 "$APP_PID" 2>/dev/null; then
  t_no "app exited after GracefulClose" "still running"
else
  t_ok "app exited after GracefulClose" ""
fi
SESSION_JSON="$FIX/state/apps/org.vibranium.FileManager/session.json"
t_eq "clean exit wrote a clean checkpoint" "True" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["clean"])' "$SESSION_JSON")"

t_section "kill -9 checkpoint"
rm -f "$SESSION_JSON"
"$APP_BIN" "$FIX/docs" < /dev/null > "$TMP/kill.log" 2>&1 &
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
for _ in $(seq 1 30); do
  [[ -f "$SESSION_JSON" ]] && break
  sleep 0.1
done
if [[ -f "$SESSION_JSON" ]]; then
  CP="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("clean"), d.get("windows"))' "$SESSION_JSON" 2>/dev/null || true)"
else
  CP="missing"
fi
t_match "unclean exit left a checkpoint (clean=False)" '^False' "$CP"

t_section "Disk properties: one-shot ATA health, header Refresh and small window"
SMART_ROOT="$TMP/smart"
REPO_ROOT="${VIBRANIUM_DIR:-$(cd "${VB_LEGACY_SUITE_DIR}/../../../.." && pwd)}"
SMART_FIXTURE="$REPO_ROOT/tests/shell/suites/cli/fixtures/udisks2-fake.py"
SMART_DIR=""
SMART_BUS_ADDR=""
SMART_BUS_PID=""
SMART_FAKE_PID=""
smart_world() {
  local name="$1" mode="$2" delay="${3:-0}" bus_out
  SMART_DIR="$SMART_ROOT/$name"
  mkdir -p "$SMART_DIR/run/vibranium" "$SMART_DIR/root" "$SMART_DIR/docs" \
    "$SMART_DIR/home" "$SMART_DIR/config/vibranium" "$SMART_DIR/state" \
    "$SMART_DIR/cache" "$SMART_DIR/data"
  chmod 700 "$SMART_DIR/run" "$SMART_DIR/run/vibranium"
  printf '{}\n' > "$SMART_DIR/config/vibranium/settings.json"
  touch "$SMART_DIR/docs/a.txt"
  bus_out="$(dbus-daemon --session --fork --print-address=1 --print-pid=1 2>/dev/null || true)"
  if [[ -z "$bus_out" ]]; then
    t_no "$name private system bus starts" "dbus-daemon failed"
    return 1
  fi
  SMART_BUS_ADDR="$(printf '%s\n' "$bus_out" | head -n 1)"
  SMART_BUS_PID="$(printf '%s\n' "$bus_out" | tail -n 1)"
  OWN_PIDS+=("$SMART_BUS_PID")
  DBUS_SYSTEM_BUS_ADDRESS="$SMART_BUS_ADDR" \
    VB_UDISKS2_ROOT="$SMART_DIR/root" \
    VB_UDISKS2_LOG="$SMART_DIR/log.jsonl" \
    VB_UDISKS2_READY="$SMART_DIR/ready" \
    VB_UDISKS2_SMART_MODE="$mode" \
    VB_UDISKS2_SMART_DELAY_MS="$delay" \
    python3 "$SMART_FIXTURE" > "$SMART_DIR/fake.out" 2> "$SMART_DIR/fake.err" &
  SMART_FAKE_PID=$!
  OWN_PIDS+=("$SMART_FAKE_PID")
  for _ in $(seq 1 150); do
    [[ -f "$SMART_DIR/ready" ]] && break
    sleep 0.05
  done
  if [[ ! -f "$SMART_DIR/ready" ]]; then
    t_no "$name UDisks2 fixture starts" "$(head -n 2 "$SMART_DIR/fake.err" 2>/dev/null)"
    return 1
  fi
  t_ok "$name UDisks2 fixture starts" "$mode delay=$delay"
  touch "$SMART_DIR/log.jsonl"
  return 0
}
smart_probe() {
  local steps="$1" rc
  printf '%s\n' "$steps" | sed "s|@DOCS@|$SMART_DIR/docs|g" > "$SMART_DIR/steps.json"
  env HOME="$SMART_DIR/home" \
    XDG_CONFIG_HOME="$SMART_DIR/config" \
    XDG_CACHE_HOME="$SMART_DIR/cache" \
    XDG_DATA_HOME="$SMART_DIR/data" \
    XDG_RUNTIME_DIR="$SMART_DIR/run" \
    VIBRANIUM_RUNTIME="$SMART_DIR/run/vibranium" \
    VIBRANIUM_STATE="$SMART_DIR/state" \
    VIBRANIUM_CACHE="$SMART_DIR/cache" \
    QT_QPA_PLATFORM=offscreen QT_FORCE_STDERR_LOGGING=1 \
    DBUS_SYSTEM_BUS_ADDRESS="$SMART_BUS_ADDR" \
    DBUS_SESSION_BUS_ADDRESS="$SMART_BUS_ADDR" \
    timeout 180 "$APP_BIN" --probe-drive "$SMART_DIR/steps.json" \
    < /dev/null > "$SMART_DIR/app.log" 2>&1
  rc=$?
  t_eq "$SMART_DIR probe exits 0" "0" "$rc"
  warn_gate "$SMART_DIR/app.log" "$SMART_DIR probe"
}
smart_state() {
  grep -a "KV $1 " "$SMART_DIR/app.log" 2>/dev/null | tail -n 1 \
    | sed 's/^.*KV [^ ]* //'
}
smart_jq() {
  smart_state "$1" | jq -r "$2" 2>/dev/null || true
}
smart_count() {
  jq -r --arg method "$1" 'select(.method == $method) | .method' \
    "$SMART_DIR/log.jsonl" 2>/dev/null | wc -l | tr -d ' '
}

if smart_world ata ata 0; then
  smart_probe '
    [{"do":"waitBackend"},{"do":"open","path":"@DOCS@"},
     {"do":"wait","ms":2600},
     {"do":"deviceProperties","device":"/dev/fake0"},
     {"do":"wait","ms":1600},{"do":"deviceState","tag":"ata"},
     {"do":"resize","width":560,"height":560},{"do":"wait","ms":300},
     {"do":"deviceState","tag":"small"},
     {"do":"deviceRefresh"},{"do":"wait","ms":1600},
     {"do":"deviceState","tag":"refreshed"},
     {"do":"wait","ms":1300},{"do":"deviceState","tag":"quiet"},
     {"do":"deviceClose"},{"do":"wait","ms":300},
     {"do":"deviceState","tag":"closed"},{"do":"quit"}]
  '
  t_eq "Disk properties opens General and ATA health on the selected partition" \
    "true deviceProperties Backup Properties Backup true" \
    "$(smart_jq ata '"\(.promptOpen) \(.kind) \(.title) \(.name) \(.factCount > 0)"')"
  t_eq "the popup title accents the partition label and drops the subtitle and rule" \
    "true true false false" \
    "$(smart_jq ata '"\(.titleAccent) \(.titleText | test(">Backup</font> Properties$")) \(.hasPopupName) \(.hasPopupSeparator)"')"
  t_eq "Healthy follows the Drive Health title and its explanation is only in the tooltip" \
    "Healthy healthy Drive health is good. Drive health is good." \
    "$(smart_jq ata '"\(.statusText) \(.healthStatus) \(.statusMessage) \(.tooltipText)"')"
  t_eq "The health page has no body message, timestamp, sample checkbox or attributes dropdown" \
    "false false false false" \
    "$(smart_jq ata '"\(.hasMessageText) \(.hasTimestamp) \(.hasSampleControl) \(.hasAttributesToggle)"')"
  t_eq "ATA health shows temperature, hours, bad sectors and failing attributes" \
    "temperature=37 °C; powerOnHours=3429 h; badSectors=0; failingAttributes=0" \
    "$(smart_jq ata '.metrics')"
  t_eq "SMART attributes are a two-column sub-section listed without a dropdown" \
    "SMART ATTRIBUTES true true 2 3 true true Reallocated Sectors 0 sectors" \
    "$(smart_jq ata '"\(.attributesHeaderTitle) \(.attributesHeaderVisible) \(.attributesSeparatorVisible) \(.attributesColumns) \(.attributesCount) \(.attributesVisible) \(.attributesHeight > 25) \(.attributes[0].title) \(.attributes[0].primary)"')"
  t_eq "Refresh sits on the right of the SMART attributes title above its separator" \
    "true true true true true true true" \
    "$(smart_jq ata '"\(.refreshInTitle) \(.refreshInsideWindow) \(.refreshEnabled) \(.refreshLabel == "Refresh") \(.attributesRuleInHeader) \(.attributesSeparatorVisible) \(.refreshSmallerThanClose)"')"
  t_eq "Close is a filled primary button" "primary" \
    "$(smart_jq ata '.closeVariant')"
  t_eq "a small window scrolls only the page and keeps Refresh and Close reachable" \
    "560x560 true true true true true true" \
    "$(smart_jq small '"\(.windowWidth)x\(.windowHeight) \(.refreshInTitle) \(.closeInsideWindow) \(.closeBelowPage) \(.pageInsideWindow) \(.pageScrollable) \(.attributesVisible)"')"
  t_eq "Refresh reloads ATA health once without live updates" \
    "ok Healthy true 3 true" \
    "$(smart_jq refreshed '"\(.healthState) \(.statusText) \(.detailsLoaded) \(.attributesCount) \(.attributesVisible)"')"
  t_eq "ATA health polling stays at zero" "2 1" \
    "$(smart_count SmartGetAttributes) $(smart_count SmartUpdate)"
  t_eq "ATA Refresh and attribute reads use nowakeup" "true true true" \
    "$(jq -r 'select(.method == "SmartUpdate") | "\(.options.nowakeup) \(.options["auth.no_user_interaction"])"' "$SMART_DIR/log.jsonl" | tail -n 1) $(jq -r 'select(.method == "SmartGetAttributes") | .options.nowakeup' "$SMART_DIR/log.jsonl" | sort -u | paste -sd, -)"
  t_eq "closing Disk properties drops the pending health state" "false 0" \
    "$(smart_jq closed '"\(.promptOpen) \(.attributesCount)"')"
fi

t_section "Disk properties: one-shot NVMe health"
if smart_world nvme nvme 0; then
  smart_probe '
    [{"do":"waitBackend"},{"do":"open","path":"@DOCS@"},
     {"do":"wait","ms":2600},
     {"do":"deviceProperties","device":"/dev/fake0"},
     {"do":"wait","ms":1600},{"do":"deviceState","tag":"nvme"},
     {"do":"wait","ms":1900},{"do":"deviceState","tag":"quiet"},
     {"do":"deviceRefresh"},{"do":"wait","ms":1600},
     {"do":"deviceState","tag":"refreshed"},
     {"do":"wait","ms":1900},{"do":"deviceState","tag":"settled"},
     {"do":"deviceClose"},{"do":"wait","ms":300},{"do":"quit"}]
  '
  t_eq "NVMe health shows status, wear, spare, errors and critical warnings" \
    "ok Healthy Drive health is good. Drive health is good. temperature=37.9 °C; powerOnHours=4321 h; wearUsed=3%; availableSpare=100%; mediaErrors=0; criticalWarnings=None" \
    "$(smart_jq nvme '"\(.healthState) \(.statusText) \(.statusMessage) \(.tooltipText) \(.metrics)"')"
  t_eq "NVMe SMART attributes stay visible in two columns and no live controls appear" \
    "true true 14 true true 2 true true false false false false" \
    "$(smart_jq nvme '"\(.detailsLoaded) \(.attributesVisible) \(.attributesCount) \(.attributesHeight > 25) \(.refreshInTitle) \(.attributesColumns) \(.attributesHeaderVisible) \(.attributesSeparatorVisible) \(.hasMessageText) \(.hasTimestamp) \(.hasSampleControl) \(.hasAttributesToggle)"')"
  t_eq "NVMe attribute rows decode without losing units" \
    "Available Spare 100 % Wear Used 3 %" \
    "$(smart_jq nvme '"\(.attributes[0].title) \(.attributes[0].primary) \(.attributes[2].title) \(.attributes[2].primary)"')"
  t_eq "NVMe Refresh reloads once and never starts live sampling" \
    "ok Healthy true 14 2 1" \
    "$(smart_jq settled '"\(.healthState) \(.statusText) \(.detailsLoaded) \(.attributesCount)"') $(smart_count SmartGetAttributes) $(smart_count SmartUpdate)"
  t_eq "NVMe Refresh asks UDisks2 for non-interactive authorization" "true false" \
    "$(jq -r 'select(.method == "SmartUpdate") | "\(.options["auth.no_user_interaction"]) \(.options.nowakeup // false)"' "$SMART_DIR/log.jsonl" | tail -n 1)"
fi

t_section "Disk properties: sleeping and denied ATA drives"
if smart_world sleeping ata-sleeping 0; then
  smart_probe '
    [{"do":"waitBackend"},{"do":"open","path":"@DOCS@"},
     {"do":"wait","ms":2600},
     {"do":"deviceProperties","device":"/dev/fake0"},
     {"do":"wait","ms":1600},{"do":"deviceState","tag":"sleeping"},
     {"do":"deviceRefresh"},{"do":"wait","ms":1600},
     {"do":"deviceState","tag":"sleeping_refresh"},
     {"do":"deviceClose"},{"do":"wait","ms":300},{"do":"quit"}]
  '
  t_eq "a sleeping ATA drive keeps General usable and explains its state in the tooltip" \
    "true Backup sleeping Sleeping The drive is sleeping and was not woken. true" \
    "$(smart_jq sleeping '"\(.promptOpen) \(.name) \(.healthState) \(.statusText) \(.tooltipText) \(.factCount > 0)"')"
  t_eq "sleeping ATA keeps the overview readings after Refresh and hides no SMART list behind a toggle" \
    "temperature=37 °C; powerOnHours=3429 h; badSectors=0; failingAttributes=0 false 0 false" \
    "$(smart_jq sleeping_refresh '"\(.metrics) \(.attributesVisible) \(.attributesCount) \(.hasAttributesToggle)"')"
  t_eq "sleeping ATA Refresh never wakes the disk" "true true true 1 1" \
    "$(jq -r 'select(.method == "SmartUpdate") | "\(.options.nowakeup) \(.options["auth.no_user_interaction"])"' "$SMART_DIR/log.jsonl" | tail -n 1) $(jq -r 'select(.method == "SmartGetAttributes") | .options.nowakeup' "$SMART_DIR/log.jsonl" | sort -u | paste -sd, -) $(smart_count SmartGetAttributes) $(smart_count SmartUpdate)"
fi
if smart_world denied denied 0; then
  smart_probe '
    [{"do":"waitBackend"},{"do":"open","path":"@DOCS@"},
     {"do":"wait","ms":2600},
     {"do":"deviceProperties","device":"/dev/fake0"},
     {"do":"wait","ms":1600},{"do":"deviceState","tag":"denied"},
     {"do":"deviceClose"},{"do":"wait","ms":300},{"do":"quit"}]
  '
  t_eq "a denied ATA drive shows permission-denied with its explanation in the tooltip" \
    "permission-denied Permission denied Permission to read SMART data was denied. false" \
    "$(smart_jq denied '"\(.healthState) \(.statusText) \(.tooltipText) \(.hasMessageText)"')"
  t_eq "denied ATA keeps General and the overview readings usable" \
    "true Backup temperature=37 °C; powerOnHours=3429 h; badSectors=0; failingAttributes=0 false 0" \
    "$(smart_jq denied '"\(.promptOpen) \(.name) \(.metrics) \(.attributesVisible) \(.attributesCount)"')"
  t_eq "denied ATA attribute reads still use nowakeup" "true" \
    "$(jq -r 'select(.method == "SmartGetAttributes") | .options.nowakeup' "$SMART_DIR/log.jsonl" | sort -u | paste -sd, -)"
fi

t_section "Disk properties: unsupported and ambiguous drives"
if smart_world unsupported unsupported 0; then
  smart_probe '
    [{"do":"waitBackend"},{"do":"open","path":"@DOCS@"},
     {"do":"wait","ms":2600},
     {"do":"deviceProperties","device":"/dev/fake0"},
     {"do":"wait","ms":1600},{"do":"deviceState","tag":"unsupported"},
     {"do":"deviceClose"},{"do":"wait","ms":300},
     {"do":"deviceProperties","device":"/dev/missing"},
     {"do":"wait","ms":1600},{"do":"deviceState","tag":"fallback"},
     {"do":"deviceClose"},{"do":"wait","ms":300},{"do":"quit"}]
  '
  t_eq "an unsupported drive shows its state with a disabled Refresh in the title" \
    "true Backup unsupported Unsupported This drive does not support SMART. false true true true true true" \
    "$(smart_jq unsupported '"\(.promptOpen) \(.name) \(.healthState) \(.statusText) \(.tooltipText) \(.refreshEnabled) \(.refreshInTitle) \(.refreshInsideWindow) \(.factCount > 0) \(.attributesHeaderVisible) \(.attributesSeparatorVisible)"')"
  t_eq "a drive with no label falls back to the raw device path in the title" \
    "/dev/missing Properties /dev/missing true true false false unavailable Unavailable" \
    "$(smart_jq fallback '"\(.title) \(.name) \(.titleAccent) \(.titleText | test(">/dev/missing</font> Properties$")) \(.hasPopupName) \(.hasPopupSeparator) \(.healthState) \(.statusText)"')"
  t_eq "unsupported drives issue no SMART calls" "0 0" \
    "$(smart_count SmartGetAttributes) $(smart_count SmartUpdate)"
fi
if smart_world ambiguous ambiguous 0; then
  smart_probe '
    [{"do":"waitBackend"},{"do":"open","path":"@DOCS@"},
     {"do":"wait","ms":2600},
     {"do":"unlock","device":"/dev/fake1","secret":"vb-luks-test-passphrase-7f3a9c"},
     {"do":"wait","ms":1000},
     {"do":"deviceProperties","device":"/dev/dm-9"},
     {"do":"wait","ms":1600},{"do":"deviceState","tag":"ambiguous"},
     {"do":"deviceClose"},{"do":"wait","ms":300},{"do":"quit"}]
  '
  t_eq "an ambiguous physical target shows unavailable without blocking General" \
    "true Vault unavailable Unavailable The physical drive for this device is ambiguous. false true true false 0" \
    "$(smart_jq ambiguous '"\(.promptOpen) \(.name) \(.healthState) \(.statusText) \(.tooltipText) \(.refreshEnabled) \(.refreshInTitle) \(.refreshInsideWindow) \(.attributesVisible) \(.attributesCount)"')"
  t_eq "ambiguous drives issue no SMART calls" "0 0" \
    "$(smart_count SmartGetAttributes) $(smart_count SmartUpdate)"
fi

t_section "Disk properties: close and switch during a pending health read"
if smart_world switch ambiguous 1500; then
  smart_probe '
    [{"do":"waitBackend"},{"do":"open","path":"@DOCS@"},
     {"do":"wait","ms":2600},
     {"do":"deviceProperties","device":"/dev/fake0"},
     {"do":"wait","ms":100},{"do":"deviceState","tag":"during"},
     {"do":"deviceClose"},{"do":"wait","ms":30},
     {"do":"deviceState","tag":"closed"},
     {"do":"deviceProperties","device":"/dev/fake2"},
     {"do":"deviceState","tag":"switched"},
     {"do":"wait","ms":1300},{"do":"deviceState","tag":"switched_late"},
     {"do":"deviceClose"},{"do":"wait","ms":300},{"do":"quit"}]
  '
  t_eq "the pending attribute request is still in flight during the first popup" \
    "true Backup ok Healthy true false true 0" \
    "$(smart_jq during '"\(.promptOpen) \(.name) \(.healthState) \(.statusText) \(.busy) \(.detailsLoaded) \(.attributesVisible) \(.attributesCount)"')"
  t_eq "closing during the request clears the health state" "false 0" \
    "$(smart_jq closed '"\(.promptOpen) \(.attributesCount)"')"
  t_eq "switching drives shows the new drive General facts without its health" \
    "true OtherVault unsupported Unsupported false false 0" \
    "$(smart_jq switched '"\(.promptOpen) \(.name) \(.healthState) \(.statusText) \(.refreshEnabled) \(.detailsLoaded) \(.attributesCount)"')"
  t_eq "the old delayed reply does not overwrite the switched drive" \
    "true OtherVault unsupported Unsupported false 0" \
    "$(smart_jq switched_late '"\(.promptOpen) \(.name) \(.healthState) \(.statusText) \(.busy) \(.attributesCount)"')"
  t_eq "closing stops further SMART requests" "1 0" \
    "$(smart_count SmartGetAttributes) $(smart_count SmartUpdate)"
fi
if smart_world reopen ata 1000; then
  smart_probe '
    [{"do":"waitBackend"},{"do":"open","path":"@DOCS@"},
     {"do":"wait","ms":2600},
     {"do":"deviceProperties","device":"/dev/fake0"},
     {"do":"wait","ms":100},{"do":"deviceState","tag":"during"},
     {"do":"deviceClose"},{"do":"wait","ms":30},
     {"do":"deviceState","tag":"closed"},
     {"do":"deviceProperties","device":"/dev/fake0"},
     {"do":"wait","ms":100},{"do":"deviceState","tag":"reopened"},
     {"do":"wait","ms":1600},{"do":"deviceState","tag":"settled"},
     {"do":"deviceClose"},{"do":"wait","ms":300},{"do":"quit"}]
  '
  t_eq "reopening while the first request is pending waits without a stale overwrite" \
    "true Backup ok Healthy true false true 0" \
    "$(smart_jq reopened '"\(.promptOpen) \(.name) \(.healthState) \(.statusText) \(.busy) \(.detailsLoaded) \(.attributesVisible) \(.attributesCount)"')"
  t_eq "the reopened drive completes its one-shot health load" \
    "true Backup ok Healthy true 3 true false" \
    "$(smart_jq settled '"\(.promptOpen) \(.name) \(.healthState) \(.statusText) \(.detailsLoaded) \(.attributesCount) \(.attributesVisible) \(.busy)"')"
  t_eq "the reopened drive performs one fresh attribute read only" "2 0" \
    "$(smart_count SmartGetAttributes) $(smart_count SmartUpdate)"
fi

t_section "Set mount point: menu, saved options, validation and scrolling"
MP_ROOT="$TMP/mountpoint"
MP_FIXTURE="$REPO_ROOT/tests/shell/suites/cli/fixtures/udisks2-fake.py"
MP_SYSTEMD_FIXTURE="$REPO_ROOT/tests/shell/suites/cli/fixtures/systemd-fake.py"
MP_DIR=""
MP_BUS_ADDR=""
MP_FSTAB_INIT='{"entries":[]}'
MP_MOUNTINFO_INIT=''
MP_SEED_INIT=''
MP_MOUNT_TARGET="/mnt/Example Disk"
MP_OLD_PATH="/run/media/user/Disk"
MP_OLD_MOUNT='100 1 0:0 / /run/media/user/Disk rw,relatime shared:1 - ext4 /dev/fake0 rw,relatime'
MP_TARGET_MOUNT='100 1 0:0 / /mnt/Example\040Disk rw,relatime shared:1 - ext4 /dev/fake0 rw,relatime'
mount_world() {
  local name="$1" fake0_type="${2:-ext4}" bus_out
  MP_DIR="$MP_ROOT/$name"
  mkdir -p "$MP_DIR/run/vibranium" "$MP_DIR/root" "$MP_DIR/docs" \
    "$MP_DIR/home" "$MP_DIR/config/vibranium" "$MP_DIR/state" \
    "$MP_DIR/cache" "$MP_DIR/data"
  chmod 700 "$MP_DIR/run" "$MP_DIR/run/vibranium"
  printf '{}\n' > "$MP_DIR/config/vibranium/settings.json"
  touch "$MP_DIR/docs/a.txt"
  printf '%s\n' "$MP_FSTAB_INIT" > "$MP_DIR/fstab.json"
  printf '%s' "$MP_MOUNTINFO_INIT" > "$MP_DIR/mountinfo"
  printf '{}\n' > "$MP_DIR/udisks-control.json"
  printf '{}\n' > "$MP_DIR/systemd-control.json"
  : > "$MP_DIR/udisks.jsonl"
  : > "$MP_DIR/systemd.jsonl"
  if [[ -n "$MP_SEED_INIT" ]]; then
    printf '%s\n' "$MP_SEED_INIT" > "$MP_DIR/seed.json"
  else
    rm -f "$MP_DIR/seed.json"
  fi
  bus_out="$(dbus-daemon --session --fork --print-address=1 --print-pid=1 2>/dev/null || true)"
  if [[ -z "$bus_out" ]]; then
    t_no "$name private system bus starts" "dbus-daemon failed"
    return 1
  fi
  MP_BUS_ADDR="$(printf '%s\n' "$bus_out" | head -n 1)"
  OWN_PIDS+=("$(printf '%s\n' "$bus_out" | tail -n 1)")
  DBUS_SYSTEM_BUS_ADDRESS="$MP_BUS_ADDR" \
    VB_UDISKS2_ROOT="$MP_DIR/root" \
    VB_UDISKS2_FSTAB="$MP_DIR/fstab.json" \
    VB_UDISKS2_MOUNTINFO="$MP_DIR/mountinfo" \
    VB_UDISKS2_CONTROL_FILE="$MP_DIR/udisks-control.json" \
    VB_UDISKS2_LOG="$MP_DIR/udisks.jsonl" \
    VB_UDISKS2_READY="$MP_DIR/udisks-ready" \
    VB_UDISKS2_SMART_MODE="ata" \
    VB_UDISKS2_FAKE0_TYPE="$fake0_type" \
    python3 "$MP_FIXTURE" > "$MP_DIR/udisks.out" 2> "$MP_DIR/udisks.err" &
  OWN_PIDS+=("$!")
  DBUS_SYSTEM_BUS_ADDRESS="$MP_BUS_ADDR" \
    VB_SYSTEMD_FSTAB="$MP_DIR/fstab.json" \
    VB_SYSTEMD_MOUNTINFO="$MP_DIR/mountinfo" \
    VB_SYSTEMD_CONTROL_FILE="$MP_DIR/systemd-control.json" \
    VB_SYSTEMD_LOG="$MP_DIR/systemd.jsonl" \
    VB_SYSTEMD_READY="$MP_DIR/systemd-ready" \
    VB_SYSTEMD_SEED="$([[ -f "$MP_DIR/seed.json" ]] && printf '%s' "$MP_DIR/seed.json")" \
    python3 "$MP_SYSTEMD_FIXTURE" > "$MP_DIR/systemd.out" 2> "$MP_DIR/systemd.err" &
  OWN_PIDS+=("$!")
  for _ in $(seq 1 150); do
    [[ -f "$MP_DIR/udisks-ready" && -f "$MP_DIR/systemd-ready" ]] && break
    sleep 0.05
  done
  if [[ ! -f "$MP_DIR/udisks-ready" || ! -f "$MP_DIR/systemd-ready" ]]; then
    t_no "$name UDisks2 and systemd fixtures start" \
      "$(head -n 2 "$MP_DIR/udisks.err" "$MP_DIR/systemd.err" 2>/dev/null)"
    return 1
  fi
  t_ok "$name UDisks2 and systemd fixtures start" ""
  return 0
}
mp_probe() {
  local steps="$1" rc
  printf '%s\n' "$steps" | sed "s|@DOCS@|$MP_DIR/docs|g" > "$MP_DIR/steps.json"
  env HOME="$MP_DIR/home" \
    XDG_CONFIG_HOME="$MP_DIR/config" \
    XDG_CACHE_HOME="$MP_DIR/cache" \
    XDG_DATA_HOME="$MP_DIR/data" \
    XDG_RUNTIME_DIR="$MP_DIR/run" \
    VIBRANIUM_RUNTIME="$MP_DIR/run/vibranium" \
    VIBRANIUM_STATE="$MP_DIR/state" \
    VIBRANIUM_CACHE="$MP_DIR/cache" \
    QT_QPA_PLATFORM=offscreen QT_FORCE_STDERR_LOGGING=1 \
    DBUS_SYSTEM_BUS_ADDRESS="$MP_BUS_ADDR" \
    DBUS_SESSION_BUS_ADDRESS="$MP_BUS_ADDR" \
    VB_FILE_MANAGER_MOUNTINFO="$MP_DIR/mountinfo" \
    VB_FILE_MANAGER_MOUNT_TIMEOUT_MS=3000 \
    VB_FILE_MANAGER_MOUNT_JOB_TIMEOUT_MS=4000 \
    timeout 120 "$APP_BIN" --probe-drive "$MP_DIR/steps.json" \
    < /dev/null > "$MP_DIR/app.log" 2>&1
  rc=$?
  t_eq "$MP_DIR probe exits 0" "0" "$rc"
  warn_gate "$MP_DIR/app.log" "$MP_DIR probe"
}
mp_state() {
  grep -a "KV $1 " "$MP_DIR/app.log" 2>/dev/null | tail -n 1 \
    | sed 's/^.*KV [^ ]* //'
}
mp_jq() {
  mp_state "$1" | jq -r "$2" 2>/dev/null || true
}
mp_log_count() {
  jq -r --arg method "$2" 'select(.method == $method) | .method' \
    "$MP_DIR/$1.jsonl" 2>/dev/null | wc -l | tr -d ' '
}
mp_udisks() {
  printf '%s\n' "$1" > "$MP_DIR/udisks-control.json"
}
mp_systemd() {
  printf '%s\n' "$1" > "$MP_DIR/systemd-control.json"
}
mp_fstab_jq() {
  jq -r "$1" "$MP_DIR/fstab.json" 2>/dev/null || true
}

MP_FSTAB_INIT='{"entries":[{"device":"/dev/fake0","dir":"/mnt/Example Disk","freq":0,"fsname":"UUID=uuid-backup","opts":"ro,exec,nosuid,nodev,noatime,nofail,uid=1000,gid=1000,umask=027,x-vibranium-managed","passno":0,"type":"vfat"}]}'
MP_MOUNTINFO_INIT=''
MP_SEED_INIT=''
if mount_world menu_vfat vfat; then
  mp_probe '
    [{"do":"waitBackend"},{"do":"open","path":"@DOCS@"},
     {"do":"wait","ms":2600},
     {"do":"resize","width":560,"height":300},
     {"do":"wait","ms":800},
     {"do":"mountPointMenu","device":"/dev/fake0","fstype":"vfat","path":"","mounted":false},
     {"do":"mountPointState","tag":"menu"},
     {"do":"mountPointMenuActivate"},
     {"do":"wait","ms":1600},
     {"do":"mountPointState","tag":"loaded"},
     {"do":"mountPointFill","targetPath":"/etc/bad"},
     {"do":"mountPointState","tag":"badpath"},
     {"do":"mountPointFill","targetPath":"/data/My Disk"},
     {"do":"mountPointState","tag":"custompath"},
     {"do":"mountPointFill","targetPath":"/mnt/Example Disk/"},
     {"do":"mountPointState","tag":"trimmed"},
     {"do":"mountPointFill","options":"uid=1000,umask=022,dmask=022"},
     {"do":"mountPointState","tag":"badmask"},
     {"do":"mountPointFill","options":"uid=bad"},
     {"do":"mountPointState","tag":"baduid"},
     {"do":"mountPointFill","options":"uid=1000,gid=1000,umask=027","allowUserMount":true},
     {"do":"mountPointState","tag":"valid"},
     {"do":"mountPointScroll","y":160},
     {"do":"wait","ms":200},
     {"do":"mountPointState","tag":"scrolled"},
     {"do":"mountPointCancel"},
     {"do":"wait","ms":300},
     {"do":"mountPointState","tag":"closed"},
     {"do":"quit"}]
  '
  t_eq "the device context menu offers an enabled Set mount point action" \
    "true Set mount point|true true" \
    "$(mp_jq menu '"\(.menuOpen) \(.menuEntries[] | select(.payload == "deviceSetMountPoint") | "\(.label)|\(.enabled)") \(.menuEntries | length > 3)"')"
  t_eq "a saved vfat configuration loads all fields, mount options and the safe defaults" \
    "true false false /mnt/Example Disk /mnt/Example Disk true true false false true noatime,uid=1000,gid=1000,umask=027 true true true true true" \
    "$(mp_jq loaded '"\(.opened) \(.busy) \(.cancelling) \(.targetPath) \(.destination) \(.readOnly) \(.executable) \(.suid) \(.deviceNodes) \(.startup) \(.options) \(.optionsValid) \(.validPath) \(.saveEnabled) \(.pathValue == .targetPath) \(.saveLabel == "Save mount point")"')"
  t_eq "the mount dialog title and section rules match the device and settings style" \
    "Mount point of Backup · vfat yellow true true true true" \
    "$(mp_jq loaded '"\(.titleText) \(.filesystemColorKey) \(.filesystemRuleVisible) \(.startupRowVisible) \(.pathY < .filesystemY and .filesystemY < .startupY) \(.locationVisible == false and .allowUserRowChecked == false)"')"
  t_eq "the filesystem option checkboxes form a two-column grid" "true" \
    "$(mp_jq loaded '.optionsTwoColumns')"
  t_eq "sections render with the mount options field, its ghosttext and no inline error text" \
    "false true true true true false false false true true 0" \
    "$(mp_jq loaded '"\(.locationVisible) \(.filesystemVisible) \(.startupRowVisible) \(.optionsVisible) \(.optionsPlaceholder == "Mount options") \(.optionsInvalid) \(.optionsErrorPresent) \(.errorVisible) \(.pathInvalid == false) \(.pathEnabled) \(.settingsContentY)"')"
  t_eq "a small window keeps the dialog and actions inside and scrolls only its fields" \
    "560x300 true true true true true true true 0 true" \
    "$(mp_jq loaded '"\(.windowWidth)x\(.windowHeight) \(.dialogInsideWindow) \(.saveInsideWindow) \(.cancelInsideWindow) \(.pathInsideWindow) \(.settingsScrollable) \(.settingsContentHeight > .settingsHeight) \(.settingsHeight > 0) \(.settingsContentY) \(.dialogHeight <= 328)"')"
  t_eq "an unsafe destination disables Save and flags the path" \
    "true false false /etc/bad true" \
    "$(mp_jq badpath '"\(.opened) \(.validPath) \(.saveEnabled) \(.destination) \(.pathInvalid)"')"
  t_eq "an arbitrary path outside the system hierarchy is accepted live" \
    "/data/My Disk true true false" \
    "$(mp_jq custompath '"\(.destination) \(.validPath) \(.saveEnabled) \(.pathInvalid)"')"
  t_eq "a trailing slash normalizes to the same destination" \
    "/mnt/Example Disk true true" \
    "$(mp_jq trimmed '"\(.destination) \(.validPath) \(.saveEnabled)"')"
  t_eq "conflicting mount option masks recolor the field and disable Save" \
    "false false true false false" \
    "$(mp_jq badmask '"\(.optionsValid) \(.saveEnabled) \(.optionsInvalid) \(.optionsErrorPresent) \(.optionsErrorVisible)"')"
  t_eq "an invalid mount option value recolors the field without adding text" \
    "false false true false false" \
    "$(mp_jq baduid '"\(.optionsValid) \(.saveEnabled) \(.optionsInvalid) \(.optionsErrorPresent) \(.optionsErrorVisible)"')"
  t_eq "correcting the mount options re-enables Save and the new checkbox binds to the dialog" \
    "true true false false false false true true" \
    "$(mp_jq valid '"\(.optionsValid) \(.saveEnabled) \(.optionsInvalid) \(.optionsErrorPresent) \(.optionsErrorVisible) \(.errorVisible) \(.allowUserMount) \(.allowUserRowChecked)"')"
  t_eq "scrolling the fields keeps the dialog and its actions reachable" \
    "true true true true true" \
    "$(mp_jq scrolled '"\(.settingsContentY > 0) \(.settingsScrollable) \(.dialogInsideWindow) \(.saveInsideWindow) \(.cancelInsideWindow)"')"
  t_eq "Cancel closes an idle dialog without a prompt" \
    "false false false true" \
    "$(mp_jq closed '"\(.opened) \(.promptOpen) \(.busy) \(.error == "")"')"
  t_eq "menu and validation never write fstab or systemd state" "0 0 0 0" \
    "$(mp_log_count udisks AddConfigurationItem) $(mp_log_count udisks UpdateConfigurationItem) $(mp_log_count systemd Reload) $(mp_log_count systemd StartUnit)"
fi

MP_FSTAB_INIT='{"entries":[]}'
MP_MOUNTINFO_INIT=''
MP_SEED_INIT=''
if mount_world save_mount ext4; then
  mp_probe '
    [{"do":"waitBackend"},{"do":"open","path":"@DOCS@"},
     {"do":"wait","ms":2600},
     {"do":"mountPointMenu","device":"/dev/fake0","fstype":"ext4","path":"","mounted":false},
     {"do":"mountPointState","tag":"menu"},
     {"do":"mountPointCloseMenu"},
     {"do":"mountPointOpen","device":"/dev/fake0","fstype":"ext4","path":"","mounted":false},
     {"do":"wait","ms":1400},
     {"do":"mountPointState","tag":"initial"},
     {"do":"mountPointFill","targetPath":"/mnt/Example Disk","readOnly":true,"startup":true,"allowUserMount":true,"options":"compress=zstd;noatime"},
     {"do":"mountPointState","tag":"filled"},
     {"do":"mountPointSave"},
     {"do":"wait","ms":1800},
     {"do":"mountPointState","tag":"saved"},
     {"do":"quit"}]
  '
  t_eq "the empty unmounted dialog starts with Save disabled and the mount options field visible" \
    "true true true false true false true true true Mount point of Backup · ext4 blue" \
    "$(mp_jq initial '"\(.opened) \(.validPath == false) \(.targetPath == "") \(.saveEnabled) \(.optionsVisible) \(.locationVisible) \(.filesystemVisible) \(.startupRowVisible) \(.errorVisible == false) \(.titleText) \(.filesystemColorKey)"')"
  t_eq "an unconfigured disk checks Allow executing programs by default" "true" \
    "$(mp_jq initial '.executable')"
  t_eq "filling a valid target and options enables Save" \
    "true true true true true compress=zstd;noatime true true" \
    "$(mp_jq filled '"\(.validPath) \(.saveEnabled) \(.readOnly) \(.startup) \(.pathInvalid == false) \(.options) \(.allowUserMount) \(.allowUserRowChecked)"')"
  t_eq "saving an unmounted disk closes the dialog and reports the mount" \
    "false false false Disk mounted at /mnt/Example Disk false" \
    "$(mp_jq saved '"\(.opened) \(.promptOpen) \(.busy) \(.notice) \(.noticeError)"')"
  t_eq "the saved fstab entry and systemd start use the selected options" \
    "1 /mnt/Example Disk ro,user,exec,nosuid,nodev,nofail,compress=zstd,noatime,x-vibranium-managed UUID=uuid-backup false 0 1 1 0" \
    "$(mp_fstab_jq '"\(.entries | length) \(.entries[0].dir) \(.entries[0].opts) \(.entries[0].fsname)"') $(jq -r 'select(.method == "AddConfigurationItem") | .args[1]["auth.no_user_interaction"]' "$MP_DIR/udisks.jsonl" | tail -n 1) $(mp_log_count udisks UpdateConfigurationItem) $(mp_log_count systemd Reload) $(mp_log_count systemd StartUnit) $(mp_log_count systemd StartTransientUnit)"
  t_eq "the started mount is verified in mountinfo" "1" \
    "$(grep -ac '/mnt/Example\\040Disk' "$MP_DIR/mountinfo")"
fi

MP_FSTAB_INIT='{"entries":[]}'
MP_MOUNTINFO_INIT="$MP_TARGET_MOUNT"
MP_SEED_INIT=''
if mount_world same_target ext4; then
  mp_probe '
    [{"do":"waitBackend"},{"do":"open","path":"@DOCS@"},
     {"do":"wait","ms":2600},
     {"do":"mountPointMenu","device":"/dev/fake0","fstype":"ext4","path":"/mnt/Example Disk","mounted":true},
     {"do":"mountPointState","tag":"mountedmenu"},
     {"do":"mountPointCloseMenu"},
     {"do":"wait","ms":200},
     {"do":"mountPointOpen","device":"/dev/fake0","fstype":"ext4","path":"/mnt/Example Disk","mounted":true},
     {"do":"wait","ms":1400},
     {"do":"mountPointState","tag":"open"},
     {"do":"mountPointFill","targetPath":"/mnt/Example Disk","startup":true},
     {"do":"mountPointState","tag":"filled"},
     {"do":"mountPointSave"},
     {"do":"wait","ms":1800},
     {"do":"mountPointState","tag":"saved"},
     {"do":"quit"}]
  '
  t_eq "an already mounted disk context menu offers Set mount point" \
    "true Set mount point|true" \
    "$(mp_jq mountedmenu '"\(.menuOpen) \(.menuEntries[] | select(.payload == "deviceSetMountPoint") | "\(.label)|\(.enabled)")"')"
  t_eq "a disk mounted at the target opens with its current path prefilled" \
    "true true /mnt/Example Disk true false" \
    "$(mp_jq open '"\(.opened) \(.validPath) \(.targetPath) \(.saveEnabled) \(.startup)"')"
  t_eq "filling startup settings updates the toggle" "true true true" \
    "$(mp_jq filled '"\(.startup) \(.saveEnabled) \(.validPath)"')"
  t_eq "saving at the mounted path closes the dialog without a move prompt or notice error" \
    "false false false Mount point saved false" \
    "$(mp_jq saved '"\(.opened) \(.promptOpen) \(.busy) \(.notice) \(.noticeError)"')"
  t_eq "saving at the mounted path writes startup options and leaves the live mount alone" \
    "rw,exec,suid,dev,nofail,relatime,x-vibranium-managed 0 0 1" \
    "$(mp_fstab_jq '.entries[0].opts') $(mp_log_count systemd StartUnit) $(mp_log_count systemd StartTransientUnit) $(grep -ac '/mnt/Example\\040Disk' "$MP_DIR/mountinfo")"
  t_eq "the live mount still carries its original mount options" "1" \
    "$(grep -ac 'shared:1 - ext4 /dev/fake0 rw,relatime' "$MP_DIR/mountinfo")"
fi

MP_FSTAB_INIT='{"entries":[]}'
MP_MOUNTINFO_INIT="$MP_OLD_MOUNT"
MP_SEED_INIT=''
if mount_world move_decline ext4; then
  mp_probe '
    [{"do":"waitBackend"},{"do":"open","path":"@DOCS@"},
     {"do":"wait","ms":2600},
     {"do":"mountPointOpen","device":"/dev/fake0","fstype":"ext4","path":"/run/media/user/Disk","mounted":true},
     {"do":"wait","ms":1400},
     {"do":"mountPointState","tag":"open"},
     {"do":"mountPointFill","targetPath":"/mnt/Example Disk"},
     {"do":"mountPointState","tag":"filled"},
     {"do":"mountPointSave"},
     {"do":"wait","ms":1900},
     {"do":"mountPointState","tag":"prompt"},
     {"do":"mountPointPromptDecline"},
     {"do":"wait","ms":1000},
     {"do":"mountPointState","tag":"declined"},
     {"do":"quit"}]
  '
  t_eq "a mounted disk with an unmanaged path starts with a blank invalid target" \
    "true false true true" \
    "$(mp_jq open '"\(.opened) \(.validPath) \(.targetPath == "") \(.saveEnabled == false)"')"
  t_eq "a mounted unmanaged disk pre-fills the current mount options" \
    "false true true true false false relatime" \
    "$(mp_jq open '"\(.readOnly) \(.executable) \(.suid) \(.deviceNodes) \(.allowUserMount) \(.startup) \(.options)"')"
  t_eq "setting a destination enables Save for a mounted disk" \
    "true true true /mnt/Example Disk" \
    "$(mp_jq filled '"\(.validPath) \(.saveEnabled) \(.pathInvalid == false) \(.destination)"')"
  t_eq "saving a mounted disk at a new path closes the dialog and opens the Move mount prompt" \
    "false true moveMountPoint Move mount? Move mount Keep current mount" \
    "$(mp_jq prompt '"\(.opened) \(.promptOpen) \(.promptKind) \(.promptTitle) \(.promptAccept) \(.promptCancel)"')"
  t_eq "the Move mount prompt names the old and new paths and notes the saved mount point" \
    "The mount point was saved. Move the mounted disk from /run/media/user/Disk to /mnt/Example Disk now?" \
    "$(mp_jq prompt '.promptMessage')"
  t_eq "declining the prompt keeps the current mount, saved config and closes the prompt" \
    "false false true true /mnt/Example Disk 1" \
    "$(mp_jq declined '"\(.promptOpen) \(.opened) \(.notice == "") \(.promptOpen == false)"') $(mp_fstab_jq '.entries[0].dir') $(grep -ac /run/media/user/Disk "$MP_DIR/mountinfo")"
  t_eq "declining never unmounts or starts a unit" "1 0 0 1" \
    "$(mp_log_count udisks AddConfigurationItem) $(mp_log_count udisks Unmount) $(mp_log_count systemd StartUnit) $(mp_log_count systemd Reload)"
fi

MP_FSTAB_INIT='{"entries":[]}'
MP_MOUNTINFO_INIT="$MP_OLD_MOUNT"
MP_SEED_INIT=''
if mount_world move_accept ext4; then
  mp_probe '
    [{"do":"waitBackend"},{"do":"open","path":"@DOCS@"},
     {"do":"wait","ms":2600},
     {"do":"mountPointOpen","device":"/dev/fake0","fstype":"ext4","path":"/run/media/user/Disk","mounted":true},
     {"do":"wait","ms":1400},
     {"do":"mountPointFill","targetPath":"/mnt/Example Disk"},
     {"do":"mountPointSave"},
     {"do":"wait","ms":1900},
     {"do":"mountPointState","tag":"prompt"},
     {"do":"mountPointPromptAccept"},
     {"do":"wait","ms":2000},
     {"do":"mountPointState","tag":"moved"},
     {"do":"quit"}]
  '
  t_eq "accepting the Move mount prompt moves the disk and shows the mounted notice" \
    "false false false Disk mounted at /mnt/Example Disk false" \
    "$(mp_jq moved '"\(.promptOpen) \(.opened) \(.busy) \(.notice) \(.noticeError)"')"
  t_eq "the accepted move unmounts with interactive auth and starts the generated unit" \
    "/mnt/Example Disk false 1 1 0" \
    "$(mp_fstab_jq '.entries[0].dir') $(jq -r 'select(.method == "Unmount") | .args[0]["auth.no_user_interaction"]' "$MP_DIR/udisks.jsonl" | tail -n 1) $(mp_log_count udisks Unmount) $(mp_log_count systemd StartUnit) $(mp_log_count systemd StartTransientUnit)"
  t_eq "the accepted move starts the new unit in fail mode" \
    "1 mnt-Example\\x20Disk.mount fail" \
    "$(mp_log_count systemd StartUnit) $(jq -r 'select(.method == "StartUnit") | .name' "$MP_DIR/systemd.jsonl" | tail -n 1) $(jq -r 'select(.method == "StartUnit") | .mode' "$MP_DIR/systemd.jsonl" | tail -n 1)"
  t_eq "mountinfo now shows only the new target" \
    "0 1" \
    "$(grep -ac /run/media/user/Disk "$MP_DIR/mountinfo") $(grep -ac '/mnt/Example\\040Disk' "$MP_DIR/mountinfo")"
fi

MP_FSTAB_INIT='{"entries":[]}'
MP_MOUNTINFO_INIT="$MP_OLD_MOUNT"
MP_SEED_INIT=''
if mount_world move_restore ext4; then
  mp_systemd '{"startMode":"failed"}'
  mp_probe '
    [{"do":"waitBackend"},{"do":"open","path":"@DOCS@"},
     {"do":"wait","ms":2600},
     {"do":"mountPointOpen","device":"/dev/fake0","fstype":"ext4","path":"/run/media/user/Disk","mounted":true},
     {"do":"wait","ms":1400},
     {"do":"mountPointFill","targetPath":"/mnt/Example Disk"},
     {"do":"mountPointSave"},
     {"do":"wait","ms":1900},
     {"do":"mountPointState","tag":"prompt"},
     {"do":"mountPointPromptAccept"},
     {"do":"wait","ms":2000},
     {"do":"mountPointState","tag":"restored"},
     {"do":"quit"}]
  '
  t_eq "the restore attempt opens the prompt and then reports a saved mount error" \
    "true true false false true" \
    "$(mp_jq prompt '"\(.promptOpen) \(.notice == "")"') $(mp_jq restored '"\(.promptOpen) \(.opened) \(.noticeError)"')"
  t_eq "a failed move restores the old mount over D-Bus and reports the saved configuration" \
    "true true true true true" \
    "$(mp_jq restored '"\(.notice | startswith("Mount point saved. ")) \(.notice | contains("The mount unit failed.")) \(.notice | contains("previous mount at /run/media/user/Disk was restored")) \(.notice | contains("saved configuration remains")) \(.opened == false and .promptOpen == false)"')"
  t_eq "restore starts a transient unit at the old path with the stable UUID" \
    "1 run-media-user-Disk.mount /run/media/user/Disk UUID=uuid-backup ext4" \
    "$(mp_log_count systemd StartTransientUnit) $(jq -r 'select(.method == "StartTransientUnit") | .name' "$MP_DIR/systemd.jsonl" | tail -n 1) $(jq -r 'select(.method == "StartTransientUnit") | .properties.Where' "$MP_DIR/systemd.jsonl" | tail -n 1) $(jq -r 'select(.method == "StartTransientUnit") | .properties.What' "$MP_DIR/systemd.jsonl" | tail -n 1) $(jq -r 'select(.method == "StartTransientUnit") | .properties.Type' "$MP_DIR/systemd.jsonl" | tail -n 1)"
  t_eq "the saved config stays at the new target while the old mount is restored" \
    "1 /mnt/Example Disk 1 0" \
    "$(mp_fstab_jq '.entries | length') $(mp_fstab_jq '.entries[0].dir') $(grep -ac /run/media/user/Disk "$MP_DIR/mountinfo") $(grep -ac '/mnt/Example\\040Disk' "$MP_DIR/mountinfo")"
fi

MP_FSTAB_INIT='{"entries":[]}'
MP_MOUNTINFO_INIT=''
MP_SEED_INIT=''
if mount_world denied_ui ext4; then
  mp_udisks '{"configMode":"denied"}'
  mp_probe '
    [{"do":"waitBackend"},{"do":"open","path":"@DOCS@"},
     {"do":"wait","ms":2600},
     {"do":"mountPointOpen","device":"/dev/fake0","fstype":"ext4","path":"","mounted":false},
     {"do":"wait","ms":1400},
     {"do":"mountPointFill","targetPath":"/mnt/Example Disk"},
     {"do":"mountPointSave"},
     {"do":"wait","ms":1600},
     {"do":"mountPointState","tag":"denied"},
     {"do":"quit"}]
  '
  t_eq "a denied configuration stays in the dialog with the denial message and usable controls" \
    "true true false Authorization was denied. Authorization was denied. false true true false" \
    "$(mp_jq denied '"\(.opened) \(.errorVisible) \(.busy) \(.error) \(.errorText) \(.promptOpen) \(.saveEnabled) \(.pathEnabled) \(.cancelling)"')"
  t_eq "a denied configuration writes nothing and does not reload systemd" \
    "0 1 0 0" \
    "$(mp_fstab_jq '.entries | length') $(mp_log_count udisks AddConfigurationItem) $(mp_log_count systemd Reload) $(mp_log_count systemd StartUnit)"
fi

MP_FSTAB_INIT='{"entries":[]}'
MP_MOUNTINFO_INIT=''
MP_SEED_INIT=''
if mount_world partial_ui ext4; then
  mp_systemd '{"startMode":"failed"}'
  mp_probe '
    [{"do":"waitBackend"},{"do":"open","path":"@DOCS@"},
     {"do":"wait","ms":2600},
     {"do":"mountPointOpen","device":"/dev/fake0","fstype":"ext4","path":"","mounted":false},
     {"do":"wait","ms":1400},
     {"do":"mountPointFill","targetPath":"/mnt/Example Disk"},
     {"do":"mountPointSave"},
     {"do":"wait","ms":1900},
     {"do":"mountPointState","tag":"partial"},
     {"do":"quit"}]
  '
  t_eq "a saved configuration with a failed mount stays in the dialog as a partial-success error" \
    "true true false true true true" \
    "$(mp_jq partial '"\(.opened) \(.busy == false) \(.promptOpen) \(.errorVisible) \(.error | startswith("Mount point saved. The mount unit failed.")) \(.error | contains("No previous mount was restored. The saved configuration remains for /mnt/Example Disk."))"')"
  t_eq "the partial-success dialog equals its visible error text and re-enables Save" \
    "true true true true" \
    "$(mp_jq partial '"\(.error == .errorText) \(.saveEnabled) \(.pathEnabled) \(.notice == "")"')"
  t_eq "the partial success keeps the fstab entry and leaves nothing mounted" \
    "1 /mnt/Example Disk 1 1 0 0" \
    "$(mp_fstab_jq '.entries | length') $(mp_fstab_jq '.entries[0].dir') $(mp_log_count udisks AddConfigurationItem) $(mp_log_count systemd StartUnit) $(mp_log_count systemd StartTransientUnit) $(grep -ac /dev/fake0 "$MP_DIR/mountinfo")"
fi

MP_FSTAB_INIT='{"entries":[]}'
MP_MOUNTINFO_INIT=''
MP_SEED_INIT=''
if mount_world cancel_ui ext4; then
  mp_udisks '{"configDelayMs":600}'
  mp_probe '
    [{"do":"waitBackend"},{"do":"open","path":"@DOCS@"},
     {"do":"wait","ms":2600},
     {"do":"mountPointOpen","device":"/dev/fake0","fstype":"ext4","path":"","mounted":false},
     {"do":"wait","ms":1400},
     {"do":"mountPointState","tag":"open"},
     {"do":"mountPointFill","targetPath":"/mnt/Example Disk"},
     {"do":"mountPointState","tag":"filled"},
     {"do":"mountPointSave"},
     {"do":"mountPointCancel"},
     {"do":"wait","ms":1600},
     {"do":"mountPointState","tag":"cancelled"},
     {"do":"quit"}]
  '
  t_eq "cancelling while the configuration request is pending closes the dialog" \
    "true" \
    "$(grep -aq '_mount_cancel=true' "$MP_DIR/app.log" && echo true || echo false)"
  t_eq "cancelling after the fstab write reports the saved configuration as an error notice" \
    "false false true" \
    "$(mp_jq cancelled '"\(.opened) \(.promptOpen) \(.noticeError)"')"
  t_eq "the cancel notice says the configuration was saved before cancellation and still remains" \
    "true true true true" \
    "$(mp_jq cancelled '"\(.notice | startswith("Mount point saved. ")) \(.notice | contains("cancelled")) \(.notice | contains("saved configuration remains for /mnt/Example Disk")) \(.opened == false)"')"
  t_eq "cancellation stops the workflow after saving fstab and before reload or start" \
    "1 /mnt/Example Disk 1 0 0 0" \
    "$(mp_fstab_jq '.entries | length') $(mp_fstab_jq '.entries[0].dir') $(mp_log_count udisks AddConfigurationItem) $(mp_log_count systemd Reload) $(mp_log_count systemd StartUnit) $(grep -ac /dev/fake0 "$MP_DIR/mountinfo")"
fi

t_summary
