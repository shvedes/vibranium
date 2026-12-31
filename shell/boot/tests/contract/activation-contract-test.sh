#!/bin/bash
# Suite: cli/activation-contract - one launch intent, delivered once,
# for every standalone app on a private dbus-daemon with its own
# activation directory.
#
# Parameterized by app ID (bus name, object path, binary, fixture file,
# Toggle mode, status detail shape). Each app runs the full contract:
#  - warm CLI forwarding: `--toggle` presents one verb; for the window
#    apps it alternates hidden/visible or closes Audio Settings. File Manager
#    adds one window per call. `--graceful-close` never shows a hidden
#    window it closes; the forwarder stays at the binary's load cost.
#  - cold D-Bus activation in server mode (--dbus-activate): Toggle
#    replies "created" and shows; Activate shows; Open opens the URI;
#    an activation with no call exits on its own.
#  - xdg-activation token: XDG_ACTIVATION_TOKEN reaches the owner in
#    platform_data of the single forwarded call.
#  - concurrent cold argv launches settle on one owner, every caller 0.
# File Manager additionally: two Open calls during load give two
# windows; --new-window/--show-items arrive as one ActivateAction.
# Audio Settings additionally: --tab mixer arrives as one ActivateAction.

source "$(dirname "${BASH_SOURCE[0]}")/../../../../tests/shell/lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../tests/shell/lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../tests/shell/lib/nativebuild.sh"

t_init "activation-contract" "single-dispatch activation: warm forward, server mode, token, races"

require_tools bash python3 grep sed awk timeout dbus-daemon dbus-monitor busctl base64

TMP="$(mktemp -d "${TMPDIR:-/tmp}/vb-activation.XXXXXX")"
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
trap_add 'kill_owner; cleanup_pids; rm -rf "$TMP"'

declare -A APP_BUS APP_OBJ APP_TOGGLE APP_DETAIL APP_BIN_BY_ID APP_FIXTURE
APP_IDS_ALL=(media-player text-editor canvas paint file-manager mpd-player yt-music audio-settings)
APP_BUS[media-player]="org.vibranium.MediaPlayer"
APP_BUS[text-editor]="org.vibranium.TextEditor"
APP_BUS[canvas]="org.vibranium.Canvas"
APP_BUS[paint]="org.vibranium.Paint"
APP_BUS[file-manager]="org.vibranium.FileManager"
APP_BUS[mpd-player]="org.vibranium.MpdPlayer"
APP_BUS[yt-music]="org.vibranium.YtMusic"
APP_BUS[audio-settings]="org.vibranium.AudioSettings"
APP_OBJ[media-player]="/org/vibranium/MediaPlayer"
APP_OBJ[text-editor]="/org/vibranium/TextEditor"
APP_OBJ[canvas]="/org/vibranium/Canvas"
APP_OBJ[paint]="/org/vibranium/Paint"
APP_OBJ[file-manager]="/org/vibranium/FileManager"
APP_OBJ[mpd-player]="/org/vibranium/MpdPlayer"
APP_OBJ[yt-music]="/org/vibranium/YtMusic"
APP_OBJ[audio-settings]="/org/vibranium/AudioSettings"
for app in "${APP_IDS_ALL[@]}"; do
  APP_TOGGLE[$app]="hide"
  case "$app" in
    media-player|text-editor|canvas|paint) APP_DETAIL[$app]="path" ;;
    file-manager) APP_TOGGLE[$app]="launch"; APP_DETAIL[$app]="windows" ;;
    audio-settings) APP_TOGGLE[$app]="close"; APP_DETAIL[$app]="none" ;;
    *) APP_DETAIL[$app]="none" ;;
  esac
done

resolve_app_bin() {
  # $1 app, $2 binary env var, $3 artifact-root env var, $4 binary name,
  # $5 component directory.
  local app="$1" env_var="$2" root_var="$3" bin_name="$4" component="$5"
  local bin="${!env_var:-}" root=""
  if [[ -z "$bin" || ! -x "$bin" ]]; then
    root="${!root_var:-}"
    if [[ -n "$root" && -x "$root/bin/$bin_name" ]]; then
      bin="$root/bin/$bin_name"
    fi
  fi
  if [[ -z "${VB_TEST_RUN_ID:-}" && ( -z "$bin" || ! -x "$bin" ) ]]; then
    bin="$VIBRANIUM_DIR/src/apps/$component/build/bin/$bin_name"
  fi
  printf '%s' "$bin"
}

APP_BIN_BY_ID[media-player]="$(resolve_app_bin media-player VB_MEDIA_PLAYER_APP_BIN VB_TEST_ARTIFACT_MEDIA_PLAYER vb-app-media-player media-player)"
APP_BIN_BY_ID[text-editor]="$(resolve_app_bin text-editor VB_TEXT_EDITOR_APP_BIN VB_TEST_ARTIFACT_TEXT_EDITOR vb-app-text-editor text-editor)"
APP_BIN_BY_ID[canvas]="$(resolve_app_bin canvas VB_CANVAS_APP_BIN VB_TEST_ARTIFACT_CANVAS vb-app-canvas canvas)"
APP_BIN_BY_ID[paint]="$(resolve_app_bin paint VB_PAINT_APP_BIN VB_TEST_ARTIFACT_PAINT vb-app-paint paint)"
APP_BIN_BY_ID[file-manager]="$(resolve_app_bin file-manager VB_FILE_MANAGER_APP_BIN VB_TEST_ARTIFACT_FILE_MANAGER vb-app-file-manager file-manager)"
APP_BIN_BY_ID[mpd-player]="$(resolve_app_bin mpd-player VB_MPD_PLAYER_APP_BIN VB_TEST_ARTIFACT_MPD_PLAYER vb-app-mpd-player mpd-player)"
APP_BIN_BY_ID[yt-music]="$(resolve_app_bin yt-music VB_YT_MUSIC_APP_BIN VB_TEST_ARTIFACT_YT_MUSIC vb-app-yt-music yt-music)"
APP_BIN_BY_ID[audio-settings]="$(resolve_app_bin audio-settings VB_AUDIO_SETTINGS_APP_BIN VB_TEST_ARTIFACT_AUDIO_SETTINGS vb-app-audio-settings audio-settings)"

t_section "the app artifacts"
for app in "${APP_IDS_ALL[@]}"; do
  bin="${APP_BIN_BY_ID[$app]}"
  if [[ -n ${VB_TEST_RUN_ID:-} ]]; then
    if [[ -z "$bin" || ! -x "$bin" ]]; then
      t_block "$app app artifact unset under runner"
    fi
  else
    [[ -n "$bin" && -x "$bin" ]] || t_block "no in-tree $app build at $bin"
  fi
  t_ok "$app app artifact is prepared" "$bin"
done

t_section "private world and bus"
FIX="$TMP/world"
mkdir -p "$FIX/home" "$FIX/config/vibranium" "$FIX/run" "$FIX/run/vibranium" "$FIX/state" "$FIX/cache" "$FIX/services"
chmod 700 "$FIX/run" "$FIX/run/vibranium"
printf '{}\n' > "$FIX/config/vibranium/settings.json"
PNG_B64='iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII='
for app in "${APP_IDS_ALL[@]}"; do
  dir="$FIX/fixtures/$app"
  mkdir -p "$dir"
  case "$app" in
    media-player)
      fixture="$dir/media-player.png"
      printf '%s' "$PNG_B64" | base64 -d > "$fixture" ;;
    text-editor)
      fixture="$dir/text-editor.txt"
      printf 'alpha\nbeta\ngamma\n' > "$fixture" ;;
    canvas)
      fixture="$dir/canvas.canvas"
      printf '{"format":"vibranium.canvas","version":1,"shapes":{},"pages":[{"id":"page-1","name":"Page 1","cameras":{}}]}' > "$fixture" ;;
    paint)
      fixture="$dir/paint.png"
      printf '%s' "$PNG_B64" | base64 -d > "$fixture" ;;
    file-manager)
      fixture="$dir/file-manager.txt"
      printf 'item\n' > "$fixture" ;;
    *)
      fixture="$dir/$app.txt"
      printf 'fixture\n' > "$fixture" ;;
  esac
  APP_FIXTURE[$app]="$fixture"
  printf '[D-BUS Service]\nName=%s\nExec=%s --dbus-activate\n' \
    "${APP_BUS[$app]}" "${APP_BIN_BY_ID[$app]}" > "$FIX/services/${APP_BUS[$app]}.service"
done
export HOME="$FIX/home" XDG_CONFIG_HOME="$FIX/config" XDG_CACHE_HOME="$FIX/cache"
export XDG_DATA_HOME="$FIX/data" XDG_RUNTIME_DIR="$FIX/run" VIBRANIUM_RUNTIME="$FIX/run/vibranium"
export VIBRANIUM_STATE="$FIX/state" VIBRANIUM_CACHE="$FIX/cache" VIBRANIUM="$VIBRANIUM_DIR"
export QT_QPA_PLATFORM=offscreen QT_FORCE_STDERR_LOGGING=1 VB_HOST_NO_JOURNAL=1
unset WAYLAND_DISPLAY XDG_ACTIVATION_TOKEN DESKTOP_STARTUP_ID

cat > "$FIX/bus.conf" <<EOF
<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <type>session</type>
  <listen>unix:path=$FIX/bus</listen>
  <servicedir>$FIX/services</servicedir>
  <policy context="default">
    <allow send_destination="*" eavesdrop="true"/>
    <allow eavesdrop="true"/>
    <allow own="*"/>
  </policy>
</busconfig>
EOF
export DBUS_SESSION_BUS_ADDRESS="unix:path=$FIX/bus"
dbus-daemon --config-file="$FIX/bus.conf" --nofork --nopidfile >"$TMP/bus.log" 2>&1 &
OWN_PIDS+=("$!")
for _ in $(seq 1 100); do [[ -S "$FIX/bus" ]] && break; sleep 0.05; done
t_true "private bus is up" test -S "$FIX/bus"

BUS=""
OBJ=""
APP_BIN=""
owner_pid() {
  busctl --user --auto-start=no call org.freedesktop.DBus /org/freedesktop/DBus \
    org.freedesktop.DBus GetConnectionUnixProcessID s "$BUS" 2>/dev/null | awk '{print $2}'
}
status_field() {
  busctl --user --auto-start=no --json=short call "$BUS" "$OBJ" org.vibranium.AppControl1 Status \
    2>/dev/null | python3 -c 'import json,sys; d=json.loads(json.load(sys.stdin)["data"][0]); print(d[sys.argv[1]])' "$1" 2>/dev/null
}
status_snapshot() {
  printf '%s|%s|%s' "$(status_field visible)" "$(status_field windows)" "$(status_field detail)"
}
wait_owner() {
  for _ in $(seq 1 200); do [[ -n "$(owner_pid)" ]] && return 0; sleep 0.05; done
  return 1
}
wait_gone() {
  for _ in $(seq 1 ${1:-200}); do [[ -z "$(owner_pid)" ]] && return 0; sleep 0.05; done
  return 1
}
wait_field() {
  # $1 field, $2 expected value
  for _ in $(seq 1 ${3:-200}); do [[ "$(status_field "$1")" == "$2" ]] && return 0; sleep 0.05; done
  return 1
}
wait_windows() {
  local expected="$1"
  for _ in $(seq 1 200); do [[ "$(status_field windows)" == "$expected" ]] && return 0; sleep 0.05; done
  return 1
}
wait_detail_contains() {
  local needle="$1"
  for _ in $(seq 1 200); do
    [[ "$(status_field detail)" == *"$needle"* ]] && return 0
    sleep 0.05
  done
  return 1
}
kill_owner() {
  local pid
  [[ -n "$BUS" ]] || return 0
  pid="$(owner_pid)"
  [[ -n "$pid" ]] && kill "$pid" 2>/dev/null
  wait_gone 100 || true
}
app() { timeout 30 "$APP_BIN" "$@" < /dev/null; }

measure() {
  python3 -I - "$@" <<'PY'
import resource, subprocess, sys, time
t = time.monotonic(); subprocess.run(sys.argv[1:], stdin=subprocess.DEVNULL, capture_output=True)
print("%d %d" % ((time.monotonic() - t) * 1000, resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss // 1024))
PY
}

uri_of() {
  python3 -c 'import pathlib,sys; print(pathlib.Path(sys.argv[1]).as_uri())' "$1"
}

close_never_shows() {
  # $1 tag: close a hidden running owner while sampling Status.
  local tag="$1" log="$TMP/$tag-close-none.log"
  ( for _ in $(seq 1 60); do status_field visible; sleep 0.02; done ) \
    >"$TMP/$tag-close-watch.log" 2>/dev/null &
  local watch=$!
  app --graceful-close >"$log" 2>&1
  t_eq "$tag warm --graceful-close exits 0" "0" "$?"
  t_contains "$tag warm --graceful-close reports the outcome" "KV graceful_close=closed" "$(cat "$log")"
  wait "$watch" 2>/dev/null || true
  t_not_contains "$tag the closing app was never shown" "True" "$(cat "$TMP/$tag-close-watch.log")"
  t_true "$tag the owner exits after a clean close" wait_gone
}

run_contract() {
  local app="$1"
  BUS="${APP_BUS[$app]}"
  OBJ="${APP_OBJ[$app]}"
  APP_BIN="${APP_BIN_BY_ID[$app]}"
  local toggle_mode="${APP_TOGGLE[$app]}" detail_kind="${APP_DETAIL[$app]}"
  local fixture="${APP_FIXTURE[$app]}" fixture_name uri before
  fixture_name="$(basename "$fixture")"
  uri="$(uri_of "$fixture")"
  rm -rf "$FIX/state/apps/$BUS"
  kill_owner || true

  t_section "$app: warm CLI forwarding delivers the actual verb once"
  app >"$TMP/$app-owner.log" 2>&1 &
  OWN_PIDS+=("$!")
  t_true "$app argv launch owns the name" wait_owner
  t_true "$app argv launch is visible" wait_field visible True
  local owner
  owner="$(owner_pid)"

  if [[ "$toggle_mode" == "hide" ]]; then
    app --toggle >"$TMP/$app-t1.log" 2>&1
    t_eq "$app warm --toggle exits 0" "0" "$?"
    t_true "$app warm --toggle hides the visible app" wait_field visible False
    app --toggle >"$TMP/$app-t2.log" 2>&1
    t_eq "$app second warm --toggle exits 0" "0" "$?"
    t_true "$app second warm --toggle shows the hidden app" wait_field visible True
    app --toggle >/dev/null 2>&1
    t_true "$app third warm --toggle hides it again" wait_field visible False
  elif [[ "$toggle_mode" == "close" ]]; then
    app --toggle >"$TMP/$app-t1.log" 2>&1
    t_eq "$app warm --toggle exits 0" "0" "$?"
    t_true "$app warm --toggle releases the owner" wait_gone
    "$APP_BIN" --dbus-activate >"$TMP/$app-toggle-owner.log" 2>&1 &
    OWN_PIDS+=("$!")
    t_true "$app hidden server-mode owner is ready for forwarding" wait_owner
    owner="$(owner_pid)"
    t_eq "$app forwarding owner starts hidden" "False" "$(status_field visible)"
  else
    local base_windows
    base_windows="$(status_field windows)"
    for n in 1 2 3; do
      app --toggle >"$TMP/$app-t$n.log" 2>&1
      t_eq "$app warm --toggle $n exits 0" "0" "$?"
      t_true "$app warm --toggle $n adds one window" wait_windows "$((base_windows + n))"
    done
    t_true "$app warm toggle leaves the app visible" wait_field visible True
  fi
  t_eq "$app warm forwards never replace the owner" "$owner" "$(owner_pid)"

  # Forwarder footprint: the binary's own load cost (--probe returns before
  # any Qt object) plus at most 10 MiB, i.e. no GUI connection and no engine.
  before="$(status_snapshot)"
  timeout 60 "$APP_BIN" --probe >"$TMP/$app-probe-load.log" 2>&1
  t_eq "$app --probe exits 0" "0" "$?"
  sleep 0.3
  t_eq "$app --probe against a running owner forwards nothing" "$before" "$(status_snapshot)"
  mkdir -p "$TMP/precompile-root-$app"
  timeout 60 "$APP_BIN" --vb-precompile "$TMP/precompile-root-$app" >"$TMP/$app-precompile.log" 2>&1
  t_eq "$app --vb-precompile exits 0" "0" "$?"
  sleep 0.3
  t_eq "$app --vb-precompile roots are not forwarded" "$before" "$(status_snapshot)"

  local load_ms load_mib fwd_ms fwd_mib
  read -r load_ms load_mib < <(measure "$APP_BIN" --probe)
  read -r fwd_ms fwd_mib < <(measure "$APP_BIN" --toggle)
  t_true "$app a warm forward stays within load cost + 10 MiB (load ${load_mib} MiB, forward ${fwd_mib} MiB)" \
    test "$fwd_mib" -le $((load_mib + 10))
  t_note "$app forward ${fwd_ms} ms / ${fwd_mib} MiB peak; load ${load_ms} ms / ${load_mib} MiB peak"
  if [[ "$toggle_mode" == "hide" ]]; then
    t_true "$app the measured toggle showed the app" wait_field visible True
    app --toggle >/dev/null 2>&1
    t_true "$app the app is hidden before the close check" wait_field visible False
    close_never_shows "$app"
  elif [[ "$toggle_mode" == "close" ]]; then
    t_true "$app the measured toggle showed the app" wait_field visible True
    t_eq "$app the measured toggle used the waiting owner" "$owner" "$(owner_pid)"
    app --toggle >"$TMP/$app-close-toggle.log" 2>&1
    t_eq "$app the closing toggle exits 0" "0" "$?"
    t_true "$app the owner exits after the closing toggle" wait_gone
  else
    t_true "$app the measured toggle added a window" wait_windows "$((base_windows + 4))"
    app --graceful-close >"$TMP/$app-close-visible.log" 2>&1
    t_eq "$app warm --graceful-close exits 0" "0" "$?"
    t_contains "$app warm --graceful-close reports the outcome" "KV graceful_close=closed" \
      "$(cat "$TMP/$app-close-visible.log")"
    t_true "$app the owner exits after a clean close" wait_gone

    # Open a hidden server-mode owner and close it: the close must never
    # present a window while it runs.
    "$APP_BIN" --dbus-activate >"$TMP/$app-hidden-owner.log" 2>&1 &
    OWN_PIDS+=("$!")
    t_true "$app hidden server-mode owner owns the name" wait_owner
    t_eq "$app hidden server-mode owner starts hidden" "False" "$(status_field visible)"
    close_never_shows "$app"
  fi
  app --graceful-close >"$TMP/$app-close-none.log" 2>&1
  t_eq "$app --graceful-close with nothing running exits 0" "0" "$?"
  t_empty "$app --graceful-close with nothing running starts nothing" "$(owner_pid)"

  t_section "$app: cold D-Bus activation runs in server mode"
  local reply
  reply="$(busctl --user call "$BUS" "$OBJ" org.vibranium.AppControl1 Toggle 2>&1)"
  t_eq "$app cold Toggle replies created" 's "created"' "$reply"
  t_true "$app cold Toggle shows the window" wait_field visible True
  busctl --user --auto-start=no call "$BUS" "$OBJ" org.vibranium.AppControl1 GracefulClose >/dev/null 2>&1
  t_true "$app closed after cold Toggle" wait_gone

  busctl --user call "$BUS" "$OBJ" org.freedesktop.Application Activate 'a{sv}' 0 >/dev/null 2>&1
  t_true "$app cold Activate shows the window" wait_field visible True
  busctl --user --auto-start=no call "$BUS" "$OBJ" org.vibranium.AppControl1 GracefulClose >/dev/null 2>&1
  t_true "$app closed after cold Activate" wait_gone

  busctl --user call "$BUS" "$OBJ" org.freedesktop.Application Open 'asa{sv}' 1 "$uri" 0 >/dev/null 2>&1
  t_true "$app cold Open shows the window" wait_field visible True
  case "$detail_kind" in
    path)
      # The window becomes visible before the pending open request binds
      # the document, so poll the status detail rather than sampling once.
      t_true "$app cold Open targets the URI" wait_detail_contains "$fixture_name" ;;
    windows)
      t_true "$app cold Open opened a window" test "$(status_field windows)" -ge 1 ;;
  esac
  busctl --user --auto-start=no call "$BUS" "$OBJ" org.vibranium.AppControl1 GracefulClose >/dev/null 2>&1
  t_true "$app closed after cold Open" wait_gone

  # An activation that never delivers a call (here: StartServiceByName)
  # must not leave an idle process behind.
  busctl --user call org.freedesktop.DBus /org/freedesktop/DBus org.freedesktop.DBus \
    StartServiceByName su "$BUS" 0 >/dev/null 2>&1
  t_true "$app bare activation owns the name" wait_owner
  t_eq "$app bare activation shows nothing" "False" "$(status_field visible)"
  t_true "$app bare activation exits within 15 s" wait_gone 300

  t_section "$app: activation token passthrough"
  app >"$TMP/$app-token-owner.log" 2>&1 &
  OWN_PIDS+=("$!")
  t_true "$app owner for the token check" wait_owner
  t_true "$app owner visible for the token check" wait_field visible True
  dbus-monitor --session "type='method_call',interface='org.freedesktop.Application'" \
    >"$TMP/$app-monitor.log" 2>&1 &
  local mon=$!
  OWN_PIDS+=("$mon")
  sleep 0.3
  XDG_ACTIVATION_TOKEN=tok-vb-123 app "$fixture" >/dev/null 2>&1
  t_eq "$app warm Open with a token exits 0" "0" "$?"
  sleep 0.3
  kill "$mon" 2>/dev/null || true
  t_eq "$app exactly one Application call was forwarded" "1" \
    "$(grep -c 'member=\(Open\|Activate\)' "$TMP/$app-monitor.log")"
  t_contains "$app the forwarded call is Open" "member=Open" "$(cat "$TMP/$app-monitor.log")"
  t_contains "$app platform_data carries the activation token" "tok-vb-123" \
    "$(cat "$TMP/$app-monitor.log")"
  kill_owner

  t_section "$app: concurrent cold launches settle on one owner"
  local race_fail=0 race_why="" round n pids running exited_ok rc pid seen detail
  local race_ext="${fixture##*.}"
  for round in $(seq 1 8); do
    pids=()
    for n in 1 2 3; do
      cp "$fixture" "$TMP/race-$n.$race_ext"
      app "$TMP/race-$n.$race_ext" >"$TMP/$app-race-$round-$n.log" 2>&1 &
      pids+=("$!")
    done
    OWN_PIDS+=("${pids[@]}")
    wait_owner || { race_fail=1; race_why+="r$round:no-owner "; }
    for _ in $(seq 1 200); do
      running=$(for pid in "${pids[@]}"; do kill -0 "$pid" 2>/dev/null && echo "$pid"; done | wc -l)
      ((running <= 1)) && break
      sleep 0.05
    done
    exited_ok=0
    for pid in "${pids[@]}"; do
      if ! kill -0 "$pid" 2>/dev/null; then
        wait "$pid"; rc=$?
        if ((rc == 0)); then exited_ok=$((exited_ok + 1)); else race_why+="r$round:rc=$rc "; fi
      fi
    done
    [[ "$running" == 1 && "$exited_ok" == 2 ]] \
      || { race_fail=1; race_why+="r$round:running=$running,ok=$exited_ok "; }
    seen=0
    for _ in $(seq 1 200); do
      case "$detail_kind" in
        path)
          detail="$(status_field detail)"
          [[ "$detail" == *race-* ]] && { seen=1; break; } ;;
        windows)
          if [[ "$(status_field visible)" == "True" && "$(status_field windows)" =~ ^[1-9][0-9]*$ ]]; then
            seen=1; break
          fi ;;
        *)
          [[ "$(status_field visible)" == "True" ]] && { seen=1; break; } ;;
      esac
      sleep 0.05
    done
    if ((!seen)); then
      race_fail=1
      race_why+="r$round:status=$(status_snapshot) "
    fi
    kill_owner
  done
  [[ -n "$race_why" ]] && t_note "$app race: $race_why"
  t_eq "$app 8 rounds of 3 concurrent launches: one owner, two clean forwards each" "0" "$race_fail"

  if [[ "$app" == "file-manager" ]]; then
    run_file_manager_special
  elif [[ "$app" == "audio-settings" ]]; then
    run_audio_special
  fi
}

run_file_manager_special() {
  local app="file-manager"
  BUS="${APP_BUS[$app]}"
  OBJ="${APP_OBJ[$app]}"
  APP_BIN="${APP_BIN_BY_ID[$app]}"
  local dir="$FIX/fixtures/$app"
  local f1="$dir/one.txt" f2="$dir/two.txt" u1 u2 p1 p2 rc1=0 rc2=0 mon
  : > "$f1"
  : > "$f2"
  u1="$(uri_of "$f1")"
  u2="$(uri_of "$f2")"
  kill_owner || true

  t_section "file-manager: two Open calls during load give two windows"
  busctl --user call "$BUS" "$OBJ" org.freedesktop.Application Open 'asa{sv}' 1 "$u1" 0 \
    >"$TMP/fm-open1.log" 2>&1 &
  p1=$!
  busctl --user call "$BUS" "$OBJ" org.freedesktop.Application Open 'asa{sv}' 1 "$u2" 0 \
    >"$TMP/fm-open2.log" 2>&1 &
  p2=$!
  wait "$p1" || rc1=$?
  wait "$p2" || rc2=$?
  t_eq "file-manager first Open exits 0" "0" "$rc1"
  t_eq "file-manager second Open exits 0" "0" "$rc2"
  t_true "file-manager two Open calls during load give two windows" wait_windows 2
  t_true "file-manager owner is visible after two Opens" wait_field visible True
  busctl --user --auto-start=no call "$BUS" "$OBJ" org.vibranium.AppControl1 GracefulClose >/dev/null 2>&1
  t_true "file-manager owner exits after closing both windows" wait_gone

  t_section "file-manager: --new-window/--show-items arrive as one ActivateAction"
  "$APP_BIN" --dbus-activate >"$TMP/fm-action-owner.log" 2>&1 &
  OWN_PIDS+=("$!")
  t_true "file-manager hidden owner for action forwarding" wait_owner
  t_eq "file-manager hidden server owner starts hidden" "False" "$(status_field visible)"

  dbus-monitor --session "type='method_call',interface='org.freedesktop.Application'" \
    >"$TMP/fm-new-window.monitor" 2>&1 &
  mon=$!
  OWN_PIDS+=("$mon")
  sleep 0.3
  app --new-window "$u1" >/dev/null 2>&1
  t_eq "file-manager --new-window exits 0" "0" "$?"
  sleep 0.3
  kill "$mon" 2>/dev/null || true
  t_eq "file-manager --new-window sends exactly one ActivateAction" "1" \
    "$(grep -c 'member=ActivateAction' "$TMP/fm-new-window.monitor")"
  t_contains "file-manager --new-window action name" 'string "newWindow"' \
    "$(cat "$TMP/fm-new-window.monitor")"
  t_contains "file-manager --new-window carries the file URI" "one.txt" \
    "$(cat "$TMP/fm-new-window.monitor")"
  t_true "file-manager --new-window opens one window" wait_windows 1
  t_true "file-manager --new-window presents the window" wait_field visible True

  dbus-monitor --session "type='method_call',interface='org.freedesktop.Application'" \
    >"$TMP/fm-show-items.monitor" 2>&1 &
  mon=$!
  OWN_PIDS+=("$mon")
  sleep 0.3
  app --show-items "$u1" >/dev/null 2>&1
  t_eq "file-manager --show-items exits 0" "0" "$?"
  sleep 0.3
  kill "$mon" 2>/dev/null || true
  t_eq "file-manager --show-items sends exactly one ActivateAction" "1" \
    "$(grep -c 'member=ActivateAction' "$TMP/fm-show-items.monitor")"
  t_contains "file-manager --show-items action name" 'string "showItems"' \
    "$(cat "$TMP/fm-show-items.monitor")"
  t_contains "file-manager --show-items carries the file URI" "one.txt" \
    "$(cat "$TMP/fm-show-items.monitor")"
  t_true "file-manager --show-items opens one more window" wait_windows 2
  app --graceful-close >"$TMP/fm-close-actions.log" 2>&1
  t_eq "file-manager --graceful-close exits 0" "0" "$?"
  t_contains "file-manager --graceful-close reports the outcome" "KV graceful_close=closed" \
    "$(cat "$TMP/fm-close-actions.log")"
  t_true "file-manager owner exits after closing action windows" wait_gone
}

run_audio_special() {
  local app="audio-settings"
  BUS="${APP_BUS[$app]}"
  OBJ="${APP_OBJ[$app]}"
  APP_BIN="${APP_BIN_BY_ID[$app]}"
  local mon
  kill_owner || true

  t_section "audio-settings: --tab mixer arrives as one ActivateAction"
  "$APP_BIN" --dbus-activate >"$TMP/audio-tab-owner.log" 2>&1 &
  OWN_PIDS+=("$!")
  t_true "audio-settings hidden owner for tab forwarding" wait_owner
  t_eq "audio-settings --dbus-activate starts hidden" "False" "$(status_field visible)"
  dbus-monitor --session "type='method_call',interface='org.freedesktop.Application'" \
    >"$TMP/audio-tab.monitor" 2>&1 &
  mon=$!
  OWN_PIDS+=("$mon")
  sleep 0.3
  app --tab mixer >/dev/null 2>&1
  t_eq "audio-settings --tab mixer exits 0" "0" "$?"
  sleep 0.3
  kill "$mon" 2>/dev/null || true
  t_eq "audio-settings --tab mixer sends exactly one ActivateAction" "1" \
    "$(grep -c 'member=ActivateAction' "$TMP/audio-tab.monitor")"
  t_contains "audio-settings --tab action name" 'string "tab"' \
    "$(cat "$TMP/audio-tab.monitor")"
  t_contains "audio-settings --tab mixer parameter" 'string "mixer"' \
    "$(cat "$TMP/audio-tab.monitor")"
  busctl --user --auto-start=no call "$BUS" "$OBJ" org.vibranium.AppControl1 GracefulClose >/dev/null 2>&1
  t_true "audio-settings closes after --tab check" wait_gone

  t_section "audio-settings: --tab equalizer opens the requested tab"
  "$APP_BIN" --dbus-activate >"$TMP/audio-tab-valid-owner.log" 2>&1 &
  OWN_PIDS+=("$!")
  t_true "audio-settings hidden owner for valid tab" wait_owner
  t_eq "audio-settings valid-tab owner starts hidden" "False" "$(status_field visible)"
  app --tab equalizer >/dev/null 2>&1
  t_eq "audio-settings --tab equalizer exits 0" "0" "$?"
  t_true "audio-settings --tab equalizer shows the window" wait_field visible True
  t_true "audio-settings --tab equalizer selects the equalizer tab" wait_detail_contains "equalizer "
  busctl --user --auto-start=no call "$BUS" "$OBJ" org.vibranium.AppControl1 GracefulClose >/dev/null 2>&1
  t_true "audio-settings closes after valid tab check" wait_gone

  t_section "audio-settings: --new arrives as one ActivateAction"
  "$APP_BIN" --dbus-activate >"$TMP/audio-new-owner.log" 2>&1 &
  OWN_PIDS+=("$!")
  t_true "audio-settings hidden owner for --new" wait_owner
  t_eq "audio-settings hidden owner starts hidden" "False" "$(status_field visible)"
  dbus-monitor --session "type='method_call',interface='org.freedesktop.Application'" \
    >"$TMP/audio-new.monitor" 2>&1 &
  mon=$!
  OWN_PIDS+=("$mon")
  sleep 0.3
  app --new >/dev/null 2>&1
  t_eq "audio-settings --new exits 0" "0" "$?"
  sleep 0.3
  kill "$mon" 2>/dev/null || true
  t_eq "audio-settings --new sends exactly one ActivateAction" "1" \
    "$(grep -c 'member=ActivateAction' "$TMP/audio-new.monitor")"
  t_contains "audio-settings --new action name" 'string "new"' \
    "$(cat "$TMP/audio-new.monitor")"
  t_true "audio-settings --new shows the window" wait_field visible True
  t_true "audio-settings --new selects the apps tab" wait_detail_contains "apps "
  busctl --user --auto-start=no call "$BUS" "$OBJ" org.vibranium.AppControl1 GracefulClose >/dev/null 2>&1
  t_true "audio-settings closes after --new check" wait_gone
}

RUN_APPS=("${APP_IDS_ALL[@]}")
if [[ -n "${VB_ACTIVATION_APP:-}" ]]; then
  RUN_APPS=("$VB_ACTIVATION_APP")
fi
for app in "${RUN_APPS[@]}"; do
  run_contract "$app"
done

if [[ -n "${VB_ACTIVATION_APP:-}" && "$VB_ACTIVATION_APP" != "media-player" ]]; then
  t_summary
  exit $?
fi

BUS="${APP_BUS[media-player]}"
OBJ="${APP_OBJ[media-player]}"
APP_BIN="${APP_BIN_BY_ID[media-player]}"
kill_owner || true

t_section "presentation state machine: rapid intent races"
kill_owner || true
STRESS_RC=0
python3 - "$APP_BIN" "$TMP" >"$TMP/stress.log" 2>&1 <<'PY' || STRESS_RC=$?
import json
import os
import pathlib
import random
import subprocess
import sys
import threading
import time

from gi.repository import Gio, GLib

APP_BIN, TMP = sys.argv[1], sys.argv[2]
BUS = "org.vibranium.MediaPlayer"
OBJ = "/org/vibranium/MediaPlayer"
CTL = "org.vibranium.AppControl1"
APP_IFACE = "org.freedesktop.Application"
DBUS = "org.freedesktop.DBus"
DBUS_OBJ = "/org/freedesktop/DBus"
CONN = Gio.bus_get_sync(Gio.BusType.SESSION, None)


def raw_call(conn, dest, path, iface, method, params=None, reply="(s)", timeout=5000):
    return conn.call_sync(dest, path, iface, method, params,
                          GLib.VariantType.new(reply),
                          Gio.DBusCallFlags.NO_AUTO_START, timeout, None)


def app_call(method, params=None):
    return raw_call(CONN, BUS, OBJ, CTL, method, params).unpack()[0]


def open_uri(uri):
    raw_call(CONN, BUS, OBJ, APP_IFACE, "Open",
             GLib.Variant("(asa{sv})", ([uri], {})), "()")


def name_has_owner():
    return raw_call(CONN, DBUS, DBUS_OBJ, DBUS, "NameHasOwner",
                    GLib.Variant("(s)", (BUS,)), "(b)", 300).unpack()[0]


def wait_no_owner(timeout=5.0):
    deadline = time.monotonic() + timeout
    while name_has_owner():
        if time.monotonic() >= deadline:
            raise RuntimeError("owner did not release the name")
        time.sleep(0.002)


def start_owner():
    wait_no_owner()
    proc = subprocess.Popen([APP_BIN, "--dbus-activate"],
                            stdin=subprocess.DEVNULL,
                            stdout=subprocess.DEVNULL,
                            stderr=subprocess.DEVNULL)
    deadline = time.monotonic() + 10.0
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            raise RuntimeError("owner exited before claiming the name: %s" % proc.returncode)
        if name_has_owner():
            return proc
        time.sleep(0.002)
    proc.kill()
    proc.wait()
    raise RuntimeError("owner did not claim the name")


def stop_owner(proc, graceful=False):
    if proc is None:
        return None
    if proc.poll() is None:
        if graceful:
            try:
                proc.wait(timeout=5.0)
            except subprocess.TimeoutExpired:
                pass
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=5.0)
    try:
        wait_no_owner()
    except RuntimeError:
        pass
    return proc.returncode

class Poller(threading.Thread):
    def __init__(self):
        super().__init__(daemon=True)
        self.lock = threading.Lock()
        self.epoch = 0
        self.active = False
        self.visible_any = False
        self.windows_any = False
        self.samples = 0
        self.errors = 0
        self.stop_event = threading.Event()

    def begin(self):
        with self.lock:
            self.epoch += 1
            self.active = True
            self.visible_any = False
            self.windows_any = False
            self.samples = 0
            self.errors = 0
        time.sleep(0.003)  # let the poller take an initial Status sample

    def end(self):
        with self.lock:
            self.active = False
            self.epoch += 1
            return self.visible_any, self.windows_any, self.samples, self.errors

    def run(self):
        conn = Gio.bus_get_sync(Gio.BusType.SESSION, None)
        while not self.stop_event.is_set():
            with self.lock:
                if not self.active:
                    self.stop_event.wait(0.002)
                    continue
                epoch = self.epoch
            try:
                res = conn.call_sync(BUS, OBJ, CTL, "Status", None,
                                     GLib.VariantType.new("(s)"),
                                     Gio.DBusCallFlags.NO_AUTO_START, 500, None)
                doc = json.loads(res.unpack()[0])
                with self.lock:
                    if self.active and self.epoch == epoch:
                        self.samples += 1
                        if doc.get("visible") is True:
                            self.visible_any = True
                        if int(doc.get("windows") or 0) > 0:
                            self.windows_any = True
            except Exception:
                with self.lock:
                    if self.active and self.epoch == epoch:
                        self.errors += 1
            time.sleep(0.0005)


POLLER = Poller()
POLLER.start()


def scenario_toggle_toggle(gap):
    proc = start_owner()
    try:
        POLLER.begin()
        first = app_call("Toggle")
        time.sleep(gap)
        second = app_call("Toggle")
        time.sleep(0.025)
        visible_any, _, samples, _ = POLLER.end()
        status = json.loads(app_call("Status"))
        ok = (first == "created" and second == "hidden"
              and status.get("visible") is False
              and status.get("intent") == "hidden"
              and visible_any is False
              and samples > 0)
        return ok, {"first": first, "second": second,
                    "visible": status.get("visible"),
                    "intent": status.get("intent"),
                    "samples": samples, "visible_any": visible_any}
    finally:
        stop_owner(proc)


def scenario_toggle_close(gap):
    proc = start_owner()
    try:
        POLLER.begin()
        app_call("Toggle")
        time.sleep(gap)
        reply = app_call("GracefulClose")
        try:
            rc = proc.wait(timeout=5.0)
        except subprocess.TimeoutExpired:
            rc = None
        _, windows_any, samples, _ = POLLER.end()
        ok = (reply == "closed" and rc == 0
              and windows_any is False and samples > 0)
        return ok, {"reply": reply, "rc": rc, "samples": samples,
                    "windows_any": windows_any}
    finally:
        stop_owner(proc, graceful=True)


def status_path(doc):
    detail = str(doc.get("detail", ""))
    if "path=" not in detail:
        return ""
    return detail.split("path=", 1)[1].split(" ", 1)[0]


def scenario_open_open(gap, path_a, path_b):
    proc = start_owner()
    try:
        uri_a = pathlib.Path(path_a).as_uri()
        uri_b = pathlib.Path(path_b).as_uri()
        open_uri(uri_a)
        time.sleep(gap)
        open_uri(uri_b)
        deadline = time.monotonic() + 10.0
        doc = {}
        while time.monotonic() < deadline:
            try:
                doc = json.loads(app_call("Status"))
                if (doc.get("visible") is True
                        and status_path(doc) == path_b):
                    break
            except Exception:
                pass
            time.sleep(0.005)
        got = status_path(doc)
        ok = doc.get("visible") is True and got == path_b
        return ok, {"visible": doc.get("visible"), "path": got}
    finally:
        try:
            app_call("GracefulClose")
        except Exception:
            pass
        stop_owner(proc, graceful=True)


path_a = os.path.join(TMP, "a2-open-a.txt")
path_b = os.path.join(TMP, "a2-open-b.txt")
for p in (path_a, path_b):
    with open(p, "w"):
        pass

base_ok = True
for name, fn, args in (
    ("toggle-toggle", scenario_toggle_toggle, (0.005,)),
    ("toggle-close", scenario_toggle_close, (0.005,)),
    ("open-open", scenario_open_open, (0.005, path_a, path_b)),
):
    try:
        ok, info = fn(*args)
    except Exception as exc:
        ok, info = False, {"error": str(exc)}
    if not ok:
        base_ok = False
    print("stress base %s: %s %s" % (name, "PASS" if ok else "FAIL", info))

seed = int(os.environ.get("VB_STRESS_SEED", "20261231")); print("stress seed=%d" % seed)
rng = random.Random(seed)
repeat_ok = True
min_gap = 1.0
max_gap = 0.0
open_b_count = 0
for i in range(200):
    for name, fn, extra in (
        ("toggle-toggle", scenario_toggle_toggle, ()),
        ("toggle-close", scenario_toggle_close, ()),
        ("open-open", scenario_open_open, (path_a, path_b)),
    ):
        gap = rng.uniform(0.0, 0.05)
        min_gap = min(min_gap, gap)
        max_gap = max(max_gap, gap)
        try:
            ok, info = fn(gap, *extra)
        except Exception as exc:
            ok, info = False, {"error": str(exc)}
        if name == "open-open" and ok:
            open_b_count += 1
        if not ok:
            repeat_ok = False
            print("stress repeat FAIL iteration=%d scenario=%s gap=%.4f %s"
                  % (i + 1, name, gap, info))
            break
    if not repeat_ok:
        break

print("stress randomized: iterations=%d gaps=%.4f..%.4f open_path_b=%d repeat_ok=%s base_ok=%s"
      % (200, min_gap, max_gap, open_b_count, repeat_ok, base_ok))

POLLER.stop_event.set()
POLLER.join(timeout=1.0)
if not (base_ok and repeat_ok and open_b_count == 200):
    sys.exit(1)
PY
cat "$TMP/stress.log"
t_eq "stress base + 200 randomized presentation iterations exit 0" "0" "$STRESS_RC"
t_contains "stress toggle-toggle base passes" "stress base toggle-toggle: PASS" "$(cat "$TMP/stress.log")"
t_contains "stress toggle-close base passes" "stress base toggle-close: PASS" "$(cat "$TMP/stress.log")"
t_contains "stress open-open base passes" "stress base open-open: PASS" "$(cat "$TMP/stress.log")"
t_contains "stress randomized 200-iteration summary is green" "iterations=200 gaps=" "$(cat "$TMP/stress.log")"
t_contains "stress randomized run opened path b every time" "open_path_b=200 repeat_ok=True base_ok=True" "$(cat "$TMP/stress.log")"

kill_owner || true
t_summary
