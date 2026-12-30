#!/bin/bash
# Runtime launch benchmark harness.
#
# Usage:
#   bash bench.sh <id> --variant A|B --pairs N [options]
#   bash bench.sh report --a <A.jsonl> --b <B.jsonl> [--metric wall_ms]
#
# IDs: B-load, B-fwd, B-cold, B-open, B-hover, B-hide, B-close, B-play.
# Options:
#   --lane off|nest        off = offscreen; nest = private nested Hyprland
#   --app <app-id>         media-player (default), text-editor, file-manager, ...
#   --media png|short|long B-open/B-hover Media Player workload
#   --trigger argv|dbus    B-cold trigger (argv default)
#   --cycles 1,5,20        B-hide cycle counts
#   --out <file-or-dir>    override VB_BENCH_OUT
#
# Each sample is one JSON line on stdout and appended to the output file.
# VB_BENCH_OUT defaults to $XDG_STATE_HOME/vibranium/bench/. All scratch state,
# media and logs live under a private temporary HOME; the only outside write
# is the output file/directory. The nested lane starts and stops only the
# Hyprland process it started itself.
set -euo pipefail

BENCH_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$BENCH_DIR/../../../.." && pwd)"
PSS_PY="$BENCH_DIR/pss.py"
WL_PY="$BENCH_DIR/wl-first-buffer.py"

ID=""
VARIANT="A"
PAIRS=10
LANE="off"
APP="media-player"
MEDIA="png"
TRIGGER="argv"
CYCLES="1,5,20"
OUT_ARG=""
REPORT_A=""
REPORT_B=""
REPORT_METRIC="wall_ms"

usage() {
  sed -n '/^# Usage:/,/^# Hyprland process/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

die() { printf 'bench: %s\n' "$*" >&2; exit 2; }

if [[ ${1:-} == "report" ]]; then
  shift
  while (($#)); do
    case "$1" in
      --a) REPORT_A="${2:-}"; shift 2 ;;
      --a=*) REPORT_A="${1#*=}"; shift ;;
      --b) REPORT_B="${2:-}"; shift 2 ;;
      --b=*) REPORT_B="${1#*=}"; shift ;;
      --metric) REPORT_METRIC="${2:-}"; shift 2 ;;
      --metric=*) REPORT_METRIC="${1#*=}"; shift ;;
      -h|--help) usage; exit 0 ;;
      *) die "unknown report option: $1" ;;
    esac
  done
  [[ -n "$REPORT_A" && -n "$REPORT_B" ]] || die "report needs --a and --b"
  python3 - "$REPORT_A" "$REPORT_B" "$REPORT_METRIC" <<'PY'
import json, math, sys
a_path, b_path, metric = sys.argv[1], sys.argv[2], sys.argv[3]

def load(path):
    out = {}
    with open(path, "r", encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            try:
                doc = json.loads(line)
            except json.JSONDecodeError:
                continue
            key = (doc.get("id", ""), doc.get("pair", len(out) + 1))
            out[key] = doc
    return out

a = load(a_path)
b = load(b_path)
diffs = []
avals = []
bvals = []
for key in sorted(set(a) & set(b)):
    if metric not in a[key] or metric not in b[key]:
        continue
    va = float(a[key][metric])
    vb = float(b[key][metric])
    avals.append(va)
    bvals.append(vb)
    diffs.append(vb - va)
if not diffs:
    print(json.dumps({"metric": metric, "pairs": 0, "error": "no paired samples"}))
    sys.exit(2)

def median(xs):
    s = sorted(xs)
    n = len(s)
    return s[n // 2] if n % 2 else (s[n // 2 - 1] + s[n // 2]) / 2.0

out = {
    "metric": metric,
    "pairs": len(diffs),
    "median_a": median(avals),
    "median_b": median(bvals),
    "paired_difference": {
        "median": median(diffs),
        "min": min(diffs),
        "max": max(diffs),
    },
}
if len(diffs) >= 20:
    s = sorted(diffs)
    out["paired_difference"]["p95"] = s[max(0, math.ceil(0.95 * len(s)) - 1)]
else:
    out["paired_difference"]["p95"] = None
print(json.dumps(out, separators=(",", ":")))
PY
  exit $?
fi

while (($#)); do
  case "$1" in
    --variant) VARIANT="${2:-}"; shift 2 ;;
    --variant=*) VARIANT="${1#*=}"; shift ;;
    --pairs) PAIRS="${2:-}"; shift 2 ;;
    --pairs=*) PAIRS="${1#*=}"; shift ;;
    --lane) LANE="${2:-}"; shift 2 ;;
    --lane=*) LANE="${1#*=}"; shift ;;
    --app) APP="${2:-}"; shift 2 ;;
    --app=*) APP="${1#*=}"; shift ;;
    --media) MEDIA="${2:-}"; shift 2 ;;
    --media=*) MEDIA="${1#*=}"; shift ;;
    --trigger) TRIGGER="${2:-}"; shift 2 ;;
    --trigger=*) TRIGGER="${1#*=}"; shift ;;
    --cycles) CYCLES="${2:-}"; shift 2 ;;
    --cycles=*) CYCLES="${1#*=}"; shift ;;
    --out) OUT_ARG="${2:-}"; shift 2 ;;
    --out=*) OUT_ARG="${1#*=}"; shift ;;
    -h|--help) usage; exit 0 ;;
    -*) die "unknown option: $1" ;;
    *) [[ -z "$ID" ]] || die "unexpected argument: $1"; ID="$1"; shift ;;
  esac
done
[[ -n "$ID" ]] || { usage >&2; exit 2; }
case "$ID" in B-load|B-fwd|B-cold|B-open|B-hover|B-hide|B-close|B-play) ;; *) die "unknown benchmark id: $ID" ;; esac
[[ "$VARIANT" == "A" || "$VARIANT" == "B" ]] || die "variant must be A or B"
[[ "$PAIRS" =~ ^[1-9][0-9]*$ ]] || die "pairs must be a positive integer"
[[ "$LANE" == "off" || "$LANE" == "nest" ]] || die "lane must be off or nest"
[[ "$TRIGGER" == "argv" || "$TRIGGER" == "dbus" ]] || die "trigger must be argv or dbus"

# Capture the caller's output destination before HOME/XDG are made private.
if [[ -n "$OUT_ARG" ]]; then
  OUT_BASE="$OUT_ARG"
elif [[ -n "${VB_BENCH_OUT:-}" ]]; then
  OUT_BASE="$VB_BENCH_OUT"
else
  OUT_BASE="${XDG_STATE_HOME:-$HOME/.local/state}/vibranium/bench"
fi

if [[ "$OUT_BASE" == *.jsonl ]]; then
  OUT_FILE="$OUT_BASE"
  mkdir -p "$(dirname "$OUT_FILE")"
elif [[ "$OUT_BASE" == */ || -d "$OUT_BASE" || "$OUT_BASE" != *.* ]]; then
  mkdir -p "$OUT_BASE"
  OUT_FILE="${OUT_BASE%/}/${ID}-${VARIANT}.jsonl"
else
  mkdir -p "$(dirname "$OUT_BASE")"
  OUT_FILE="$OUT_BASE"
fi

ORIG_WAYLAND_DISPLAY="${WAYLAND_DISPLAY:-}"
ORIG_XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-}"
# Keep the private home path short: Hyprland's Unix IPC socket paths have a
# tight length limit, and the nested runtime directory lives under HOME.
BENCH_HOME="$(mktemp -d "${TMPDIR:-/tmp}/vbr.XXXXXX")"
chmod 700 "$BENCH_HOME"
export HOME="$BENCH_HOME"
export XDG_CONFIG_HOME="$HOME/.config"
export XDG_CACHE_HOME="$HOME/.cache"
export XDG_DATA_HOME="$HOME/.local/share"
export XDG_STATE_HOME="$HOME/.local/state"
export VIBRANIUM="$ROOT"
unset WAYLAND_DISPLAY WAYLAND_DEBUG XDG_ACTIVATION_TOKEN DESKTOP_STARTUP_ID
if [[ "$LANE" == "off" ]]; then
  export QT_QPA_PLATFORM=offscreen
fi
mkdir -p "$XDG_CONFIG_HOME/vibranium" "$XDG_CACHE_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$HOME/run"
printf '{}\n' > "$XDG_CONFIG_HOME/vibranium/settings.json"
chmod 700 "$HOME/run"

OWN_PIDS=()
NEST_PID=""
BUS_PID=""
OWNER_PID=""
cleanup() {
  local pid
  if [[ -n "${OWNER_PID:-}" ]]; then
    kill "$OWNER_PID" 2>/dev/null || true
  fi
  for pid in "${OWN_PIDS[@]:-}"; do
    [[ -n "$pid" ]] && kill "$pid" 2>/dev/null || true
  done
  for pid in "${OWN_PIDS[@]:-}"; do
    [[ -n "$pid" ]] && wait "$pid" 2>/dev/null || true
  done
  if [[ "${VB_BENCH_KEEP_HOME:-0}" == "1" ]]; then
    printf 'bench: kept private home %s\n' "$HOME" >&2
  else
    rm -rf "$HOME"
  fi
}
trap cleanup EXIT

app_bin() {
  local app="$1" env_var="" root_var="" bin_name component
  bin_name="vb-app-$app"
  component="$app"
  case "$app" in
    media-player) env_var=VB_MEDIA_PLAYER_APP_BIN; root_var=VB_TEST_ARTIFACT_MEDIA_PLAYER ;;
    text-editor) env_var=VB_TEXT_EDITOR_APP_BIN; root_var=VB_TEST_ARTIFACT_TEXT_EDITOR ;;
    canvas) env_var=VB_CANVAS_APP_BIN; root_var=VB_TEST_ARTIFACT_CANVAS ;;
    paint) env_var=VB_PAINT_APP_BIN; root_var=VB_TEST_ARTIFACT_PAINT ;;
    file-manager) env_var=VB_FILE_MANAGER_APP_BIN; root_var=VB_TEST_ARTIFACT_FILE_MANAGER ;;
    mpd-player) env_var=VB_MPD_PLAYER_APP_BIN; root_var=VB_TEST_ARTIFACT_MPD_PLAYER ;;
    yt-music) env_var=VB_YT_MUSIC_APP_BIN; root_var=VB_TEST_ARTIFACT_YT_MUSIC ;;
    audio-settings) env_var=VB_AUDIO_SETTINGS_APP_BIN; root_var=VB_TEST_ARTIFACT_AUDIO_SETTINGS ;;
    *) die "unknown app: $app" ;;
  esac
  local bin="${!env_var:-}" root="${!root_var:-}"
  if [[ -z "$bin" || ! -x "$bin" ]]; then
    if [[ -n "$root" && -x "$root/bin/$bin_name" ]]; then
      bin="$root/bin/$bin_name"
    fi
  fi
  if [[ -z "$bin" || ! -x "$bin" ]]; then
    bin="$ROOT/src/apps/$component/build/bin/$bin_name"
  fi
  [[ -x "$bin" ]] || die "no app binary for $app: $bin"
  if [[ "$VARIANT" == "B" && -n "${VB_BENCH_BIN_B:-}" ]]; then
    bin="$VB_BENCH_BIN_B"
  elif [[ "$VARIANT" == "A" && -n "${VB_BENCH_BIN_A:-}" ]]; then
    bin="$VB_BENCH_BIN_A"
  fi
  printf '%s' "$bin"
}

bus_name_for() {
  case "$1" in
    media-player) printf 'org.vibranium.MediaPlayer' ;;
    text-editor) printf 'org.vibranium.TextEditor' ;;
    canvas) printf 'org.vibranium.Canvas' ;;
    paint) printf 'org.vibranium.Paint' ;;
    file-manager) printf 'org.vibranium.FileManager' ;;
    mpd-player) printf 'org.vibranium.MpdPlayer' ;;
    yt-music) printf 'org.vibranium.YtMusic' ;;
    audio-settings) printf 'org.vibranium.AudioSettings' ;;
  esac
}
obj_path_for() {
  case "$1" in
    media-player) printf '/org/vibranium/MediaPlayer' ;;
    text-editor) printf '/org/vibranium/TextEditor' ;;
    canvas) printf '/org/vibranium/Canvas' ;;
    paint) printf '/org/vibranium/Paint' ;;
    file-manager) printf '/org/vibranium/FileManager' ;;
    mpd-player) printf '/org/vibranium/MpdPlayer' ;;
    yt-music) printf '/org/vibranium/YtMusic' ;;
    audio-settings) printf '/org/vibranium/AudioSettings' ;;
  esac
}

write_services() {
  local app bin name
  mkdir -p "$HOME/services"
  for app in media-player text-editor canvas paint file-manager mpd-player yt-music audio-settings; do
    name="$(bus_name_for "$app")"
    if ! bin="$(app_bin "$app" 2>/dev/null)"; then
      continue
    fi
    [[ -n "$bin" && -x "$bin" ]] || continue
    printf '[D-BUS Service]\nName=%s\nExec=%s --dbus-activate\n' "$name" "$bin" > "$HOME/services/$name.service"
  done
}

start_bus() {
  [[ -n "${BUS_PID:-}" ]] && return 0
  write_services
  mkdir -p "$HOME/run/vibranium"
  chmod 700 "$HOME/run" "$HOME/run/vibranium"
  export VIBRANIUM_RUNTIME="$HOME/run/vibranium"
  export VIBRANIUM_STATE="$XDG_STATE_HOME"
  export VIBRANIUM_CACHE="$XDG_CACHE_HOME"
  cat > "$HOME/bus.conf" <<EOF
<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <type>session</type>
  <listen>unix:path=$HOME/run/bus</listen>
  <servicedir>$HOME/services</servicedir>
  <policy context="default">
    <allow send_destination="*" eavesdrop="true"/>
    <allow eavesdrop="true"/>
    <allow own="*"/>
  </policy>
</busconfig>
EOF
  dbus-daemon --config-file="$HOME/bus.conf" --fork --print-pid=1 > "$HOME/bus.pid" 2> "$HOME/bus.log"
  BUS_PID="$(cat "$HOME/bus.pid")"
  export DBUS_SESSION_BUS_ADDRESS="unix:path=$HOME/run/bus"
  OWN_PIDS+=("$BUS_PID")
  for _ in $(seq 1 100); do [[ -S "$HOME/run/bus" ]] && return 0; sleep 0.05; done
  die "private dbus-daemon failed to start"
}

start_nest() {
  [[ "$LANE" == "nest" ]] || return 0
  command -v Hyprland >/dev/null 2>&1 || die "Hyprland not found for --lane nest"
  local nest="$HOME/nest"
  local run_dir="$nest/r"
  mkdir -p "$run_dir"
  chmod 700 "$run_dir"
  cat > "$nest/hyprland.conf" <<'EOF'
monitor = , 1280x800@60, 0x0, 1
animations { enabled = false }
misc {
    disable_hyprland_logo = true
    disable_splash_rendering = true
}
input { kb_layout = us }
EOF
  local host_sock="" uid_sock="" cand uid
  if [[ -n "$ORIG_WAYLAND_DISPLAY" ]]; then
    case "$ORIG_WAYLAND_DISPLAY" in
      */*) host_sock="$ORIG_WAYLAND_DISPLAY" ;;
      *) if [[ -n "$ORIG_XDG_RUNTIME_DIR" ]]; then
           host_sock="$ORIG_XDG_RUNTIME_DIR/$ORIG_WAYLAND_DISPLAY"
         fi ;;
    esac
    [[ -S "$host_sock" ]] || host_sock=""
  fi
  uid="$(id -u)"
  for cand in wayland-1 wayland-0 wayland-2; do
    if [[ -S "/run/user/$uid/$cand" ]]; then uid_sock="/run/user/$uid/$cand"; break; fi
  done

  _try_hypr() {
    local label="$1"
    shift
    rm -rf "$run_dir"/* 2>/dev/null || true
    env "$@" XDG_RUNTIME_DIR="$run_dir" \
      Hyprland --config "$nest/hyprland.conf" > "$nest/hyprland-$label.log" 2>&1 &
    NEST_PID=$!
    local socket="" i=0 s
    while ((i < 32)); do
      for s in "$run_dir"/wayland-*; do
        if [[ -S "$s" && "$s" != *.lock ]]; then socket="$(basename "$s")"; break; fi
      done
      [[ -n "$socket" ]] && break
      kill -0 "$NEST_PID" 2>/dev/null || break
      sleep 0.25
      i=$((i + 1))
    done
    if [[ -n "$socket" ]]; then
      BENCH_HYPR_LABEL="$label"
      BENCH_WAYLAND_DISPLAY="$socket"
      return 0
    fi
    kill "$NEST_PID" 2>/dev/null || true
    wait "$NEST_PID" 2>/dev/null || true
    NEST_PID=""
    return 1
  }

  if ! _try_hypr headless -u WAYLAND_DISPLAY AQ_BACKEND=headless; then
    if [[ -n "$host_sock" ]]; then
      _try_hypr host-ambient -u AQ_BACKEND WAYLAND_DISPLAY="$host_sock" || true
    fi
    if [[ -z "${NEST_PID:-}" && -n "$uid_sock" ]]; then
      _try_hypr host-uid -u AQ_BACKEND WAYLAND_DISPLAY="$uid_sock" || true
    fi
  fi
  if [[ -z "${NEST_PID:-}" ]]; then
    local tail_log=""
    tail_log="$(tail -n 2 "$nest/hyprland-headless.log" 2>/dev/null | tr '\n' ' ')"
    die "nested Hyprland failed to start ($tail_log)"
  fi
  export XDG_RUNTIME_DIR="$run_dir"
  export WAYLAND_DISPLAY="$BENCH_WAYLAND_DISPLAY"
  unset QT_QPA_PLATFORM
  BENCH_NEST_RUNTIME="$run_dir"
  OWN_PIDS+=("$NEST_PID")
}

build_meta() {
  local bin="$1" build_id="" git_tree git_dirty page_cache compositor renderer screen_size
  build_id="$(readelf -n "$bin" 2>/dev/null | awk '/Build ID:/ { print $3; exit }' || true)"
  if [[ -z "$build_id" ]]; then
    build_id="$(sha256sum "$bin" | awk '{ print $1 }')"
  fi
  git_tree="$(git -C "$ROOT" rev-parse 'HEAD^{tree}' 2>/dev/null || echo unknown)"
  if [[ -n "$(git -C "$ROOT" status --porcelain 2>/dev/null || true)" ]]; then
    git_dirty=true
  else
    git_dirty=false
  fi
  if [[ "$LANE" == "nest" ]]; then
    compositor="Hyprland(${BENCH_HYPR_LABEL:-nested})"; renderer="software"; screen_size="${VB_BENCH_SCREEN_SIZE:-1280x800}"
  else
    compositor="none"; renderer="offscreen"; screen_size="${VB_BENCH_SCREEN_SIZE:-1180x760}"
  fi
  page_cache="warm"
  if [[ ${EUID:-$(id -u)} -eq 0 && "${VB_BENCH_NO_DROP_CACHES:-0}" != "1" ]]; then
    sync
    if (echo 3 > /proc/sys/vm/drop_caches) 2>/dev/null; then
      page_cache="dropped"
    fi
  fi
  VB_JOB_META="$(python3 - "$ID" "$VARIANT" "$LANE" "$APP" "$bin" "$git_tree" "$git_dirty" "$build_id" "$compositor" "$renderer" "$screen_size" "$page_cache" <<'PY'
import json, sys
keys = ["id", "variant", "lane", "app", "binary", "git_tree", "git_dirty",
        "build_id", "compositor", "renderer", "screen_size", "page_cache"]
doc = dict(zip(keys, sys.argv[1:]))
doc["git_dirty"] = doc["git_dirty"] == "true"
doc["schema"] = "vibranium.runtime-bench.v1"
print(json.dumps(doc, separators=(",", ":")))
PY
)"
  export VB_JOB_META
}

ensure_media() {
  local kind="$1" media_dir="$HOME/.cache/vibranium/runtime-bench/media" target
  mkdir -p "$media_dir"
  case "$kind" in
    png)
      target="$media_dir/photo-1920x1080.png"
      if [[ ! -s "$target" ]]; then
        command -v ffmpeg >/dev/null 2>&1 || die "ffmpeg is required to generate media fixtures"
        ffmpeg -nostdin -loglevel error -y -f lavfi -i "testsrc2=size=1920x1080:rate=1:duration=1" \
          -frames:v 1 "$target" || die "ffmpeg PNG fixture generation failed"
      fi ;;
    short)
      target="$media_dir/clip-1280x720-30s.mp4"
      if [[ ! -s "$target" ]]; then
        command -v ffmpeg >/dev/null 2>&1 || die "ffmpeg is required to generate media fixtures"
        ffmpeg -nostdin -loglevel error -y -f lavfi -i "testsrc2=size=1280x720:rate=30:duration=30" \
          -c:v libx264 -preset ultrafast -crf 28 -g 60 -pix_fmt yuv420p -an "$target" \
          || die "ffmpeg 30 s clip generation failed"
      fi ;;
    long)
      target="$media_dir/clip-1280x720-2h.mp4"
      if [[ ! -s "$target" ]]; then
        command -v ffmpeg >/dev/null 2>&1 || die "ffmpeg is required to generate media fixtures"
        ffmpeg -nostdin -loglevel error -y -f lavfi -i "testsrc2=size=1280x720:rate=1:duration=7200" \
          -c:v libx264 -preset ultrafast -crf 32 -g 60 -pix_fmt yuv420p -an "$target" \
          || die "ffmpeg 2 h clip generation failed"
      fi ;;
    short-b)
      target="$media_dir/clip-b-1280x720-2s.mp4"
      if [[ ! -s "$target" ]]; then
        command -v ffmpeg >/dev/null 2>&1 || die "ffmpeg is required to generate media fixtures"
        ffmpeg -nostdin -loglevel error -y -f lavfi -i "testsrc2=size=1280x720:rate=30:duration=2" \
          -c:v libx264 -preset ultrafast -crf 28 -g 60 -pix_fmt yuv420p -an "$target" \
          || die "ffmpeg replacement clip generation failed"
      fi ;;
    audio)
      target="$media_dir/tone-90s.m4a"
      if [[ ! -s "$target" ]]; then
        command -v ffmpeg >/dev/null 2>&1 || die "ffmpeg is required to generate media fixtures"
        ffmpeg -nostdin -loglevel error -y -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=90" \
          -c:a aac -b:a 64k "$target" \
          || die "ffmpeg audio fixture generation failed"
      fi ;;
    *) die "unknown media fixture: $kind" ;;
  esac
  printf '%s' "$target"
}

status_json() {
  busctl --user --auto-start=no --json=short call "$BUS" "$OBJ" \
    org.vibranium.AppControl1 Status 2>/dev/null \
    | python3 -c 'import json,sys; print(json.dumps(json.loads(json.load(sys.stdin)["data"][0])))' 2>/dev/null
}
status_visible() {
  status_json | python3 -c 'import json,sys; print(json.load(sys.stdin).get("visible"))' 2>/dev/null
}
wait_visible() {
  local expected="$1" i=0
  while ((i < 200)); do
    [[ "$(status_visible)" == "$expected" ]] && return 0
    sleep 0.05
    i=$((i + 1))
  done
  return 1
}
bus_owner_pid() {
  busctl --user --auto-start=no call org.freedesktop.DBus /org/freedesktop/DBus \
    org.freedesktop.DBus GetConnectionUnixProcessID s "$BUS" 2>/dev/null | awk '{print $2}'
}
start_bus_owner() {
  local name="$1"
  BUS="$(bus_name_for "$APP")"
  OBJ="$(obj_path_for "$APP")"
  "$name" --dbus-activate > "$HOME/owner.log" 2>&1 &
  OWNER_PID=$!
  OWN_PIDS+=("$OWNER_PID")
  local i=0
  while ((i < 200)); do
    [[ -n "$(bus_owner_pid)" ]] && return 0
    sleep 0.05
    i=$((i + 1))
  done
  die "app owner did not claim $BUS"
}
stop_bus_owner() {
  if [[ -n "${OWNER_PID:-}" ]] && kill -0 "$OWNER_PID" 2>/dev/null; then
    busctl --user --auto-start=no call "$BUS" "$OBJ" org.vibranium.AppControl1 GracefulClose >/dev/null 2>&1 || true
    local i=0
    while kill -0 "$OWNER_PID" 2>/dev/null && ((i < 100)); do sleep 0.05; i=$((i + 1)); done
    kill "$OWNER_PID" 2>/dev/null || true
    wait "$OWNER_PID" 2>/dev/null || true
  fi
  OWNER_PID=""
}

run_b_load() {
  local bin; bin="$(app_bin "$APP")"
  build_meta "$bin"
  python3 - "$bin" "$PAIRS" <<'PY'
import json, os, subprocess, sys, time
bin_path, pairs = sys.argv[1], int(sys.argv[2])
meta = json.loads(os.environ["VB_JOB_META"])
for i in range(1, pairs + 1):
    start = time.monotonic_ns()
    p = subprocess.Popen([bin_path, "--probe"], stdin=subprocess.DEVNULL,
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    _, status, ru = os.wait4(p.pid, 0)
    end = time.monotonic_ns()
    sample = dict(meta)
    sample.update({
        "id": "B-load",
        "pair": i,
        "wall_ms": round((end - start) / 1e6, 3),
        "maxrss_kib": int(ru.ru_maxrss),
        "exit_code": os.waitstatus_to_exitcode(status),
    })
    print(json.dumps(sample, separators=(",", ":")), flush=True)
PY
}

run_b_fwd() {
  local bin; bin="$(app_bin "$APP")"
  start_bus
  build_meta "$bin"
  BUS="$(bus_name_for "$APP")"
  OBJ="$(obj_path_for "$APP")"
  "$bin" > "$HOME/owner.log" 2>&1 &
  OWNER_PID=$!
  OWN_PIDS+=("$OWNER_PID")
  local i=0
  while ((i < 400)); do
    [[ -n "$(bus_owner_pid)" && "$(status_visible)" == "True" ]] && break
    sleep 0.05
    i=$((i + 1))
  done
  if [[ -n "$(bus_owner_pid)" && "$(status_visible)" == "True" ]]; then
    busctl --user --auto-start=no call "$BUS" "$OBJ" org.vibranium.AppControl1 Toggle >/dev/null 2>&1 || true
  fi
  python3 - "$bin" "$PAIRS" "$BUS" "$OBJ" <<'PY'
import json, os, subprocess, sys, time
bin_path, pairs, bus, obj = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4]
meta = json.loads(os.environ["VB_JOB_META"])
env = os.environ.copy()

def call_control(verb):
    subprocess.run(["busctl", "--user", "--auto-start=no", "call", bus, obj,
                    "org.vibranium.AppControl1", verb],
                   env=env, stdin=subprocess.DEVNULL,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)

def get_status():
    p = subprocess.run(["busctl", "--user", "--auto-start=no", "--json=short", "call",
                        bus, obj, "org.vibranium.AppControl1", "Status"],
                       env=env, stdin=subprocess.DEVNULL,
                       stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, check=False)
    try:
        envelope = json.loads(p.stdout)
        return json.loads(envelope["data"][0])
    except Exception:
        return None

def wait_visible(expected, timeout=8.0):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        doc = get_status()
        if doc is not None and doc.get("visible") is expected:
            return doc
        time.sleep(0.03)
    return get_status()

for i in range(1, pairs + 1):
    before = get_status()
    if before is None:
        print(json.dumps({"id": "B-fwd", "pair": i, "error": "owner status unavailable",
                          "variant": meta.get("variant")}, separators=(",", ":")), flush=True)
        continue
    if before.get("visible") is True:
        call_control("Toggle")
        before = wait_visible(False) or get_status()
    start = time.monotonic_ns()
    p = subprocess.Popen([bin_path, "--toggle"], env=env, stdin=subprocess.DEVNULL,
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    _, status, ru = os.wait4(p.pid, 0)
    end = time.monotonic_ns()
    after = wait_visible(True)
    sample = dict(meta)
    sample.update({
        "id": "B-fwd",
        "pair": i,
        "wall_ms": round((end - start) / 1e6, 3),
        "maxrss_kib": int(ru.ru_maxrss),
        "exit_code": os.waitstatus_to_exitcode(status),
        "status_before": before,
        "status_after": after,
    })
    print(json.dumps(sample, separators=(",", ":")), flush=True)
PY
  stop_bus_owner
}

# Shared launcher for B-cold and B-open: isolated state per sample, trace edge
# parsing, optional Wayland first-buffer proof, PSS/threads at edge + 650 ms.
measure_launch_samples() {
  local bin="$1" job_id="$2" edges="$3" extra_json="$4"
  VB_BENCH_BIN="$bin" VB_JOB_ID="$job_id" VB_EDGES="$edges" VB_EXTRA_ARGS_JSON="$extra_json" \
  VB_PSS_PY="$PSS_PY" VB_WL_PY="$WL_PY" VB_ROOT_DIR="$ROOT" \
  VB_BENCH_LANE="$LANE" VB_BENCH_WAYLAND="${BENCH_WAYLAND_DISPLAY:-}" \
  VB_BENCH_RUNTIME="${BENCH_NEST_RUNTIME:-}" VB_PAIRS="$PAIRS" \
  python3 - <<'PY'
import json, os, re, signal, subprocess, sys, time
bin_path = os.environ["VB_BENCH_BIN"]
job_id = os.environ["VB_JOB_ID"]
edges = [e for e in os.environ["VB_EDGES"].split(",") if e]
extra_args = json.loads(os.environ["VB_EXTRA_ARGS_JSON"])
pss_py = os.environ["VB_PSS_PY"]
wl_py = os.environ["VB_WL_PY"]
root = os.environ["VB_ROOT_DIR"]
lane = os.environ["VB_BENCH_LANE"]
wayland_display = os.environ.get("VB_BENCH_WAYLAND", "")
nest_runtime = os.environ.get("VB_BENCH_RUNTIME", "")
pairs = int(os.environ["VB_PAIRS"])
meta = json.loads(os.environ["VB_JOB_META"])
base_home = os.environ["HOME"]

TRACE_RE = re.compile(r"^VBTRACE\s+(\S+)\s+(\d+)\s*$")
ATTACH_RE = re.compile(r"\bwl_surface(?:@|#)(\d+)\.attach\(([^)]*)\)")
COMMIT_RE = re.compile(r"\bwl_surface(?:@|#)(\d+)\.commit\(\)")

def non_null(args):
    first = args.split(",", 1)[0].strip().lower()
    return first not in {"", "nil", "null", "none", "0", "0x0"}

def read_new(file_path, offset):
    try:
        with open(file_path, "r", encoding="utf-8", errors="replace") as f:
            f.seek(offset)
            text = f.read()
            return text, f.tell()
    except OSError:
        return "", offset

def pss_sample(pid):
    try:
        out = subprocess.run([sys.executable, pss_py, str(pid), "--json"],
                             stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=5)
        if out.returncode == 0:
            return json.loads(out.stdout)
    except Exception:
        pass
    return {"pss_kib": None, "private_dirty_kib": None, "rss_kib": None,
            "threads": None, "children": None, "processes": []}

for i in range(1, pairs + 1):
    sample_home = os.path.join(base_home, "samples", f"{job_id}-{meta.get('variant','A')}-{i}")
    os.makedirs(sample_home, exist_ok=True)
    dirs = {k: os.path.join(sample_home, d) for k, d in {
        "config": "config", "cache": "cache", "data": "data",
        "state": "state", "runtime": "run/vibranium"}.items()
    }
    for d in dirs.values():
        os.makedirs(d, exist_ok=True)
    os.makedirs(os.path.join(dirs["config"], "vibranium"), exist_ok=True)
    with open(os.path.join(dirs["config"], "vibranium", "settings.json"), "w") as f:
        f.write("{}\n")
    os.chmod(os.path.join(sample_home, "run"), 0o700) if os.path.isdir(os.path.join(sample_home, "run")) else None

    env = os.environ.copy()
    env.update({
        "HOME": sample_home,
        "XDG_CONFIG_HOME": dirs["config"],
        "XDG_CACHE_HOME": dirs["cache"],
        "XDG_DATA_HOME": dirs["data"],
        "XDG_STATE_HOME": dirs["state"],
        "VIBRANIUM_STATE": dirs["state"],
        "VIBRANIUM_CACHE": dirs["cache"],
        "VIBRANIUM_RUNTIME": dirs["runtime"],
        "VIBRANIUM": root,
        "VB_TRACE": "1",
        "VB_HOST_NO_JOURNAL": "1",
        "QT_FORCE_STDERR_LOGGING": "1",
    })
    env.pop("XDG_ACTIVATION_TOKEN", None)
    env.pop("DESKTOP_STARTUP_ID", None)
    if lane == "nest":
        env.pop("QT_QPA_PLATFORM", None)
        env["XDG_RUNTIME_DIR"] = nest_runtime
        env["WAYLAND_DISPLAY"] = wayland_display
        env["WAYLAND_DEBUG"] = "client"
        env["LIBGL_ALWAYS_SOFTWARE"] = "1"
        env["QT_WAYLAND_DISABLE_WINDOWDECORATION"] = "1"
    else:
        env["QT_QPA_PLATFORM"] = "offscreen"
        env["XDG_RUNTIME_DIR"] = os.path.join(sample_home, "run")
        env.pop("WAYLAND_DISPLAY", None)
        env.pop("WAYLAND_DEBUG", None)

    stderr_path = os.path.join(sample_home, "stderr.log")
    cmd = [bin_path] + extra_args
    start_ns = time.monotonic_ns()
    log_f = open(stderr_path, "wb")
    proc = subprocess.Popen(cmd, env=env, stdin=subprocess.DEVNULL,
                            stdout=subprocess.DEVNULL, stderr=log_f,
                            start_new_session=True)
    log_f.close()
    offset = 0
    trace_edges = {}
    all_edges = []
    content_ns = None
    content_edge = None
    ready_ns = None
    first_buffer_ms = None
    attach_surface = None
    deadline = time.monotonic() + 20.0
    settle_until = None
    while time.monotonic() < deadline:
        fresh, offset = read_new(stderr_path, offset)
        if fresh:
            for line in fresh.splitlines():
                m = TRACE_RE.match(line)
                if m:
                    edge, ns = m.group(1), int(m.group(2))
                    if edge not in trace_edges:
                        trace_edges[edge] = ns
                        all_edges.append((edge, ns))
                    if edge.startswith("ready(") and ready_ns is None:
                        ready_ns = ns
                    if edge in edges and content_ns is None:
                        content_ns, content_edge = ns, edge
                if lane == "nest" and first_buffer_ms is None:
                    am = ATTACH_RE.search(line)
                    if am and non_null(am.group(2)):
                        attach_surface = am.group(1)
                        continue
                    cm = COMMIT_RE.search(line)
                    if cm and attach_surface is not None and cm.group(1) == attach_surface:
                        first_buffer_ms = round((time.monotonic_ns() - start_ns) / 1e6, 3)
        target_ns = ready_ns if job_id == "B-cold" else content_ns
        if target_ns is not None and settle_until is None:
            settle_until = time.monotonic() + 0.65
        # Keep reading commits during settling so a late first buffer is
        # timestamped when observed rather than at the end of the sample.
        if (settle_until is not None and time.monotonic() >= settle_until
                and (lane != "nest" or first_buffer_ms is not None)):
            break
        if proc.poll() is not None:
            break
        time.sleep(0.005)
    # Drain anything written while sampling.
    fresh, offset = read_new(stderr_path, offset)
    if fresh:
        for line in fresh.splitlines():
            m = TRACE_RE.match(line)
            if m:
                edge, ns = m.group(1), int(m.group(2))
                if edge not in trace_edges:
                    trace_edges[edge] = ns
                    all_edges.append((edge, ns))
                if edge.startswith("ready(") and ready_ns is None:
                    ready_ns = ns
                if edge in edges and content_ns is None:
                    content_ns, content_edge = ns, edge
            if lane == "nest" and first_buffer_ms is None:
                am = ATTACH_RE.search(line)
                if am and non_null(am.group(2)):
                    attach_surface = am.group(1)
                    continue
                cm = COMMIT_RE.search(line)
                if cm and attach_surface is not None and cm.group(1) == attach_surface:
                    first_buffer_ms = round((time.monotonic_ns() - start_ns) / 1e6, 3)

    pss = pss_sample(proc.pid) if proc.poll() is None else {
        "pss_kib": None, "private_dirty_kib": None, "rss_kib": None,
        "threads": None, "children": None, "processes": []
    }
    try:
        os.killpg(proc.pid, signal.SIGTERM)
    except ProcessLookupError:
        pass
    try:
        proc.wait(timeout=2.0)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        proc.wait(timeout=2.0)

    wl_proof = {"found": False}
    if lane == "nest":
        try:
            out = subprocess.run([sys.executable, wl_py, stderr_path],
                                 stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=5)
            wl_proof = json.loads(out.stdout or "{\"found\":false}")
        except Exception as exc:
            wl_proof = {"found": False, "error": str(exc)}

    target_ns = ready_ns if job_id == "B-cold" else content_ns
    edge_ms = round((target_ns - start_ns) / 1e6, 3) if target_ns is not None else None
    elapsed_ms = round((time.monotonic_ns() - start_ns) / 1e6, 3)
    sample = dict(meta)
    sample.update({
        "id": job_id,
        "pair": i,
        "wall_ms": edge_ms if edge_ms is not None else None,
        "elapsed_ms": elapsed_ms,
        "edge": content_edge if job_id != "B-cold" else ("ready(" if ready_ns is not None else None),
        "edge_ms": edge_ms,
        "ready_ms": round((ready_ns - start_ns) / 1e6, 3) if ready_ns is not None else None,
        "first_buffer_ms": first_buffer_ms,
        "wl_first_buffer": wl_proof,
        "trace_edges": [{"edge": e, "at_ms": round((ns - start_ns) / 1e6, 3)}
                        for e, ns in all_edges],
        "pss_kib": pss.get("pss_kib"),
        "private_dirty_kib": pss.get("private_dirty_kib"),
        "rss_kib": pss.get("rss_kib"),
        "threads": pss.get("threads"),
        "children": pss.get("children"),
        "processes": pss.get("processes", []),
        "exit_code": proc.returncode,
    })
    if target_ns is None:
        sample["error"] = "timeout waiting for trace edge"
    print(json.dumps(sample, separators=(",", ":")), flush=True)
PY
}

run_b_cold() {
  local bin; bin="$(app_bin "$APP")"
  start_bus
  start_nest
  build_meta "$bin"
  if [[ "$TRIGGER" == "dbus" ]]; then
    # D-Bus activation path: argv server-mode process plus a Toggle call.
    local script="$HOME/dbus-cold.py"
    cat > "$script" <<'PY'
import json, os, subprocess, sys, time
bin_path = os.environ["VB_BENCH_BIN"]
bus = os.environ["VB_BUS"]
obj = os.environ["VB_OBJ"]
pairs = int(os.environ["VB_PAIRS"])
meta = json.loads(os.environ["VB_JOB_META"])
base_home = os.environ["HOME"]
for i in range(1, pairs + 1):
    home = os.path.join(base_home, "samples", f"B-cold-dbus-{meta.get('variant','A')}-{i}")
    os.makedirs(home, exist_ok=True)
    env = os.environ.copy()
    env.update({"HOME": home,
                "XDG_CONFIG_HOME": os.path.join(home, "config"),
                "XDG_CACHE_HOME": os.path.join(home, "cache"),
                "XDG_DATA_HOME": os.path.join(home, "data"),
                "XDG_STATE_HOME": os.path.join(home, "state"),
                "VIBRANIUM_STATE": os.path.join(home, "state"),
                "VIBRANIUM_CACHE": os.path.join(home, "cache"),
                "VIBRANIUM_RUNTIME": os.path.join(home, "run", "vibranium"),
                "VB_TRACE": "1", "QT_QPA_PLATFORM": "offscreen"})
    for d in (env["XDG_CONFIG_HOME"], env["XDG_CACHE_HOME"], env["XDG_DATA_HOME"],
              env["XDG_STATE_HOME"], env["XDG_RUNTIME_DIR"] if "XDG_RUNTIME_DIR" in env else home,
              os.path.join(home, "run"), os.path.join(home, "run", "vibranium")):
        os.makedirs(d, exist_ok=True)
    # Start an isolated server-mode process; the measured edge is the Toggle
    # call into it, mirroring D-Bus activation without sharing stderr.
    log_path = os.path.join(home, "stderr.log")
    log = open(log_path, "wb")
    p = subprocess.Popen([bin_path, "--dbus-activate"], env=env, stdin=subprocess.DEVNULL,
                         stdout=subprocess.DEVNULL, stderr=log, start_new_session=True)
    log.close()
    # The app's private bus service is global; use argv ownership when a test
    # bus is not shared per sample. The trace edges from the launched process
    # are the measured readiness edges.
    start = time.monotonic_ns()
    ready_ns = None
    trace_edges = []
    deadline = time.monotonic() + 20.0
    while time.monotonic() < deadline:
        try:
            with open(log_path, "r", encoding="utf-8", errors="replace") as f:
                for line in f:
                    if line.startswith("VBTRACE "):
                        parts = line.split()
                        if len(parts) >= 3:
                            edge, ns = parts[1], int(parts[2])
                            trace_edges.append(edge)
                            if edge.startswith("ready(") and ready_ns is None:
                                ready_ns = ns
        except OSError:
            pass
        if ready_ns is not None or p.poll() is not None:
            break
        time.sleep(0.005)
    pss = {"pss_kib": None, "private_dirty_kib": None, "rss_kib": None, "threads": None, "children": None}
    if ready_ns is not None and p.poll() is None:
        time.sleep(0.65)
        try:
            out = subprocess.run([sys.executable, os.environ["VB_PSS_PY"], str(p.pid), "--json"],
                                 capture_output=True, text=True, timeout=5)
            if out.returncode == 0:
                pss = json.loads(out.stdout)
        except Exception:
            pass
    try:
        os.killpg(p.pid, 15)
        p.wait(timeout=2)
    except Exception:
        try:
            os.killpg(p.pid, 9)
        except Exception:
            pass
    edge_ms = round((ready_ns - start) / 1e6, 3) if ready_ns is not None else None
    sample = dict(meta)
    sample.update({"id": "B-cold", "pair": i, "trigger": "dbus", "wall_ms": edge_ms,
                   "edge_ms": edge_ms, "edge": "ready(" if ready_ns is not None else None,
                   "trace_edges": trace_edges,
                   "pss_kib": pss.get("pss_kib"), "private_dirty_kib": pss.get("private_dirty_kib"),
                   "threads": pss.get("threads"), "children": pss.get("children"),
                   "exit_code": p.returncode})
    if ready_ns is None:
        sample["error"] = "timeout waiting for ready edge"
    print(json.dumps(sample, separators=(",", ":")), flush=True)
PY
    VB_BENCH_BIN="$bin" VB_PAIRS="$PAIRS" VB_BUS="$(bus_name_for "$APP")" \
      VB_OBJ="$(obj_path_for "$APP")" VB_PSS_PY="$PSS_PY" python3 "$script"
  else
    measure_launch_samples "$bin" "B-cold" "ready(" "[]"
  fi
}

run_b_hover() {
  local bin; bin="$(app_bin "$APP")"
  start_bus
  start_nest
  build_meta "$bin"
  local kind="$MEDIA" clip replacement
  case "$kind" in
    short|video)
      kind="short"
      clip="$(ensure_media short)" ;;
    long)
      clip="$(ensure_media long)" ;;
    *)
      die "B-hover needs --media short or long" ;;
  esac
  replacement="$(ensure_media short-b)"
  VB_BENCH_BIN="$bin" VB_JOB_ID="B-hover" VB_CLIP="$clip" \
  VB_REPLACE_CLIP="$replacement" VB_MEDIA_KIND="$kind" VB_PAIRS="$PAIRS" \
  VB_PSS_PY="$PSS_PY" VB_BENCH_LANE="$LANE" \
  VB_BENCH_WAYLAND="${BENCH_WAYLAND_DISPLAY:-}" \
  VB_BENCH_RUNTIME="${BENCH_NEST_RUNTIME:-}" VB_ROOT_DIR="$ROOT" \
  python3 - <<'PY'
import json, os, re, signal, subprocess, sys, time
bin_path = os.environ["VB_BENCH_BIN"]
clip = os.environ["VB_CLIP"]
replacement = os.environ["VB_REPLACE_CLIP"]
kind = os.environ["VB_MEDIA_KIND"]
pairs = int(os.environ["VB_PAIRS"])
lane = os.environ["VB_BENCH_LANE"]
wayland_display = os.environ.get("VB_BENCH_WAYLAND", "")
nest_runtime = os.environ.get("VB_BENCH_RUNTIME", "")
root = os.environ["VB_ROOT_DIR"]
meta = json.loads(os.environ["VB_JOB_META"])
base_home = os.environ["HOME"]
TRACE_RE = re.compile(r"^VBTRACE\s+(\S+)\s+(\d+)\s*$")
duration_ms = 7200000 if kind == "long" else 30000
first_ms = 5000
jump_ms = round(duration_ms * 0.8)
scrub_ms = round(duration_ms * 0.5)
replace_ms = round(duration_ms * 0.2)

for i in range(1, pairs + 1):
    sample_home = os.path.join(base_home, "samples", f"B-hover-{meta.get('variant','A')}-{kind}-{i}")
    dirs = {k: os.path.join(sample_home, d) for k, d in {
        "config": "config", "cache": "cache", "data": "data",
        "state": "state", "runtime": "run/vibranium"}.items()}
    for d in dirs.values():
        os.makedirs(d, exist_ok=True)
    os.makedirs(os.path.join(dirs["config"], "vibranium"), exist_ok=True)
    os.makedirs(os.path.join(sample_home, "run"), exist_ok=True)
    os.chmod(os.path.join(sample_home, "run"), 0o700)
    with open(os.path.join(dirs["config"], "vibranium", "settings.json"), "w") as f:
        f.write("{}\n")

    env = os.environ.copy()
    env.update({
        "HOME": sample_home,
        "XDG_CONFIG_HOME": dirs["config"],
        "XDG_CACHE_HOME": dirs["cache"],
        "XDG_DATA_HOME": dirs["data"],
        "XDG_STATE_HOME": dirs["state"],
        "VIBRANIUM_STATE": dirs["state"],
        "VIBRANIUM_CACHE": dirs["cache"],
        "VIBRANIUM_RUNTIME": dirs["runtime"],
        "VIBRANIUM": root,
        "VB_TRACE": "1",
        "VB_HOST_NO_JOURNAL": "1",
        "QT_FORCE_STDERR_LOGGING": "1",
    })
    env.pop("XDG_ACTIVATION_TOKEN", None)
    env.pop("DESKTOP_STARTUP_ID", None)
    if lane == "nest":
        env.pop("QT_QPA_PLATFORM", None)
        env["XDG_RUNTIME_DIR"] = nest_runtime
        env["WAYLAND_DISPLAY"] = wayland_display
        env["WAYLAND_DEBUG"] = "client"
        env["LIBGL_ALWAYS_SOFTWARE"] = "1"
        env["QT_WAYLAND_DISABLE_WINDOWDECORATION"] = "1"
    else:
        env["QT_QPA_PLATFORM"] = "offscreen"
        env["XDG_RUNTIME_DIR"] = os.path.join(sample_home, "run")
        env.pop("WAYLAND_DISPLAY", None)
        env.pop("WAYLAND_DEBUG", None)

    steps = [
        {"do": "present"},
        {"do": "wait", "ms": 300},
        {"do": "open", "path": clip},
        {"do": "waitBackend"},
        {"do": "wait", "ms": 1200},
        {"do": "previewWarm", "ms": first_ms},
        {"do": "wait", "ms": 800},
        {"do": "previewHover", "ms": first_ms},
        {"do": "wait", "ms": 1200},
        {"do": "previewHover", "ms": jump_ms},
        {"do": "wait", "ms": 1200},
        {"do": "play"},
        {"do": "previewScrub", "ms": scrub_ms},
        {"do": "wait", "ms": 1200},
        {"do": "previewHover", "ms": replace_ms, "replace": replacement},
        {"do": "wait", "ms": 1200},
        {"do": "kvStatus"},
        {"do": "quit"},
    ]
    drive_path = os.path.join(sample_home, "drive.json")
    with open(drive_path, "w", encoding="utf-8") as f:
        json.dump(steps, f)
    log_path = os.path.join(sample_home, "stderr.log")
    log_f = open(log_path, "wb")
    start_ns = time.monotonic_ns()
    proc = subprocess.Popen([bin_path, "--probe-drive", drive_path], env=env,
                            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                            stderr=log_f, start_new_session=True)
    log_f.close()
    timed_out = False
    try:
        proc.wait(timeout=35.0)
    except subprocess.TimeoutExpired:
        timed_out = True
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        proc.wait(timeout=2.0)
    try:
        log_text = open(log_path, "r", encoding="utf-8", errors="replace").read()
    except OSError:
        log_text = ""
    edges = []
    for line in log_text.splitlines():
        m = TRACE_RE.match(line)
        if m:
            edges.append((m.group(1), int(m.group(2))))
    req = next(((e, ns) for e, ns in edges if e == "preview-requested"), None)
    vis = next(((e, ns) for e, ns in edges if e == "preview-visible" and req and ns >= req[1]), None)
    exact = next(((e, ns) for e, ns in edges if e == "preview-exact" and req and ns >= req[1]), None)
    def at_ms(ns):
        return round((ns - start_ns) / 1e6, 3) if ns is not None else None
    sample = dict(meta)
    sample.update({
        "id": "B-hover",
        "pair": i,
        "media": kind,
        "clip": os.path.basename(clip),
        "first_requested_ms": at_ms(req[1]) if req else None,
        "first_visible_ms": at_ms(vis[1]) if vis else None,
        "first_exact_ms": at_ms(exact[1]) if exact else None,
        "requested_to_visible_ms": round((vis[1] - req[1]) / 1e6, 3) if req and vis else None,
        "requested_to_exact_ms": round((exact[1] - req[1]) / 1e6, 3) if req and exact else None,
        "visible_to_exact_ms": round((exact[1] - vis[1]) / 1e6, 3) if vis and exact else None,
        "preview_requested_count": sum(1 for e, _ in edges if e == "preview-requested"),
        "preview_visible_count": sum(1 for e, _ in edges if e == "preview-visible"),
        "preview_exact_count": sum(1 for e, _ in edges if e == "preview-exact"),
        "trace_edges": [{"edge": e, "at_ms": at_ms(ns)} for e, ns in edges],
        "exit_code": proc.returncode,
    })
    if timed_out:
        sample["error"] = "timeout waiting for probe-drive exit"
    elif req is None:
        sample["error"] = "missing preview-requested trace"
    elif vis is None:
        sample["error"] = "missing preview-visible trace"
    elif exact is None:
        sample["error"] = "missing preview-exact trace"
    print(json.dumps(sample, separators=(",", ":")), flush=True)
PY
}

run_b_play() {
  local bin; bin="$(app_bin "$APP")"
  start_bus
  start_nest
  build_meta "$bin"
  local audio; audio="$(ensure_media audio)"
  VB_BENCH_BIN="$bin" VB_AUDIO="$audio" VB_PAIRS="$PAIRS" \
  VB_PSS_PY="$PSS_PY" VB_BENCH_LANE="$LANE" \
  VB_BENCH_WAYLAND="${BENCH_WAYLAND_DISPLAY:-}" \
  VB_BENCH_RUNTIME="${BENCH_NEST_RUNTIME:-}" VB_ROOT_DIR="$ROOT" \
  python3 - <<'PY'
import json, os, signal, subprocess, sys, time
bin_path = os.environ["VB_BENCH_BIN"]
audio = os.environ["VB_AUDIO"]
pairs = int(os.environ["VB_PAIRS"])
lane = os.environ["VB_BENCH_LANE"]
wayland_display = os.environ.get("VB_BENCH_WAYLAND", "")
nest_runtime = os.environ.get("VB_BENCH_RUNTIME", "")
root = os.environ["VB_ROOT_DIR"]
pss_py = os.environ["VB_PSS_PY"]
meta = json.loads(os.environ["VB_JOB_META"])
base_home = os.environ["HOME"]

def pss_sample(pid):
    try:
        out = subprocess.run([sys.executable, pss_py, str(pid), "--json"],
                             stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=5)
        if out.returncode == 0:
            return json.loads(out.stdout)
    except Exception:
        pass
    return {"pss_kib": None, "private_dirty_kib": None, "rss_kib": None,
            "threads": None, "children": None, "processes": []}

def read_new(file_path, offset):
    try:
        with open(file_path, "r", encoding="utf-8", errors="replace") as f:
            f.seek(offset)
            text = f.read()
            return text, f.tell()
    except OSError:
        return "", offset

def decoder_fds(pids):
    target = os.path.realpath(audio)
    count = 0
    for pid in pids:
        fd_dir = f"/proc/{pid}/fd"
        try:
            entries = os.listdir(fd_dir)
        except OSError:
            continue
        for entry in entries:
            try:
                if os.path.realpath(os.readlink(f"{fd_dir}/{entry}")) == target:
                    count += 1
            except OSError:
                pass
    return count

for i in range(1, pairs + 1):
    sample_home = os.path.join(base_home, "samples", f"B-play-{meta.get('variant','A')}-{i}")
    dirs = {k: os.path.join(sample_home, d) for k, d in {
        "config": "config", "cache": "cache", "data": "data",
        "state": "state", "runtime": "run/vibranium"}.items()}
    for d in dirs.values():
        os.makedirs(d, exist_ok=True)
    os.makedirs(os.path.join(dirs["config"], "vibranium"), exist_ok=True)
    os.makedirs(os.path.join(sample_home, "run"), exist_ok=True)
    os.chmod(os.path.join(sample_home, "run"), 0o700)
    with open(os.path.join(dirs["config"], "vibranium", "settings.json"), "w") as f:
        f.write("{}\n")

    env = os.environ.copy()
    env.update({
        "HOME": sample_home,
        "XDG_CONFIG_HOME": dirs["config"],
        "XDG_CACHE_HOME": dirs["cache"],
        "XDG_DATA_HOME": dirs["data"],
        "XDG_STATE_HOME": dirs["state"],
        "VIBRANIUM_STATE": dirs["state"],
        "VIBRANIUM_CACHE": dirs["cache"],
        "VIBRANIUM_RUNTIME": dirs["runtime"],
        "VIBRANIUM": root,
        "VB_TRACE": "1",
        "VB_HOST_NO_JOURNAL": "1",
        "QT_FORCE_STDERR_LOGGING": "1",
        "VB_YT_MUSIC_PROVIDER": "fixture",
        "VB_YT_MUSIC_AUDIO": "null",
        "VB_YT_MUSIC_NO_TRAY": "1",
        "VB_YT_MUSIC_TRACK_CACHE_MIB": "0",
        "VB_YT_MUSIC_FIXTURE_MEDIA_DIR": os.path.dirname(audio),
    })
    env.pop("XDG_ACTIVATION_TOKEN", None)
    env.pop("DESKTOP_STARTUP_ID", None)
    if lane == "nest":
        env.pop("QT_QPA_PLATFORM", None)
        env["XDG_RUNTIME_DIR"] = nest_runtime
        env["WAYLAND_DISPLAY"] = wayland_display
        env["WAYLAND_DEBUG"] = "client"
        env["LIBGL_ALWAYS_SOFTWARE"] = "1"
        env["QT_WAYLAND_DISABLE_WINDOWDECORATION"] = "1"
    else:
        env["QT_QPA_PLATFORM"] = "offscreen"
        env["XDG_RUNTIME_DIR"] = os.path.join(sample_home, "run")
        env.pop("WAYLAND_DISPLAY", None)
        env.pop("WAYLAND_DEBUG", None)

    steps = [
        {"do": "waitBackend"},
        {"do": "present"},
        {"do": "wait", "ms": 800},
        {"do": "playUrl", "url": "file://" + os.path.abspath(audio),
         "title": "Bench playback", "artist": "Fixture", "durationSec": 90},
        {"do": "waitPlaying"},
        {"do": "hide"},
        {"do": "wait", "ms": 30000},
        {"do": "kvStatus"},
        {"do": "wait", "ms": 4000},
        {"do": "quit"},
    ]
    drive_path = os.path.join(sample_home, "drive.json")
    with open(drive_path, "w", encoding="utf-8") as f:
        json.dump(steps, f)
    log_path = os.path.join(sample_home, "stderr.log")
    log_f = open(log_path, "wb")
    start_ns = time.monotonic_ns()
    proc = subprocess.Popen([bin_path, "--probe-drive", drive_path], env=env,
                            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                            stderr=log_f, start_new_session=True)
    log_f.close()
    offset = 0
    status_doc = None
    pss = {"pss_kib": None, "private_dirty_kib": None, "rss_kib": None,
           "threads": None, "children": None, "processes": []}
    sampled_ms = None
    decoder_count = 0
    deadline = time.monotonic() + 45.0
    while time.monotonic() < deadline and proc.poll() is None:
        fresh, offset = read_new(log_path, offset)
        if fresh:
            for line in fresh.splitlines():
                if "KV step7 " in line:
                    try:
                        status_doc = json.loads(line.split("KV step7 ", 1)[1].strip())
                    except Exception:
                        status_doc = None
                    if status_doc is not None:
                        pss = pss_sample(proc.pid)
                        decoder_count = decoder_fds(pss.get("processes") or [proc.pid])
                        sampled_ms = round((time.monotonic_ns() - start_ns) / 1e6, 3)
                        break
        if status_doc is not None:
            break
        time.sleep(0.03)
    timed_out = False
    try:
        proc.wait(timeout=10.0)
    except subprocess.TimeoutExpired:
        timed_out = True
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        proc.wait(timeout=2.0)
    if status_doc is None and not timed_out:
        log_text = ""
        try:
            log_text = open(log_path, "r", encoding="utf-8", errors="replace").read()
        except OSError:
            pass
        if "KV play_error=" in log_text:
            status_doc = {"error": log_text.split("KV play_error=", 1)[1].splitlines()[0]}
    sample = dict(meta)
    sample.update({
        "id": "B-play",
        "pair": i,
        "sampled_ms": sampled_ms,
        "pss_kib": pss.get("pss_kib"),
        "private_dirty_kib": pss.get("private_dirty_kib"),
        "rss_kib": pss.get("rss_kib"),
        "threads": pss.get("threads"),
        "children": pss.get("children"),
        "processes": pss.get("processes", []),
        "decoder_count": decoder_count,
        "state": status_doc.get("state") if isinstance(status_doc, dict) else None,
        "title": status_doc.get("title") if isinstance(status_doc, dict) else None,
        "position_sec": status_doc.get("position") if isinstance(status_doc, dict) else None,
        "visible": status_doc.get("visible") if isinstance(status_doc, dict) else None,
        "windows": status_doc.get("windows") if isinstance(status_doc, dict) else None,
        "status": status_doc,
        "exit_code": proc.returncode,
    })
    if status_doc is None:
        sample["error"] = "timeout waiting for hidden playback sample" if not timed_out else "timeout waiting for app exit"
    elif isinstance(status_doc, dict) and status_doc.get("error"):
        sample["error"] = "playback failed: " + str(status_doc.get("error"))
    print(json.dumps(sample, separators=(",", ":")), flush=True)
PY
}

run_b_open() {
  local bin; bin="$(app_bin "$APP")"
  start_bus
  start_nest
  build_meta "$bin"
  local arg="" edges="ready(" extra_json="[]"
  case "$APP" in
    media-player)
      if [[ "$MEDIA" == "video" || "$MEDIA" == "short" ]]; then
        arg="$(ensure_media short)"; edges="video-first-frame"
      elif [[ "$MEDIA" == "long" ]]; then
        arg="$(ensure_media long)"; edges="video-first-frame"
      else
        arg="$(ensure_media png)"; edges="image-ready"
      fi ;;
    text-editor)
      mkdir -p "$HOME/fixtures/text-editor"
      arg="$HOME/fixtures/text-editor/document.txt"
      python3 - "$arg" <<'PY'
import sys
with open(sys.argv[1], "w", encoding="utf-8") as f:
    for i in range(200):
        f.write(f"line {i:03d}: the quick brown fox jumps over the lazy dog\n")
PY
      edges="document-painted" ;;
    file-manager)
      mkdir -p "$HOME/fixtures/file-manager"
      for n in 1 2 3 4 5 6 7 8; do : > "$HOME/fixtures/file-manager/item-$n.txt"; done
      arg="$HOME/fixtures/file-manager"
      edges="listing-first-page" ;;
    *)
      mkdir -p "$HOME/fixtures/$APP"
      arg="$HOME/fixtures/$APP/fixture.txt"
      printf 'fixture\n' > "$arg"
      edges="ready(" ;;
  esac
  extra_json="$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1:]))' "$arg")"
  measure_launch_samples "$bin" "B-open" "$edges" "$extra_json"
}

run_b_hide() {
  local bin; bin="$(app_bin "$APP")"
  start_bus
  build_meta "$bin"
  BUS="$(bus_name_for "$APP")"
  OBJ="$(obj_path_for "$APP")"
  local count
  for count in ${CYCLES//,/ }; do
    [[ "$count" =~ ^[1-9][0-9]*$ ]] || die "bad --cycles value: $count"
    start_bus_owner "$bin"
    local ok=1 i
    for ((i = 1; i <= count; i++)); do
      busctl --user --auto-start=no call "$BUS" "$OBJ" org.vibranium.AppControl1 Toggle >/dev/null 2>&1 || { ok=0; break; }
      if ! wait_visible True; then ok=0; break; fi
      busctl --user --auto-start=no call "$BUS" "$OBJ" org.vibranium.AppControl1 Toggle >/dev/null 2>&1 || { ok=0; break; }
      if ! wait_visible False; then ok=0; break; fi
    done
    sleep 2.5
    local owner_pid; owner_pid="$(bus_owner_pid)"
    local pss_json='{}'
    if [[ -n "$owner_pid" ]]; then
      pss_json="$(python3 "$PSS_PY" "$owner_pid" --json 2>/dev/null || echo '{}')"
    fi
    local status; status="$(status_json || true)"
    python3 - "$VB_JOB_META" "$count" "$ok" "$status" "$pss_json" <<'PY'
import json, sys
meta = json.loads(sys.argv[1])
count = int(sys.argv[2])
ok = sys.argv[3] == "1"
try:
    status = json.loads(sys.argv[4]) if sys.argv[4] else None
except Exception:
    status = None
try:
    pss = json.loads(sys.argv[5]) if sys.argv[5] else {}
except Exception:
    pss = {}
sample = dict(meta)
sample.update({
    "id": "B-hide",
    "cycle_count": count,
    "cycles_ok": ok,
    "status": status,
    "windows": status.get("windows") if isinstance(status, dict) else None,
    "visible": status.get("visible") if isinstance(status, dict) else None,
    "pss_kib": pss.get("pss_kib"),
    "private_dirty_kib": pss.get("private_dirty_kib"),
    "threads": pss.get("threads"),
    "children": pss.get("children"),
    "processes": pss.get("processes", []),
})
print(json.dumps(sample, separators=(",", ":")), flush=True)
PY
    stop_bus_owner
  done
}

run_b_close() {
  local bin; bin="$(app_bin "$APP")"
  start_bus
  build_meta "$bin"
  BUS="$(bus_name_for "$APP")"
  OBJ="$(obj_path_for "$APP")"
  "$bin" > "$HOME/owner.log" 2>&1 &
  OWNER_PID=$!
  OWN_PIDS+=("$OWNER_PID")
  local i=0
  while ((i < 400)); do
    [[ -n "$(bus_owner_pid)" && "$(status_visible)" == "True" ]] && break
    sleep 0.05
    i=$((i + 1))
  done
  local owner_pid; owner_pid="$(bus_owner_pid)"
  if [[ -z "$owner_pid" ]]; then die "app owner did not start for B-close"; fi
  VB_BUS="$BUS" VB_OBJ="$OBJ" VB_OWNER_PID="$owner_pid" python3 - "$VB_JOB_META" <<'PY'
import json, os, subprocess, sys, time
meta = json.loads(sys.argv[1])
bus, obj, pid = os.environ["VB_BUS"], os.environ["VB_OBJ"], int(os.environ["VB_OWNER_PID"])
start = time.monotonic_ns()
proc = subprocess.run(["busctl", "--user", "--auto-start=no", "call", bus, obj,
                       "org.vibranium.AppControl1", "GracefulClose"],
                      stdin=subprocess.DEVNULL, capture_output=True, text=True)
reply_ns = time.monotonic_ns()
while os.path.exists(f"/proc/{pid}"):
    try:
        with open(f"/proc/{pid}/stat", "r", encoding="utf-8", errors="replace") as f:
            raw = f.read()
        if raw[raw.rfind(")") + 2:].split()[0] == "Z":
            break
    except OSError:
        break
    if time.monotonic_ns() - reply_ns > 10_000_000_000:
        break
    time.sleep(0.002)
exit_ns = time.monotonic_ns()
remaining = 0
for entry in os.listdir("/proc"):
    if not entry.isdigit():
        continue
    try:
        with open(f"/proc/{entry}/stat", "r", encoding="utf-8", errors="replace") as f:
            raw = f.read()
        fields = raw[raw.rfind(")") + 2:].split()
        if len(fields) > 2 and int(fields[2]) == pid and fields[0] != "Z":
            remaining += 1
    except Exception:
        pass
sample = dict(meta)
sample.update({
    "id": "B-close",
    "wall_ms": round((exit_ns - start) / 1e6, 3),
    "reply_ms": round((reply_ns - start) / 1e6, 3),
    "exit_after_reply_ms": round((exit_ns - reply_ns) / 1e6, 3),
    "reply": proc.stdout.strip(),
    "reply_rc": proc.returncode,
    "remaining_processes": remaining,
})
print(json.dumps(sample, separators=(",", ":")), flush=True)
PY
  kill "$OWNER_PID" 2>/dev/null || true
  wait "$OWNER_PID" 2>/dev/null || true
  OWNER_PID=""
}

SAMPLES="$HOME/samples.jsonl"
: > "$SAMPLES"
case "$ID" in
  B-load) run_b_load ;;
  B-fwd) run_b_fwd ;;
  B-cold) run_b_cold ;;
  B-open) run_b_open ;;
  B-hover) run_b_hover ;;
  B-hide) run_b_hide ;;
  B-close) run_b_close ;;
  B-play) run_b_play ;;
esac >> "$SAMPLES"

# Persist only after the whole invocation succeeded; one JSON line per sample.
cat "$SAMPLES" >> "$OUT_FILE"
cat "$SAMPLES"
