#!/bin/bash
# Suite: cli/app-control - mediaPlayer + textEditor parameter sets.
#
# vb-shell app verbs against the standalone apps on a private bus
#: status of a stopped app answers rc3 without
# activating, app open auto-starts through the installed D-Bus
# activation service, the legacy `app call <id>...` spellings map
# 1:1 with a deprecation line, toggle hides/shows, close settles
# to rc0 and a second close is rc4, and the settings-file flags
# (no env) route identically. Shell mode never intercepts (the QS
# route answers instead, which needs a live shell this lane lacks).

source "$(dirname "${BASH_SOURCE[0]}")/../../../../tests/shell/lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../tests/shell/lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../tests/shell/lib/nativebuild.sh"

t_init "app-control" "vb-shell app verbs: standalone mediaPlayer D-Bus client"

require_tools bash python3 grep sed awk timeout dbus-daemon busctl ffmpeg

TMP="$(mktemp -d "${TMPDIR:-/tmp}/vb-app-control.XXXXXX")"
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

t_section "the app artifact"
APP_BIN=""
if [[ -n ${VB_TEST_RUN_ID:-} ]]; then
  APP_BIN="${VB_MEDIA_PLAYER_APP_BIN:-}"
  if [[ -z "$APP_BIN" || ! -x "$APP_BIN" ]]; then
    ROOT="${VB_TEST_ARTIFACT_MEDIA_PLAYER:-}"
    [[ -n "$ROOT" && -x "$ROOT/src/commands/vb-app-media-player" ]] && APP_BIN="$ROOT/src/commands/vb-app-media-player"
  fi
  TE_APP_BIN=""
  if [[ -n ${VB_TEST_RUN_ID:-} ]]; then
    TE_APP_BIN="${VB_TEXT_EDITOR_APP_BIN:-}"
    if [[ -z "$TE_APP_BIN" || ! -x "$TE_APP_BIN" ]]; then
      TEROOT="${VB_TEST_ARTIFACT_TEXT_EDITOR:-}"
      [[ -n "$TEROOT" && -x "$TEROOT/bin/vb-app-text-editor" ]] && TE_APP_BIN="$TEROOT/bin/vb-app-text-editor"
    fi
    if [[ -z "$TE_APP_BIN" || ! -x "$TE_APP_BIN" ]]; then
      t_block "text editor app artifact unset under runner (VB_TEXT_EDITOR_APP_BIN=$TE_APP_BIN)"
    fi
    t_ok "the text editor artifact is prepared" "$TE_APP_BIN"
  fi
  CANVAS_BIN=""
  PAINT_BIN=""
  if [[ -n ${VB_TEST_RUN_ID:-} ]]; then
    CANVAS_BIN="${VB_CANVAS_APP_BIN:-}"
    if [[ -z "$CANVAS_BIN" || ! -x "$CANVAS_BIN" ]]; then
      CVROOT="${VB_TEST_ARTIFACT_CANVAS:-}"
      [[ -n "$CVROOT" && -x "$CVROOT/bin/vb-app-canvas" ]] && CANVAS_BIN="$CVROOT/bin/vb-app-canvas"
    fi
    PAINT_BIN="${VB_PAINT_APP_BIN:-}"
    if [[ -z "$PAINT_BIN" || ! -x "$PAINT_BIN" ]]; then
      PTROOT="${VB_TEST_ARTIFACT_PAINT:-}"
      [[ -n "$PTROOT" && -x "$PTROOT/bin/vb-app-paint" ]] && PAINT_BIN="$PTROOT/bin/vb-app-paint"
    fi
    if [[ -z "$CANVAS_BIN" || ! -x "$CANVAS_BIN" || -z "$PAINT_BIN" || ! -x "$PAINT_BIN" ]]; then
      t_block "canvas/paint app artifacts unset under runner (canvas=$CANVAS_BIN paint=$PAINT_BIN)"
    fi
    t_ok "the canvas and paint artifacts are prepared" "$CANVAS_BIN $PAINT_BIN"
  fi
  FM_BIN=""
  MPD_BIN=""
  YT_BIN=""
  if [[ -n ${VB_TEST_RUN_ID:-} ]]; then
    FM_BIN="${VB_FILE_MANAGER_APP_BIN:-}"
    if [[ -z "$FM_BIN" || ! -x "$FM_BIN" ]]; then
      FMROOT="${VB_TEST_ARTIFACT_FILE_MANAGER:-}"
      [[ -n "$FMROOT" && -x "$FMROOT/bin/vb-app-file-manager" ]] && FM_BIN="$FMROOT/bin/vb-app-file-manager"
    fi
    if [[ -z "$FM_BIN" || ! -x "$FM_BIN" ]]; then
      t_block "file manager app artifact unset under runner (VB_FILE_MANAGER_APP_BIN=$FM_BIN)"
    fi
    t_ok "the file manager artifact is prepared" "$FM_BIN"
  fi
  if [[ -n ${VB_TEST_RUN_ID:-} ]]; then
    MPD_BIN="${VB_MPD_PLAYER_APP_BIN:-}"
    if [[ -z "$MPD_BIN" || ! -x "$MPD_BIN" ]]; then
      MPDROOT="${VB_TEST_ARTIFACT_MPD_PLAYER:-}"
      [[ -n "$MPDROOT" && -x "$MPDROOT/bin/vb-app-mpd-player" ]] && MPD_BIN="$MPDROOT/bin/vb-app-mpd-player"
    fi
    if [[ -z "$MPD_BIN" || ! -x "$MPD_BIN" ]]; then
      t_block "MPD player app artifact unset under runner (VB_MPD_PLAYER_APP_BIN=$MPD_BIN)"
    fi
    t_ok "the MPD player artifact is prepared" "$MPD_BIN"
  fi
  if [[ -n ${VB_TEST_RUN_ID:-} ]]; then
    YT_BIN="${VB_YT_MUSIC_APP_BIN:-}"
    if [[ -z "$YT_BIN" || ! -x "$YT_BIN" ]]; then
      YTROOT="${VB_TEST_ARTIFACT_YT_MUSIC:-}"
      [[ -n "$YTROOT" && -x "$YTROOT/bin/vb-app-yt-music" ]] && YT_BIN="$YTROOT/bin/vb-app-yt-music"
    fi
    if [[ -z "$YT_BIN" || ! -x "$YT_BIN" ]]; then
      t_block "YT Music app artifact unset under runner (VB_YT_MUSIC_APP_BIN=$YT_BIN)"
    fi
    t_ok "the YT Music artifact is prepared" "$YT_BIN"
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
if [[ -z ${TE_APP_BIN:-} ]]; then
  TE_APP_BIN="$VIBRANIUM_DIR/src/apps/text-editor/build/bin/vb-app-text-editor"
  if [[ ! -x "$TE_APP_BIN" ]]; then
    t_block "text editor app not prepared (in-tree build missing): $TE_APP_BIN"
  fi
fi
if [[ -z ${CANVAS_BIN:-} ]]; then
  CANVAS_BIN="$VIBRANIUM_DIR/src/apps/canvas/build/bin/vb-app-canvas"
  PAINT_BIN="$VIBRANIUM_DIR/src/apps/paint/build/bin/vb-app-paint"
  if [[ ! -x "$CANVAS_BIN" || ! -x "$PAINT_BIN" ]]; then
    t_block "canvas/paint apps not prepared (in-tree builds missing)"
  fi
fi
if [[ -z ${YT_BIN:-} ]]; then
  YT_BIN="$VIBRANIUM_DIR/src/apps/yt-music/build/bin/vb-app-yt-music"
  if [[ ! -x "$YT_BIN" ]]; then
    t_block "YT Music app not prepared (in-tree build missing): $YT_BIN"
  fi
fi
if [[ -z ${MPD_BIN:-} ]]; then
  MPD_BIN="$VIBRANIUM_DIR/src/apps/mpd-player/build/bin/vb-app-mpd-player"
  if [[ ! -x "$MPD_BIN" ]]; then
    t_block "MPD player app not prepared (in-tree build missing): $MPD_BIN"
  fi
fi
if [[ -z ${FM_BIN:-} ]]; then
  FM_BIN="$VIBRANIUM_DIR/src/apps/file-manager/build/bin/vb-app-file-manager"
  if [[ ! -x "$FM_BIN" ]]; then
    t_block "file manager app not prepared (in-tree build missing): $FM_BIN"
  fi
fi
VB_SHELL="$VIBRANIUM_DIR/src/commands/vb-shell"
t_true "vb-shell is present" test -x "$VB_SHELL"

t_section "scratch world and activation service"
FIX="$TMP/world"
mkdir -p "$FIX/home" "$FIX/config/vibranium" "$FIX/run" "$FIX/state" \
  "$FIX/cache" "$FIX/data/dbus-1/services"
chmod 700 "$FIX/run"
printf '{}\n' > "$FIX/config/vibranium/settings.json"
cat > "$FIX/data/dbus-1/services/org.vibranium.MediaPlayer.service" <<EOF
[D-BUS Service]
Name=org.vibranium.MediaPlayer
Exec=$APP_BIN
SystemdService=app-org.vibranium.MediaPlayer.service
EOF
cat > "$FIX/data/dbus-1/services/org.vibranium.TextEditor.service" <<EOF
[D-BUS Service]
Name=org.vibranium.TextEditor
Exec=$TE_APP_BIN
SystemdService=app-org.vibranium.TextEditor.service
EOF
printf 'hello standalone\n' > "$FIX/tee.txt"
cat > "$FIX/data/dbus-1/services/org.vibranium.Canvas.service" <<EOF
[D-BUS Service]
Name=org.vibranium.Canvas
Exec=$CANVAS_BIN
SystemdService=app-org.vibranium.Canvas.service
EOF
cat > "$FIX/data/dbus-1/services/org.vibranium.Paint.service" <<EOF
[D-BUS Service]
Name=org.vibranium.Paint
Exec=$PAINT_BIN
SystemdService=app-org.vibranium.Paint.service
EOF
cat > "$FIX/data/dbus-1/services/org.vibranium.FileManager.service" <<EOF
[D-BUS Service]
Name=org.vibranium.FileManager
Exec=$FM_BIN
SystemdService=app-org.vibranium.FileManager.service
EOF
cat > "$FIX/data/dbus-1/services/org.vibranium.MpdPlayer.service" <<EOF
[D-BUS Service]
Name=org.vibranium.MpdPlayer
Exec=$MPD_BIN
SystemdService=app-org.vibranium.MpdPlayer.service
EOF
cat > "$FIX/data/dbus-1/services/org.vibranium.YtMusic.service" <<EOF
[D-BUS Service]
Name=org.vibranium.YtMusic
Exec=$YT_BIN
SystemdService=app-org.vibranium.YtMusic.service
EOF
mkdir -p "$FIX/run/vibranium"
printf '{"format":"vibranium.canvas","version":1,"shapes":{},"pages":[{"id":"page-1","name":"Page 1","cameras":{}}]}' > "$FIX/drawing.canvas"
export HOME="$FIX/home"
export XDG_CONFIG_HOME="$FIX/config"
export XDG_CACHE_HOME="$FIX/cache"
export XDG_DATA_HOME="$FIX/data"
export XDG_RUNTIME_DIR="$FIX/run"
export VIBRANIUM_RUNTIME="$FIX/run/vibranium"
export VIBRANIUM_STATE="$FIX/state"
export VIBRANIUM_CACHE="$FIX/cache"
export VIBRANIUM="$VIBRANIUM_DIR"
export QT_QPA_PLATFORM=offscreen
export QT_FORCE_STDERR_LOGGING=1
unset WAYLAND_DISPLAY

ffmpeg -nostdin -loglevel error -y -f lavfi -i "testsrc2=size=64x48:rate=1:duration=1" \
  -frames:v 1 "$FIX/p.png" || t_block "fixture png failed"
ffmpeg -nostdin -loglevel error -y -f lavfi -i "testsrc2=size=320x240:rate=30:duration=3" \
  -c:v libx264 -preset ultrafast -crf 23 -g 60 -pix_fmt yuv420p -an "$FIX/v.mp4" \
  || t_block "fixture encode failed"
t_ok "fixtures prepared" "$FIX"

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

vbs() {
  # $1 rc-file, rest argv; stdout -> $TMP/out, stderr -> $TMP/err.
  local rcf="$1"; shift
  timeout 30 "$VB_SHELL" "$@" < /dev/null > "$TMP/out" 2> "$TMP/err"
  printf '%s\n' "$?" > "$rcf"
}
rc_of() { cat "$1"; }
json_field() {
  python3 -c '
import json, sys
doc = json.load(open(sys.argv[1]))
cur = doc
for part in sys.argv[2].split("."):
    cur = cur[part]
print(cur)
' "$1" "$2"
}
name_owned() {
  local bus="${1:-org.vibranium.MediaPlayer}"
  busctl --user call org.freedesktop.DBus /org/freedesktop/DBus \
    org.freedesktop.DBus NameHasOwner s "$bus" 2>/dev/null \
    | grep -q "true"
}
wait_released() {
  local bus="$1"
  for _ in $(seq 1 150); do
    name_owned "$bus" || return 0
    sleep 0.1
  done
  return 1
}

t_section "status of a stopped app never activates"
vbs "$TMP/rc" --json app call mediaPlayer status
t_eq "legacy status rc is 3 when stopped" "3" "$(rc_of "$TMP/rc")"
t_eq "legacy status answers running=false" "False" "$(json_field "$TMP/out" result.running)"
t_true "legacy spelling prints the deprecation line" \
  grep -q "deprecated" "$TMP/err"
if name_owned; then
  t_no "status did not activate the app" "name owned after status"
else
  t_ok "status did not activate the app" ""
fi

t_section "open auto-starts through the activation service"
vbs "$TMP/rc" --json app open mediaPlayer "$FIX/p.png"
t_eq "app open rc is 0" "0" "$(rc_of "$TMP/rc")"
READY=0
for _ in $(seq 1 300); do
  vbs "$TMP/rc" --json app status mediaPlayer
  if [[ "$(rc_of "$TMP/rc")" == "0" ]] \
    && [[ "$(json_field "$TMP/out" result.detail 2>/dev/null || true)" == *"path=$FIX/p.png"* ]]; then
    READY=1
    break
  fi
  sleep 0.1
done
t_eq "status reports running after open" "1" "$READY"
t_eq "status reports visible" "True" "$(json_field "$TMP/out" result.visible)"
t_eq "status reports the opened path" "$FIX/p.png" \
  "$(json_field "$TMP/out" result.detail | sed -n 's/.*path=\([^ ]*\).*/\1/p')"

t_section "legacy openPath maps and switches the file"
vbs "$TMP/rc" --json app call mediaPlayer openPath "$FIX/v.mp4"
t_eq "legacy openPath rc is 0" "0" "$(rc_of "$TMP/rc")"
t_true "legacy openPath prints the deprecation line" grep -q "deprecated" "$TMP/err"
sleep 1
vbs "$TMP/rc" --json app status mediaPlayer
t_eq "file switched by openPath" "$FIX/v.mp4" \
  "$(json_field "$TMP/out" result.detail | sed -n 's/.*path=\([^ ]*\).*/\1/p')"

t_section "toggle hides and shows"
vbs "$TMP/rc" --json app toggle mediaPlayer
t_eq "toggle rc is 0" "0" "$(rc_of "$TMP/rc")"
t_eq "toggle hid the window" "hidden" "$(json_field "$TMP/out" result.outcome)"
vbs "$TMP/rc" --json app status mediaPlayer
t_eq "status agrees hidden" "False" "$(json_field "$TMP/out" result.visible)"

t_section "app verbs route with no flag at all"
vbs "$TMP/rc" --json app toggle mediaPlayer
t_eq "toggle rc is 0" "0" "$(rc_of "$TMP/rc")"
t_eq "toggle showed" "shown" "$(json_field "$TMP/out" result.outcome)"

t_section "close settles, second close is unavailable"
vbs "$TMP/rc" --json app close mediaPlayer
t_eq "close rc is 0" "0" "$(rc_of "$TMP/rc")"
t_eq "close outcome is closed" "closed" "$(json_field "$TMP/out" result.outcome)"
wait_released org.vibranium.MediaPlayer || true
if name_owned; then
  t_no "app released the name after close" "still owned"
else
  t_ok "app released the name after close" ""
fi
vbs "$TMP/rc" --json app close mediaPlayer
t_eq "second close rc is 4 (not running)" "4" "$(rc_of "$TMP/rc")"

t_section "textEditor: status of a stopped app never activates"
vbs "$TMP/rc" --json app call textEditor status
t_eq "legacy TE status rc is 3 when stopped" "3" "$(rc_of "$TMP/rc")"
t_eq "legacy TE status answers running=false" "False" "$(json_field "$TMP/out" result.running)"

t_section "textEditor: open auto-starts, legacy new, toggle, close"
vbs "$TMP/rc" --json app open textEditor "$FIX/tee.txt"
t_eq "TE app open rc is 0" "0" "$(rc_of "$TMP/rc")"
READY=0
for _ in $(seq 1 300); do
  vbs "$TMP/rc" --json app status textEditor
  if [[ "$(rc_of "$TMP/rc")" == "0" ]] \
    && [[ "$(json_field "$TMP/out" result.detail 2>/dev/null || true)" == *"path=$FIX/tee.txt"* ]]; then
    READY=1
    break
  fi
  sleep 0.1
done
t_eq "TE status reports running with the opened path" "1" "$READY"
t_eq "TE status reports visible" "True" "$(json_field "$TMP/out" result.visible)"
vbs "$TMP/rc" --json app call textEditor new
t_eq "legacy TE new rc is 0" "0" "$(rc_of "$TMP/rc")"
t_eq "legacy TE new outcome" "new" "$(json_field "$TMP/out" result.outcome)"
t_true "legacy TE spelling prints the deprecation line" grep -q "deprecated" "$TMP/err"
vbs "$TMP/rc" --json app toggle textEditor
t_eq "TE toggle hid" "hidden" "$(json_field "$TMP/out" result.outcome)"
vbs "$TMP/rc" --json app toggle textEditor
t_eq "TE toggle showed" "shown" "$(json_field "$TMP/out" result.outcome)"
vbs "$TMP/rc" --json app close textEditor
t_eq "TE close rc is 0" "0" "$(rc_of "$TMP/rc")"
t_eq "TE close outcome is closed" "closed" "$(json_field "$TMP/out" result.outcome)"
wait_released org.vibranium.TextEditor || true
vbs "$TMP/rc" --json app close textEditor
t_eq "TE second close rc is 4 (not running)" "4" "$(rc_of "$TMP/rc")"

t_section "canvas: status stopped, open, new, toggle, close"
printf '{"format":"vibranium.canvas","version":1,"shapes":{},"pages":[{"id":"page-1","name":"Page 1","cameras":{}}]}' > "$FIX/drawing.canvas"
vbs "$TMP/rc" --json app call canvas status
t_eq "legacy canvas status rc is 3 when stopped" "3" "$(rc_of "$TMP/rc")"
vbs "$TMP/rc" --json app open canvas "$FIX/drawing.canvas"
t_eq "canvas app open rc is 0" "0" "$(rc_of "$TMP/rc")"
READY=0
for _ in $(seq 1 300); do
  vbs "$TMP/rc" --json app status canvas
  if [[ "$(rc_of "$TMP/rc")" == "0" ]] \
    && [[ "$(json_field "$TMP/out" result.detail 2>/dev/null || true)" == *"path=$FIX/drawing.canvas"* ]]; then
    READY=1
    break
  fi
  sleep 0.1
done
t_eq "canvas status reports running with the opened path" "1" "$READY"
vbs "$TMP/rc" --json app call canvas new
t_eq "legacy canvas new rc is 0" "0" "$(rc_of "$TMP/rc")"
t_eq "legacy canvas new outcome" "new" "$(json_field "$TMP/out" result.outcome)"
vbs "$TMP/rc" --json app toggle canvas
t_eq "canvas toggle hid" "hidden" "$(json_field "$TMP/out" result.outcome)"
vbs "$TMP/rc" --json app toggle canvas
t_eq "canvas toggle showed" "shown" "$(json_field "$TMP/out" result.outcome)"
vbs "$TMP/rc" --json app close canvas
t_eq "canvas close outcome is closed" "closed" "$(json_field "$TMP/out" result.outcome)"
wait_released org.vibranium.Canvas || true
vbs "$TMP/rc" --json app close canvas
t_eq "canvas second close rc is 4 (not running)" "4" "$(rc_of "$TMP/rc")"

t_section "paint: status stopped, open, new, toggle, close"
vbs "$TMP/rc" --json app call paint status
t_eq "legacy paint status rc is 3 when stopped" "3" "$(rc_of "$TMP/rc")"
vbs "$TMP/rc" --json app open paint "$FIX/p.png"
t_eq "paint app open rc is 0" "0" "$(rc_of "$TMP/rc")"
READY=0
for _ in $(seq 1 300); do
  vbs "$TMP/rc" --json app status paint
  if [[ "$(rc_of "$TMP/rc")" == "0" ]] \
    && [[ "$(json_field "$TMP/out" result.detail 2>/dev/null || true)" == *"path=$FIX/p.png"* ]]; then
    READY=1
    break
  fi
  sleep 0.1
done
t_eq "paint status reports running with the opened path" "1" "$READY"
vbs "$TMP/rc" --json app call paint new
t_eq "legacy paint new rc is 0" "0" "$(rc_of "$TMP/rc")"
t_eq "legacy paint new outcome" "new" "$(json_field "$TMP/out" result.outcome)"
vbs "$TMP/rc" --json app toggle paint
t_eq "paint toggle hid" "hidden" "$(json_field "$TMP/out" result.outcome)"
vbs "$TMP/rc" --json app toggle paint
t_eq "paint toggle showed" "shown" "$(json_field "$TMP/out" result.outcome)"
vbs "$TMP/rc" --json app close paint
t_eq "paint close outcome is closed" "closed" "$(json_field "$TMP/out" result.outcome)"
wait_released org.vibranium.Paint || true
vbs "$TMP/rc" --json app close paint
t_eq "paint second close rc is 4 (not running)" "4" "$(rc_of "$TMP/rc")"

t_section "mpdPlayer: status stopped, open, toggle, close (fixture MPD)"
cat > "$FIX/fake-mpd.py" <<'PYEOF'
import socket, sys, threading, time
port = int(sys.argv[1])
srv = socket.socket()
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", port))
srv.listen(16)
def handle(conn):
    f = conn.makefile("rwb", buffering=0)
    f.write(b"OK MPD 0.23.5\n")
    while True:
        line = f.readline()
        if not line:
            return
        f.write(b"OK\n")
def accept_loop():
    while True:
        conn, _ = srv.accept()
        threading.Thread(target=handle, args=(conn,), daemon=True).start()
threading.Thread(target=accept_loop, daemon=True).start()
while True:
    time.sleep(3600)
PYEOF
MPD_PORT=16601
python3 "$FIX/fake-mpd.py" "$MPD_PORT" > "$FIX/fake-mpd.log" 2>&1 &
FAKE_PID=$!
OWN_PIDS+=("$FAKE_PID")
for _ in $(seq 1 50); do
  (exec 3<>/dev/tcp/127.0.0.1/$MPD_PORT) 2>/dev/null && { exec 3<&-; exec 3>&-; break; }
  sleep 0.1
done
printf '{"mpdPlayer":{"host":"127.0.0.1","port":%s}}' "$MPD_PORT" \
  > "$FIX/config/vibranium/settings.json"
# mpd state import happens on first app start through the atomic import;
# seed state.json directly so the worker configures the fixture endpoint.
mkdir -p "$FIX/state/apps/org.vibranium.MpdPlayer"
printf '{"mpdPlayer":{"host":"127.0.0.1","port":%s}}' "$MPD_PORT" \
  > "$FIX/state/apps/org.vibranium.MpdPlayer/state.json"
touch "$FIX/state/apps/org.vibranium.MpdPlayer/imported"
vbs "$TMP/rc" --json app call mpdPlayer status
t_eq "legacy MPD status rc is 3 when stopped" "3" "$(rc_of "$TMP/rc")"
vbs "$TMP/rc" --json app open mpdPlayer
t_eq "MPD app open rc is 0" "0" "$(rc_of "$TMP/rc")"
READY=0
for _ in $(seq 1 200); do
  vbs "$TMP/rc" --json app status mpdPlayer
  if [[ "$(rc_of "$TMP/rc")" == "0" ]] && [[ "$(json_field "$TMP/out" result.visible 2>/dev/null || true)" == "True" ]]; then
    READY=1
    break
  fi
  sleep 0.1
done
t_eq "MPD status reports the window" "1" "$READY"
vbs "$TMP/rc" --json app toggle mpdPlayer
t_eq "MPD toggle hid" "hidden" "$(json_field "$TMP/out" result.outcome)"
vbs "$TMP/rc" --json app toggle mpdPlayer
TOGGLE_OUT="$(json_field "$TMP/out" result.outcome)"
t_true "MPD toggle showed" \
  test "$TOGGLE_OUT" == "shown" -o "$TOGGLE_OUT" == "created"
vbs "$TMP/rc" --json app close mpdPlayer
t_eq "MPD close outcome is closed" "closed" "$(json_field "$TMP/out" result.outcome)"
wait_released org.vibranium.MpdPlayer || true
vbs "$TMP/rc" --json app close mpdPlayer
t_eq "MPD second close rc is 4 (not running)" "4" "$(rc_of "$TMP/rc")"
kill "$FAKE_PID" 2>/dev/null || true

t_section "ytMusic: status stopped, openUri, toggle, close (fake socket backend)"
mkdir -p "$FIX/run/vibranium"
python3 "$TESTS_SHELL_DIR/suites/qml/probes/yt-music-fake-backend.py" \
  "$FIX/run/vibranium/yt-music.sock" > "$FIX/fake-yt.log" 2>&1 &
YT_FAKE_PID=$!
OWN_PIDS+=("$YT_FAKE_PID")
for _ in $(seq 1 50); do
  [[ -S "$FIX/run/vibranium/yt-music.sock" ]] && break
  sleep 0.1
done
vbs "$TMP/rc" --json app call ytMusic status
t_eq "legacy YT status rc is 3 when stopped" "3" "$(rc_of "$TMP/rc")"
vbs "$TMP/rc" --json app open ytMusic "https://music.youtube.com/watch?v=fixtureZul1"
t_eq "YT app open rc is 0" "0" "$(rc_of "$TMP/rc")"
READY=0
for _ in $(seq 1 200); do
  vbs "$TMP/rc" --json app status ytMusic
  if [[ "$(rc_of "$TMP/rc")" == "0" ]] && [[ "$(json_field "$TMP/out" result.visible 2>/dev/null || true)" == "True" ]]; then
    READY=1
    break
  fi
  sleep 0.1
done
t_eq "YT status reports the window" "1" "$READY"
vbs "$TMP/rc" --json app toggle ytMusic
t_eq "YT toggle hid" "hidden" "$(json_field "$TMP/out" result.outcome)"
vbs "$TMP/rc" --json app toggle ytMusic
TOGGLE_OUT="$(json_field "$TMP/out" result.outcome)"
t_true "YT toggle showed" \
  test "$TOGGLE_OUT" == "shown" -o "$TOGGLE_OUT" == "created"
vbs "$TMP/rc" --json app close ytMusic
t_eq "YT close outcome is closed" "closed" "$(json_field "$TMP/out" result.outcome)"
wait_released org.vibranium.YtMusic || true
vbs "$TMP/rc" --json app close ytMusic
t_eq "YT second close rc is 4 (not running)" "4" "$(rc_of "$TMP/rc")"
kill "$YT_FAKE_PID" 2>/dev/null || true

t_section "fileManager: status stopped, open, newWindow, showItems, close"
mkdir -p "$FIX/fmdocs" "$FIX/fmother"
touch "$FIX/fmdocs/a.txt"
vbs "$TMP/rc" --json app call fileManager status
t_eq "legacy FM status rc is 3 when stopped" "3" "$(rc_of "$TMP/rc")"
t_eq "legacy FM status answers running=false" "False" "$(json_field "$TMP/out" result.running)"
vbs "$TMP/rc" --json app open fileManager "$FIX/fmdocs"
t_eq "FM app open rc is 0" "0" "$(rc_of "$TMP/rc")"
READY=0
for _ in $(seq 1 150); do
  vbs "$TMP/rc" --json app status fileManager
  if [[ "$(rc_of "$TMP/rc")" == "0" ]] \
    && [[ "$(json_field "$TMP/out" result.detail 2>/dev/null || true)" == *"path=$FIX/fmdocs"* ]]; then
    READY=1
    break
  fi
  sleep 0.1
done
t_eq "FM status reports running with the opened folder" "1" "$READY"
W_BEFORE="$(json_field "$TMP/out" result.windows)"
vbs "$TMP/rc" --json app call fileManager newWindow "$FIX/fmother"
t_eq "legacy FM newWindow rc is 0" "0" "$(rc_of "$TMP/rc")"
t_eq "legacy FM newWindow outcome" "newWindow" "$(json_field "$TMP/out" result.outcome)"
sleep 1
vbs "$TMP/rc" --json app status fileManager
t_eq "FM newWindow added a window" "$((W_BEFORE + 1))" "$(json_field "$TMP/out" result.windows)"
vbs "$TMP/rc" --json app call fileManager showItems "$FIX/fmdocs/a.txt"
t_eq "legacy FM showItems rc is 0" "0" "$(rc_of "$TMP/rc")"
t_eq "legacy FM showItems outcome" "showItems" "$(json_field "$TMP/out" result.outcome)"
sleep 1
vbs "$TMP/rc" --json app status fileManager
t_eq "FM showItems opened another window on the parent" "$((W_BEFORE + 2))" "$(json_field "$TMP/out" result.windows)"
vbs "$TMP/rc" --json app toggle fileManager
t_eq "FM toggle creates" "created" "$(json_field "$TMP/out" result.outcome)"
vbs "$TMP/rc" --json app close fileManager
t_eq "FM close outcome is closed" "closed" "$(json_field "$TMP/out" result.outcome)"
wait_released org.vibranium.FileManager || true
vbs "$TMP/rc" --json app close fileManager
t_eq "FM second close rc is 4 (not running)" "4" "$(rc_of "$TMP/rc")"

t_section "no flag or env selects a shell route"
export VB_MEDIA_PLAYER=shell
vbs "$TMP/rc" --json app call mediaPlayer status
t_eq "status with VB_MEDIA_PLAYER=shell still answers rc3 stopped" "3" "$(rc_of "$TMP/rc")"
t_eq "status envelope reports running=false" "False" "$(json_field "$TMP/out" result.running)"
unset VB_MEDIA_PLAYER

t_summary
