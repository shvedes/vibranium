#!/bin/bash
# Suite: cli/annotation-contract - Annotation1.
#
# org.vibranium.Annotation1 on the standalone Media Player against
# a private bus: Begin accepts once
# and refuses while live, exactly one Finished per accepted
# request (cancelled after ActivateAction annotateCancel, saved
# after annotateSave with the file written), the source temp is
# deleted at settlement, an ordinary Open does not settle a live
# annotation, a stale cancel settles nothing twice, and SIGTERM
# with a live session deletes the temp (bridge teardown).
#
# Drive seam: ActivateAction("annotateCancel"/"annotateSave") is
# the app's test action (same channel the Settings app's "page"
# action uses); production callers settle through the window's
# own save/close paths, which emit the same Finished.

source "$(dirname "${BASH_SOURCE[0]}")/../../../../../tests/shell/lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../../tests/shell/lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../../tests/shell/lib/nativebuild.sh"

t_init "annotation-contract" "Annotation1: Begin once, Finished once, temp owned, stale ignored"

require_tools bash python3 grep sed awk timeout dbus-daemon busctl ffmpeg

TMP="$(mktemp -d "${TMPDIR:-/tmp}/vb-annotation-contract.XXXXXX")"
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

t_section "scratch world"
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
export VIBRANIUM="$VIBRANIUM_DIR"
export QT_QPA_PLATFORM=offscreen
export QT_FORCE_STDERR_LOGGING=1
unset WAYLAND_DISPLAY

ffmpeg -nostdin -loglevel error -y -f lavfi -i "testsrc2=size=64x48:rate=1:duration=1" \
  -frames:v 1 "$FIX/p.png" || t_block "fixture png failed"
t_ok "fixture prepared" "$FIX"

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

MP_CALL="busctl --user call org.vibranium.MediaPlayer /org/vibranium/MediaPlayer"
begin_anno() {
  # $1 requestId $2 source $3 save
  $MP_CALL org.vibranium.Annotation1 Begin sss "$1" "$2" "$3" 2>/dev/null || true
}
action() {
  $MP_CALL org.freedesktop.Application ActivateAction sava{sv} "$1" 0 0 2>/dev/null || true
}
finished_count() {
  grep -ac '"member":"Finished"' "$1" 2>/dev/null || true
}
finished_payload() {
  # $1 monitor log $2 n-th (1-based) Finished: prints "outcome|path".
  grep -a '"member":"Finished"' "$1" 2>/dev/null | sed -n "$2p" | python3 -c '
import json, sys
doc = json.load(sys.stdin)
data = doc["payload"]["data"]
print(data[1] + "|" + data[2])
'
}

t_section "the app owns the name"
"$APP_BIN" < /dev/null > "$TMP/app.log" 2>&1 &
APP_PID=$!
OWN_PIDS+=("$APP_PID")
OWNED=0
for _ in $(seq 1 100); do
  if busctl --user call org.freedesktop.DBus /org/freedesktop/DBus \
      org.freedesktop.DBus NameHasOwner s org.vibranium.MediaPlayer 2>/dev/null \
      | grep -q "true"; then
    OWNED=1
    break
  fi
  kill -0 "$APP_PID" 2>/dev/null || break
  sleep 0.1
done
t_eq "media player owns its bus name" "1" "$OWNED"

MONITOR="$TMP/monitor.log"
timeout 60 busctl --user --json=short monitor org.vibranium.MediaPlayer \
  > "$MONITOR" 2>&1 &
MON_PID=$!
OWN_PIDS+=("$MON_PID")
sleep 1

t_section "Begin settles exactly once"
cp "$FIX/p.png" "$FIX/crop1.png"
R1="$(begin_anno req-1 "$FIX/crop1.png" "$FIX/annotated1.png")"
t_match "first Begin accepted" '^bs true ""' "$R1"
R2="$(begin_anno req-2 "$FIX/crop1.png" "$FIX/annotated1.png")"
t_match "Begin while one is live refused" 'annotation-busy' "$R2"

# An ordinary Open must not settle the live annotation (M10).
cp "$FIX/p.png" "$FIX/other.png"
busctl --user call org.vibranium.MediaPlayer /org/vibranium/MediaPlayer \
  org.freedesktop.Application Open asa{sv} 1 "file://$FIX/other.png" 0 \
  > /dev/null 2>&1 || true
sleep 1
t_eq "ordinary Open settled nothing" "0" "$(finished_count "$MONITOR")"

action annotateCancel
sleep 1
t_eq "cancel emitted exactly one Finished" "1" "$(finished_count "$MONITOR")"
t_eq "cancelled outcome carries no path" "cancelled|" "$(finished_payload "$MONITOR" 1)"
t_missing "cancel deleted the source temp" "$FIX/crop1.png"

action annotateCancel
sleep 1
t_eq "stale cancel emitted no second Finished" "1" "$(finished_count "$MONITOR")"

t_section "save settlement writes the file"
cp "$FIX/p.png" "$FIX/crop2.png"
RES3="$(begin_anno req-3 "$FIX/crop2.png" "$FIX/annotated3.png")"
t_match "Begin after settlement accepted again" '^bs true ""' "$RES3"
action annotateSave
sleep 2
t_eq "save emitted a second Finished" "2" "$(finished_count "$MONITOR")"
t_eq "saved outcome carries the save path" "saved|$FIX/annotated3.png" "$(finished_payload "$MONITOR" 2)"
t_file "saved annotation file exists" "$FIX/annotated3.png"
t_missing "save deleted the source temp" "$FIX/crop2.png"

t_section "teardown deletes a live temp"
# The save settlement closed the viewer (the accepted close path
# exits the app), so the teardown leg starts a fresh process.
for _ in $(seq 1 50); do
  kill -0 "$APP_PID" 2>/dev/null || break
  sleep 0.1
done
"$APP_BIN" < /dev/null > "$TMP/app2.log" 2>&1 &
APP_PID=$!
OWN_PIDS+=("$APP_PID")
for _ in $(seq 1 100); do
  if busctl --user call org.freedesktop.DBus /org/freedesktop/DBus \
      org.freedesktop.DBus NameHasOwner s org.vibranium.MediaPlayer 2>/dev/null \
      | grep -q "true"; then
    break
  fi
  sleep 0.1
done
cp "$FIX/p.png" "$FIX/crop3.png"
R4="$(begin_anno req-4 "$FIX/crop3.png" "$FIX/annotated4.png")"
t_match "third Begin accepted" '^bs true ""' "$R4"
kill "$APP_PID" 2>/dev/null || true
for _ in $(seq 1 50); do
  kill -0 "$APP_PID" 2>/dev/null || break
  sleep 0.1
done
if kill -0 "$APP_PID" 2>/dev/null; then
  t_no "app exits on SIGTERM" "still running"
  kill -9 "$APP_PID" 2>/dev/null || true
else
  t_ok "app exits on SIGTERM" ""
fi
wait "$APP_PID" 2>/dev/null || true
t_missing "teardown deleted the live temp" "$FIX/crop3.png"

t_summary
