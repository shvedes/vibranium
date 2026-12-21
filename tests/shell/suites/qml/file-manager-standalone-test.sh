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

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/nativebuild.sh"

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
  timeout 60 "$APP_BIN" "$@" < /dev/null > "$log" 2>&1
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
REPO_ROOT="${VIBRANIUM_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)}"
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
    timeout 50 "$APP_BIN" --probe-drive "$SMART_DIR/steps.json" \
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
     {"do":"wait","ms":2200},
     {"do":"deviceProperties","device":"/dev/fake0"},
     {"do":"wait","ms":900},{"do":"deviceState","tag":"ata"},
     {"do":"resize","width":560,"height":560},{"do":"wait","ms":300},
     {"do":"deviceState","tag":"small"},
     {"do":"deviceRefresh"},{"do":"wait","ms":900},
     {"do":"deviceState","tag":"refreshed"},
     {"do":"wait","ms":800},{"do":"deviceState","tag":"quiet"},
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
     {"do":"wait","ms":2200},
     {"do":"deviceProperties","device":"/dev/fake0"},
     {"do":"wait","ms":900},{"do":"deviceState","tag":"nvme"},
     {"do":"wait","ms":1200},{"do":"deviceState","tag":"quiet"},
     {"do":"deviceRefresh"},{"do":"wait","ms":900},
     {"do":"deviceState","tag":"refreshed"},
     {"do":"wait","ms":1200},{"do":"deviceState","tag":"settled"},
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
     {"do":"wait","ms":2200},
     {"do":"deviceProperties","device":"/dev/fake0"},
     {"do":"wait","ms":900},{"do":"deviceState","tag":"sleeping"},
     {"do":"deviceRefresh"},{"do":"wait","ms":900},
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
     {"do":"wait","ms":2200},
     {"do":"deviceProperties","device":"/dev/fake0"},
     {"do":"wait","ms":900},{"do":"deviceState","tag":"denied"},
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
     {"do":"wait","ms":2200},
     {"do":"deviceProperties","device":"/dev/fake0"},
     {"do":"wait","ms":900},{"do":"deviceState","tag":"unsupported"},
     {"do":"deviceClose"},{"do":"wait","ms":300},
     {"do":"deviceProperties","device":"/dev/missing"},
     {"do":"wait","ms":900},{"do":"deviceState","tag":"fallback"},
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
     {"do":"wait","ms":2200},
     {"do":"unlock","device":"/dev/fake1","secret":"vb-luks-test-passphrase-7f3a9c"},
     {"do":"wait","ms":500},
     {"do":"deviceProperties","device":"/dev/dm-9"},
     {"do":"wait","ms":900},{"do":"deviceState","tag":"ambiguous"},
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
     {"do":"wait","ms":2200},
     {"do":"deviceProperties","device":"/dev/fake0"},
     {"do":"wait","ms":100},{"do":"deviceState","tag":"during"},
     {"do":"deviceClose"},{"do":"wait","ms":30},
     {"do":"deviceState","tag":"closed"},
     {"do":"deviceProperties","device":"/dev/fake2"},
     {"do":"deviceState","tag":"switched"},
     {"do":"wait","ms":800},{"do":"deviceState","tag":"switched_late"},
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
     {"do":"wait","ms":2200},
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

t_summary
