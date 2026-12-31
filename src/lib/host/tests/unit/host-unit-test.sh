#!/bin/bash
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../../.. && pwd)"
  export VB_REPO_ROOT
fi
# Suite: native/host-unit - Vibranium.Host types (VbProcess/VbSocket/
# VbFileView, the jsonadapter-var-object twin against real QS), the
# session single-instance hel, the portalclient against a fake
# portal test double, and the daemonclient against a real vibranium.
# Scenarios live in src/lib/host/tests/scenarios/ and run through the
# host-driver test binary (src/lib/host/tests).

source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"
source "$VB_REPO_ROOT/tests/shell/lib/nativebuild.sh"
source "$VB_REPO_ROOT/tests/shell/lib/qmlprobe.sh"

t_init "host-unit" "Vibranium.Host types, session, portalclient, daemonclient"

require_tools base64 bash clang++ dbus-daemon grep make python3 sed timeout

TMP="$(mktemp -d "${TMPDIR:-/tmp}/vb-host-unit.XXXXXX")"
SCEN="$VIBRANIUM_DIR/src/lib/host/tests/scenarios"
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
trap_add 'cleanup_pids; rm -rf "$TMP"'

export QT_QPA_PLATFORM=offscreen
export QT_FORCE_STDERR_LOGGING=1

# kv <file> <key> - last "KV <key>=<value>" value, or "" when absent.
kv() {
  local file="$1" key="$2" line
  line="$(grep -a "KV ${key}=" "$file" 2>/dev/null | tail -n 1)"
  printf '%s' "${line##*KV ${key}=}"
}

# kv_all <file> <key> - every value for key, one per line.
kv_all() {
  grep -a "KV $2=" "$1" 2>/dev/null | sed "s/.*KV $2=//"
}

t_section "the host driver artifact"
if [[ -n ${VB_TEST_RUN_ID:-} ]]; then
  DRIVER="${VB_HOST_DRIVER_BIN:-}"
  PLUGIN_DIR=""
  [[ -n ${VB_HOST_PLUGIN_FILE:-} ]] && PLUGIN_DIR="$(dirname "$VB_HOST_PLUGIN_FILE")"
  DAEMON_ROOT="${VB_TEST_ARTIFACT_VIBRANIUM:-}"
  DAEMON_BIN=""
  [[ -n "$DAEMON_ROOT" && -x "$DAEMON_ROOT/bin/vibranium" ]] && DAEMON_BIN="$DAEMON_ROOT/bin/vibranium"
  [[ -z "$DAEMON_BIN" && -n ${VIBRANIUM_DAEMON_BACKEND:-} && -x ${VIBRANIUM_DAEMON_BACKEND:-} ]] && DAEMON_BIN="$VIBRANIUM_DAEMON_BACKEND"
  if [[ -z "$DRIVER" || ! -x "$DRIVER" || -z "$PLUGIN_DIR" || ! -f "$PLUGIN_DIR/qmldir" ]]; then
    t_block "host driver artifact unset under runner (VB_HOST_DRIVER_BIN=$DRIVER)"
  fi
  t_ok "the host driver artifact is prepared" "$DRIVER"
else
  BUILD_DEST="$TMP/hostbuild"
  if native_build "$VIBRANIUM_DIR/src/lib/host/tests" "$BUILD_DEST" >/dev/null 2>&1 &&
    [[ -x "$BUILD_DEST/bin/host-driver" ]]; then
    DRIVER="$BUILD_DEST/bin/host-driver"
    PLUGIN_DIR="$BUILD_DEST/obj/Vibranium/Host"
    t_ok "the host driver artifact is prepared" "native_build"
  else
    t_no "the host driver artifact is prepared" "native_build failed"
    t_summary
    exit 1
  fi
  DAEMON_BIN="$VIBRANIUM_DIR/src/services/vibranium/build/bin/vibranium"
  if [[ ! -x "$DAEMON_BIN" ]]; then
    if native_build "$VIBRANIUM_DIR/src/services/vibranium" "$TMP/vdbuild" >/dev/null 2>&1 &&
      [[ -x "$TMP/vdbuild/bin/vibranium" ]]; then
      DAEMON_BIN="$TMP/vdbuild/bin/vibranium"
    else
      DAEMON_BIN=""
    fi
  fi
fi
PLUGIN_IMPORT_PATH="${PLUGIN_DIR%/Vibranium/Host}"

run_driver() {
  # run_driver <out-file> <timeout-s> -- <driver args...>
  # QML modes load Vibranium.Host from the artifact plugin (pinned
  # import path, no static registration) so the plugin path is what
  # every scenario exercises and registration happens exactly once.
  local out="$1" limit="$2"
  shift 2
  [[ "$1" == "--" ]] && shift
  QML_IMPORT_PATH="$PLUGIN_IMPORT_PATH" HOST_DRIVER_NO_STATIC_REGISTER=1 \
    timeout "$limit" "$DRIVER" "$@" >"$out" 2>&1
}

run_driver_chooser() {
  # run_driver_chooser <out-file> <timeout-s> -- <driver args...>
  # Generic-Chooser scenarios (Vibranium.Common.Io Chooser, the
  # fallback wrapper over VbChooser) additionally import the repo
  # qml/ tree after the plugin path, so Vibranium.Host still
  # resolves to the artifact plugin. QT_QPA_PLATFORMTHEME is
  # emptied: an ambient portal-aware theme (qt6ct/xdgdesktopportal)
  # makes synchronous Settings/FileChooser-version reads at
  # startup, which on a bus with no portal owner stall ~25 s per
  # call trying to auto-activate the system portal service.
  local out="$1" limit="$2"
  shift 2
  [[ "$1" == "--" ]] && shift
  QT_QPA_PLATFORMTHEME= \
    QML_IMPORT_PATH="$PLUGIN_IMPORT_PATH:$VIBRANIUM_DIR/src/ui-kit" \
    HOST_DRIVER_NO_STATIC_REGISTER=1 \
    timeout "$limit" "$DRIVER" "$@" >"$out" 2>&1
}

# assert_chooser_fallback <prefix> <log> <rc> <available-at-open>
# Shared chooser-fallback assertions for chooser-fallback.qml, run in
# both flavours: no portal owner on the bus at all, and a fake portal
# present whose mid-open ServiceUnknown is mapped to
# portal-unavailable by portalclient). Both must engage the
# Chooser fallback, present its FileDialog (visible at the poll,
# with the scenario's title and SaveFile fileMode for mode
# "save" - FileMode enum 2), and withhold finished until
# cancel, which yields exactly one finished with response 1 -
# the _finishFallback double-finish guard: fallback.close
# inside cancel must not produce a second finished (id 0)
# alongside cancel's own. The driver log is the suite-written
# combined output file, so the absence of any "Cannot assign to
# non-existent property" QML warning (the pre-fix fallback abort)
# is asserted by grep count on it. The dialog accepted path
# (response 0 via dialog accept) remains unverified offscreen:
# the scenario only ever cancels. Result shape is the backend
# map's seven keys.
assert_chooser_fallback() {
  local prefix="$1" log="$2" rc="$3" avail="$4"
  t_eq "$prefix scenario exits clean" "0" "$rc"
  t_eq "$prefix scenario done" "chooser-fallback" "$(kv "$log" DONE)"
  t_eq "$prefix available at open" "$avail" "$(kv "$log" available_at_open)"
  t_eq "$prefix request id nonzero" "true" "$(kv "$log" rid_nonzero)"
  t_eq "$prefix fallback engaged" "true" "$(kv "$log" fallback_engaged)"
  t_eq "$prefix no finished before cancel" "0" "$(kv "$log" finished_before_cancel)"
  t_eq "$prefix busy while fallback live" "true" "$(kv "$log" busy_while_fallback)"
  t_eq "$prefix fallback dialog seen presenting" "true" "$(kv "$log" fallback_seen_visible)"
  t_eq "$prefix fallback dialog presented at poll" "true" "$(kv "$log" fallback_visible)"
  t_eq "$prefix fallback title is scenario title" "vanishme" "$(kv "$log" fallback_title)"
  t_eq "$prefix fallback fileMode is SaveFile" "2" "$(kv "$log" fallback_fileMode)"
  t_eq "$prefix no Cannot-assign QML warning" "0" \
    "$(grep -ac 'Cannot assign to non-existent property' "$log" || true)"
  t_eq "$prefix cancel response is 1" "1" "$(kv_all "$log" finished_response | head -n 1)"
  t_eq "$prefix cancel finished id is the request" "1" "$(kv_all "$log" finished_id | head -n 1)"
  t_eq "$prefix cancel error empty" "" "$(kv_all "$log" finished_error | head -n 1)"
  t_eq "$prefix result keys shape" "choices,error,filter,paths,response,uris,writable" \
    "$(kv "$log" finished_keys)"
  t_eq "$prefix result uris empty" "[]" "$(kv "$log" finished_uris)"
  t_eq "$prefix result paths empty" "[]" "$(kv "$log" finished_paths)"
  t_eq "$prefix result writable false" "false" "$(kv "$log" finished_writable)"
  t_eq "$prefix result filter empty object" "{}" "$(kv "$log" finished_filter)"
  t_eq "$prefix result choices empty object" "{}" "$(kv "$log" finished_choices)"
  t_eq "$prefix exactly one finished at cancel" "1" "$(kv "$log" count_after_cancel_call)"
  t_eq "$prefix exactly one finished total" "1" "$(kv "$log" finished_total)"
  t_eq "$prefix not busy after cancel" "false" "$(kv "$log" busy_after_cancel)"
  t_eq "$prefix fallback cleared after cancel" "false" "$(kv "$log" fallbackLive_after_cancel)"
}

t_section "the plugin module loads through qml6"
mkdir -p "$TMP/probe"
if command -v qml6 >/dev/null 2>&1; then
  QML_RC=0
  QML_IMPORT_PATH="$PLUGIN_IMPORT_PATH" XDG_RUNTIME_DIR= HOST_TEST_DIR="$TMP/probe" \
    timeout 20 qml6 "$SCEN/misc.qml" >"$TMP/plugin.log" 2>&1 || QML_RC=$?
  if [[ "$QML_RC" == "0" ]]; then
    t_ok "qml6 loads Vibranium.Host from the plugin .so" ""
  else
    t_no "qml6 loads Vibranium.Host from the plugin .so" \
      "rc=$QML_RC import=$PLUGIN_IMPORT_PATH: $(tail -n 5 "$TMP/plugin.log" 2>/dev/null)"
  fi
  t_eq "plugin VbHost.env missing is undefined" "true" "$(kv "$TMP/plugin.log" host_env_missing)"
  for _ in $(seq 1 50); do
    [[ -f "$TMP/probe/detached.txt" ]] && break
    sleep 0.1
  done
  t_eq "plugin execDetached wrote its marker" "detached-ok" "$(cat "$TMP/probe/detached.txt" 2>/dev/null)"
else
  t_skip "qml6 plugin load" "qml6 unavailable"
fi

t_section "VbHost, VbElapsedTimer and execDetached (static registration)"
rm -f "$TMP/probe/detached.txt"
MISC_RC=0
XDG_RUNTIME_DIR= HOST_TEST_DIR="$TMP/probe" \
  run_driver "$TMP/misc.log" 20 -- qml "$SCEN/misc.qml" || MISC_RC=$?
if [[ "$MISC_RC" == "0" ]]; then
  t_ok "misc scenario exits clean" ""
else
  t_no "misc scenario exits clean" "rc=$MISC_RC: $(tail -n 8 "$TMP/misc.log" 2>/dev/null)"
fi
t_eq "host_pid is the driver pid shape" "true" \
  "$([[ $(kv "$TMP/misc.log" host_pid) =~ ^[0-9]+$ ]] && echo true || echo false)"
t_eq "env present reads true" "true" "$(kv "$TMP/misc.log" host_env_present)"
t_eq "env missing is undefined" "true" "$(kv "$TMP/misc.log" host_env_missing)"
t_eq "offscreen screens tracked" "1" "$(kv "$TMP/misc.log" host_screens_count)"
t_eq "system font family resolved" "true" "$(kv "$TMP/misc.log" host_font_family_nonempty)"
t_eq "platform icon found" "true" "$(kv "$TMP/misc.log" host_icon_found)"
t_eq "missing platform icon is empty" "true" "$(kv "$TMP/misc.log" host_icon_miss_empty)"
t_eq "timer elapsed after wait" "true" "$(kv "$TMP/misc.log" timer_elapsed_ge_250)"
t_eq "timer after restart is small" "true" "$(kv "$TMP/misc.log" timer_after_restart_small)"
for _ in $(seq 1 50); do
  [[ -f "$TMP/probe/detached.txt" ]] && break
  sleep 0.1
done
t_eq "execDetached marker written" "detached-ok" "$(cat "$TMP/probe/detached.txt" 2>/dev/null)"

t_section "session scope pure helpers"
PP_RC=0
run_driver "$TMP/paths-parity.log" 15 -- paths-parity || PP_RC=$?
t_eq "vb::paths and VbPaths agree for the environment table" "0" "$PP_RC"
t_contains "paths parity covered the row table" "PATHS_PARITY rows=5 failures=0" "$(cat "$TMP/paths-parity.log")"

run_driver "$TMP/scope.log" 10 -- scope-print
t_eq "cgroup service unit" "vibranium-shell.service" "$(kv "$TMP/scope.log" unit_cgroup_v2)"
t_eq "cgroup scope unit" "vibranium-yt-music-123.scope" "$(kv "$TMP/scope.log" unit_cgroup_scope)"
t_eq "scope name for pid" "vibranium-4242.scope" "$(kv "$TMP/scope.log" scope_name)"
t_eq "isOwnScope" "yes" "$(kv "$TMP/scope.log" own_scope)"
t_eq "isOwnUnit match" "yes" "$(kv "$TMP/scope.log" own_unit_match)"
t_eq "isOwnUnit miss" "no" "$(kv "$TMP/scope.log" own_unit_miss)"
t_contains "current unit resolves" "KV current_unit=" "$(grep -a 'KV current_unit=' "$TMP/scope.log" || true)"

t_section "VbProcess collectors, split parser, stdin, crash"
PROC_RC=0
run_driver "$TMP/process.log" 25 -- qml "$SCEN/process.qml" || PROC_RC=$?
t_eq "process scenario exits clean" "0" "$PROC_RC"
t_eq "exited code/status" "0/0" "$(kv "$TMP/process.log" p1_exited)"
t_eq "waitForEnd collector text" '"e1\no1\no2"' "$(kv "$TMP/process.log" p1_wait_text)"
t_eq "waitForEnd publishes once" "1" "$(kv "$TMP/process.log" p1_wait_changes)"
t_eq "fast collector text" '"e2e3\n"' "$(kv "$TMP/process.log" p1_fast_text)"
FAST_CHANGES="$(kv "$TMP/process.log" p1_fast_changes)"
t_eq "fast collector changed at least once" "true" \
  "$([[ $FAST_CHANGES =~ ^[0-9]+$ && $FAST_CHANGES -ge 1 ]] && echo true || echo false)"
t_eq "split parser lines incl trailing partial" '["a","b","partialc","tail-no-newline"]' \
  "$(kv "$TMP/process.log" p2_lines)"
t_eq "stdin write echoes through cat" '"hello-stdin\n"' "$(kv "$TMP/process.log" p3_cat_text)"
t_eq "crash signal code" "11" "$(kv "$TMP/process.log" p4_crashed)"
t_eq "crash exited status" "11/1" "$(kv "$TMP/process.log" p4_exited)"
t_eq "process scenario done" "process" "$(kv "$TMP/process.log" DONE)"

t_section "VbSocket line-split"
SOCK_PATH="$TMP/probe/test.sock"
SOCK_RC=0
HOST_TEST_SOCKET="$SOCK_PATH" \
  run_driver "$TMP/socket.log" 20 -- qml-socket "$SCEN/socket.qml" "$SOCK_PATH" || SOCK_RC=$?
t_eq "socket scenario exits clean" "0" "$SOCK_RC"
t_eq "socket lines split across chunks" '["hello","world","pong"]' "$(kv "$TMP/socket.log" socket_lines)"
t_eq "socket connected state" "true" "$(kv "$TMP/socket.log" socket_connected)"

t_section "VbFileView behaviour"
FV_DIR="$TMP/probe/fv"
mkdir -p "$FV_DIR"
printf '{"data":{"a":1},"extra":42,"title":"hello","nested":{"inner":"orig","keep":7}}\n' \
  > "$FV_DIR/watch.json"
rm -f "$FV_DIR/bw.json"
FV_RC=0
HOST_TEST_DIR="$FV_DIR" \
  run_driver "$TMP/fileview.log" 25 -- qml "$SCEN/fileview.qml" || FV_RC=$?
t_eq "fileview scenario exits clean" "0" "$FV_RC"
t_eq "missing file loadFailed code 2" "2" "$(kv "$TMP/fileview.log" missing_code)"
t_eq "directory loadFailed code 4" "4" "$(kv "$TMP/fileview.log" dir_code)"
t_eq "own write echo suppressed" "0" "$(kv "$TMP/fileview.log" watch_fileChanged_after_own)"
t_eq "adapterUpdated on local write" "1" "$(kv "$TMP/fileview.log" watch_adapterUpdated_count)"
t_eq "external atomic rewrite seen once" "1" "$(kv "$TMP/fileview.log" watch_fileChanged_after_external)"
t_eq "reloaded data after external" '{"a":9}' "$(kv "$TMP/fileview.log" watch_reloaded_data)"
t_eq "blockWrites defers then saves" "1" "$(kv "$TMP/fileview.log" bw_saved_after_unblock)"
t_eq "deferred body on disk" "deferred-body" "$(cat "$FV_DIR/bw.json" 2>/dev/null)"
t_contains "external watch file has new data" '"a":9' "$(cat "$FV_DIR/watch.json")"

printf '{"data":{"a":1},"extra":42,"title":"hello"}\n' > "$FV_DIR/min.json"
UNK_RC=0
HOST_TEST_DIR="$FV_DIR" \
  run_driver "$TMP/unknown.log" 15 -- qml "$SCEN/fileview-unknown.qml" || UNK_RC=$?
t_eq "unknown-key scenario exits clean" "0" "$UNK_RC"
t_contains "unknown key preserved on write" '"extra": 42' "$(cat "$FV_DIR/min.json")"
t_contains "declared key carries local value" '"title": "local"' "$(cat "$FV_DIR/min.json")"

t_section "jsonadapter-var-object twin (plain host vs real QS)"
mkdir -p "$TMP/twin"
printf '{"data":{"a":1},"title":"hello","nested":{"inner":"orig"}}\n' > "$TMP/twin/plain.json"
TWIN_RC=0
HOST_TEST_FILE="$TMP/twin/plain.json" \
  run_driver "$TMP/twin-plain.log" 15 -- qml "$SCEN/twin-plain.qml" || TWIN_RC=$?
t_eq "plain twin exits clean" "0" "$TWIN_RC"
t_eq "plain twin loaded data" '{"a":1}' "$(kv "$TMP/twin-plain.log" loaded_data)"
t_contains "plain twin var object not null" '"a": 2' "$(cat "$TMP/twin/plain.json")"
if command -v qs >/dev/null 2>&1; then
  printf '{"data":{"a":1},"title":"hello","nested":{"inner":"orig"}}\n' > "$TMP/twin/qs.json"
  export HOST_TEST_FILE="$TMP/twin/qs.json"
  QP_RC=0
  qp_run "$SCEN/twin-qs.qml" 20 || QP_RC=$?
  t_eq "QS twin probe reaches DONE" "0" "$QP_RC"
  t_eq "QS twin loaded data" '{"a":1}' "$(qp_get loaded_data)"
  t_eq "QS twin loaded nested" "orig" "$(qp_get loaded_nested)"
  unset HOST_TEST_FILE
  if cmp -s "$TMP/twin/plain.json" "$TMP/twin/qs.json"; then
    t_ok "twin outputs are byte-identical" "$(sha256sum "$TMP/twin/plain.json" | cut -d' ' -f1)"
  else
    t_no "twin outputs are byte-identical" "$(diff "$TMP/twin/plain.json" "$TMP/twin/qs.json" 2>&1 | head -20)"
  fi
else
  t_skip "QS twin case" "qs unavailable; plain side recorded byte shape in plain.json"
fi

t_section "VbAppWindow close routing and geometry"
AW_HOME="$TMP/awhome"
mkdir -p "$AW_HOME/.config"
AW_RC=0
HOME="$AW_HOME" XDG_CONFIG_HOME="$AW_HOME/.config" \
  run_driver "$TMP/appwindow.log" 15 -- qml "$SCEN/appwindow.qml" || AW_RC=$?
t_eq "appwindow scenario exits clean" "0" "$AW_RC"
t_eq "first close requests veto" "veto" "$(kv_all "$TMP/appwindow.log" closeRequested | head -n 1)"
t_eq "second close allowed" "allow" "$(kv_all "$TMP/appwindow.log" closeRequested | tail -n 1)"
t_eq "window survives veto" "true" "$(kv "$TMP/appwindow.log" after_veto_visible)"
t_eq "window title" "HostTestWindow" "$(kv "$TMP/appwindow.log" window_title)"
t_file "geometry persisted under app id" "$AW_HOME/.config/vibranium/org.vibranium.HostTestApp.conf"
t_contains "persisted geometry width" "geometry_width=320" \
  "$(cat "$AW_HOME/.config/vibranium/org.vibranium.HostTestApp.conf" 2>/dev/null)"

# A private session bus for the D-Bus phases. Each phase starts its
# own bus and kills only the pids it started.
start_bus() {
  unset DBUS_SESSION_BUS_ADDRESS
  cat > "$TMP/session.conf" <<'EOF'
<busconfig>
  <type>session</type>
  <listen>unix:tmpdir=/tmp</listen>
  <policy context="default">
    <allow send_destination="*" eavesdrop="true"/>
    <allow eavesdrop="true"/>
    <allow own="*"/>
  </policy>
</busconfig>
EOF
  BUS_OUT="$(dbus-daemon --config-file="$TMP/session.conf" --fork --print-address=1 --print-pid=1 2>/dev/null)"
  export DBUS_SESSION_BUS_ADDRESS="$(printf '%s\n' "$BUS_OUT" | head -n 1)"
  BUS_PID="$(printf '%s\n' "$BUS_OUT" | tail -n 1)"
  OWN_PIDS+=("$BUS_PID")
  [[ -n "$DBUS_SESSION_BUS_ADDRESS" && -n "$BUS_PID" ]]
}

t_section "session single-instance forwarding"
if start_bus; then
  t_ok "private bus started" "pid $BUS_PID"
  timeout 25 "$DRIVER" session-server org.vibranium.TestApp >"$TMP/session-server.log" 2>&1 &
  SRV_PID=$!
  OWN_PIDS+=("$SRV_PID")
  SRV_READY=0
  for _ in $(seq 1 50); do
    grep -aq "SESSIONSERVER ready" "$TMP/session-server.log" 2>/dev/null && { SRV_READY=1; break; }
    sleep 0.1
  done
  t_eq "session server acquired the name" "1" "$SRV_READY"

  CLIENT_RC=0
  timeout 10 "$DRIVER" session-client org.vibranium.TestApp "$TMP/abs file.txt" >"$TMP/session-client.log" 2>&1 || CLIENT_RC=$?
  t_eq "loser forwards and exits 0" "0" "$CLIENT_RC"
  t_contains "client reports forwarded" "SESSIONCLIENT forwarded" "$(cat "$TMP/session-client.log")"

  CLIENT2_RC=0
  timeout 10 "$DRIVER" session-client org.vibranium.TestApp >"$TMP/session-client2.log" 2>&1 || CLIENT2_RC=$?
  t_eq "bare loser forwards and exits 0" "0" "$CLIENT2_RC"
  sleep 0.5
  t_contains "owner got Open with uri and token" \
    "SESSION open uris=file://$TMP/abs%20file.txt token=test-token-1" \
    "$(cat "$TMP/session-server.log")"
  t_contains "owner got bare Activate with token" \
    "SESSION activate token=test-token-1" "$(cat "$TMP/session-server.log")"

  ACTION_RC=0
  timeout 10 "$DRIVER" session-action org.vibranium.TestApp new alpha beta >"$TMP/session-action.log" 2>&1 || ACTION_RC=$?
  t_eq "ActivateAction client delivered and exited 0" "0" "$ACTION_RC"
  t_contains "client reports ActivateAction delivered" "SESSIONACTION delivered" "$(cat "$TMP/session-action.log")"
  sleep 0.5
  t_contains "owner got one ActivateAction with name, params and token" \
    "SESSION action action=new params=alpha,beta token=test-token-1" \
    "$(cat "$TMP/session-server.log")"

  MISSING_RC=0
  timeout 10 "$DRIVER" session-action org.vibranium.NoSuchApp new >"$TMP/session-action-missing.log" 2>&1 || MISSING_RC=$?
  t_eq "ActivateAction without an owner exits 3 (no-owner)" "3" "$MISSING_RC"
  t_contains "ActivateAction client reports no-owner" "SESSIONACTION no-owner" \
    "$(cat "$TMP/session-action-missing.log")"

  # AppControl1 export regression: the session-server fixture above is
  # a bare SessionService (no identity/handlers). ExportAdaptors only
  # reaches direct children of the registered object, and the
  # AppControlAdaptor is constructed as a direct child of the service,
  # so this fails if adaptor ownership regresses.
  if command -v busctl >/dev/null 2>&1; then
    OBJ_PATH="/org/vibranium/TestApp"
    INTRO_OUT="$(busctl --user introspect org.vibranium.TestApp "$OBJ_PATH" 2>/dev/null || true)"
    t_contains "AppControl1 appears in bus introspection" \
      "org.vibranium.AppControl1" "$INTRO_OUT"
    STATUS_OUT="$(busctl --user call org.vibranium.TestApp "$OBJ_PATH" \
      org.vibranium.AppControl1 Status 2>/dev/null || true)"
    t_contains "AppControl1 Status callable on bare SessionService" \
      "windows" "$STATUS_OUT"
    TOGGLE_OUT="$(busctl --user call org.vibranium.TestApp "$OBJ_PATH" \
      org.vibranium.AppControl1 Toggle 2>/dev/null || true)"
    t_contains "AppControl1 Toggle answers default hidden" "hidden" "$TOGGLE_OUT"
    GC_OUT="$(busctl --user call org.vibranium.TestApp "$OBJ_PATH" \
      org.vibranium.AppControl1 GracefulClose 2>/dev/null || true)"
    t_contains "AppControl1 GracefulClose answers default refused-busy" \
      "refused-busy" "$GC_OUT"
  else
    t_skip "AppControl1 export assertions" "busctl unavailable"
  fi

  kill "$SRV_PID" 2>/dev/null || true
  wait "$SRV_PID" 2>/dev/null || true
  kill "$BUS_PID" 2>/dev/null || true
  wait "$BUS_PID" 2>/dev/null || true
else
  t_no "private bus started" "dbus-daemon failed"
fi

t_section "portalclient against the fake portal"
if python3 -c 'import dbus, gi' 2>/dev/null; then
  if start_bus; then
    python3 "$SCEN/fake-portal.py" >"$TMP/fakeportal.log" 2>&1 &
    FP_PID=$!
    OWN_PIDS+=("$FP_PID")
    FP_READY=0
    for _ in $(seq 1 50); do
      grep -aq "FAKEPORTAL ready" "$TMP/fakeportal.log" 2>/dev/null && { FP_READY=1; break; }
      sleep 0.1
    done
    t_eq "fake portal owns the frontend name" "1" "$FP_READY"

    CH_RC=0
    run_driver "$TMP/chooser.log" 25 -- qml "$SCEN/chooser.qml" || CH_RC=$?
    t_eq "chooser scenario exits clean" "0" "$CH_RC"
    t_eq "chooser available at open" "true" "$(kv "$TMP/chooser.log" available_at_open)"
    t_eq "save request id nonzero" "true" "$(kv "$TMP/chooser.log" save_rid_nonzero)"
    t_eq "busy after open" "true" "$(kv "$TMP/chooser.log" busy_after_open)"
    t_eq "second open while busy returns 0" "0" "$(kv "$TMP/chooser.log" second_open_rid)"
    t_eq "save response before the method reply is received" "0" "$(kv_all "$TMP/chooser.log" finished_response | head -n 1)"
    # Save-phase fields come from the first finished emission; the
    # cancel emission (last) carries empty results.
    t_eq "paths decoded from raw bytes" \
      '["/tmp/opencode hostlibs3/portal space/a b.png","/tmp/plain file.txt"]' \
      "$(kv_all "$TMP/chooser.log" finished_paths | head -n 1)"
    t_eq "filter name round-trips" "Images" "$(kv_all "$TMP/chooser.log" finished_filter_name | head -n 1)"
    t_eq "choice round-trips" "png" "$(kv_all "$TMP/chooser.log" finished_choices_fmt | head -n 1)"
    t_eq "writable round-trips" "true" "$(kv_all "$TMP/chooser.log" finished_writable | head -n 1)"
    t_eq "cancel response is 1" "1" "$(kv_all "$TMP/chooser.log" finished_response | tail -n 1)"
    t_eq "late response after cancel dropped" "2" "$(kv "$TMP/chooser.log" finished_total)"
    t_contains "fake saw SaveFile wire shape" \
      "method=SaveFile parent=wayland:fakeparent title=Save it" "$(cat "$TMP/fakeportal.log")"
    t_contains "fake saw filters" "filters=count=1 name=Images patterns=2" "$(cat "$TMP/fakeportal.log")"
    t_contains "fake received Request.Close" "FAKEPORTAL close=1" "$(cat "$TMP/fakeportal.log")"
    kill "$FP_PID" 2>/dev/null || true
    wait "$FP_PID" 2>/dev/null || true
    kill "$BUS_PID" 2>/dev/null || true
    wait "$BUS_PID" 2>/dev/null || true
  else
    t_no "private bus started for portal phase" "dbus-daemon failed"
  fi
else
  t_skip "portalclient fake-portal phase" "python dbus/gi modules unavailable"
fi

t_section "generic Chooser per-instance busy and no-portal fallback"
if python3 -c 'import dbus, gi' 2>/dev/null; then
  if start_bus; then
    python3 "$SCEN/fake-portal.py" >"$TMP/fakeportal-p18p19.log" 2>&1 &
    FP_PID=$!
    OWN_PIDS+=("$FP_PID")
    FP_READY=0
    for _ in $(seq 1 50); do
      grep -aq "FAKEPORTAL ready" "$TMP/fakeportal-p18p19.log" 2>/dev/null && { FP_READY=1; break; }
      sleep 0.1
    done
    t_eq "fake portal owns the frontend name " "1" "$FP_READY"

    # two generic Chooser instances against the held
    # ("hangme") fake requests. Instance-local busy is already
    # covered at the VbChooser level by chooser.qml above (second
    # open = 0, cancel = response 1, late response dropped); here
    # the wrapper plus a second instance must not let A's busy
    # block B, and cancelling A must leave B untouched.
    INST_RC=0
    run_driver_chooser "$TMP/chooser-instances.log" 15 -- qml "$SCEN/chooser-instances.qml" || INST_RC=$?
    t_eq "chooser instances scenario exits clean" "0" "$INST_RC"
    t_eq "chooser instances scenario done" "chooser-instances" "$(kv "$TMP/chooser-instances.log" DONE)"
    t_eq "instance A available at open" "true" "$(kv "$TMP/chooser-instances.log" a_available_at_open)"
    t_eq "instance B available at open" "true" "$(kv "$TMP/chooser-instances.log" b_available_at_open)"
    t_eq "A open request id nonzero" "true" "$(kv "$TMP/chooser-instances.log" a_rid_nonzero)"
    t_eq "A busy after open" "true" "$(kv "$TMP/chooser-instances.log" a_busy_after_open)"
    t_eq "A second open while busy returns 0" "0" "$(kv "$TMP/chooser-instances.log" a_second_open_rid)"
    t_eq "B open succeeds while A busy" "true" "$(kv "$TMP/chooser-instances.log" b_rid_nonzero)"
    t_eq "B busy after its open" "true" "$(kv "$TMP/chooser-instances.log" b_busy_after_open)"
    t_eq "A still busy after B opened" "true" "$(kv "$TMP/chooser-instances.log" a_busy_after_b_open)"
    t_eq "B second open while busy returns 0" "0" "$(kv "$TMP/chooser-instances.log" b_second_open_rid)"
    t_eq "A busy before cancel" "true" "$(kv "$TMP/chooser-instances.log" a_busy_before_cancel)"
    t_eq "B busy before cancel" "true" "$(kv "$TMP/chooser-instances.log" b_busy_before_cancel)"
    t_eq "A cancel response is 1" "1" "$(kv_all "$TMP/chooser-instances.log" a_finished_response | head -n 1)"
    t_eq "A result keys shape" "choices,error,filter,paths,response,uris,writable" \
      "$(kv "$TMP/chooser-instances.log" a_finished_keys)"
    t_eq "A not busy after cancel" "false" "$(kv "$TMP/chooser-instances.log" a_busy_after_cancel)"
    t_eq "B still busy after A cancel" "true" "$(kv "$TMP/chooser-instances.log" b_busy_after_a_cancel)"
    t_eq "B cancel response is 1" "1" "$(kv_all "$TMP/chooser-instances.log" b_finished_response | head -n 1)"
    t_eq "B result keys shape" "choices,error,filter,paths,response,uris,writable" \
      "$(kv "$TMP/chooser-instances.log" b_finished_keys)"
    t_eq "B not busy after cancel" "false" "$(kv "$TMP/chooser-instances.log" b_busy_after_cancel)"
    t_eq "A exactly one finished (late response dropped)" "1" "$(kv "$TMP/chooser-instances.log" a_finished_total)"
    t_eq "B exactly one finished (late response dropped)" "1" "$(kv "$TMP/chooser-instances.log" b_finished_total)"
    t_eq "fake portal held both instance requests" "2" \
      "$(grep -ac 'title=hangme' "$TMP/fakeportal-p18p19.log")"
    t_eq "fake portal received both Request.Close" "2" \
      "$(grep -ac 'FAKEPORTAL close=1' "$TMP/fakeportal-p18p19.log")"

    # portal present at open, but the fake fails the method
    # call mid-open with ServiceUnknown, which portalclient maps
    # to portal-unavailable and Chooser turns into the fallback.
    FB_RC=0
    run_driver_chooser "$TMP/chooser-fallback-fake.log" 15 -- qml "$SCEN/chooser-fallback.qml" || FB_RC=$?
    assert_chooser_fallback "mid-open unavailable" "$TMP/chooser-fallback-fake.log" "$FB_RC" "true"
    t_contains "fake portal saw vanishme SaveFile" \
      "method=SaveFile parent= title=vanishme" "$(cat "$TMP/fakeportal-p18p19.log")"
    t_contains "fake portal injected ServiceUnknown" \
      "FAKEPORTAL vanish=1" "$(cat "$TMP/fakeportal-p18p19.log")"
    kill "$FP_PID" 2>/dev/null || true
    wait "$FP_PID" 2>/dev/null || true
    kill "$BUS_PID" 2>/dev/null || true
    wait "$BUS_PID" 2>/dev/null || true
  else
    t_no "private bus started for phase" "dbus-daemon failed"
  fi

  # no frontend is running or activatable on the private bus.
  if start_bus; then
    FB2_RC=0
    run_driver_chooser "$TMP/chooser-fallback-absent.log" 15 -- qml "$SCEN/chooser-fallback.qml" || FB2_RC=$?
    assert_chooser_fallback "no portal" "$TMP/chooser-fallback-absent.log" "$FB2_RC" "false"
    kill "$BUS_PID" 2>/dev/null || true
    wait "$BUS_PID" 2>/dev/null || true
  else
    t_no "private bus started for phase" "dbus-daemon failed"
  fi
else
  t_skip "generic Chooser fallback phase" "python dbus/gi modules unavailable"
fi

t_section "daemonclient against a real vibranium"
if [[ -n "$DAEMON_BIN" && -x "$DAEMON_BIN" ]]; then
  if start_bus; then
    DROOT="$TMP/daemonroot"
    mkdir -p "$DROOT/home" "$DROOT/config/vibranium" "$DROOT/run" "$DROOT/state"
    printf '{}\n' > "$DROOT/config/vibranium/settings.json"
    mkdir -p "$DROOT/run/vibranium"
    export HOME="$DROOT/home" XDG_CONFIG_HOME="$DROOT/config" \
      XDG_RUNTIME_DIR="$DROOT/run" VIBRANIUM_RUNTIME="$DROOT/run/vibranium" \
      VIBRANIUM_STATE="$DROOT/state" VB_VIBRANIUM_HOME="$VIBRANIUM_DIR" \
      VB_VIBRANIUM_IDLE_EXIT_MS=0
    "$DAEMON_BIN" --daemon >"$DROOT/daemon.log" 2>&1 &
    DPID=$!
    OWN_PIDS+=("$DPID")
    DREADY=0
    for _ in $(seq 1 100); do
      [[ -S "$DROOT/run/vibranium/vibranium.sock" ]] && { DREADY=1; break; }
      sleep 0.1
    done
    t_eq "vibranium resident bound its socket" "1" "$DREADY"

    DM_RC=0
    run_driver "$TMP/daemon.log" 30 -- qml "$SCEN/daemon.qml" || DM_RC=$?
    t_eq "daemon scenario exits clean" "0" "$DM_RC"
    t_eq "daemon ready" "1" "$(kv "$TMP/daemon.log" ready)"
    t_eq "daemon source is bus" "bus" "$(kv "$TMP/daemon.log" source)"
    t_eq "capital and lowercase properties agree" "true" "$(kv "$TMP/daemon.log" lower_eq_capital)"
    t_eq "settings body carries catalog values" "true" "$(kv "$TMP/daemon.log" settings_has_fps)"
    t_eq "faults body names settings" "true" "$(kv "$TMP/daemon.log" faults_has_settings)"
    t_eq "stale transact conflicts (code 2)" "2" "$(kv_all "$TMP/daemon.log" transact_code | head -n 1)"
    t_eq "correct transact ok follows" "true" "$(kv_all "$TMP/daemon.log" transact_ok | tail -n 1)"
    t_eq "committed domains" '["settings"]' "$(kv "$TMP/daemon.log" committed_domains)"
    t_eq "new value visible after transact" "true" "$(kv "$TMP/daemon.log" final_settings_step9)"

    kill "$DPID" 2>/dev/null || true
    wait "$DPID" 2>/dev/null || true
    unset VB_VIBRANIUM_IDLE_EXIT_MS

    MANIFEST_REV="$(python3 -c "import json;print(json.load(open('$DROOT/run/vibranium/pub/manifest.json'))['revision'])" 2>/dev/null || echo MISSING)"
    DM2_RC=0
    DAEMON_MODE=files run_driver "$TMP/daemon-files.log" 20 -- qml "$SCEN/daemon.qml" || DM2_RC=$?
    t_eq "files-mode scenario exits clean" "0" "$DM2_RC"
    t_eq "files fallback source" "files" "$(kv "$TMP/daemon-files.log" source)"
    t_eq "files fallback revision matches manifest" "$MANIFEST_REV" "$(kv "$TMP/daemon-files.log" revision)"
    t_eq "files fallback unavailable on bus" "false" "$(kv "$TMP/daemon-files.log" available)"

    kill "$BUS_PID" 2>/dev/null || true
    wait "$BUS_PID" 2>/dev/null || true
  else
    t_no "private bus started for daemon phase" "dbus-daemon failed"
  fi
else
  t_skip "daemonclient phase" "vibranium binary unavailable"
fi

t_section "VbHost typed APIs, IconIndex and notifications"
if python3 -c 'import dbus, gi' 2>/dev/null; then
  if start_bus; then
    mkdir -p "$TMP/probe/icons" "$TMP/xdgdata/applications"
    printf '<svg xmlns="http://www.w3.org/2000/svg" width="8" height="8">\n<path d="M0 0h8v8H0z"/>\n</svg>\n' \
      > "$TMP/probe/icons/probe.svg"
    printf 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAFgwJ/lK3Q6wAAAABJRU5ErkJggg==' \
      | base64 -d > "$TMP/probe/tiny.png"
    printf 'rm' > "$TMP/probe/rm.txt"
    printf 'a' > "$TMP/probe/a.txt"
    printf 'b' > "$TMP/probe/b.txt"
    cat > "$TMP/probe/launch.sh" <<'SH'
#!/bin/sh
printf launched > "$1"
SH
    chmod +x "$TMP/probe/launch.sh"
    cat > "$TMP/xdgdata/applications/vb-host-probe.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=VbHostProbe
Exec=$TMP/probe/launch.sh $TMP/probe/launched.txt
Terminal=false
EOF

    python3 "$SCEN/fake-notifications.py" >"$TMP/fakenotif.log" 2>&1 &
    FN_PID=$!
    OWN_PIDS+=("$FN_PID")
    python3 "$SCEN/fake-daemon.py" >"$TMP/fakedaemon.log" 2>&1 &
    FD_PID=$!
    OWN_PIDS+=("$FD_PID")
    API_READY=0
    for _ in $(seq 1 50); do
      grep -aq "FAKENOTIF ready" "$TMP/fakenotif.log" 2>/dev/null \
        && grep -aq "FAKEDAEMON ready" "$TMP/fakedaemon.log" 2>/dev/null \
        && { API_READY=1; break; }
      sleep 0.1
    done
    t_eq "fake notifications and daemon own their names" "1" "$API_READY"

    API_RC=0
    HOST_TEST_DIR="$TMP" XDG_DATA_HOME="$TMP/xdgdata" \
      run_driver "$TMP/host-apis.log" 25 -- qml "$SCEN/host-apis.qml" || API_RC=$?
    t_eq "host APIs scenario exits clean" "0" "$API_RC"
    t_eq "host APIs scenario done" "host-apis" "$(kv "$TMP/host-apis.log" DONE)"
    t_eq "makeDirectory creates the directory" "true" "$(kv "$TMP/host-apis.log" mk_ok)"
    t_eq "makeDirectory is idempotent" "true" "$(kv "$TMP/host-apis.log" mk_twice_ok)"
    t_eq "makeDirectory rejects relative paths" "false" "$(kv "$TMP/host-apis.log" mk_relative_ok)"
    t_eq "statPath reports the created directory" "true" "$(kv "$TMP/host-apis.log" stat_isDir)"
    t_eq "statPath reports missing paths" "false" "$(kv "$TMP/host-apis.log" stat_missing_exists)"
    t_eq "removeFile removes a file" "true" "$(kv "$TMP/host-apis.log" rm_ok)"
    t_eq "removed file is gone" "true" "$(kv "$TMP/host-apis.log" rm_gone)"
    t_eq "removeFile on a missing file succeeds" "true" "$(kv "$TMP/host-apis.log" rm_missing_ok)"
    t_eq "removeFiles removes every path" "true" "$(kv "$TMP/host-apis.log" rms_ok)"
    t_eq "removeFiles leaves no second file" "true" "$(kv "$TMP/host-apis.log" rms_gone)"
    t_eq "clipboard text round-trips" "hello-host" "$(kv "$TMP/host-apis.log" clip_text)"
    t_eq "clipboard lists text/plain" "true" "$(kv "$TMP/host-apis.log" clip_has_plain)"
    t_eq "copyImageFile accepts a png" "true" "$(kv "$TMP/host-apis.log" copy_image_ok)"
    t_eq "copyImageFile offers image/png" "true" "$(kv "$TMP/host-apis.log" copy_image_mime)"
    t_eq "saveClipboardData writes image bytes" "true" "$(kv "$TMP/host-apis.log" save_data_ok)"
    t_eq "saved clipboard file is a PNG" "1" "$(python3 -c 'import sys; d=open(sys.argv[1],"rb").read(); sys.exit(0 if d[:8]==b"\x89PNG\r\n\x1a\n" and len(d)>8 else 1)' "$TMP/api/saved.png" 2>/dev/null && echo 1 || echo 0)"
    t_eq "saveClipboardData rejects a missing MIME" "false" "$(kv "$TMP/host-apis.log" save_data_bad_ok)"
    t_eq "setClipboardUris accepts paths" "true" "$(kv "$TMP/host-apis.log" uris_ok)"
    t_eq "uri list offers the png as file://" "true" "$(kv "$TMP/host-apis.log" uris_has_png)"
    t_eq "uri list percent-encodes spaces" "true" "$(kv "$TMP/host-apis.log" uris_has_space)"
    t_eq "clipboard text is replaced after URIs" "plain-final" "$(kv "$TMP/host-apis.log" clip_text_final)"
    t_eq "IconIndex becomes ready" "true" "$(kv "$TMP/host-apis.log" icons_ready)"
    t_eq "IconIndex indexed the probe svg" "1" "$(kv "$TMP/host-apis.log" icons_count)"
    t_eq "IconIndex raw map carries the svg text" "true" "$(kv "$TMP/host-apis.log" icons_name)"
    t_eq "IconIndex strips newlines from the svg text" "true" "$(kv "$TMP/host-apis.log" icons_raw_nonewline)"
    t_eq "IconIndex exposes a file URL" "true" "$(kv "$TMP/host-apis.log" icons_url_file)"
    t_eq "setWallpaper rejects a missing path" "false" "$(kv "$TMP/host-apis.log" wallpaper_missing_ok)"
    t_eq "setWallpaper sends the daemon transaction" "true" "$(kv "$TMP/host-apis.log" wallpaper_set_ok)"
    t_contains "fake daemon saw Snapshot" "FAKEDAEMON snapshot=1" "$(cat "$TMP/fakedaemon.log")"
    t_contains "fake daemon saw the wallpaper transaction" \
      "FAKEDAEMON transact domain=wallpaper expected=7" "$(cat "$TMP/fakedaemon.log")"
    t_contains "wallpaper ops carry the set operation" '"op":"set"' "$(cat "$TMP/fakedaemon.log")"
    t_contains "wallpaper ops carry the image path" "$TMP/probe/tiny.png" "$(cat "$TMP/fakedaemon.log")"
    t_eq "launchDesktopEntry starts the desktop entry" "true" "$(kv "$TMP/host-apis.log" launch_ok)"
    LAUNCHED=0
    for _ in $(seq 1 20); do
      [[ -f "$TMP/probe/launched.txt" ]] && { LAUNCHED=1; break; }
      sleep 0.1
    done
    t_eq "launched application wrote its marker" "1" "$LAUNCHED"
    t_eq "launched marker content" "launched" "$(cat "$TMP/probe/launched.txt" 2>/dev/null)"
    t_eq "notify returns the notification id" "42" "$(kv "$TMP/host-apis.log" notify_id)"
    t_eq "ActionInvoked reaches actionInvoked" "42" "$(kv "$TMP/host-apis.log" notify_action_id)"
    t_eq "ActionInvoked carries the action key" "default" "$(kv "$TMP/host-apis.log" notify_action_key)"
    t_contains "fake notifications saw app and replace id" \
      "app=Vibranium Test replace=99" "$(cat "$TMP/fakenotif.log")"
    t_contains "fake notifications saw summary and body" \
      "summary=Host API body=Body" "$(cat "$TMP/fakenotif.log")"
    t_contains "fake notifications saw actions" \
      "actions=default,Open" "$(cat "$TMP/fakenotif.log")"
    t_contains "fake notifications saw urgency normal" \
      "urgency=1" "$(cat "$TMP/fakenotif.log")"
    t_contains "fake notifications saw the timeout" \
      "timeout=3000" "$(cat "$TMP/fakenotif.log")"
    t_eq "pulse query resolves with no stream" "-1" "$(kv "$TMP/host-apis.log" pulse_index)"

    kill "$FN_PID" 2>/dev/null || true
    wait "$FN_PID" 2>/dev/null || true
    kill "$FD_PID" 2>/dev/null || true
    wait "$FD_PID" 2>/dev/null || true
    kill "$BUS_PID" 2>/dev/null || true
    wait "$BUS_PID" 2>/dev/null || true
  else
    t_no "private bus started for host APIs phase" "dbus-daemon failed"
  fi
else
  t_skip "VbHost typed APIs phase" "python dbus/gi modules unavailable"
fi

t_summary
