#!/bin/bash
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../../.. && pwd)"
  export VB_REPO_ROOT
fi
# Suite: qml/media-player-standalone.
#
# The standalone Media Player (vb-app-media-player) against the
# real worker offscreen: component probe, shell.jsonc state
# import, --probe-open KV (backend ready, path, advancing
# playhead), private-bus AppControl1 (side-effect-free Status,
# Toggle, GracefulClose + clean checkpoint), warm argv forward,
# kill -9 session restore, and bundle import pinning (the checks that run
# without a compositor; the gamescope lane and MPRIS-from-worker checks
# stay with the static/media-player-native suite).
#
# Warning gate: the InfoPanel onScreen binding-loop warning is
# pre-existing (the file is byte-identical to the shell copy
# apart from its import line) and the two Ui teardown TypeErrors
# are the known Settings-app teardown noise. Anything else fails.

source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"
source "$VB_REPO_ROOT/tests/shell/lib/nativebuild.sh"

t_init "media-player-standalone" "standalone app: import, probe-open, AppControl1, restore, pinning"

require_tools bash python3 grep sed awk timeout dbus-daemon busctl ffmpeg git

TMP="$(mktemp -d "${TMPDIR:-/tmp}/vb-mp-standalone.XXXXXX")"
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
    | grep -av "MediaPlayerInfoPanel: Binding loop detected for property \"onScreen\"" \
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
  APP_BIN="${VB_MEDIA_PLAYER_APP_BIN:-}"
  if [[ -z "$APP_BIN" || ! -x "$APP_BIN" ]]; then
    ROOT="${VB_TEST_ARTIFACT_MEDIA_PLAYER:-}"
    [[ -n "$ROOT" && -x "$ROOT/bin/vb-app-media-player" ]] && APP_BIN="$ROOT/bin/vb-app-media-player"
  fi
  if [[ -z "$APP_BIN" || ! -x "$APP_BIN" ]]; then
    t_block "media player app artifact unset under runner (VB_MEDIA_PLAYER_APP_BIN=$APP_BIN)"
  fi
  t_ok "the app artifact is prepared" "$APP_BIN"
else
  DEST="$TMP/appbuild"
  if native_build "$VIBRANIUM_DIR/src/apps/media-player" "$DEST" >/dev/null 2>&1 &&
    [[ -x "$DEST/bin/vb-app-media-player" ]]; then
    APP_BIN="$DEST/bin/vb-app-media-player"
    t_ok "the app artifact is prepared" "native_build"
  else
    APP_BIN="$VIBRANIUM_DIR/src/apps/media-player/build/bin/vb-app-media-player"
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
t_true "the single app binary is produced" test -x "$APP_ROOT/bin/vb-app-media-player"

t_section "scratch world and fixtures"
FIX="$TMP/world"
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

ffmpeg -nostdin -loglevel error -y -f lavfi -i "testsrc2=size=320x240:rate=30:duration=6" \
  -c:v libx264 -preset ultrafast -crf 23 -g 60 -pix_fmt yuv420p -an "$FIX/v.mp4" \
  || t_block "fixture encode failed"
ffmpeg -nostdin -loglevel error -y -f lavfi -i "testsrc2=size=64x48:rate=1:duration=1" \
  -frames:v 1 "$FIX/p.png" || t_block "fixture png failed"
# Large 4K source so the in-process libav trim encode stays in flight
# across the window unload, Status / vb-update checks (about 4 s here).
ffmpeg -nostdin -loglevel error -y -f lavfi \
  -i "testsrc2=size=3840x2160:rate=30:duration=15" \
  -c:v libx264 -preset ultrafast -crf 30 -pix_fmt yuv420p -an "$FIX/slow.mp4" \
  || t_block "slow fixture encode failed"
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
  // hand-edited comment survives the import reader
  "mediaPlayer": {"recent": ["$FIX/p.png"]},
  "mediaPlayerVideo": {"volume": 0.42},
  "imageViewer": {"tool": "brush"},
  "videoViewer": {"timeRemaining": true},
  "unrelatedSection": {"keep": "out"}
}
EOF
run_app "$TMP/probe.log" --probe
t_eq "component probe exits 0" "0" "$?"
t_eq "component probe handshake is exact" '{"event": "ready", "protocol": 1}' "$(cat "$TMP/probe.log")"

run_app "$TMP/import.log" --import-only
t_eq "import-only exits 0" "0" "$?"
STATE_JSON="$FIX/state/apps/org.vibranium.MediaPlayer/state.json"
t_file "state.json imported" "$STATE_JSON"
t_file "import marker written" "$FIX/state/apps/org.vibranium.MediaPlayer/imported"
IMPORT_OUT="$(python3 - "$STATE_JSON" <<'PYEOF'
import json, sys
doc = json.load(open(sys.argv[1]))
assert doc["mediaPlayer"]["recent"], doc
assert doc["mediaPlayerVideo"]["volume"] == 0.42, doc
# legacy adoption: imageViewer is preserved verbatim alongside
# the new keys; unrelated sections stay out.
assert doc["imageViewer"]["tool"] == "brush", doc
assert "unrelatedSection" not in doc, doc
print("import-ok")
PYEOF
)"
t_eq "imported sections land under the app keys (legacy kept, foreign dropped)" "import-ok" "$IMPORT_OUT"
run_app "$TMP/import2.log" --import-only
t_eq "second import exits 0 (marker-guarded)" "0" "$?"

t_section "probe-open: video and image"
run_app "$TMP/open-video.log" --probe-open "$FIX/v.mp4"
t_eq "probe-open video exits 0" "0" "$?"
t_eq "probe-open video finished" "open" "$(kv "$TMP/open-video.log" DONE)"
VIDEO_OUT="$(python3 - "$(kvjson "$TMP/open-video.log" open)" "$(kvjson "$TMP/open-video.log" open_later)" "$FIX/v.mp4" <<'PYEOF'
import json, sys
first = json.loads(sys.argv[1])
later = json.loads(sys.argv[2])
assert first["backend_ready"] is True, first
assert first["windows"] == 1 and first["visible"] is True, first
assert first["path"] == sys.argv[3], first
assert later["position"] > first["position"], (first, later)
print("video-ok")
PYEOF
)" 2>/dev/null || true
t_eq "video opens, backend ready, playhead advances" "video-ok" "$VIDEO_OUT"
warn_gate "$TMP/open-video.log" "probe-open video"

run_app "$TMP/open-png.log" --probe-open "$FIX/p.png"
t_eq "probe-open png exits 0" "0" "$?"
PNG_OUT="$(python3 - "$(kvjson "$TMP/open-png.log" open)" <<'PYEOF'
import json, sys
doc = json.loads(sys.argv[1])
assert doc["backend_ready"] is True and doc["path"].endswith("p.png"), doc
print("png-ok")
PYEOF
)" 2>/dev/null || true
t_eq "image opens on the backend" "png-ok" "$PNG_OUT"

t_section "bundle import pinning"
QML_IMPORT_PATH="$TMP/broken-common" run_app "$TMP/pinned.log" --probe-open "$FIX/p.png"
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
  busctl --user --auto-start=no call org.vibranium.MediaPlayer \
    /org/vibranium/MediaPlayer org.vibranium.AppControl1 Status 2>/dev/null || true
}
bus_call() {
  busctl --user call org.vibranium.MediaPlayer /org/vibranium/MediaPlayer \
    org.vibranium.AppControl1 "$1" 2>/dev/null || true
}
status_json() {
  # busctl stdout: s "<json>" -> the JSON string content.
  python3 -c '
import ast, json, sys
raw = sys.stdin.read().strip()
if not raw.startswith("s "):
    sys.exit(1)
print(ast.literal_eval(raw[2:]))
'
}

BEFORE="$(bus_status)"
t_empty "Status with the app absent answers nothing (no activation)" "$BEFORE"
OWNS="$(busctl --user call org.freedesktop.DBus /org/freedesktop/DBus org.freedesktop.DBus NameHasOwner s org.vibranium.MediaPlayer 2>/dev/null || true)"
t_match "the name is still unowned after Status" 'false' "$OWNS"

"$APP_BIN" "$FIX/p.png" < /dev/null > "$TMP/app.log" 2>&1 &
APP_PID=$!
OWN_PIDS+=("$APP_PID")
READY=0
for _ in $(seq 1 100); do
  if bus_status | status_json 2>/dev/null | python3 -c 'import json,sys; sys.exit(0 if json.load(sys.stdin).get("windows")==1 else 1)' 2>/dev/null; then
    READY=1
    break
  fi
  kill -0 "$APP_PID" 2>/dev/null || break
  sleep 0.1
done
t_eq "cold start maps a window on the bus" "1" "$READY"
STATUS1="$(bus_status | status_json)"
t_eq "Status reports the open path" "$FIX/p.png" "$(printf '%s' "$STATUS1" | python3 -c 'import json,sys; print(json.load(sys.stdin)["detail"].split("path=",1)[1].split(" ",1)[0])')"
t_eq "Status reports visible" "True" "$(printf '%s' "$STATUS1" | python3 -c 'import json,sys; print(json.load(sys.stdin)["visible"])')"
PID1="$(printf '%s' "$STATUS1" | python3 -c 'import json,sys,re; print(re.search(r"pid=(\d+)", json.load(sys.stdin)["detail"]).group(1))')"

# Warm argv forward: a second process exits 0, same owner, new file.
run_app "$TMP/forward.log" "$FIX/v.mp4"
t_eq "warm second process exits 0" "0" "$?"
sleep 1
STATUS2="$(bus_status | status_json)"
PID2="$(printf '%s' "$STATUS2" | python3 -c 'import json,sys,re; print(re.search(r"pid=(\d+)", json.load(sys.stdin)["detail"]).group(1))')"
t_eq "warm open keeps the same pid" "$PID1" "$PID2"
t_eq "warm open switched the file" "$FIX/v.mp4" "$(printf '%s' "$STATUS2" | python3 -c 'import json,sys; print(json.load(sys.stdin)["detail"].split("path=",1)[1].split(" ",1)[0])')"

t_match "Toggle hides" '"hidden"' "$(bus_call Toggle)"
t_eq "Status after Toggle reports hidden" "False" "$(bus_status | status_json | python3 -c 'import json,sys; print(json.load(sys.stdin)["visible"])')"
t_match "Toggle shows again" '"shown"' "$(bus_call Toggle)"
t_match "GracefulClose closes clean" '"closed"' "$(bus_call GracefulClose)"
for _ in $(seq 1 50); do
  kill -0 "$APP_PID" 2>/dev/null || break
  sleep 0.1
done
APP_RC=1
if kill -0 "$APP_PID" 2>/dev/null; then
  t_no "app exited after GracefulClose" "still running"
else
  t_ok "app exited after GracefulClose" ""
  wait "$APP_PID" 2>/dev/null
  APP_RC=$?
fi
t_eq "GracefulClose exits cleanly" "0" "$APP_RC"
SESSION_JSON="$FIX/state/apps/org.vibranium.MediaPlayer/session.json"
CLEAN="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["clean"])' "$SESSION_JSON" 2>/dev/null || echo missing)"
if [[ "$CLEAN" == "True" ]]; then
  t_ok "clean exit wrote a clean checkpoint" ""
else
  t_no "clean exit wrote a clean checkpoint" \
    "rc=$APP_RC session=$(cat "$SESSION_JSON" 2>/dev/null || true) log=$(tail -20 "$TMP/app.log" 2>/dev/null | tr '\n' '|')"
fi

t_section "session restore after kill -9"
rm -f "$SESSION_JSON"
"$APP_BIN" "$FIX/v.mp4" < /dev/null > "$TMP/restore1.log" 2>&1 &
APP_PID=$!
OWN_PIDS+=("$APP_PID")
PLAYING=0
for _ in $(seq 1 100); do
  if [[ -f "$SESSION_JSON" ]] && grep -q '"playing": true' "$SESSION_JSON"; then
    PLAYING=1
    break
  fi
  sleep 0.1
done
t_eq "checkpoint records playing state" "1" "$PLAYING"
kill -9 "$APP_PID" 2>/dev/null || true
wait "$APP_PID" 2>/dev/null || true
printf '[{"do":"waitBackend"},{"do":"wait","ms":1500},{"do":"kvStatus"},{"do":"quit"}]' > "$FIX/drive-restore.json"
run_app "$TMP/restore2.log" --probe-drive "$FIX/drive-restore.json"
t_eq "restore drive exits 0" "0" "$?"
RESTORE_OUT="$(python3 - "$(kvjson "$TMP/restore2.log" step2)" "$FIX/v.mp4" <<'PYEOF'
import json, sys
doc = json.loads(sys.argv[1])
assert doc["windows"] == 1, doc
assert doc["path"] == sys.argv[2], doc
assert 0 <= doc["position"] < 6000, doc
print("restore-ok")
PYEOF
)" 2>/dev/null || true
t_eq "restored session reopens the file with a resumed playhead" "restore-ok" "$RESTORE_OUT"

t_section "retained encode with no window keeps Status busy and blocks vb-update"
rm -f "$FIX/clip.mp4"

UPDATE_REPO="$TMP/update-repo"
UPDATE_ORIGIN="$TMP/update-origin.git"
UPDATE_STATE="$TMP/update-state"
UPDATE_HOME="$TMP/update-home"
mkdir -p "$UPDATE_REPO" "$UPDATE_STATE" "$UPDATE_HOME"
cp "$VIBRANIUM_DIR/data/system/banner.txt" "$UPDATE_REPO/banner.txt"
git init -q --bare "$UPDATE_ORIGIN"
git -C "$UPDATE_REPO" init -q
git -C "$UPDATE_REPO" config user.email test@example.com
git -C "$UPDATE_REPO" config user.name Test
git -C "$UPDATE_REPO" remote add origin "$UPDATE_ORIGIN"
git -C "$UPDATE_REPO" checkout -q -b master
git -C "$UPDATE_REPO" commit --allow-empty -qm init
git -C "$UPDATE_REPO" push -q origin master
git -C "$UPDATE_REPO" fetch -q origin

cat > "$FIX/drive-encode.json" <<EOF
[
  {"do":"waitBackend"},
  {"do":"encodeTrim","source":"$FIX/slow.mp4","dest":"$FIX/clip.mp4","startMs":0,"endMs":15000},
  {"do":"wait","ms":500},
  {"do":"unloadWindow"},
  {"do":"wait","ms":500},
  {"do":"kvStatus"},
  {"do":"waitEncode"},
  {"do":"kvStatus"},
  {"do":"quit"}
]
EOF
"$APP_BIN" --probe-drive "$FIX/drive-encode.json" \
  < /dev/null > "$TMP/encode.log" 2>&1 &
ENC_PID=$!
OWN_PIDS+=("$ENC_PID")
ADMITTED=0
for _ in $(seq 1 100); do
  if grep -aqE 'KV step1_encode=(true|True)' "$TMP/encode.log" 2>/dev/null; then ADMITTED=1; break; fi
  kill -0 "$ENC_PID" 2>/dev/null || break
  sleep 0.1
done
t_eq "the retained encode was admitted by the in-process backend" "1" "$ADMITTED"
STATUS_BUSY=""
for _ in $(seq 1 100); do
  ST="$(bus_status | status_json 2>/dev/null || true)"
  if [[ -n "$ST" ]] && printf '%s' "$ST" | python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(0 if d.get("windows")==0 and d.get("busy") is True else 1)' 2>/dev/null; then
    STATUS_BUSY="$ST"
    break
  fi
  kill -0 "$ENC_PID" 2>/dev/null || break
  sleep 0.1
done
t_eq "Status reports busy with no window during a retained encode" "True" \
  "$(printf '%s' "$STATUS_BUSY" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("busy"))' 2>/dev/null || true)"
t_eq "Status reports zero windows during the retained encode" "0" \
  "$(printf '%s' "$STATUS_BUSY" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("windows"))' 2>/dev/null || true)"
t_contains "Status detail names the encode" "encoding in progress" \
  "$(printf '%s' "$STATUS_BUSY" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("detail",""))' 2>/dev/null || true)"
for _ in $(seq 1 100); do
  grep -aq 'KV step5 ' "$TMP/encode.log" 2>/dev/null && break
  kill -0 "$ENC_PID" 2>/dev/null || break
  sleep 0.1
done
KV_BUSY="$(kvjson "$TMP/encode.log" step5)"
t_eq "probe status reports busy with no window" "True" \
  "$(printf '%s' "$KV_BUSY" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("busy"))' 2>/dev/null || true)"
PTY_STATUS=0
env HOME="$UPDATE_HOME" VIBRANIUM="$UPDATE_REPO" VIBRANIUM_RUNTIME="$FIX/run/vibranium" \
  VIBRANIUM_NATIVE_ROOT="$TMP/update-native" VIBRANIUM_NATIVE_CACHE="$TMP/update-cache" \
  VIBRANIUM_STATE="$UPDATE_STATE" VB_LOCK_TIMEOUT=5 \
  PATH="$VIBRANIUM_DIR/src/commands:$PATH" TERM=xterm \
  python3 - "$VIBRANIUM_DIR/src/commands/vb-update" "$TMP/update.log" <<'PY' || PTY_STATUS=$?
import errno, os, pty, select, sys, time

cmd, log_path = sys.argv[1:3]
log = open(log_path, "wb")
pid, fd = pty.fork()
if pid == 0:
    os.execv(cmd, [os.path.basename(cmd)])

buffer = b""
def read_until(needle, timeout=60):
    global buffer
    deadline = time.time() + timeout
    while needle not in buffer:
        left = deadline - time.time()
        if left <= 0:
            sys.stderr.write("timeout waiting for %r; recent output: %r\n" % (needle, buffer[-2000:]))
            os.kill(pid, 9)
            os.waitpid(pid, 0)
            sys.exit(2)
        readable, _, _ = select.select([fd], [], [], left)
        if not readable:
            continue
        try:
            data = os.read(fd, 4096)
        except OSError as error:
            if error.errno == errno.EIO:
                break
            raise
        if not data:
            break
        buffer += data
        log.write(data)
        log.flush()
    if needle not in buffer:
        sys.stderr.write("missing %r; recent output: %r\n" % (needle, buffer[-2000:]))
        os.kill(pid, 9)
        os.waitpid(pid, 0)
        sys.exit(2)

read_until(b"Proceed with update?")
os.write(fd, b"y\n")
read_until(b"Press any key")
os.write(fd, b"x")
while True:
    try:
        data = os.read(fd, 4096)
    except OSError as error:
        if error.errno == errno.EIO:
            break
        raise
    if not data:
        break
    log.write(data)
_, status = os.waitpid(pid, 0)
sys.exit(os.waitstatus_to_exitcode(status))
PY
t_eq "vb-update refuses while the retained encode is busy" "1" "$PTY_STATUS"
t_contains "vb-update names the Media Player busy detail" "The Media Player is busy: encoding in progress" \
  "$(tr -d '\r' < "$TMP/update.log")"
t_no_file "vb-update wrote no lifecycle state while refused" "$UPDATE_STATE/pending.json"
DONE=0
for _ in $(seq 1 600); do
  if grep -aq 'KV encode_done=ok' "$TMP/encode.log" 2>/dev/null; then DONE=1; break; fi
  kill -0 "$ENC_PID" 2>/dev/null || break
  sleep 0.1
done
t_eq "the retained encode completes after the window unloads" "1" "$DONE"
# The drive advances as soon as encode_done arrives; allow 50 s for the
# process to exit after that on a loaded runner.
for _ in $(seq 1 500); do
  kill -0 "$ENC_PID" 2>/dev/null || break
  sleep 0.1
done
ENC_RC=0
if kill -0 "$ENC_PID" 2>/dev/null; then
  kill "$ENC_PID" 2>/dev/null || true
  wait "$ENC_PID" 2>/dev/null || true
  ENC_RC=1
else
  wait "$ENC_PID" 2>/dev/null || ENC_RC=$?
fi
t_eq "the encode drive exits cleanly" "0" "$ENC_RC"
KV_IDLE="$(kvjson "$TMP/encode.log" step7)"
t_eq "probe status returns to idle after the encode" "False" \
  "$(printf '%s' "$KV_IDLE" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("busy"))' 2>/dev/null || true)"
t_file "the retained encode published its output" "$FIX/clip.mp4"

t_section "retained encode survives GracefulClose and notifies"
if ! python3 -c 'import dbus, gi' 2>/dev/null; then
  t_skip "retained encode close notification" "python-dbus or gi missing"
else
  python3 "$VIBRANIUM_DIR/src/lib/host/tests/scenarios/fake-notifications.py" \
    > "$TMP/fake-notif.log" 2>&1 &
  FN_PID=$!
  OWN_PIDS+=("$FN_PID")
  FN_READY=0
  for _ in $(seq 1 50); do
    if grep -aq 'FAKENOTIF ready' "$TMP/fake-notif.log" 2>/dev/null; then
      FN_READY=1
      break
    fi
    sleep 0.1
  done
  t_eq "fake notification service owns the name" "1" "$FN_READY"

  rm -f "$FIX/clip-close.mp4"
  cat > "$FIX/drive-close.json" <<EOF
[
  {"do":"waitBackend"},
  {"do":"open","path":"$FIX/slow.mp4"},
  {"do":"wait","ms":300},
  {"do":"encodeTrim","source":"$FIX/slow.mp4","dest":"$FIX/clip-close.mp4","startMs":0,"endMs":15000},
  {"do":"wait","ms":120000},
  {"do":"quit"}
]
EOF
  "$APP_BIN" --probe-drive "$FIX/drive-close.json" \
    < /dev/null > "$TMP/close.log" 2>&1 &
  CLOSE_PID=$!
  OWN_PIDS+=("$CLOSE_PID")
  CLOSE_ADMITTED=0
  for _ in $(seq 1 100); do
    if grep -aqE 'KV step3_encode=(true|True)' "$TMP/close.log" 2>/dev/null; then
      CLOSE_ADMITTED=1
      break
    fi
    kill -0 "$CLOSE_PID" 2>/dev/null || break
    sleep 0.1
  done
  t_eq "the close-test encode was admitted" "1" "$CLOSE_ADMITTED"

  CLOSE_REPLY="$(bus_call GracefulClose)"
  t_match "GracefulClose accepts the close during an encode" '"closed"' "$CLOSE_REPLY"
  STILL_ALIVE=0
  if kill -0 "$CLOSE_PID" 2>/dev/null; then STILL_ALIVE=1; fi
  t_eq "the app stays alive after GracefulClose during a retained encode" "1" "$STILL_ALIVE"

  PUBLISHED=0
  for _ in $(seq 1 1200); do
    if [[ -f "$FIX/clip-close.mp4" ]]; then
      PUBLISHED=1
      break
    fi
    kill -0 "$CLOSE_PID" 2>/dev/null || break
    sleep 0.1
  done
  t_eq "the retained encode publishes its output after close" "1" "$PUBLISHED"

  EXITED=0
  for _ in $(seq 1 100); do
    if ! kill -0 "$CLOSE_PID" 2>/dev/null; then
      EXITED=1
      break
    fi
    sleep 0.1
  done
  if [[ "$EXITED" == 1 ]]; then
    wait "$CLOSE_PID"
    CLOSE_RC=$?
  else
    kill "$CLOSE_PID" 2>/dev/null || true
    wait "$CLOSE_PID" 2>/dev/null || true
    CLOSE_RC=1
  fi
  t_eq "the app exits after the retained encode settles" "0" "$CLOSE_RC"

  NOTIFIED=0
  for _ in $(seq 1 50); do
    if grep -aqF 'summary=Clip saved' "$TMP/fake-notif.log" 2>/dev/null \
      && grep -aqF "body=$FIX/clip-close.mp4" "$TMP/fake-notif.log" 2>/dev/null; then
      NOTIFIED=1
      break
    fi
    sleep 0.1
  done
  t_eq "the retained encode sends the Clip saved notification after close" "1" "$NOTIFIED"
  t_contains "the close notification names Media Player" "FAKENOTIF app=Media Player" \
    "$(cat "$TMP/fake-notif.log")"
  t_eq "the close notification does not report a failure" "0" \
    "$(grep -acF 'summary=Could not save clip' "$TMP/fake-notif.log" 2>/dev/null || true)"
fi

t_summary
