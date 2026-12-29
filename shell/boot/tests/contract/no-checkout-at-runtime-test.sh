#!/bin/bash
# Suite: static/no-checkout-at-runtime - runtime path contract.
#
# Each of the eight apps is copied into its own generation root under a
# temporary directory (bin/, qml/, share/vibranium/icons) and started with
# --probe-open from an unrelated empty cwd. HOME is an empty fixture and
# VIBRANIUM is absent, so a binary that still probes the checkout, the cwd or
# ~/.local/share/vibranium cannot open or find its icons. Every app must finish
# with DONE=open and report a non-zero icon index count.

source "$(dirname "${BASH_SOURCE[0]}")/../../../../tests/shell/lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../tests/shell/lib/harness.sh"

t_init "no-checkout-at-runtime" "each app opens from a copied generation with an empty HOME and no VIBRANIUM"

require_tools bash base64 cp env find grep mkdir mktemp python3 timeout

ROOT="$VIBRANIUM_DIR"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/vb-no-checkout-at-runtime.XXXXXX")"
trap_add 'chmod -R u+w "$TMP" 2>/dev/null || true; rm -rf "$TMP"'

# The MPD player's --probe-open waits for a connected backend. In an empty
# environment its default endpoint is localhost:6600; provide a tiny MPD
# greeting fixture when nothing already listens there (the host may run mpd).
MPD_FIX_PID=""
if ! (exec 3<>/dev/tcp/127.0.0.1/6600) 2>/dev/null; then
  cat > "$TMP/fake-mpd.py" <<'PYEOF'
import socket, sys, threading, time
srv = socket.socket()
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", 6600))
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
  python3 "$TMP/fake-mpd.py" > "$TMP/fake-mpd.log" 2>&1 &
  MPD_FIX_PID=$!
  for _ in $(seq 1 50); do
    (exec 3<>/dev/tcp/127.0.0.1/6600) 2>/dev/null && break
    sleep 0.1
  done
fi
trap_add 'if [[ -n ${MPD_FIX_PID:-} ]]; then kill "$MPD_FIX_PID" 2>/dev/null || true; wait "$MPD_FIX_PID" 2>/dev/null || true; fi'

kv() {
  local file="$1" key="$2" line
  line="$(grep -a "KV ${key}=" "$file" 2>/dev/null | tail -n 1)"
  printf '%s' "${line##*KV ${key}=}"
}

app_artifact_root() {
  local artifact="$1" key root
  key="$(printf '%s' "$artifact" | tr '[:lower:]-' '[:upper:]_')"
  eval "root=\${VB_TEST_ARTIFACT_${key}:-}"
  if [[ -z "$root" ]]; then
    root="$ROOT/src/apps/$artifact/build"
  fi
  printf '%s' "$root"
}

make_png() {
  printf '%s' 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=' \
    | base64 -d > "$1"
}

icon_count() {
  python3 - "$1" <<'PY'
import json
import re
import sys

for line in reversed(open(sys.argv[1], errors="replace").read().splitlines()):
    match = re.search(r"KV open (\{.*\})\s*$", line)
    if not match:
        continue
    try:
        doc = json.loads(match.group(1))
    except json.JSONDecodeError:
        continue
    value = doc.get("icons", -1)
    print(value if isinstance(value, int) else -1)
    raise SystemExit(0)
print(-1)
PY
}

check_app() {
  local app="$1" arg_kind="$2" arg_value="$3"
  local srcroot case_dir gen log rc icons arg

  srcroot="$(app_artifact_root "$app")"
  case_dir="$TMP/$app"
  gen="$case_dir/gen"
  mkdir -p "$case_dir/home" "$case_dir/run/vibranium" "$case_dir/cwd" "$case_dir/fixtures"
  chmod 700 "$case_dir/run" "$case_dir/run/vibranium"

  if [[ ! -x "$srcroot/bin/vb-app-$app" || ! -d "$srcroot/qml" ]]; then
    t_no "$app artifact has bin and qml" "$srcroot"
    return
  fi
  if [[ ! -d "$srcroot/share/vibranium/icons" ]] ||
    [[ -z "$(find "$srcroot/share/vibranium/icons" -type f -print -quit)" ]]; then
    t_no "$app artifact carries share/vibranium/icons" "$srcroot"
    return
  fi
  mkdir -p "$gen"
  cp -a "$srcroot/bin" "$srcroot/qml" "$srcroot/share" "$gen/"
  t_ok "$app copied into an isolated generation" "$gen"
  t_true "$app generation carries icons" test -d "$gen/share/vibranium/icons"

  case "$arg_kind" in
    canvas)
      printf '{"format":"vibranium.canvas","version":1,"shapes":{},"pages":[{"id":"page-1","name":"Page 1","cameras":{}}]}' \
        > "$case_dir/fixtures/drawing.canvas"
      arg="$case_dir/fixtures/drawing.canvas"
      ;;
    png)
      make_png "$case_dir/fixtures/pic.png"
      arg="$case_dir/fixtures/pic.png"
      ;;
    text)
      printf 'alpha\nbeta\ngamma\n' > "$case_dir/fixtures/note.txt"
      arg="$case_dir/fixtures/note.txt"
      ;;
    folder)
      mkdir -p "$case_dir/fixtures/docs"
      arg="$case_dir/fixtures/docs"
      ;;
    literal)
      arg="$arg_value"
      ;;
  esac

  log="$case_dir/open.log"
  (
    cd "$case_dir/cwd" || exit 1
    local -a env_args=(
      "PATH=/usr/local/bin:/usr/bin:/bin"
      "HOME=$case_dir/home"
      "XDG_RUNTIME_DIR=$case_dir/run"
      "QT_QPA_PLATFORM=offscreen"
      "QT_FORCE_STDERR_LOGGING=1"
      "LANG=C.UTF-8"
      "LC_ALL=C.UTF-8"
    )
    env -i "${env_args[@]}" timeout 300 "$gen/bin/vb-app-$app" --probe-open "$arg" \
      < /dev/null > "$log" 2>&1
  )
  rc=$?
  t_eq "$app --probe-open exits 0" "0" "$rc"
  t_eq "$app --probe-open finished" "open" "$(kv "$log" DONE)"
  icons="$(icon_count "$log")"
  if [[ "$icons" =~ ^[0-9]+$ ]] && (( icons > 0 )); then
    t_ok "$app icon index reports entries" "$icons"
  else
    t_no "$app icon index reports entries" "$icons"
    t_note "$app log tail: $(tail -n 20 "$log" | tr '\n' '|')"
  fi
}

t_section "each app resolves its own generation and icons"
check_app canvas canvas -
check_app paint png -
check_app text-editor text -
check_app file-manager folder -
check_app media-player png -
check_app mpd-player literal x
check_app audio-settings literal x
check_app yt-music literal "https://music.youtube.com/"

t_summary
