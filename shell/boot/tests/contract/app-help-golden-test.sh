#!/bin/bash
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../.. && pwd)"
  export VB_REPO_ROOT
fi
# Suite: byte-exact help pages for `app` and its branches. The app pages
# are served locally by vb-shell; the fake transport supplies the remaining
# QS descriptors. The client must render them exactly as the snapshots.

source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"

t_init "app-help-golden" "four byte-exact app help pages and no Output sections"

CLIENT="$VIBRANIUM_DIR/src/commands/vb-shell"
FIXTURE="$TESTS_SHELL_DIR/fixtures/cli/fixtures"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/vb-app-help.XXXXXX")"
trap_add 'rm -rf "$WORK"'
export PATH="$FIXTURE:$PATH"
export VIBRANIUM="$VIBRANIUM_DIR"
export PYTHONPYCACHEPREFIX="${TMPDIR:-/tmp}/opencode/vb-app-help-pycache"

export VIBRANIUM_RUNTIME="$WORK/runtime"
export FAKE_QS_MODE_FILE="$WORK/mode"
export FAKE_QS_LOG="$WORK/qs.log"
mkdir -p "$VIBRANIUM_RUNTIME"
echo ok >"$FAKE_QS_MODE_FILE"
: >"$FAKE_QS_LOG"
python3 -B "$FIXTURE/shell_socket.py" "$VIBRANIUM_RUNTIME/shell.sock" \
  "$FAKE_QS_MODE_FILE" "$FAKE_QS_LOG" "$VIBRANIUM_DIR" &
SOCKET_PID=$!
trap_add 'kill "$SOCKET_PID" 2>/dev/null || true; wait "$SOCKET_PID" 2>/dev/null || true'
for _ in $(seq 1 100); do
  [[ -S "$VIBRANIUM_RUNTIME/shell.sock" ]] && break
  sleep 0.05
done

export FAKE_QS_MODE="ok"

check_page() {
  local label="$1" mode="$2" golden="$3"
  shift 3
  echo "${mode:-ok}" >"$FAKE_QS_MODE_FILE"
  FAKE_QS_MODE="$mode"
  python3 -B "$CLIENT" "$@" >"$WORK/out" 2>"$WORK/err"
  t_status "$label exits 0" 0 python3 -B "$CLIENT" "$@"
  t_eq "$label has no stderr" "" "$(cat "$WORK/err")"
  t_eq "$label matches the snapshot byte for byte" "0" "$(cmp -s "$WORK/out" "$golden"; echo $?)"
  t_eq "$label ends with one LF" "1" "$(python3 - "$WORK/out" <<'PY'
import sys
b = open(sys.argv[1], 'rb').read()
print(1 if b.endswith(b'\n') and not b.endswith(b'\n\n') else 0)
PY
)"
  t_eq "$label has no trailing blanks" "0" "$(grep -c '[[:blank:]]$' "$WORK/out")"
  t_not_contains "$label has no Output section" "Output:" "$(cat "$WORK/out")"
  t_not_contains "$label has no Arguments section" "Arguments:" "$(cat "$WORK/out")"
}

cat >"$WORK/golden1" <<'EOF'
Usage: vb-shell app

Manage Vibranium's Quickshell apps

Commands:
  list    List all known apps
  open    Open ID
  close   Close ID
  toggle  Toggle ID window
  call    Manipulate ID with its IPC

Notes:
  Use 'vb-shell app call help' to see available per-app calls
EOF

cat >"$WORK/golden2" <<'EOF'
Usage: vb-shell app call <ID>

Explicit per-app commands

Commands:
  list <ID>  List supported commands for ID

Notes:
  Use 'vb-shell app list' to see available apps

Examples:
  vb-shell app call list audioSettings
  vb-shell app call audioSettings help
EOF

cat >"$WORK/golden3" <<'EOF'
Usage: vb-shell app call audioSettings

Audio Settings: native Pavucontrol replacement, with Pipewire node graph included

Commands:
  openTab   <TAB>  Open Audio Settings with <TAB> focused
  selectTab <TAB>  Select a <TAB> in existing window
  status           Audio Settings status

Notes:
  Valid tab ids are: apps, devices, recording, equalizer, configuration, graph

Examples:
  vb-shell app call audioSettings openTab configuration
  vb-shell app call audioSettings selectTab devices
  vb-shell app call audioSettings status
EOF

cat >"$WORK/golden4" <<'EOF'
Usage: vb-shell app call mediaPlayer

A simple, Vibranium-native media player and editor

Commands:
  openPath [<PATH>]  Open a media file in <PATH>
  status             Media Player status

Examples:
  vb-shell app call mediaPlayer openPath /home/user/Pictures/my-image.png
  vb-shell app call mediaPlayer status
EOF

t_section "snapshot 1 - vb-shell app"
check_page "the app page" "" "$WORK/golden1" app
t_not_contains "a target root never prints Examples" "Examples:" "$(cat "$WORK/out")"

t_section "snapshot 2 - vb-shell app call"
check_page "the call branch" "" "$WORK/golden2" app call

t_section "snapshot 3 - vb-shell app call audioSettings"
check_page "the audio settings page" "" "$WORK/golden3" app call audioSettings

t_section "snapshot 4 - vb-shell app call mediaPlayer"
check_page "the media player page" "" "$WORK/golden4" app call mediaPlayer

t_section "audio volume options share one column (no placeholder on toggle/get)"
cat >"$WORK/golden-volume" <<'EOF'
Usage: vb-shell audio volume

Default output level and mute

Commands:
  up    [step <N>]  Raise the default output volume
  down  [step <N>]  Lower the default output volume
  toggle            Mute or unmute the default output
  get               Get current default output level
  set   <N>         Set the output level, 0-200 percent

Examples:
  vb-shell audio volume up step 10
EOF
check_page "the volume controller" golden-audio-volume "$WORK/golden-volume" audio volume
t_eq "up/down/set options share the toggle column" "1" \
  "$(python3 - "$WORK/out" <<'PY'
import sys
lines = open(sys.argv[1], encoding='utf-8').read().splitlines()
start = lines.index('Commands:') + 1
block = lines[start:start + 5]
cols = set()
for line in block:
    places = [p for p in (line.find('<'), line.find('[')) if p >= 0]
    if places:
        cols.add(min(places))
bare = [len(line[:len(line) - len(line.lstrip()) + 6]) for line in block
        if '<' not in line and '[' not in line]
print(1 if len(cols) == 1 and all(c == next(iter(cols)) for c in bare) else 0)
PY
)"

t_section "root clipboard shows controllers only"
cat >"$WORK/golden-clip-root" <<'EOF'
Usage: vb-shell clipboard

clipboard history and system selection

Commands:
  window  Control the clipboard panel
  list    List clipboard rows by bucket
  pin     Pin one normal-bucket row
  unpin   Unpin one pinned-bucket row
  purge   Delete one row by bucket
  clear   Clear one bucket
  select  Seat one row of the open panel's current filter
  copy    Write new data to the system clipboard from the terminal
EOF
check_page "the clipboard root" golden-clipboard-root "$WORK/golden-clip-root" clipboard
t_eq "root clipboard has exactly one window row" "1" "$(grep -c '^  window ' "$WORK/out")"
t_eq "root clipboard has no window children" "0" \
  "$(grep -Ec '^  window (open|close|toggle)' "$WORK/out")"
t_eq "root clipboard has no placeholders" "0" "$(grep -c '[<[]' "$WORK/out")"

t_section "clipboard controller help pages"
cat >"$WORK/golden-clip-window" <<'EOF'
Usage: vb-shell clipboard window

Clipboard panel visibility

Commands:
  open   [pinned]  Show the clipboard panel
  close            Hide the clipboard panel
  toggle [pinned]  Show or hide the clipboard panel

Examples:
  vb-shell clipboard window open
  vb-shell clipboard window toggle
  vb-shell clipboard window toggle pinned
EOF
check_page "the clipboard window controller" golden-clipboard-window "$WORK/golden-clip-window" clipboard window
t_not_contains "window page has no Output section" "Output:" "$(cat "$WORK/out")"

cat >"$WORK/golden-clip-list" <<'EOF'
Usage: vb-shell clipboard list

Clipboard buckets and the current filtered view

Commands:
  list          List the regular bucket with safe previews
  list pinned   List the pinned bucket with safe previews
  list current  List the open panel's current filtered projection

Examples:
  vb-shell clipboard list
  vb-shell clipboard list pinned
EOF
check_page "the clipboard list controller" golden-clipboard-list "$WORK/golden-clip-list" clipboard list
t_not_contains "list page has no Output section" "Output:" "$(cat "$WORK/out")"

t_section "clipboard leaf and copy controller help"
cat >"$WORK/golden-clip-open" <<'EOF'
Usage: vb-shell clipboard window open [pinned]

Show the clipboard panel

Notes:
  The optional 'pinned' literal opens the pinned view; it has no argument label

Examples:
  vb-shell clipboard window open
  vb-shell clipboard window open pinned
EOF
check_page "the clipboard window open leaf" golden-clip-window-open "$WORK/golden-clip-open" clipboard window open
t_not_contains "no Options section on the leaf" "Options:" "$(cat "$WORK/out")"
t_not_contains "no PINNED label on the leaf" "PINNED" "$(cat "$WORK/out")"

cat >"$WORK/golden-clip-copy" <<'EOF'
Usage: vb-shell clipboard copy

Write new data to the system clipboard from the terminal

Commands:
  entry regular|pinned <INDEX>   Put one bucket row back on the system clipboard
  text                 <TEXT|->  Copy UTF-8 text from one literal word or stdin
  uri                  <URI>     Copy one absolute URI as text/uri-list
  file                 <PATH>    Copy one file or directory URI, resolved from the caller's cwd
  image                <MIME> -  Copy image bytes from stdin

Notes:
  verbs are 'entry', 'text', 'uri', 'file' and 'image'
  No history entry is injected by a stream write; the shell's watcher captures it
  The shell is confirmed with 'clipboard ping' before a stream write runs

Examples:
  vb-shell clipboard copy entry regular 0
  vb-shell clipboard copy text 'hello'
  vb-shell clipboard copy uri 'https://example.org/a'
  vb-shell clipboard copy file ./notes.txt
  vb-shell clipboard copy image image/png - < shot.png
EOF
check_page "the clipboard copy controller" golden-clipboard-copy "$WORK/golden-clip-copy" clipboard copy
t_contains "copy controller teaches entry" "entry regular|pinned <INDEX>" "$(cat "$WORK/out")"

t_section "root bar help lists bare branch nouns, no placeholders"
cat >"$WORK/golden-bar-root" <<'EOF'
Usage: vb-shell bar

Query and manipulate Vibranium's status bar

Commands:
  enable      Enable the statusbar
  disable     Disable the statusbar
  toggle      Toggle the statusbar
  show        Unhide the statusbar
  hide        Hide the statusbar
  showToggle  Show/Hide the statusbar temporarly
  position    Read or pin the bar edge
  layout      Read or validate the complete slot layout
  module      Inspect and operate configured bar modules
EOF
check_page "the bar root" golden-bar-root "$WORK/golden-bar-root" bar
t_eq "no angle-bracket placeholders in root bar help" "0" \
  "$(grep -c '[<[]' "$WORK/out")"

t_section "bare bar position set is a one-line usage"
echo bar-position-usage >"$FAKE_QS_MODE_FILE"
FAKE_QS_MODE=bar-position-usage
python3 -B "$CLIENT" bar position set >"$WORK/out" 2>"$WORK/err"
t_eq "only the usage line is printed" "Usage: vb-shell bar position set top|bottom|toggle" \
  "$(cat "$WORK/out")"
t_eq "no second line is printed" "1" "$(wc -l < "$WORK/out")"
t_empty "stderr stays clean" "$(cat "$WORK/err")"

t_section "audio stream controller help"
cat >"$WORK/golden-stream" <<'EOF'
Usage: vb-shell audio stream <ID> [<ACTION>]

Per-application stream controls

Commands:
  list                    Live application playback and capture streams
  <ID> set <N>            Set an application stream's level, 0-150 percent
  <ID> mute <BOOL>        Set an application stream's explicit mute
  <ID> route <DEVICE>     Move an application stream to a matching device
  route-status <REQUEST>  Read the state of one stream route request

Notes:
  Stream IDs come from 'vb-shell audio stream list'
  Device refs come from 'audio sink list' or 'audio source list'

Examples:
  vb-shell audio stream list
  vb-shell audio stream n1.2 set 50
  vb-shell audio stream route-status r1.1
EOF
check_page "the stream controller" golden-audio-stream "$WORK/golden-stream" audio stream
t_not_contains "stream help has no Arguments section" "Arguments:" "$(cat "$WORK/out")"
t_contains "stream help quotes the list command" "'vb-shell audio stream list'" "$(cat "$WORK/out")"

t_section "a missing id teaches before showing a minimal help page"
for verb in open toggle; do
  echo "app-${verb}-help" >"$FAKE_QS_MODE_FILE"
  FAKE_QS_MODE="app-${verb}-help"
  python3 -B "$CLIENT" app "$verb" >"$WORK/out" 2>"$WORK/err"
  t_status "app $verb with no id succeeds" 0 python3 -B "$CLIENT" app "$verb"
  t_eq "app $verb starts with the teaching line" \
    "Use 'app list' to see available apps" "$(head -1 "$WORK/out")"
  t_eq "app $verb has the blank line" "" "$(sed -n 2p "$WORK/out")"
  t_contains "app $verb help shows Usage" "Usage: vb-shell app $verb <ID>" "$(cat "$WORK/out")"
  t_contains "app $verb help shows Examples" "Examples:" "$(cat "$WORK/out")"
  t_contains "app $verb help has the concrete example" \
    "vb-shell app $verb audioSettings" "$(cat "$WORK/out")"
  t_not_contains "app $verb help has no summary or notes" "Notes:" "$(cat "$WORK/out")"
  t_not_contains "app $verb help has no Arguments" "Arguments:" "$(cat "$WORK/out")"
  t_not_contains "app $verb help has no Output" "Output:" "$(cat "$WORK/out")"
done
echo ok >"$FAKE_QS_MODE_FILE"
FAKE_QS_MODE=ok

t_section "the leaf help pages on app open, close and toggle"
for verb in open close toggle; do
  python3 -B "$CLIENT" app "$verb" help >"$WORK/leaf" 2>"$WORK/err"
  t_status "app $verb help exits 0" 0 python3 -B "$CLIENT" app "$verb" help
  t_contains "app $verb help shows Usage" "Usage: vb-shell app $verb" "$(cat "$WORK/leaf")"
  t_not_contains "app $verb help has no Notes section" "Notes:" "$(cat "$WORK/leaf")"
  t_not_contains "app $verb help has no Arguments section" "Arguments:" "$(cat "$WORK/leaf")"
  t_not_contains "app $verb help has no Output section" "Output:" "$(cat "$WORK/leaf")"
done

t_section "an unknown app id is a local usage error"
python3 -B "$CLIENT" app close bogusApp >"$WORK/out" 2>"$WORK/err"
t_status "an unknown id exits 2" 2 python3 -B "$CLIENT" app close bogusApp
t_contains "an unknown id reports unknown app" "unknown app" "$(cat "$WORK/out")"
python3 -B "$CLIENT" --json app close bogusApp >"$WORK/out" 2>"$WORK/err"
t_eq "the JSON envelope names the refusal" "unknown app" \
  "$(python3 - "$WORK/out" <<'PY'
import json, sys
print(json.load(open(sys.argv[1]))["error"])
PY
)"

t_summary
