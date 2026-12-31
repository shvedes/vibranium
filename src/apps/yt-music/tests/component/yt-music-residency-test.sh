#!/bin/bash
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../../.. && pwd)"
  export VB_REPO_ROOT
fi
# Suite: qml/yt-music-residency - residency in the headless profile.
#
# YT Music releases its UI when hidden without interrupting playback:
# - the controller and its view models are destroyed on hide and restored
#   on present (static wiring + reopen behavior below);
# - an idle, non-playing hidden session exits after the idle timeout,
#   writing the session checkpoint and queue checkpoint first;
# - hidden playback stays alive past the idle timeout, keeps one MPRIS
#   name in one process, and reopens with advancing position.
#
# Long hidden playback and hidden-PSS budget checks stay outside this
# headless suite.

source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"
source "$VB_REPO_ROOT/tests/shell/lib/nativebuild.sh"

t_init "yt-music-residency" "standalone YT Music: lazy controller, hidden playback, idle exit with checkpoint"

require_tools bash python3 grep sed awk timeout dbus-daemon busctl

TMP="$(mktemp -d "${TMPDIR:-/tmp}/vb-yt-music-residency.XXXXXX")"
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

kvjson() {
  # $1 log, $2 step tag ("step6"): prints the last KV JSON object.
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

setup_world() {
  local w="$1"
  mkdir -p "$w/home" "$w/config/vibranium" "$w/run/vibranium" \
    "$w/state" "$w/cache" "$w/data"
  chmod 700 "$w/run" "$w/run/vibranium"
  printf '{}\n' > "$w/config/vibranium/settings.json"
}

base_env() {
  local w="$1"
  export HOME="$w/home"
  export XDG_CONFIG_HOME="$w/config"
  export XDG_CACHE_HOME="$w/cache"
  export XDG_DATA_HOME="$w/data"
  export XDG_RUNTIME_DIR="$w/run"
  export VIBRANIUM_RUNTIME="$w/run/vibranium"
  export VIBRANIUM_STATE="$w/state"
  export VIBRANIUM_CACHE="$w/cache"
  export QT_QPA_PLATFORM=offscreen
  export QT_FORCE_STDERR_LOGGING=1
  export VB_YT_MUSIC_NO_TRAY=1
  export VB_YT_MUSIC_AUDIO=null
  export VB_YT_MUSIC_PROVIDER=fixture
  export VB_YT_MUSIC_TRACK_CACHE_MIB=0
  export VB_YT_MUSIC_IDLE_MS=500
  unset WAYLAND_DISPLAY DBUS_SESSION_BUS_ADDRESS VIBRANIUM_YT_MUSIC_BACKEND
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
    APP_BIN="$VIBRANIUM_DIR/src/apps/yt-music/build/bin/vb-app-yt-music"
    if [[ -x "$APP_BIN" ]]; then
      t_ok "the app artifact is prepared" "in-tree build"
    else
      t_no "the app artifact is prepared" "native_build failed and no in-tree binary"
      t_summary
      exit 1
    fi
  fi
fi

t_section "wiring: controller is presentation state"
APP_QML="$VIBRANIUM_DIR/src/apps/yt-music/qml/YtMusic/YtMusicApp.qml"
HIDE_BLOCK="$(sed -n '/^  function hide() {/,/^  }/p' "$APP_QML")"
t_contains "hide captures the navigation snapshot" "root._pendingSession = snapshot" "$HIDE_BLOCK"
t_contains "hide detaches the client" "root.controller.detach()" "$HIDE_BLOCK"
t_contains "hide hands the controller and its view models to the engine release" "vbYt.noteWindowHidden()" "$HIDE_BLOCK"
t_contains "present creates the controller lazily" "controllerLoader.active = true" \
  "$(sed -n '/^  function _ensureController() {/,/^  }/p' "$APP_QML")"
SERVICE_CPP="$VIBRANIUM_DIR/src/apps/yt-music/src/service.cpp"
HOLDS="$(sed -n '/const bool busy = attached/,/setLifecycle(Lifecycle::Idle);/p' "$SERVICE_CPP")"
t_contains "embedded idle holds on a paused state" "PlayState::Paused" "$HOLDS"
t_contains "embedded idle holds on a resumable queue" "_playback.queue().length() > 0" "$HOLDS"
t_contains "embedded idle holds on a transfer" "_downloadsBusy" "$HOLDS"
t_contains "embedded idle holds on an active tray" "_tray.registered()" "$HOLDS"

t_section "idle hidden session exits and writes checkpoints"
W_IDLE="$TMP/world-idle"
setup_world "$W_IDLE"
base_env "$W_IDLE"
unset VB_YT_MUSIC_IDLE_MS
cat > "$W_IDLE/drive.json" <<'EOF'
[{"do":"waitBackend"},{"do":"present"},{"do":"wait","ms":800},{"do":"hide"},{"do":"wait","ms":13000},{"do":"kvStatus"},{"do":"quit"}]
EOF
timeout 20 "$APP_BIN" --probe-drive "$W_IDLE/drive.json" \
  < /dev/null > "$W_IDLE/log" 2>&1
IDLE_RC=$?
t_eq "idle hidden app exits 0 before the drive finishes" "0" "$IDLE_RC"
t_contains "the hide step ran" "KV step3_hide=true" "$(<"$W_IDLE/log")"
t_not_contains "the process exited during the hidden wait (no later status)" "KV step5 " "$(<"$W_IDLE/log")"
t_not_contains "the drive did not reach its quit step" "KV DONE=drive" "$(<"$W_IDLE/log")"
SESSION_JSON="$W_IDLE/state/apps/org.vibranium.YtMusic/session.json"
t_file "idle exit wrote the session checkpoint" "$SESSION_JSON"
t_eq "the session checkpoint is clean" "True" \
  "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["clean"])' "$SESSION_JSON" 2>/dev/null || echo missing)"
QUEUE_CHECK="$(python3 - "$W_IDLE/state/yt-music/state.db" <<'PYEOF'
import json, sqlite3, sys
try:
    db = sqlite3.connect(sys.argv[1])
    row = db.execute("SELECT json FROM queue_state WHERE id=1").fetchone()
except Exception as exc:
    print("error: " + str(exc))
    raise SystemExit(0)
if row is None:
    print("missing queue checkpoint")
else:
    doc = json.loads(row[0])
    print("ok" if isinstance(doc.get("entries"), list) else "bad queue checkpoint")
PYEOF
)"
t_eq "idle exit wrote the queue checkpoint before exiting" "ok" "$QUEUE_CHECK"
warn_gate "$W_IDLE/log" "idle exit"

t_section "hidden playback survives, reopens, and keeps one MPRIS name"
W_PLAY="$TMP/world-play"
setup_world "$W_PLAY"
base_env "$W_PLAY"
export VB_YT_MUSIC_FIXTURE_MEDIA_DIR="$W_PLAY"
python3 - "$W_PLAY/tone.wav" <<'PYEOF'
import math, struct, sys, wave
with wave.open(sys.argv[1], "wb") as w:
    w.setnchannels(1)
    w.setsampwidth(2)
    w.setframerate(8000)
    frames = b"".join(struct.pack("<h", int(1200 * math.sin(2 * math.pi * 440 * i / 8000)))
                     for i in range(8000 * 12))
    w.writeframes(frames)
PYEOF
BUS_OUT="$(dbus-daemon --session --fork --print-address=1 --print-pid=1 2>/dev/null || true)"
if [[ -z "$BUS_OUT" ]]; then
  t_no "private bus started" "dbus-daemon failed"
  t_summary
  exit 1
fi
export DBUS_SESSION_BUS_ADDRESS="$(printf '%s\n' "$BUS_OUT" | head -n 1)"
BUS_PID="$(printf '%s\n' "$BUS_OUT" | tail -n 1)"
OWN_PIDS+=("$BUS_PID")
cat > "$W_PLAY/drive.json" <<EOF
[{"do":"waitBackend"},{"do":"present"},{"do":"wait","ms":800},
 {"do":"playUrl","url":"file://$W_PLAY/tone.wav","title":"Residency tone","artist":"Fixture","durationSec":12},
 {"do":"waitPlaying"},{"do":"wait","ms":500},{"do":"kvStatus"},{"do":"hide"},
 {"do":"wait","ms":3000},{"do":"kvStatus"},{"do":"wait","ms":2000},{"do":"present"},{"do":"wait","ms":1500},
 {"do":"kvStatus"},{"do":"quit"}]
EOF
"$APP_BIN" --probe-drive "$W_PLAY/drive.json" < /dev/null > "$W_PLAY/log" 2>&1 &
APP_PID=$!
OWN_PIDS+=("$APP_PID")
HIDDEN_SEEN=0
for _ in $(seq 1 150); do
  if grep -aq "KV step7_hide=true" "$W_PLAY/log" 2>/dev/null; then
    HIDDEN_SEEN=1
    break
  fi
  kill -0 "$APP_PID" 2>/dev/null || break
  sleep 0.1
done
t_eq "the app entered the hidden phase" "1" "$HIDDEN_SEEN"
ALIVE_HIDDEN=0
if kill -0 "$APP_PID" 2>/dev/null; then ALIVE_HIDDEN=1; fi
t_eq "playback keeps the idle process alive while hidden" "1" "$ALIVE_HIDDEN"
# Hide is asynchronous: the owner asks the presentation child to hide,
# the child sends its snapshot and closes the socket, and only then does
# the owner release the QML engine and clear its window count. Wait for
# that release before inspecting the engine, child process and bus names.
HIDDEN_STATUS=""
for _ in $(seq 1 50); do
  HIDDEN_STATUS="$(busctl --user --auto-start=no call org.vibranium.YtMusic \
    /org/vibranium/YtMusic org.vibranium.AppControl1 Status 2>/dev/null || true)"
  [[ "$HIDDEN_STATUS" == *"engine=released windows=0"* ]] && break
  kill -0 "$APP_PID" 2>/dev/null || break
  sleep 0.1
done
MPRIS_OWNERS="$(busctl --user --no-pager list --no-legend 2>/dev/null \
  | awk '{print $1}' | grep -cxF "org.mpris.MediaPlayer2.VibraniumYtMusic" || true)"
APP_OWNERS="$(busctl --user --no-pager list --no-legend 2>/dev/null \
  | awk '{print $1}' | grep -cxF "org.vibranium.YtMusic" || true)"
t_eq "one MPRIS name while hidden" "1" "$MPRIS_OWNERS"
t_eq "one app bus name while hidden" "1" "$APP_OWNERS"
t_contains "hidden playback releases the QML engine" "engine=released windows=0" "$HIDDEN_STATUS"
CHILDREN=""
if [[ -r "/proc/$APP_PID/task/$APP_PID/children" ]]; then
  read -r CHILDREN < "/proc/$APP_PID/task/$APP_PID/children" || true
fi
CHILD_COUNT=0
if [[ -n "${CHILDREN// /}" ]]; then CHILD_COUNT=1; fi
DECODER_FDS=0
if [[ -d "/proc/$APP_PID/fd" ]]; then
  DECODER_FDS="$(ls -l "/proc/$APP_PID/fd" 2>/dev/null | grep -Fc "$W_PLAY/tone.wav" || true)"
fi
t_eq "hidden playback is one owner, no presentation child, one MPRIS/app name and one decoder" \
  "0 1 1 1" "$CHILD_COUNT $MPRIS_OWNERS $APP_OWNERS $DECODER_FDS"
for _ in $(seq 1 50); do
  grep -aq "KV step9 " "$W_PLAY/log" 2>/dev/null && break
  sleep 0.1
done
busctl --user --auto-start=no call org.mpris.MediaPlayer2.VibraniumYtMusic \
  /org/mpris/MediaPlayer2 org.mpris.MediaPlayer2 Raise
t_eq "MPRIS accepts Raise while the engine is released" "0" "$?"
RAISED=0
for _ in $(seq 1 15); do
  RAISE_STATUS="$(busctl --user --auto-start=no call org.vibranium.YtMusic \
    /org/vibranium/YtMusic org.vibranium.AppControl1 Status 2>/dev/null || true)"
  if [[ "$RAISE_STATUS" == *"engine=loaded windows=1"* ]]; then
    RAISED=1
    break
  fi
  sleep 0.05
done
t_eq "MPRIS Raise recreates the window without a presenting probe step" "1" "$RAISED"
APP_DONE=0
for _ in $(seq 1 300); do
  if ! kill -0 "$APP_PID" 2>/dev/null; then APP_DONE=1; break; fi
  sleep 0.1
done
if [[ "$APP_DONE" != "1" ]]; then
  kill "$APP_PID" 2>/dev/null || true
fi
wait "$APP_PID" 2>/dev/null
PLAY_RC=$?
t_eq "the hidden playback probe exits 0" "0" "$PLAY_RC"
t_contains "the drive reached its quit step" "KV DONE=drive" "$(<"$W_PLAY/log")"
PRE_JSON="$(kvjson "$W_PLAY/log" step6)"
HID_JSON="$(kvjson "$W_PLAY/log" step9)"
REOPEN_JSON="$(kvjson "$W_PLAY/log" step13)"
PLAY_CHECK="$(python3 - "$PRE_JSON" "$HID_JSON" "$REOPEN_JSON" <<'PYEOF'
import json, sys
try:
    pre, hid, reopen = (json.loads(sys.argv[i]) for i in (1, 2, 3))
except Exception as exc:
    print("bad KV JSON: " + str(exc))
    raise SystemExit(0)
checks = [
    ("pre-hide playing", pre.get("state") == "playing" and pre.get("visible") is True
     and pre.get("windows") == 1 and pre.get("title") == "Residency tone", pre),
    ("hidden still playing with no window", hid.get("state") == "playing"
     and hid.get("visible") is False and hid.get("windows") == 0
     and hid.get("title") == "Residency tone", hid),
    ("reopen playing with one window", reopen.get("state") == "playing"
     and reopen.get("visible") is True and reopen.get("windows") == 1
     and reopen.get("title") == "Residency tone", reopen),
]
if not all(ok for _, ok, _ in checks):
    failed = next(label for label, ok, _ in checks if not ok)
    print("failed: " + failed)
    raise SystemExit(0)
pre_pos = float(pre.get("position", 0))
hidden_pos = float(hid.get("position", 0))
re_pos = float(reopen.get("position", 0))
if not pre_pos < hidden_pos < re_pos or re_pos < pre_pos + 2.0:
    print(f"position did not advance through hide/reopen: {pre_pos}, {hidden_pos}, {re_pos}")
elif re_pos >= 12.0:
    print(f"position reached the track end: {re_pos}")
else:
    print("ok")
PYEOF
)"
if [[ "$PLAY_CHECK" == "ok" ]]; then
  t_ok "hidden playback keeps state and position continuous across reopen" ""
else
  t_no "hidden playback keeps state and position continuous across reopen" "$PLAY_CHECK"
fi
warn_gate "$W_PLAY/log" "hidden playback"

t_summary
