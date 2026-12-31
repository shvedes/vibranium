#!/bin/bash
# Suite: file-manager-backend - the JSON-lines native backend that owns every
# filesystem mutation, driven as a real subprocess with an isolated HOME.
#
# Split from file-manager-contract so the protocol runtime (build, list/rename/
# copy/trash, streamed search, cancellation, mounts, archives, thumbnails) can
# run independently of the 900 static wiring assertions. The binary is built
# through lib/nativebuild.sh: the compile is parallel, cached across runs, and
# keyed on every input, so neither suite pays for the other's build.

source "$(dirname "${BASH_SOURCE[0]}")/../../../../../tests/shell/lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../../tests/shell/lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../../tests/shell/lib/nativebuild.sh"

t_init "file-manager-backend" "the native File Manager protocol and its runtime guarantees"

require_tools awk c++ cc dbus-daemon git grep jq make mkfifo pkg-config python3 readelf sed seq sort timeout truncate

FM_BACKEND="$VIBRANIUM_DIR/src/apps/file-manager"
BUILD="$VIBRANIUM_DIR/src/commands/vb-native"

t_section "the native backend builds cleanly"
TMP="$(mktemp -d)"
trap_add 'rm -rf "$TMP"'
if native_build "$FM_BACKEND" "$TMP/build" \
    "$VIBRANIUM_DIR/src/lib/ipc" "$VIBRANIUM_DIR/src/build" \
    >"$TMP/build.log" 2>&1; then
  t_ok "the backend compiles" "make BUILD_DIR=$TMP/build"
else
  t_no "the backend compiles" "$(cat "$TMP/build.log")"
  t_summary
  exit 1
fi
APP_BIN="$TMP/build/bin/vb-app-file-manager"
HARNESS_BIN="${VB_FILE_MANAGER_HARNESS_BIN:-$TMP/build/tests/file-manager-backend-harness}"
if [[ ! -x "$HARNESS_BIN" ]]; then
  make -s -C "$FM_BACKEND" BUILD_DIR="$TMP/build" backend-harness >/dev/null 2>&1 || true
fi
# The protocol fixtures drive the test-only stdio harness; the shipped
# app binary no longer speaks the pipe protocol.
BIN="$HARNESS_BIN"
t_file "the app binary is produced" "$APP_BIN"
t_file "the test backend harness is produced" "$BIN"
t_file "the IPC static archive is produced" "$TMP/build/obj/libvb-native-ipc.a"
t_file "the MediaInfo static archive is produced" "$TMP/build/obj/libvb-mediainfo.a"
t_empty "worker supervision is no longer linked" "$(find "$TMP/build" -name libvb-worker.a 2>/dev/null)"
t_empty "the component installs no library payload" "$(find "$TMP/build/lib" -type f 2>/dev/null)"
t_eq "the build produces the single app binary" \
  "$TMP/build/bin/vb-app-file-manager" "$(find "$TMP/build/bin" -type f | LC_ALL=C sort)"
if readelf -d "$APP_BIN" | grep -Eq 'NEEDED.*libvips'; then
  t_ok "image thumbnails link libvips directly" "the backend links libvips"
else
  t_no "image thumbnails link libvips directly" "libvips is not linked"
fi
if pkg-config --exists libffmpegthumbnailer libavformat libavutil 2>/dev/null; then
  if readelf -d "$APP_BIN" | grep -Eq 'NEEDED.*libffmpegthumbnailer'; then
    t_ok "video thumbnails link libffmpegthumbnailer directly" "the backend links libffmpegthumbnailer"
  else
    t_no "video thumbnails link libffmpegthumbnailer directly" "libffmpegthumbnailer is not linked"
  fi
elif readelf -d "$APP_BIN" | grep -Eq 'NEEDED.*(libffmpegthumbnailer|libavformat|libavutil)'; then
  t_no "video thumbnails build without media codecs" "a media codec is linked without pkg-config metadata"
else
  t_ok "video thumbnails build without media codecs" "optional codec libraries are absent"
fi

WORK="$TMP/work"
mkdir -p "$WORK/sub" "$TMP/home" "$TMP/data"
printf 'alpha\n' > "$WORK/a.txt"
printf 'beta\n' > "$WORK/b.txt"
printf '{"id":"1","cmd":"trash","paths":["%s"]}\n' "$WORK/a.txt" > "$TMP/requests"
printf '{"id":"2","cmd":"list","path":"%s"}\n' "$WORK" >> "$TMP/requests"
printf '{"id":"3","cmd":"mkdir","path":"%s/new folder"}\n' "$WORK" >> "$TMP/requests"
printf '{"id":"4","cmd":"newFile","path":"%s/new folder/blank.txt"}\n' "$WORK" >> "$TMP/requests"
printf '{"id":"5","cmd":"copy","sources":["%s/b.txt"],"destination":"%s/sub"}\n' "$WORK" "$WORK" >> "$TMP/requests"
printf '{"id":"6","cmd":"rename","path":"%s/sub/b.txt","name":"renamed.txt"}\n' "$WORK" >> "$TMP/requests"
printf '{"id":"7","cmd":"search","root":"%s","query":"renamed"}\n' "$WORK" >> "$TMP/requests"
printf '{"id":"8","cmd":"trashList"}\n' >> "$TMP/requests"
printf '{"id":"9","cmd":"restoreTrash","paths":["%s/data/Trash/files/a.txt"]}\n' "$TMP" >> "$TMP/requests"
printf '{"id":"10","cmd":"delete","paths":["%s/sub/renamed.txt"]}\n' "$WORK" >> "$TMP/requests"
printf '{"id":"11","cmd":"usage","path":"%s"}\n' "$WORK" >> "$TMP/requests"

HOME="$TMP/home" XDG_DATA_HOME="$TMP/data" "$BIN" --vb-backend < "$TMP/requests" > "$TMP/replies" 2>"$TMP/errors"
t_empty "the backend writes no stderr" "$(<"$TMP/errors")"
t_eq "every request answers successfully" "11" "$(jq -r 'select(.id != null) | select(.ok == true) | .id' "$TMP/replies" | wc -l | tr -d ' ')"
t_eq "the ready handshake is the first line" "ready" "$(head -1 "$TMP/replies" | jq -r '.event')"

t_eq "trash moves the source into the XDG trash" "$TMP/data/Trash/files/a.txt" \
  "$(jq -r 'select(.id == "1" and has("ok")) | .result.trashed[0]' "$TMP/replies")"
t_eq "list returns the surviving file and folder" "b.txt sub" \
  "$(jq -r 'select(.id == "2") | .result.entries[].name' "$TMP/replies" | sort | paste -sd' ' -)"
t_eq "list counts two files after the trash" "1" \
  "$(jq -r 'select(.id == "2") | .result.stats.files' "$TMP/replies")"
t_eq "list entries carry owner/group/created" "true" \
  "$(jq -r 'select(.id == "2") | .result.entries[] | select(.name == "b.txt") | (.owner != "" and .group != "" and (.created | type == "number"))' "$TMP/replies")"
t_eq "list entries carry a four-digit octal mode" "true" \
  "$(jq -r 'select(.id == "2") | .result.entries[] | select(.name == "b.txt") | (.octal | test("^[0-7]{4}$"))' "$TMP/replies")"
t_eq "mkdir creates the folder" "true" \
  "$(jq -r 'select(.id == "3") | .ok' "$TMP/replies")"
t_true "mkdir landed on disk" "$([ -d "$WORK/new folder" ] && echo true || echo false)"
t_file "newFile creates the file" "$WORK/new folder/blank.txt"
t_contains "copy reports its target" "$WORK/sub/b.txt" \
  "$(jq -r 'select(.id == "5" and has("ok")) | .result.targets[]' "$TMP/replies")"
t_eq "rename reports the new name" "renamed.txt" \
  "$(jq -r 'select(.id == "6") | .result.entry.name' "$TMP/replies")"
t_no_file "rename leaves no source behind" "$WORK/sub/b.txt"
t_contains "search finds the renamed file" "renamed.txt" \
  "$(jq -r 'select(.id == "7") | .result.entries[].name' "$TMP/replies")"
t_eq "list entries report whether the mode can be changed" "true" \
  "$(jq -r 'select(.id == "2") | .result.entries[] | select(.name == "b.txt") | (.executableEditable | type == "boolean")' "$TMP/replies")"
t_eq "the current user can chmod a file they own" "true" \
  "$(jq -r 'select(.id == "2") | .result.entries[] | select(.name == "b.txt") | .executableEditable' "$TMP/replies")"
t_eq "trashList exposes the original path" "$WORK/a.txt" \
  "$(jq -r 'select(.id == "8") | .result.entries[0].originalPath' "$TMP/replies")"
t_file "restoreTrash puts the file back" "$WORK/a.txt"
t_no_file "delete removes the renamed copy" "$WORK/sub/renamed.txt"
t_eq "usage reports the folder budget" "2" \
  "$(jq -r 'select(.id == "11") | .result.folders' "$TMP/replies")"

t_section "the listing family has a typed in-process parity test"
mkdir -p "$TMP/parity/stream" "$TMP/parity/sub"
printf 'alpha\n' > "$TMP/parity/a.txt"
printf 'beta beta\n' > "$TMP/parity/b.log"
printf 'hidden\n' > "$TMP/parity/.hidden"
for index in $(seq -w 1 320); do : > "$TMP/parity/stream/bulk-$index.txt"; done
if HOME="$TMP/home" "$BIN" --listing-parity "$TMP/parity" \
    "$TMP/parity/missing" "$TMP/parity/a.txt" \
    >"$TMP/listing-parity-out" 2>"$TMP/listing-parity-err"; then
  t_ok "fixture requests replay identically through the JSON and typed listing paths" \
    "$(<"$TMP/listing-parity-out")"
else
  t_no "fixture requests replay identically through the JSON and typed listing paths" \
    "$(<"$TMP/listing-parity-err")"
fi
t_eq "the listing parity run covers every fixture without a mismatch" \
  "LISTING_PARITY cases=13 mismatches=0 lines=15" "$(<"$TMP/listing-parity-out")"
t_empty "the listing parity run writes no stderr" "$(<"$TMP/listing-parity-err")"

t_section "the stat and operations family has a typed in-process parity test"
mkdir -p "$TMP/statops-home" "$TMP/statops-data" "$TMP/statops-parity"
if HOME="$TMP/statops-home" XDG_DATA_HOME="$TMP/statops-data" \
    "$BIN" --statops-parity "$TMP/statops-parity" \
    >"$TMP/statops-parity-out" 2>"$TMP/statops-parity-err"; then
  t_ok "fixture requests replay identically through the JSON and typed stat/operations paths" \
    "$(<"$TMP/statops-parity-out")"
else
  t_no "fixture requests replay identically through the JSON and typed stat/operations paths" \
    "$(<"$TMP/statops-parity-err")"
fi
t_eq "the stat/operations parity run covers every fixture without a mismatch" \
  "STATOPS_PARITY cases=36 mismatches=0 lines=59" "$(<"$TMP/statops-parity-out")"
t_empty "the stat/operations parity run writes no stderr" "$(<"$TMP/statops-parity-err")"

t_section "a refreshed folder can continue in streamed pages"
mkdir -p "$TMP/pages/z"
touch "$TMP/pages/a" "$TMP/pages/b" "$TMP/pages/c"
first="$(printf '{"id":1,"cmd":"list","path":"%s","limit":2}\n' "$TMP/pages" |
  HOME="$TMP/home" "$BIN" --vb-backend | jq -c 'select(.ok).result')"
next="$(jq -c '{id:2,cmd:"list",path,stream:true,cursor,snapshot}' <<<"$first" |
  HOME="$TMP/home" "$BIN" --vb-backend | jq -c 'select(.event == "entries")')"
t_eq "mixed framing preserves folders-first order across pages" "z a b c" \
  "$(printf '%s\n' "$first" "$next" | jq -r '.entries[].name' | paste -sd' ' -)"
t_eq "mixed framing covers every child exactly once" "a b c z" \
  "$(printf '%s\n' "$first" "$next" | jq -r '.entries[].name' | sort | paste -sd' ' -)"

folder_first="$(printf '{"id":1,"cmd":"list","path":"%s","limit":1}\n' "$TMP/pages" |
  HOME="$TMP/home" "$BIN" --vb-backend | jq -c 'select(.ok).result')"
after_folder="$(jq -c '{id:2,cmd:"list",path,limit:1,cursor,snapshot}' <<<"$folder_first" |
  HOME="$TMP/home" "$BIN" --vb-backend | jq -c 'select(.ok).result')"
t_eq "a directory cursor continues with files whose names sort earlier" "z a" \
  "$(printf '%s\n' "$folder_first" "$after_folder" | jq -r '.entries[].name' | paste -sd' ' -)"

t_section "streamed search publishes path matches while it walks"
SEARCH_ROOT="$TMP/search-root"
mkdir -p "$SEARCH_ROOT/Project/Sources" "$SEARCH_ROOT/.cache"
printf 'x\n' > "$SEARCH_ROOT/Project/Sources/app.cpp"
printf 'x\n' > "$SEARCH_ROOT/.cache/secret.tmp"
printf 'x\n' > "$SEARCH_ROOT/notes.txt"
printf '{"id":"s1","cmd":"search","root":"%s","query":"Sources/","showHidden":false,"stream":true}\n' \
  "$SEARCH_ROOT" > "$TMP/search-requests"
printf '{"id":"s2","cmd":"search","root":"%s","query":"secret","showHidden":false,"stream":true}\n' \
  "$SEARCH_ROOT" >> "$TMP/search-requests"
printf '{"id":"s3","cmd":"search","root":"%s","query":"secret","showHidden":true,"stream":true}\n' \
  "$SEARCH_ROOT" >> "$TMP/search-requests"
HOME="$TMP/home" XDG_DATA_HOME="$TMP/data" "$BIN" --vb-backend < "$TMP/search-requests" \
  > "$TMP/search-replies" 2>"$TMP/search-errors"
t_empty "the streamed searches write no stderr" "$(<"$TMP/search-errors")"
t_eq "a streamed search answers before its terminal reply" "entries" \
  "$(sed -n '2p' "$TMP/search-replies" | jq -r '.event')"
t_contains "a folder in the relative path selects its children" "app.cpp" \
  "$(jq -r 'select(.id == "s1" and .event == "entries") | .entries[].name' "$TMP/search-replies")"
t_eq "the matching folder itself is not a path hit" "0" \
  "$(jq -r 'select(.id == "s1" and .event == "entries") | .entries[] | select(.name == "Sources") | 1' "$TMP/search-replies" | wc -l | tr -d ' ')"
t_eq "the terminal streamed reply carries totals only" "0" \
  "$(jq -r 'select(.id == "s1" and has("ok")) | .result.entries | length' "$TMP/search-replies")"
t_eq "the terminal streamed reply reports its match count" "1" \
  "$(jq -r 'select(.id == "s1" and has("ok")) | .result.count' "$TMP/search-replies")"
t_eq "hidden entries stay out when hidden is off" "0" \
  "$(jq -r 'select(.id == "s2" and has("ok")) | .result.count' "$TMP/search-replies")"
t_eq "hidden entries arrive when hidden is on" "1" \
  "$(jq -r 'select(.id == "s3" and has("ok")) | .result.count' "$TMP/search-replies")"


t_section "git signs resolve by raw path for listings and search"
GIT_SIGNS="$TMP/git-signs"
mkdir -p "$GIT_SIGNS/sub/deep" "$TMP/git-home"
git -C "$GIT_SIGNS" init -q
printf 'one\n' > "$GIT_SIGNS/a.txt"
printf 'two\n' > "$GIT_SIGNS/b.txt"
printf 'sub\n' > "$GIT_SIGNS/sub/c.txt"
printf 'deep\n' > "$GIT_SIGNS/sub/deep/d.txt"
git -C "$GIT_SIGNS" add .
git -C "$GIT_SIGNS" -c user.name=Test -c user.email=test@example.com commit -qm initial
printf 'changed\n' >> "$GIT_SIGNS/a.txt"
rm "$GIT_SIGNS/b.txt"
printf 'new\n' > "$GIT_SIGNS/untracked.txt"
printf 'added\n' > "$GIT_SIGNS/added.txt"
git -C "$GIT_SIGNS" add added.txt
printf 'changed\n' >> "$GIT_SIGNS/sub/c.txt"
git -C "$GIT_SIGNS" add sub/c.txt
printf 'nested\n' > "$GIT_SIGNS/sub/deep/nested.txt"
rm "$GIT_SIGNS/sub/deep/d.txt"
printf '%s\n' \
  '{"id":"g1","cmd":"list","path":"'"$GIT_SIGNS"'","showHidden":true}' \
  '{"id":"g1s","cmd":"gitSigns","root":"'"$GIT_SIGNS"'"}' \
  '{"id":"g2","cmd":"list","path":"'"$GIT_SIGNS"'/sub"}' \
  '{"id":"g2s","cmd":"gitSigns","root":"'"$GIT_SIGNS"'/sub"}' \
  '{"id":"g3","cmd":"search","root":"'"$GIT_SIGNS"'","query":"a.txt"}' \
  '{"id":"g4","cmd":"search","root":"'"$GIT_SIGNS"'","query":"nested.txt"}' \
  > "$TMP/git-requests"
HOME="$TMP/git-home" XDG_DATA_HOME="$TMP/data" "$BIN" --vb-backend \
  < "$TMP/git-requests" > "$TMP/git-replies" 2>"$TMP/git-errors"
t_empty "the git signs listings write no stderr" "$(<"$TMP/git-errors")"
t_eq "worktree modification carries the modified bit" "4" \
  "$(jq -r 'select(.id == "g1s") | .result.entries[] | select(.name == "a.txt") | .gitStatus' "$TMP/git-replies")"
t_eq "staged addition carries the added bit" "16" \
  "$(jq -r 'select(.id == "g1s") | .result.entries[] | select(.name == "added.txt") | .gitStatus' "$TMP/git-replies")"
t_eq "untracked file carries the untracked bit" "32" \
  "$(jq -r 'select(.id == "g1s") | .result.entries[] | select(.name == "untracked.txt") | .gitStatus' "$TMP/git-replies")"
t_eq "folders aggregate deleted, modified and untracked descendants" "38" \
  "$(jq -r 'select(.id == "g1s") | .result.entries[] | select(.name == "sub") | .gitStatus' "$TMP/git-replies")"
t_eq "folders carry per-category descendant counts" "0,1,1,0,0,1" \
  "$(jq -r 'select(.id == "g1s") | .result.entries[] | select(.name == "sub") | .gitCounts' "$TMP/git-replies")"
t_eq "a file counts as one in its category" "0,0,1,0,0,0" \
  "$(jq -r 'select(.id == "g1s") | .result.entries[] | select(.name == "a.txt") | .gitCounts' "$TMP/git-replies")"
t_eq "a local repository listing reports its repository context" "true" \
  "$(jq -r 'select(.id == "g1") | .result.inGitRepo' "$TMP/git-replies")"
t_eq "staged and unstaged masks are carried on entries" "16 0" \
  "$(jq -r 'select(.id == "g1s") | .result.entries[] | select(.name == "added.txt") | "\(.gitStaged) \(.gitUnstaged)"' "$TMP/git-replies")"
t_eq "the repository metadata folder stays clean" "0" \
  "$(jq -r 'select(.id == "g1") | .result.entries[] | select(.name == ".git") | .gitStatus' "$TMP/git-replies")"
t_eq "a deleted tracked file is not synthesized as a ghost row" "0" \
  "$(jq -r 'select(.id == "g1") | [.result.entries[] | select(.name == "b.txt")] | length' "$TMP/git-replies")"
t_eq "a subfolder listing carries scoped exact and aggregate bits" "4 34" \
  "$(jq -r 'select(.id == "g2s") | .result.entries[] | select(.name == "c.txt" or .name == "deep") | .gitStatus' "$TMP/git-replies" | sort -n | paste -sd' ' -)"
t_eq "search results carry the entry bits" "4 32" \
  "$(jq -r 'select(.id == "g3" or .id == "g4") | .result.entries[] | .gitStatus' "$TMP/git-replies" | paste -sd' ' -)"

# Private bus fixture for the network/diagnostics reads. These two
# commands instantiate the GIO volume monitor, whose unix monitor
# activates gvfs-udisks2-volume-monitor on the session bus; that daemon
# in turn needs a system bus to reach UDisks2. A clean container has no
# system bus socket at all, and GLib then writes one warning to the
# backend's stderr ("remote volume monitor with dbus name
# org.gtk.vfs.UDisks2VolumeMonitor is not supported") even though the
# GVfs VFS itself — the source of the scheme list these commands report
# — works through session-bus activation of gvfsd. Physical-drive
# enumeration is not what is under test here (the mounts section below
# starts its own bus and drives a UDisks2 fake); the monitor only has to start
# cleanly and report the drives of a machine with none. So this suite
# owns both buses: an empty private system bus and a private session
# bus started with DBUS_SYSTEM_BUS_ADDRESS pointing at it, which the
# D-Bus-activated monitor daemon inherits. No host bus, device or FUSE
# mount is involved, and both daemons are killed on cleanup below.
VB_FM_SYSBUS_PID="" VB_FM_SESSBUS_PID=""
fm_diag_fixture_cleanup() {
  local pid _try
  for pid in "${VB_FM_SESSBUS_PID:-}" "${VB_FM_SYSBUS_PID:-}"; do
    [[ -n $pid ]] || continue
    kill -TERM "$pid" 2>/dev/null || true
  done
  for pid in "${VB_FM_SESSBUS_PID:-}" "${VB_FM_SYSBUS_PID:-}"; do
    [[ -n $pid ]] || continue
    for _try in $(seq 1 50); do
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.02
    done
    kill -KILL "$pid" 2>/dev/null || true
  done
}
trap_add fm_diag_fixture_cleanup
mkdir -p "$TMP/buses"
mapfile -t _fm_bus_lines < <(dbus-daemon --session \
  --address="unix:path=$TMP/buses/sys.sock" --fork \
  --print-address=1 --print-pid=1)
VB_FM_SYSBUS_ADDR="${_fm_bus_lines[0]:-}"
VB_FM_SYSBUS_PID="${_fm_bus_lines[1]:-}"
mapfile -t _fm_bus_lines < <(DBUS_SYSTEM_BUS_ADDRESS="$VB_FM_SYSBUS_ADDR" \
  dbus-daemon --session --address="unix:path=$TMP/buses/sess.sock" --fork \
  --print-address=1 --print-pid=1)
VB_FM_SESSBUS_ADDR="${_fm_bus_lines[0]:-}"
VB_FM_SESSBUS_PID="${_fm_bus_lines[1]:-}"
t_not_empty "the private system bus fixture started" "$VB_FM_SYSBUS_ADDR"
t_not_empty "the private session bus fixture started" "$VB_FM_SESSBUS_ADDR"

# A CUPS endpoint with nothing listening, so the diagnostics CUPS rows
# are deterministic on every host (a developer machine may have a real
# scheduler and a default printer; the assertions below pin the
# no-scheduler reporting instead of whichever the host happens to run).
# Functional printing against a live scheduler is covered separately
# by fixtures/file-manager-cups.py against its own mock IPP server.
VB_FM_CLOSED_CUPS_PORT="$(python3 -c \
  'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')"

diag_state() {
  jq -r --arg name "$1" \
    'select(.id == "diag") | .result.daemons[] | select(.name == $name) | .state' \
    "$TMP/diagnostic-replies"
}
diag_cause() {
  jq -r --arg name "$1" \
    'select(.id == "diag") | .result.daemons[] | select(.name == $name) | .cause' \
    "$TMP/diagnostic-replies"
}

printf '{"id":"networks","cmd":"networks"}\n' > "$TMP/network-requests"
DBUS_SESSION_BUS_ADDRESS="$VB_FM_SESSBUS_ADDR" \
DBUS_SYSTEM_BUS_ADDRESS="$VB_FM_SYSBUS_ADDR" \
HOME="$TMP/home" XDG_DATA_HOME="$TMP/data" "$BIN" --vb-backend < "$TMP/network-requests" > "$TMP/network-replies" 2>"$TMP/network-errors"
t_empty "the network inventory writes no stderr" "$(<"$TMP/network-errors")"
t_eq "the network inventory answers with a scheme list and live mounts" "true" \
  "$(jq -r 'select(.id == "networks") | (.ok == true) and (.result.available | type == "boolean") and (.result.schemes | type == "array") and (.result.connected | type == "array")' "$TMP/network-replies")"
printf '{"id":"diag","cmd":"diagnostics"}\n' > "$TMP/diagnostic-requests"
DBUS_SESSION_BUS_ADDRESS="$VB_FM_SESSBUS_ADDR" \
DBUS_SYSTEM_BUS_ADDRESS="$VB_FM_SYSBUS_ADDR" \
CUPS_SERVER="127.0.0.1:$VB_FM_CLOSED_CUPS_PORT" \
HOME="$TMP/home" XDG_DATA_HOME="$TMP/data" "$BIN" --vb-backend < "$TMP/diagnostic-requests" > "$TMP/diagnostic-replies" 2>"$TMP/diagnostic-errors"
t_empty "the diagnostics read writes no stderr" "$(<"$TMP/diagnostic-errors")"
t_eq "the handshake exposes the thumbnail worker budget" "true" \
  "$(jq -r 'select(.event == "ready") | ((.thumbnailWorkers | type == "number" and . >= 1) and (has("startupMs") | not))' "$TMP/diagnostic-replies")"
t_eq "diagnostics include thumbnail, archive, desktop-entry and print libraries" "gvfs,gvfs-mtp,glib,mediainfo,libvips,libffmpegthumbnailer,libarchive,liblzma,libzip,cups,cupsd,cups-default" \
  "$(jq -r 'select(.id == "diag") | .result.daemons | map(.name) | join(",")' "$TMP/diagnostic-replies")"
# The documented state vocabulary (src/apps/file-manager/src/
# diagnostics.h) is healthy|degraded|missing|blocked; "blocked" is a
# row whose prerequisite was not available to check (the summary count
# assertion below already accounted for it). Omitting it here made the
# suite red wherever a row was legitimately blocked — in a clean
# container, cups-default with no scheduler running.
t_eq "diagnostics carry a state for every dependency" "true" \
  "$(jq -r 'select(.id == "diag") | .result.daemons | all(.state == "healthy" or .state == "degraded" or .state == "missing" or .state == "blocked")' "$TMP/diagnostic-replies")"

# The GVfs rows are derived from the same inventory the networks
# command just reported, so they must agree with it: a transport
# scheme (sftp/smb/ftp/dav/davs/webdav/nfs/afp — the backend's own
# list in DeviceService::diagnostics) makes the gvfs row healthy, no
# schemes at all makes it missing, and gvfs-mtp is blocked only when
# GVfs itself is unavailable.
gvfs_expected="missing"
mtp_seen=""
for _scheme in $(jq -r 'select(.id == "networks") | .result.schemes[]' "$TMP/network-replies"); do
  case "$_scheme" in
    sftp|smb|ftp|dav|davs|webdav|nfs|afp) gvfs_expected="healthy" ;;
    mtp) mtp_seen="1" ;;
  esac
done
mtp_expected="blocked"
if [[ $gvfs_expected == "healthy" ]]; then
  mtp_expected="missing"
  [[ -n $mtp_seen ]] && mtp_expected="healthy"
fi
t_eq "the GVfs diagnostics row follows the network inventory" \
  "$gvfs_expected" "$(diag_state gvfs)"
t_eq "the GVfs-MTP diagnostics row follows the network inventory" \
  "$mtp_expected" "$(diag_state gvfs-mtp)"

# With the CUPS library compiled in and no scheduler at the configured
# endpoint, the authoritative reporting is: library healthy, scheduler
# degraded (service-unreachable), default printer blocked on the
# scheduler. That is the unavailable-service contract; the functional
# contract against a reachable scheduler is file-manager-cups.py.
if pkg-config --exists cups; then
  t_eq "the CUPS library row is healthy when the library is compiled in" \
    "healthy" "$(diag_state cups)"
  t_eq "an unreachable scheduler reports degraded" \
    "degraded" "$(diag_state cupsd)"
  t_eq "and names the service-unreachable cause" \
    "service-unreachable" "$(diag_cause cupsd)"
  t_eq "the default-printer row is blocked on the unreachable scheduler" \
    "blocked" "$(diag_state cups-default)"
  t_eq "and names its scheduler dependency" \
    "dependency" "$(diag_cause cups-default)"
else
  t_note "no CUPS development files in this environment; CUPS diagnostics rows are not pinned"
fi

t_eq "diagnostics groups follow functional responsibility" \
  "printing,filesystem,media,archives" \
  "$(jq -r 'select(.id == "diag") | .result.groups | map(.id) | join(",")' "$TMP/diagnostic-replies")"
t_eq "each group carries every check of its category" "true" \
  "$(jq -r 'select(.id == "diag") | .result.groups | all(. as $g | (.checks | length > 0 and all(.category == $g.id)))' "$TMP/diagnostic-replies")"
t_eq "every check carries the structured diagnostic contract" "true" \
  "$(jq -r 'select(.id == "diag") | .result.groups | map(.checks[]) | all(has("id") and has("category") and has("description") and has("state") and has("message") and (.details | type == "array") and has("impact") and has("resolution") and has("optional"))' "$TMP/diagnostic-replies")"
t_eq "the health summary derives from every check" "true" \
  "$(jq -r 'select(.id == "diag") | .result.summary as $s | (($s.total == 12) and ($s.counts.healthy + $s.counts.degraded + $s.counts.missing + $s.counts.blocked == 12) and (["healthy", "partial", "degraded"] | index($s.state) != null))' "$TMP/diagnostic-replies")"

# The unavailable-GVfs reporting contract, forced deterministically
# with the local VFS (the same device the remote section below uses):
# no GVfs at all means the gvfs row is missing and the dependent
# gvfs-mtp row is blocked — reported, not crashed or silent.
printf '{"id":"diag-unavailable","cmd":"diagnostics"}\n' > "$TMP/diagnostic-unavailable-requests"
GIO_USE_VFS=local \
DBUS_SESSION_BUS_ADDRESS="$VB_FM_SESSBUS_ADDR" \
DBUS_SYSTEM_BUS_ADDRESS="$VB_FM_SYSBUS_ADDR" \
CUPS_SERVER="127.0.0.1:$VB_FM_CLOSED_CUPS_PORT" \
HOME="$TMP/home" XDG_DATA_HOME="$TMP/data" "$BIN" --vb-backend \
  < "$TMP/diagnostic-unavailable-requests" \
  > "$TMP/diagnostic-unavailable-replies" 2>"$TMP/diagnostic-unavailable-errors"
t_empty "the unavailable-VFS diagnostics read writes no stderr" \
  "$(<"$TMP/diagnostic-unavailable-errors")"
t_eq "without a GVfs VFS the gvfs row reports missing" "missing" \
  "$(jq -r 'select(.id == "diag-unavailable") | .result.daemons[] | select(.name == "gvfs") | .state' "$TMP/diagnostic-unavailable-replies")"
t_eq "and the dependent gvfs-mtp row reports blocked" "blocked" \
  "$(jq -r 'select(.id == "diag-unavailable") | .result.daemons[] | select(.name == "gvfs-mtp") | .state' "$TMP/diagnostic-unavailable-replies")"
fm_diag_fixture_cleanup
VB_FM_SYSBUS_PID="" VB_FM_SESSBUS_PID=""

# A network URI must reach the GIO lane instead of failing the local path
# validator. Force a missing VFS here. The network fixture separately
# exercises the mounted path and cancellation during I/O.
printf '{"id":"12","cmd":"list","path":"sftp://127.0.0.1:1/","stream":false}\n' \
  > "$TMP/remote-requests"
printf '{"id":"13","cmd":"mkdir","path":"sftp://127.0.0.1:1/new"}\n' \
  >> "$TMP/remote-requests"
timeout 15 env GIO_USE_VFS=local GIO_USE_VOLUME_MONITOR=unix \
  HOME="$TMP/home" XDG_DATA_HOME="$TMP/data" "$BIN" --vb-backend \
  < "$TMP/remote-requests" > "$TMP/remote-replies" 2>"$TMP/remote-errors"
t_empty "network reads write no stderr" "$(<"$TMP/remote-errors")"
remote_code="$(jq -r 'select(.id == "12") | .error.code' "$TMP/remote-replies")"
if [[ "$remote_code" == "network-error" || "$remote_code" == "unavailable" ]]; then
  t_ok "a network URI reaches the GIO lane" "error code: $remote_code"
else
  t_no "a network URI reaches the GIO lane" "unexpected code: $remote_code"
fi
remote_write_code="$(jq -r 'select(.id == "13") | .error.code' "$TMP/remote-replies")"
if [[ "$remote_write_code" == "network-error" || "$remote_write_code" == "unavailable" ]]; then
  t_ok "a remote write reaches the GIO lane" "error code: $remote_write_code"
else
  t_no "a remote write reaches the GIO lane" "unexpected code: $remote_write_code"
fi

# MediaInfo is optional at build time. When the development package is here,
# drive the real library through the backend and verify that the reply is the
# compact preview shape rather than MediaInfo's full report.
if pkg-config --exists libmediainfo; then
  mkdir -p "$TMP/media"
  python3 - "$TMP/media" <<'PY'
import base64
import pathlib
import sys
import wave

root = pathlib.Path(sys.argv[1])
with wave.open(str(root / "tone.wav"), "wb") as audio:
    audio.setnchannels(1)
    audio.setsampwidth(2)
    audio.setframerate(8000)
    audio.writeframes(b"\0\0" * 4000)
png = base64.b64decode(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAusB9Y9Zl9sAAAAASUVORK5CYII="
)
(root / "pixel.png").write_bytes(png)
(root / "note.txt").write_text("plain text\n")
PY
  printf '{"id":"20","cmd":"mediaInfo","path":"%s/media/tone.wav"}\n' "$TMP" > "$TMP/media-requests"
  printf '{"id":"21","cmd":"mediaInfo","path":"%s/media/pixel.png"}\n' "$TMP" >> "$TMP/media-requests"
  printf '{"id":"22","cmd":"mediaInfo","path":"%s/media/note.txt"}\n' "$TMP" >> "$TMP/media-requests"
  HOME="$TMP/home" XDG_DATA_HOME="$TMP/data" "$BIN" --vb-backend \
    < "$TMP/media-requests" > "$TMP/media-replies" 2>"$TMP/media-errors"
  t_empty "media probes write no stderr" "$(<"$TMP/media-errors")"
  t_eq "the backend probes audio through MediaInfo" "audio Wave PCM 500 8000" \
    "$(jq -r 'select(.id == "20") | .result.media | "\(.kind) \(.format) \(.audio) \(.durationMs) \(.sampleRate)"' "$TMP/media-replies")"
  t_eq "the backend probes images through MediaInfo" "image PNG 1 1" \
    "$(jq -r 'select(.id == "21") | .result.media | "\(.kind) \(.format) \(.width) \(.height)"' "$TMP/media-replies")"
  t_eq "files MediaInfo cannot describe return no media rows" "null" \
    "$(jq -r 'select(.id == "22") | .result.media' "$TMP/media-replies")"
  # The projected facts carry an (often empty) "track" string field; a full
  # MediaInfo dump instead nests a "track" array of per-stream objects.
  t_not_contains "the media reply is not a full MediaInfo dump" '"track":[' "$(<"$TMP/media-replies")"
else
  t_ok "MediaInfo integration skipped" "pkg-config has no libmediainfo"
fi

SAME="$TMP/same"
mkdir -p "$SAME"
printf 'self\n' > "$SAME/same.txt"
printf '{"id":"30","cmd":"conflicts","sources":["%s/same.txt"],"destination":"%s"}\n' "$SAME" "$SAME" > "$TMP/same-requests"
printf '{"id":"31","cmd":"copy","sources":["%s/same.txt"],"destination":"%s"}\n' "$SAME" "$SAME" >> "$TMP/same-requests"
printf '{"id":"32","cmd":"copy","sources":["%s/same.txt"],"destination":"%s","overwrite":true}\n' "$SAME" "$SAME" >> "$TMP/same-requests"
HOME="$TMP/home" XDG_DATA_HOME="$TMP/data" "$BIN" --vb-backend \
  < "$TMP/same-requests" > "$TMP/same-replies" 2>/dev/null
t_eq "pasting into the source folder reports a conflict" "$SAME/same.txt" \
  "$(jq -r 'select(.id == "30") | .result.conflicts[0].target' "$TMP/same-replies")"
t_eq "Keep Both copies the same file under a numbered name" "$SAME/same (2).txt" \
  "$(jq -r 'select(.id == "31" and has("ok")) | .result.targets[0]' "$TMP/same-replies")"
t_eq "Overwrite never deletes the source of a same-path paste" "$SAME/same.txt" \
  "$(jq -r 'select(.id == "32" and has("ok")) | .result.skipped[0]' "$TMP/same-replies")"
t_eq "the source survives a same-path Overwrite" "self" "$(cat "$SAME/same.txt")"

printf '{"id":"12","cmd":"trash","paths":["%s"]}\n' "$WORK/new folder/blank.txt" > "$TMP/empty"
printf '{"id":"13","cmd":"trashList"}\n' >> "$TMP/empty"
printf '{"id":"14","cmd":"emptyTrash"}\n' >> "$TMP/empty"
printf '{"id":"15","cmd":"trashList"}\n' >> "$TMP/empty"
HOME="$TMP/home" XDG_DATA_HOME="$TMP/data" "$BIN" --vb-backend < "$TMP/empty" > "$TMP/empty-replies" 2>/dev/null
t_eq "the Trash had one item before emptying" "1" \
  "$(jq -r 'select(.id == "13") | .result.count' "$TMP/empty-replies")"
t_eq "emptyTrash removes the file and its info record" "2" \
  "$(jq -r 'select(.id == "14" and has("ok")) | .result.removed' "$TMP/empty-replies")"
t_eq "emptyTrash clears the Trash listing" "0" \
  "$(jq -r 'select(.id == "15") | .result.count' "$TMP/empty-replies")"
t_contains "copy streams progress events" "copy" \
  "$(jq -r 'select(.event == "progress") | .op' "$TMP/replies" | sort -u | paste -sd' ' -)"
t_contains "delete streams progress events" "delete" \
  "$(jq -r 'select(.event == "progress") | .op' "$TMP/replies" | sort -u | paste -sd' ' -)"
t_contains "trash streams progress events" "trash" \
  "$(jq -r 'select(.event == "progress") | .op' "$TMP/replies" | sort -u | paste -sd' ' -)"
t_contains "restore streams progress events" "restore" \
  "$(jq -r 'select(.event == "progress") | .op' "$TMP/replies" | sort -u | paste -sd' ' -)"
t_eq "emptyTrash leaves no files under Trash/files" "0" \
  "$(find "$TMP/data/Trash/files" -mindepth 1 2>/dev/null | wc -l | tr -d ' ')"

t_section "a running copy can be cancelled from the request stream"
# Deterministic in-flight copy: an LD_PRELOAD shim holds the worker
# inside its first copy_file_range chunk until this suite removes the
# gate file (fixtures/file-manager-copy-stall.c, the same gate pattern
# as the archive stall fixture). The previous fixture assumed a 1 GiB
# sparse copy would still be running when the cancel arrived; on
# overlayfs copy_file_range reflinks it in milliseconds, so the copy
# had already finished — ping idle, cancel refused, target present.
# Here the operation is observably held (entered marker + busy ping)
# for exactly as long as the test needs, with an 8 MiB fixture, on any
# filesystem, and no production copy path is slowed or altered.
if cc -shared -fPIC -o "$TMP/file-manager-copy-stall.so" \
    "$TESTS_SHELL_DIR/fixtures/static/fixtures/file-manager-copy-stall.c" \
    -ldl 2>"$TMP/copy-stall-build.log"; then
  mkdir -p "$TMP/cancel-src" "$TMP/cancel-dst" "$TMP/runtime/vibranium"
  truncate -s 8M "$TMP/cancel-src/big.bin"
  printf 'small\n' > "$TMP/cancel-src/small.txt"
  mkfifo "$TMP/cancel-in" "$TMP/cancel-out"
  : > "$TMP/copy-gate"
  rm -f "$TMP/copy-entered"
  VB_FM_COPY_GATE="$TMP/copy-gate" VB_FM_COPY_ENTERED="$TMP/copy-entered" \
  LD_PRELOAD="$TMP/file-manager-copy-stall.so" \
  HOME="$TMP/home" XDG_DATA_HOME="$TMP/data" VIBRANIUM_RUNTIME="$TMP/runtime/vibranium" "$BIN" \
    < "$TMP/cancel-in" > "$TMP/cancel-out" 2>"$TMP/cancel-err" &
  CANCEL_PID=$!
  exec 7>"$TMP/cancel-in" 8<"$TMP/cancel-out"
  if IFS= read -r -t 3 -u 8 ready && [[ "$ready" == *'"ready"'* ]]; then
    t_ok "the cancellable backend starts" "ready=$ready"
  else
    t_no "the cancellable backend starts" "no ready line"
  fi
  printf '{"id":"copy-1","cmd":"copy","sources":["%s"],"destination":"%s"}\n' \
    "$TMP/cancel-src/big.bin" "$TMP/cancel-dst" >&7
  : > "$TMP/cancel-replies"
  # Wait for the observable hold point, not for elapsed copy time: the
  # shim creates the entered marker while the worker is inside the
  # first chunk. Cancel only once the operation has claimed the
  # engine: the reader thread's answer is honest, so a cancel that
  # beats the copy would report false.
  for _ in $(seq 1 200); do
    [[ -f "$TMP/copy-entered" ]] && break
    sleep 0.025
  done
  if [[ -f "$TMP/copy-entered" ]]; then
    t_ok "the copy reached the held chunk" "entered marker present"
  else
    t_no "the copy reached the held chunk" "no entered marker within 5s"
  fi
  printf '{"id":"ping-busy","cmd":"ping"}\n' >&7
  BUSY_REPLY=""
  for _ in $(seq 1 50); do
    if IFS= read -r -t 1 -u 8 line; then
      printf '%s\n' "$line" >> "$TMP/cancel-replies"
      if jq -e 'select(.id == "ping-busy" and has("ok"))' >/dev/null 2>&1 <<<"$line"; then
        BUSY_REPLY="$line"
        break
      fi
    fi
  done
  t_eq "the backend ping reports a running mutation" "true" \
    "$(jq -r 'select(.id == "ping-busy") | .result.busy' <<<"$BUSY_REPLY" 2>/dev/null)"
  t_contains "the busy report names the operation" "copy" \
    "$(jq -r 'select(.id == "ping-busy") | .result.operations[].description' <<<"$BUSY_REPLY" 2>/dev/null)"
  printf '{"id":"cancel-1","cmd":"cancel"}\n' >&7
  # The cancel reply arrives while the worker is still held; collect
  # it (and any progress lines queued ahead of it) before opening the
  # gate, so "cancel answers immediately" is measured against a copy
  # that is provably still running.
  cancel_seen=""
  for _ in $(seq 1 50); do
    if IFS= read -r -t 1 -u 8 line; then
      printf '%s\n' "$line" >> "$TMP/cancel-replies"
      if jq -e 'select(.id == "cancel-1" and has("ok"))' >/dev/null 2>&1 <<<"$line"; then
        cancel_seen="1"
        break
      fi
    fi
  done
  if [[ -n $cancel_seen ]]; then
    t_ok "cancel answers while the copy is held" "cancel reply before gate release"
  else
    t_no "cancel answers while the copy is held" "no cancel reply within 50s"
  fi
  rm -f "$TMP/copy-gate"
  for _ in $(seq 1 200); do
    if ! IFS= read -r -t 5 -u 8 line; then break; fi
    printf '%s\n' "$line" >> "$TMP/cancel-replies"
    if jq -e 'select(.id == "copy-1" and has("ok"))' >/dev/null 2>&1 <<<"$line"; then break; fi
  done
  # Snapshot the destination before the control copy below lands a
  # file in it: the cancelled copy must have left nothing behind.
  cancel_partial_count="$(find "$TMP/cancel-dst" -type f 2>/dev/null | wc -l | tr -d ' ')"
  # Subsequent usability, and the mutation control for the stall: with
  # the gate gone the same shimmed backend completes a copy normally,
  # so the cancellation above was the cancel request's doing, not the
  # fixture's.
  printf '{"id":"copy-after-cancel","cmd":"copy","sources":["%s/small.txt"],"destination":"%s"}\n' \
    "$TMP/cancel-src" "$TMP/cancel-dst" >&7
  for _ in $(seq 1 200); do
    if ! IFS= read -r -t 5 -u 8 line; then break; fi
    printf '%s\n' "$line" >> "$TMP/cancel-replies"
    if jq -e 'select(.id == "copy-after-cancel" and has("ok"))' >/dev/null 2>&1 <<<"$line"; then break; fi
  done
  t_eq "the backend copies again after a cancellation" "true" \
    "$(jq -r 'select(.id == "copy-after-cancel" and has("ok")) | .ok' "$TMP/cancel-replies" | head -1)"
  t_file "the post-cancel copy landed" "$TMP/cancel-dst/small.txt"
  t_eq "the post-cancel copy is byte-identical" "small" \
    "$(cat "$TMP/cancel-dst/small.txt" 2>/dev/null)"
  printf '{"id":"ping-idle","cmd":"ping"}\n' >&7
  IDLE_REPLY=""
  for _ in $(seq 1 50); do
    if IFS= read -r -t 1 -u 8 line; then
      printf '%s\n' "$line" >> "$TMP/cancel-replies"
      if jq -e 'select(.id == "ping-idle" and has("ok"))' >/dev/null 2>&1 <<<"$line"; then
        IDLE_REPLY="$line"
        break
      fi
    fi
  done
  t_eq "the backend ping returns to idle after the mutation" "false" \
    "$(jq -r 'select(.id == "ping-idle") | .result.busy' <<<"$IDLE_REPLY" 2>/dev/null)"
  exec 7>&- 8<&-
  wait "$CANCEL_PID" 2>/dev/null || true
  t_empty "the cancellable backend writes no stderr" "$(<"$TMP/cancel-err")"
  t_eq "cancel answers immediately" "true" \
    "$(jq -r 'select(.id == "cancel-1") | .result.cancelled' "$TMP/cancel-replies" | head -1)"
  t_eq "the copy reports that it was cancelled" "true" \
    "$(jq -r 'select(.id == "copy-1" and has("ok")) | .result.cancelled' "$TMP/cancel-replies" | head -1)"
  t_eq "a cancelled copy leaves no partial target" "0" "$cancel_partial_count"
else
  t_no "the copy stall fixture builds" "$(cat "$TMP/copy-stall-build.log")"
fi

t_section "interactive work stays responsive during a slow mount"
if timeout 30s python3 "$TESTS_SHELL_DIR/fixtures/static/fixtures/file-manager-identity.py" "$BIN"; then
  t_ok "byte-exact identity and listing continuation hold" "file-manager-identity.py"
else
  t_no "byte-exact identity and listing continuation hold" "file-manager-identity.py"
fi

if timeout 30s python3 "$TESTS_SHELL_DIR/fixtures/static/fixtures/file-manager-cups-timeout.py" "$BIN"; then
  t_ok "a silent CUPS endpoint has a deadline and does not block shutdown" "file-manager-cups-timeout.py"
else
  t_no "a silent CUPS endpoint has a deadline and does not block shutdown" "file-manager-cups-timeout.py"
fi

if pkg-config --exists cups; then
  if timeout 90s python3 "$TESTS_SHELL_DIR/fixtures/static/fixtures/file-manager-cups.py" "$BIN"; then
    t_ok "CUPS status, capabilities, jobs and cancellation stay bounded" \
      "file-manager-cups.py"
  else
    t_no "CUPS status, capabilities, jobs and cancellation stay bounded" \
      "file-manager-cups.py"
  fi
fi

if timeout 60s python3 "$TESTS_SHELL_DIR/fixtures/static/fixtures/file-manager-bulk-safety.py" "$BIN"; then
  t_ok "Bulk Rename protects names, permissions and its captured directory" \
    "file-manager-bulk-safety.py"
else
  t_no "Bulk Rename protects names, permissions and its captured directory" \
    "file-manager-bulk-safety.py"
fi

if timeout 30s python3 "$TESTS_SHELL_DIR/fixtures/static/fixtures/file-manager-concurrency.py" "$BIN"; then
  t_ok "navigation, pane watches, stalled output and safe replacement" "protocol fixture passed"
else
  t_no "navigation, pane watches, stalled output and safe replacement" "protocol fixture failed"
fi

if timeout 15s python3 "$TESTS_SHELL_DIR/fixtures/static/fixtures/file-manager-watch-membership.py" "$BIN"; then
  t_ok "watcher create, rename and delete report entries and raw removed keys" "protocol fixture passed"
else
  t_no "watcher create, rename and delete report entries and raw removed keys" "protocol fixture failed"
fi

if timeout 20s python3 "$TESTS_SHELL_DIR/fixtures/static/fixtures/file-manager-git-watch.py" "$BIN"; then
  t_ok "git signs refresh live on worktree edits and repository metadata changes" "protocol fixture passed"
else
  t_no "git signs refresh live on worktree edits and repository metadata changes" "protocol fixture failed"
fi

if timeout 20s python3 "$TESTS_SHELL_DIR/fixtures/static/fixtures/file-manager-git-actions.py" "$BIN"; then
  t_ok "git stage, unstage, restore and discard follow staged/unstaged status and repository roots" "protocol fixture passed"
else
  t_no "git stage, unstage, restore and discard follow staged/unstaged status and repository roots" "protocol fixture failed"
fi

if pkg-config --exists gio-2.0 gio-unix-2.0; then
  t_section "network browsing and transfers stay responsive and recoverable"
  FIXTURES="$TESTS_SHELL_DIR/fixtures/static/fixtures"
  if cc -shared -fPIC -o "$TMP/file-manager-gio.so" "$FIXTURES/file-manager-gio.c" \
      $(pkg-config --cflags --libs gio-2.0) -ldl &&
      timeout 30s python3 "$FIXTURES/file-manager-network.py" "$BIN" "$TMP/file-manager-gio.so"; then
    t_ok "remote streaming, cancellation, path escaping and safe overwrite" "protocol fixture passed"
  else
    t_no "remote streaming, cancellation, path escaping and safe overwrite" "protocol fixture failed"
  fi
fi

t_section "open with discovers, associates and launches applications"
if timeout 30s python3 "$TESTS_SHELL_DIR/fixtures/static/fixtures/file-manager-open-with.py" "$BIN"; then
  t_ok "inventory filters, MIME associations, field codes and live invalidation" \
    "protocol fixture passed"
else
  t_no "inventory filters, MIME associations, field codes and live invalidation" \
    "protocol fixture failed"
fi

t_section "thumbnail decoders and cache"
if timeout 30s python3 "$TESTS_SHELL_DIR/fixtures/static/fixtures/file-manager-thumbnails.py" "$BIN"; then
  t_ok "optional decoders, parallel results, zoom variants and cache clearing" "protocol fixture passed"
else
  t_no "optional decoders, parallel results, zoom variants and cache clearing" "protocol fixture failed"
fi

t_section "archive creation and extraction"
if timeout 30s python3 "$TESTS_SHELL_DIR/fixtures/static/fixtures/file-manager-archives.py" "$BIN"; then
  t_ok "archive formats, permissions, passwords, conflicts and cancellation" "protocol fixture passed"
else
  t_no "archive formats, permissions, passwords, conflicts and cancellation" "protocol fixture failed"
fi
if pkg-config --exists libarchive; then
  if cc -shared -fPIC -o "$TMP/file-manager-archive-stall.so" \
      "$TESTS_SHELL_DIR/fixtures/static/fixtures/file-manager-archive-stall.c" \
      $(pkg-config --cflags libarchive) -ldl &&
      timeout 30s python3 "$TESTS_SHELL_DIR/fixtures/static/fixtures/file-manager-archives.py" \
        "$BIN" "$TMP/file-manager-archive-stall.so"; then
    t_ok "a stalled codec leaves browsing, file writes and cancellation responsive" "protocol fixture passed"
  else
    t_no "a stalled codec leaves browsing, file writes and cancellation responsive" "protocol fixture failed"
  fi
fi

t_section "open terminal hands the folder to the terminal as a working directory"
mkdir -p "$TMP/terminal-bin"
cat > "$TMP/terminal-bin/xdg-terminal-exec" <<EOF
#!/bin/sh
printf '%s\n' "\$@" > "$TMP/terminal-args"
EOF
chmod +x "$TMP/terminal-bin/xdg-terminal-exec"
printf '{"id":"term","cmd":"openTerminal","path":"%s"}\n' "$WORK" > "$TMP/terminal-requests"
PATH="$TMP/terminal-bin:$PATH" HOME="$TMP/home" XDG_DATA_HOME="$TMP/data" "$BIN" --vb-backend \
  < "$TMP/terminal-requests" > "$TMP/terminal-replies" 2>"$TMP/terminal-errors"
t_empty "the terminal launch writes no stderr" "$(<"$TMP/terminal-errors")"
t_eq "the terminal request succeeds" "true" \
  "$(jq -r 'select(.id == "term") | .ok' "$TMP/terminal-replies")"
for _ in $(seq 1 100); do
  [[ -f "$TMP/terminal-args" ]] && break
  sleep 0.02
done
t_eq "the folder becomes the terminal working directory" "--dir=$WORK" \
  "$(sed -n '1p' "$TMP/terminal-args" 2>/dev/null)"
t_eq "the folder is not passed as a command" "1" \
  "$(wc -l < "$TMP/terminal-args" 2>/dev/null | tr -d ' ')"

t_section "mounts use UDisks2 and report their mount point"
# The fake owns org.freedesktop.UDisks2 on the private system bus. Mount
# points live under /var/tmp so places does not classify them as system
# mounts (which /tmp would be); every call is logged and the fake never
# records the passphrase.
UDISKS_ROOT="$(mktemp -d /var/tmp/vb-fm-udisks.XXXXXX)"
UDISKS_RUNTIME="$UDISKS_ROOT/runtime"
UNLOCK_SECRET="vb-luks-test-passphrase-7f3a9c"
# Only consider files touched while this section runs: other checkouts of
# this same test file in shared scratch (e.g. /tmp/opencode) contain the
# literal passphrase and are not written by the app under test.
touch "$UDISKS_ROOT/scan-start"
trap_add 'rm -rf "$UDISKS_ROOT"'
UDISKS_PID=""
UDISKS_BUS_PID=""
UDISKS_BUS_ADDR=""
mkdir -p "$UDISKS_RUNTIME/vibranium"
chmod 700 "$UDISKS_RUNTIME" "$UDISKS_RUNTIME/vibranium"
cleanup_udisks_bus() {
  if [[ -n ${UDISKS_BUS_PID:-} ]]; then
    kill -TERM "$UDISKS_BUS_PID" 2>/dev/null || true
    for _ in $(seq 1 50); do
      kill -0 "$UDISKS_BUS_PID" 2>/dev/null || break
      sleep 0.02
    done
    kill -KILL "$UDISKS_BUS_PID" 2>/dev/null || true
    wait "$UDISKS_BUS_PID" 2>/dev/null || true
    UDISKS_BUS_PID=""
  fi
}
trap_add 'cleanup_udisks_bus'
mapfile -t _udisks_bus_lines < <(dbus-daemon --session \
  --address="unix:path=$UDISKS_ROOT/bus.sock" --fork \
  --print-address=1 --print-pid=1)
UDISKS_BUS_ADDR="${_udisks_bus_lines[0]:-}"
UDISKS_BUS_PID="${_udisks_bus_lines[1]:-}"
t_not_empty "the UDisks2 test bus started" "$UDISKS_BUS_ADDR"
start_udisks_fake() {
  local tag="$1" delay="${2:-0}" mode="${3:-ata}" smart_delay="${4:-0}"
  rm -f "$UDISKS_ROOT/log-$tag" "$UDISKS_ROOT/ready-$tag"
  mkdir -p "$UDISKS_ROOT/root-$tag"
  DBUS_SYSTEM_BUS_ADDRESS="$UDISKS_BUS_ADDR" \
  VB_UDISKS2_ROOT="$UDISKS_ROOT/root-$tag" \
  VB_UDISKS2_LOG="$UDISKS_ROOT/log-$tag" \
  VB_UDISKS2_READY="$UDISKS_ROOT/ready-$tag" \
  VB_UDISKS2_UNLOCK_DELAY_MS="$delay" \
  VB_UDISKS2_SMART_MODE="$mode" \
  VB_UDISKS2_SMART_DELAY_MS="$smart_delay" \
    python3 "$TESTS_SHELL_DIR/fixtures/cli/fixtures/udisks2-fake.py" \
      >"$UDISKS_ROOT/out-$tag" 2>"$UDISKS_ROOT/err-$tag" &
  UDISKS_PID=$!
  for _ in $(seq 1 100); do
    [[ -f "$UDISKS_ROOT/ready-$tag" ]] && return 0
    sleep 0.02
  done
  return 1
}
stop_udisks_fake() {
  if [[ -n ${UDISKS_PID:-} ]]; then
    kill -TERM "$UDISKS_PID" 2>/dev/null || true
    for _ in $(seq 1 50); do
      kill -0 "$UDISKS_PID" 2>/dev/null || break
      sleep 0.02
    done
    kill -KILL "$UDISKS_PID" 2>/dev/null || true
    wait "$UDISKS_PID" 2>/dev/null || true
    UDISKS_PID=""
  fi
}
trap_add 'stop_udisks_fake'

if start_udisks_fake normal 0; then
  t_ok "the UDisks2 fake starts on the private system bus" "ready"
else
  t_no "the UDisks2 fake starts on the private system bus" "$(cat "$UDISKS_ROOT/err-normal" 2>/dev/null)"
fi
UDISKS_LOG="$UDISKS_ROOT/log-normal"
printf '{"id":"1","cmd":"places"}\n' > "$TMP/device-requests"
printf '{"id":"2","cmd":"mount","device":"/dev/fake0"}\n' >> "$TMP/device-requests"
printf '{"id":"3","cmd":"places"}\n' >> "$TMP/device-requests"
printf '{"id":"4","cmd":"unmount","device":"/dev/fake0"}\n' >> "$TMP/device-requests"
printf '{"id":"5","cmd":"unlock","device":"/dev/fake1","secret":"%s"}\n' "$UNLOCK_SECRET" >> "$TMP/device-requests"
printf '{"id":"6","cmd":"places"}\n' >> "$TMP/device-requests"
printf '{"id":"7","cmd":"lock","device":"/dev/fake1"}\n' >> "$TMP/device-requests"
printf '{"id":"8","cmd":"powerOff","device":"/dev/fake0"}\n' >> "$TMP/device-requests"
printf '{"id":"9","cmd":"places"}\n' >> "$TMP/device-requests"
GIO_USE_VFS=local GIO_USE_VOLUME_MONITOR=unix \
DBUS_SYSTEM_BUS_ADDRESS="$UDISKS_BUS_ADDR" \
DBUS_SESSION_BUS_ADDRESS="$UDISKS_BUS_ADDR" \
HOME="$TMP/home" XDG_DATA_HOME="$TMP/data" \
XDG_RUNTIME_DIR="$UDISKS_RUNTIME" VIBRANIUM_RUNTIME="$UDISKS_RUNTIME/vibranium" \
  "$BIN" --vb-backend < "$TMP/device-requests" \
    > "$TMP/device-replies" 2>"$TMP/device-errors"
t_empty "the UDisks2 backend writes no stderr" "$(<"$TMP/device-errors")"

t_eq "an unmounted filesystem is listed" "Backup" \
  "$(jq -r 'select(.id == "1") | .result.devices[] | select(.device == "/dev/fake0") | .label' "$TMP/device-replies")"
t_eq "the device row carries its device path" "/dev/fake0" \
  "$(jq -r 'select(.id == "1") | .result.devices[] | select(.device == "/dev/fake0") | .device' "$TMP/device-replies")"
t_eq "the removable bit comes from the UDisks2 drive" "true" \
  "$(jq -r 'select(.id == "1") | .result.devices[] | select(.device == "/dev/fake0") | .removable' "$TMP/device-replies")"
t_eq "a locked LUKS container is marked locked" "true" \
  "$(jq -r 'select(.id == "1") | .result.devices[] | select(.device == "/dev/fake1") | .locked' "$TMP/device-replies")"
t_eq "no cleartext device exists before unlock" "0" \
  "$(jq -r 'select(.id == "1") | .result.devices[] | select(.device == "/dev/dm-9") | .device' "$TMP/device-replies" | wc -l | tr -d ' ')"
t_eq "the root device is mounted at /" "/ true" \
  "$(jq -r 'select(.id == "1") | .result.devices[] | select(.system == true) | "\(.path) \(.mounted)"' "$TMP/device-replies")"
t_eq "the root device carries a visible label" "true" \
  "$(jq -r 'select(.id == "1") | .result.devices[] | select(.system == true) | (.label | length > 0)' "$TMP/device-replies")"

t_eq "mount returns the UDisks2 mount point" "$UDISKS_ROOT/root-normal/mounts/Backup" \
  "$(jq -r 'select(.id == "2") | .result.path' "$TMP/device-replies")"
t_eq "a mounted device stays removable and reports its mount point" "true $UDISKS_ROOT/root-normal/mounts/Backup" \
  "$(jq -r 'select(.id == "3") | .result.devices[] | select(.device == "/dev/fake0") | "\(.mounted) \(.mountPath)"' "$TMP/device-replies")"
t_eq "unmount succeeds through UDisks2" "false" \
  "$(jq -r 'select(.id == "4") | .result.mounted' "$TMP/device-replies")"
t_eq "unlock reports the cleartext device and its mount" "/dev/dm-9 true $UDISKS_ROOT/root-normal/mounts/Vault" \
  "$(jq -r 'select(.id == "5") | "\(.result.cleartextDevice) \(.result.mounted) \(.result.mountPath)"' "$TMP/device-replies")"
t_eq "an unlocked encrypted volume stays in the list and is removable" "/dev/dm-9 true" \
  "$(jq -r 'select(.id == "6") | .result.devices[] | select(.device == "/dev/dm-9") | "\(.device) \(.removable)"' "$TMP/device-replies")"
t_eq "the unlocked parent container is hidden behind its cleartext device" "0" \
  "$(jq -r 'select(.id == "6") | .result.devices[] | select(.device == "/dev/fake1") | .device' "$TMP/device-replies" | wc -l | tr -d ' ')"
t_eq "lock succeeds through UDisks2" "true" \
  "$(jq -r 'select(.id == "7") | .result.locked' "$TMP/device-replies")"
t_eq "locking hides the cleartext device and restores the LUKS row" "true" \
  "$(jq -r 'select(.id == "9") | (.result.devices[] | select(.device == "/dev/fake1") | .locked) as $locked | ((.result.devices | map(select(.device == "/dev/dm-9")) | length) == 0) and $locked' "$TMP/device-replies")"
t_eq "powerOff goes to the drive object" "true /org/freedesktop/UDisks2/drives/UsbDrive0" \
  "$(jq -r 'select(.id == "8") | "\(.result.poweredOff) \(.result.drive)"' "$TMP/device-replies")"

log_has() {
  jq -e --arg method "$1" --arg object "$2" \
    'select(.method == $method and .object == $object)' "$UDISKS_LOG" >/dev/null 2>&1
}
if log_has Mount /org/freedesktop/UDisks2/block_devices/fake0; then
  t_ok "UDisks2 received Filesystem.Mount for the partition" "fake0"
else
  t_no "UDisks2 received Filesystem.Mount for the partition" "$(cat "$UDISKS_LOG" 2>/dev/null)"
fi
if log_has Unmount /org/freedesktop/UDisks2/block_devices/fake0; then
  t_ok "UDisks2 received Filesystem.Unmount for the partition" "fake0"
else
  t_no "UDisks2 received Filesystem.Unmount for the partition" "$(cat "$UDISKS_LOG" 2>/dev/null)"
fi
if log_has Unlock /org/freedesktop/UDisks2/block_devices/fake1; then
  t_ok "UDisks2 received Encrypted.Unlock for the LUKS container" "fake1"
else
  t_no "UDisks2 received Encrypted.Unlock for the LUKS container" "$(cat "$UDISKS_LOG" 2>/dev/null)"
fi
if log_has Mount /org/freedesktop/UDisks2/block_devices/dm_2d9; then
  t_ok "unlock mounts the cleartext device through UDisks2" "dm_2d9"
else
  t_no "unlock mounts the cleartext device through UDisks2" "$(cat "$UDISKS_LOG" 2>/dev/null)"
fi
if log_has Lock /org/freedesktop/UDisks2/block_devices/fake1; then
  t_ok "UDisks2 received Encrypted.Lock for the LUKS container" "fake1"
else
  t_no "UDisks2 received Encrypted.Lock for the LUKS container" "$(cat "$UDISKS_LOG" 2>/dev/null)"
fi
if log_has PowerOff /org/freedesktop/UDisks2/drives/UsbDrive0; then
  t_ok "UDisks2 received Drive.PowerOff for the removable drive" "UsbDrive0"
else
  t_no "UDisks2 received Drive.PowerOff for the removable drive" "$(cat "$UDISKS_LOG" 2>/dev/null)"
fi
t_eq "the passphrase never reaches the mock's log" "0" \
  "$(grep -Fc "$UNLOCK_SECRET" "$UDISKS_LOG" 2>/dev/null || true)"
t_empty "the unlock passphrase is never stored in the runtime directory" \
  "$(grep -R -a -l -F -- "$UNLOCK_SECRET" "$UDISKS_RUNTIME" 2>/dev/null || true)"
t_empty "the unlock passphrase is never stored in /tmp" \
  "$(find /tmp -xdev -user "$(id -u)" -type f -size -5M \
      -newer "$UDISKS_ROOT/scan-start" \
      ! -path "$TMP/*" ! -path "$UDISKS_ROOT/*" -print0 2>/dev/null |
    xargs -0 -r grep -a -l -F -- "$UNLOCK_SECRET" 2>/dev/null || true)"
t_eq "the fake service writes no errors" "" "$(<"$UDISKS_ROOT/err-normal")"
stop_udisks_fake

t_section "a pending unlock can be cancelled"
if start_udisks_fake delayed 1500; then
  t_ok "a delayed UDisks2 fake starts for cancellation" "ready"
else
  t_no "a delayed UDisks2 fake starts for cancellation" "$(cat "$UDISKS_ROOT/err-delayed" 2>/dev/null)"
fi
DELAYED_LOG="$UDISKS_ROOT/log-delayed"
mkfifo "$UDISKS_ROOT/cancel-in" "$UDISKS_ROOT/cancel-out"
DBUS_SYSTEM_BUS_ADDRESS="$UDISKS_BUS_ADDR" \
DBUS_SESSION_BUS_ADDRESS="$UDISKS_BUS_ADDR" \
HOME="$TMP/home" XDG_DATA_HOME="$TMP/data" \
XDG_RUNTIME_DIR="$UDISKS_RUNTIME" VIBRANIUM_RUNTIME="$UDISKS_RUNTIME/vibranium" \
  "$BIN" --vb-backend < "$UDISKS_ROOT/cancel-in" \
    > "$UDISKS_ROOT/cancel-out" 2>"$UDISKS_ROOT/cancel-err" &
CANCEL_PID=$!
exec 7>"$UDISKS_ROOT/cancel-in"
exec 8<"$UDISKS_ROOT/cancel-out"
IFS= read -r -t 10 _ready <&8 || true
printf '{"id":"u1","cmd":"unlock","device":"/dev/fake1","secret":"%s"}\n' "$UNLOCK_SECRET" >&7
for _ in $(seq 1 250); do
  grep -Fq '"method": "Unlock"' "$DELAYED_LOG" 2>/dev/null && break
  sleep 0.02
done
printf '{"id":"c1","cmd":"cancel","target":"u1"}\n' >&7
: > "$UDISKS_ROOT/cancel-replies"
for _ in $(seq 1 200); do
  if IFS= read -r -t 0.5 _line <&8; then
    printf '%s\n' "$_line" >> "$UDISKS_ROOT/cancel-replies"
  fi
  if grep -Fq '"id":"c1"' "$UDISKS_ROOT/cancel-replies" &&
     grep -Fq '"id":"u1"' "$UDISKS_ROOT/cancel-replies"; then
    break
  fi
done
exec 7>&-
for _ in $(seq 1 100); do
  kill -0 "$CANCEL_PID" 2>/dev/null || break
  sleep 0.02
done
kill -TERM "$CANCEL_PID" 2>/dev/null || true
wait "$CANCEL_PID" 2>/dev/null || true
exec 8<&-
t_empty "the cancelled unlock writes no stderr" "$(<"$UDISKS_ROOT/cancel-err")"
t_eq "cancel answers while UDisks2 is still delayed" "true" \
  "$(jq -r 'select(.id == "c1") | .result.cancelled' "$UDISKS_ROOT/cancel-replies")"
t_eq "the unlock reports cancellation instead of mounting" "cancelled" \
  "$(jq -r 'select(.id == "u1") | .error.code' "$UDISKS_ROOT/cancel-replies")"
t_eq "a cancelled unlock never reaches Filesystem.Mount" "0" \
  "$(jq -r 'select(.method == "Mount") | .method' "$DELAYED_LOG" 2>/dev/null | wc -l | tr -d ' ')"
t_eq "the cancelled request still reached UDisks2 Encrypted.Unlock" "true" \
  "$(jq -r 'select(.method == "Unlock") | .accepted' "$DELAYED_LOG" 2>/dev/null)"
t_eq "the cancelled request keeps the passphrase out of the log" "0" \
  "$(grep -Fc "$UNLOCK_SECRET" "$DELAYED_LOG" 2>/dev/null || true)"
stop_udisks_fake

t_section "SMART health resolves UDisks drives and uses cached properties"
run_udisks_bin() {
  local tag="$1" req="$2"
  DBUS_SYSTEM_BUS_ADDRESS="$UDISKS_BUS_ADDR" \
  DBUS_SESSION_BUS_ADDRESS="$UDISKS_BUS_ADDR" \
  HOME="$TMP/home" XDG_DATA_HOME="$TMP/data" \
  XDG_RUNTIME_DIR="$UDISKS_RUNTIME" VIBRANIUM_RUNTIME="$UDISKS_RUNTIME/vibranium" \
    timeout 25 "$BIN" --vb-backend < "$req" \
      > "$UDISKS_ROOT/replies-$tag" 2> "$UDISKS_ROOT/errors-$tag"
  return $?
}
udisks_reply() {
  local tag="$1" id="$2" filter="$3"
  jq -r --arg id "$id" "select(.id == \$id) | $filter" "$UDISKS_ROOT/replies-$tag"
}
start_udisks_fake smart-ata 0 ata 0 || t_no "ATA SMART fixture starts" "$(cat "$UDISKS_ROOT/err-smart-ata" 2>/dev/null)"
SMART_LOG="$UDISKS_ROOT/log-smart-ata"
DRIVE_OBJ="/org/freedesktop/UDisks2/drives/UsbDrive0"
printf '%s\n' \
  '{"id":"i1","cmd":"deviceInfo","device":"/dev/fake0"}' \
  '{"id":"h1","cmd":"deviceHealth","device":"/dev/fake0"}' \
  '{"id":"h2","cmd":"deviceHealth","device":"/dev/fake0","drive":"'"$DRIVE_OBJ"'","family":"ata"}' \
  > "$UDISKS_ROOT/req-smart-ata-info"
run_udisks_bin smart-ata-info "$UDISKS_ROOT/req-smart-ata-info"
t_empty "the ATA SMART backend writes no stderr" "$(cat "$UDISKS_ROOT/errors-smart-ata-info" 2>/dev/null)"
t_eq "a partition resolves to its underlying ATA drive" "ready ata $DRIVE_OBJ" \
  "$(udisks_reply smart-ata-info i1 '.result.health | "\(.state) \(.family) \(.drive)"')"
t_eq "deviceInfo keeps the General facts" "Partition /dev/fake0" \
  "$(udisks_reply smart-ata-info i1 '.result.lines[] | select(.label == "Type" or .label == "Device") | .value' | paste -sd' ' -)"
t_eq "deviceInfo titles a labeled partition by its label" "Backup" \
  "$(udisks_reply smart-ata-info i1 '.result.title')"
t_eq "ATA health decodes temperature, power-on hours and zero counters" \
  "ok healthy 37 °C 3429 h 0 0 1769000000" \
  "$(udisks_reply smart-ata-info h1 '.result | "\(.state) \(.status) \(.temperature) \(.powerOnHours) \(.badSectors) \(.failingAttributes) \(.sampleUpdated)"')"
t_eq "a cached drive health read matches the resolved target" \
  "ok $DRIVE_OBJ ata true false" \
  "$(udisks_reply smart-ata-info h2 '.result | "\(.state) \(.drive) \(.family) \(.capabilities.refresh) \(.capabilities.nvmeSampling)"')"
t_eq "initial info and direct health scan the inventory twice, not per poll" "2" \
  "$(jq -r 'select(.method == "GetManagedObjects") | .method' "$SMART_LOG" | wc -l | tr -d ' ')"
t_eq "the cached property poll never calls SmartGetAttributes" "0" \
  "$(jq -r 'select(.method == "SmartGetAttributes") | .method' "$SMART_LOG" | wc -l | tr -d ' ')"
printf '%s\n' \
  '{"id":"p1","cmd":"deviceHealth","device":"/dev/fake0","drive":"'"$DRIVE_OBJ"'","family":"ata"}' \
  > "$UDISKS_ROOT/req-smart-ata-poll"
run_udisks_bin smart-ata-poll "$UDISKS_ROOT/req-smart-ata-poll"
t_eq "the cached poll does not rescan the UDisks inventory" "2" \
  "$(jq -r 'select(.method == "GetManagedObjects") | .method' "$SMART_LOG" | wc -l | tr -d ' ')"
t_eq "the cached poll still reads the drive properties" "true" \
  "$(jq -r 'select(.method == "GetProperty" and .object == "'"$DRIVE_OBJ"'") | .property' "$SMART_LOG" | grep -qx SmartUpdated && echo true || echo false)"
printf '%s\n' \
  '{"id":"a1","cmd":"deviceHealthAttributes","device":"/dev/fake0","drive":"'"$DRIVE_OBJ"'","family":"ata"}' \
  > "$UDISKS_ROOT/req-smart-ata-attrs"
run_udisks_bin smart-ata-attrs "$UDISKS_ROOT/req-smart-ata-attrs"
t_eq "ATA attribute details decode the attribute table" \
  "ok 3 0 3 5 Pending Sectors 3 0 sectors" \
  "$(udisks_reply smart-ata-attrs a1 '.result | "\(.state) \(.attributes|length) \(.failingAttributeCount) \(.attributes[0].prettyUnit) \(.attributes[0].id) \(.attributes[2].name) \(.attributes[2].prettyUnit) \(.attributes[2].prettyText)"')"
t_eq "ATA SmartGetAttributes asks UDisks not to wake a sleeping disk" "true" \
  "$(jq -r 'select(.method == "SmartGetAttributes" and .object == "'"$DRIVE_OBJ"'") | .options.nowakeup' "$SMART_LOG" | tail -n 1)"
t_eq "attribute details do not rescan the inventory" "2" \
  "$(jq -r 'select(.method == "GetManagedObjects") | .method' "$SMART_LOG" | wc -l | tr -d ' ')"
printf '%s\n' \
  '{"id":"r1","cmd":"deviceHealthRefresh","device":"/dev/fake0","drive":"'"$DRIVE_OBJ"'","family":"ata"}' \
  > "$UDISKS_ROOT/req-smart-ata-refresh"
run_udisks_bin smart-ata-refresh "$UDISKS_ROOT/req-smart-ata-refresh"
t_eq "ATA Refresh runs SmartUpdate and reports the new sample" \
  "ok true 1769000060" \
  "$(udisks_reply smart-ata-refresh r1 '.result | "\(.state) \(.refreshed) \(.sampleUpdated)"')"
t_eq "ATA Refresh sends nowakeup and suppresses interactive auth" "true true" \
  "$(jq -r 'select(.method == "SmartUpdate" and .object == "'"$DRIVE_OBJ"'") | "\(.options.nowakeup) \(.options["auth.no_user_interaction"])"' "$SMART_LOG" | tail -n 1)"
stop_udisks_fake

t_section "SMART health converts an unlocked encrypted volume to its physical drive"
start_udisks_fake smart-luks 0 ata 0 || t_no "encrypted SMART fixture starts" "$(cat "$UDISKS_ROOT/err-smart-luks" 2>/dev/null)"
printf '%s\n' \
  '{"id":"u1","cmd":"unlock","device":"/dev/fake1","secret":"'"$UNLOCK_SECRET"'"}' \
  '{"id":"i1","cmd":"deviceInfo","device":"/dev/dm-9"}' \
  '{"id":"h1","cmd":"deviceHealth","device":"/dev/dm-9"}' \
  > "$UDISKS_ROOT/req-smart-luks"
run_udisks_bin smart-luks "$UDISKS_ROOT/req-smart-luks"
t_empty "the encrypted SMART backend writes no stderr" "$(cat "$UDISKS_ROOT/errors-smart-luks" 2>/dev/null)"
t_eq "the unlocked cleartext volume resolves through its encrypted parent" "ready ata $DRIVE_OBJ" \
  "$(udisks_reply smart-luks i1 '.result.health | "\(.state) \(.family) \(.drive)"')"
t_eq "cleartext device health reaches the same physical drive" "ok $DRIVE_OBJ healthy" \
  "$(udisks_reply smart-luks h1 '.result | "\(.state) \(.drive) \(.status)"')"
stop_udisks_fake

t_section "SMART health keeps missing readings separate from zero"
start_udisks_fake smart-missing 0 ata-missing 0 || t_no "missing ATA SMART fixture starts" "$(cat "$UDISKS_ROOT/err-smart-missing" 2>/dev/null)"
printf '%s\n' \
  '{"id":"h1","cmd":"deviceHealth","device":"/dev/fake0","drive":"'"$DRIVE_OBJ"'","family":"ata"}' \
  > "$UDISKS_ROOT/req-smart-missing"
run_udisks_bin smart-missing "$UDISKS_ROOT/req-smart-missing"
t_eq "missing temperature and bad sectors stay null while zero power-on and failures stay zero" \
  "ok null 0 h null 0 1769000000" \
  "$(udisks_reply smart-missing h1 '.result | "\(.state) \(.temperature) \(.powerOnHours) \(.badSectors) \(.failingAttributes) \(.sampleUpdated)"')"
t_eq "missing values stay null in the metrics list" "null 0 h" \
  "$(udisks_reply smart-missing h1 '.result.metrics[] | select(.id == "temperature" or .id == "powerOnHours") | .value' | paste -sd' ' -)"
stop_udisks_fake

t_section "SMART health reports ATA failure, large counters and permission states"
start_udisks_fake smart-failing 0 ata-failing 0 || t_no "failing ATA SMART fixture starts" "$(cat "$UDISKS_ROOT/err-smart-failing" 2>/dev/null)"
printf '%s\n' \
  '{"id":"h1","cmd":"deviceHealth","device":"/dev/fake0","drive":"'"$DRIVE_OBJ"'","family":"ata"}' \
  '{"id":"a1","cmd":"deviceHealthAttributes","device":"/dev/fake0","drive":"'"$DRIVE_OBJ"'","family":"ata"}' \
  > "$UDISKS_ROOT/req-smart-failing"
run_udisks_bin smart-failing "$UDISKS_ROOT/req-smart-failing"
t_eq "ATA health marks failing status and preserves large counters exactly" \
  "failing 1 9007199254740993 5003999585967 h" \
  "$(udisks_reply smart-failing h1 '.result | "\(.status) \(.failingAttributes) \(.badSectors) \(.powerOnHours)"')"
t_eq "failing attributes are marked and their pretty counter stays exact" \
  "failing true 9007199254740993 1" \
  "$(udisks_reply smart-failing a1 '.result as $r | "\($r.status) \($r.attributes[0].failing) \($r.attributes[0].pretty) \($r.failingAttributeCount)"')"
stop_udisks_fake

start_udisks_fake smart-sleep 0 ata-sleeping 0 || t_no "sleeping ATA fixture starts" "$(cat "$UDISKS_ROOT/err-smart-sleep" 2>/dev/null)"
printf '%s\n' \
  '{"id":"a1","cmd":"deviceHealthAttributes","device":"/dev/fake0","drive":"'"$DRIVE_OBJ"'","family":"ata"}' \
  '{"id":"r1","cmd":"deviceHealthRefresh","device":"/dev/fake0","drive":"'"$DRIVE_OBJ"'","family":"ata"}' \
  > "$UDISKS_ROOT/req-smart-sleep"
run_udisks_bin smart-sleep "$UDISKS_ROOT/req-smart-sleep"
t_eq "nowakeup detail and Refresh report a sleeping drive" "sleeping sleeping" \
  "$(jq -r 'select(.id == "a1" or .id == "r1") | .result.state' "$UDISKS_ROOT/replies-smart-sleep" | paste -sd' ' -)"
t_eq "the sleeping drive message explains it was not woken" "true" \
  "$(jq -r 'select(.id == "a1") | .result.message | contains("not woken")' "$UDISKS_ROOT/replies-smart-sleep")"
stop_udisks_fake

start_udisks_fake smart-denied 0 denied 0 || t_no "denied SMART fixture starts" "$(cat "$UDISKS_ROOT/err-smart-denied" 2>/dev/null)"
printf '%s\n' \
  '{"id":"a1","cmd":"deviceHealthAttributes","device":"/dev/fake0","drive":"'"$DRIVE_OBJ"'","family":"ata"}' \
  '{"id":"r1","cmd":"deviceHealthRefresh","device":"/dev/fake0","drive":"'"$DRIVE_OBJ"'","family":"ata"}' \
  > "$UDISKS_ROOT/req-smart-denied"
run_udisks_bin smart-denied "$UDISKS_ROOT/req-smart-denied"
t_eq "denied ATA SMART calls show permission-denied instead of an error reply" "true permission-denied true permission-denied" \
  "$(jq -r 'select(.id == "a1" or .id == "r1") | "\(.ok) \(.result.state)"' "$UDISKS_ROOT/replies-smart-denied" | tr '\n' ' ' | sed 's/ $//')"
stop_udisks_fake

start_udisks_fake smart-unsupported 0 unsupported 0 || t_no "unsupported SMART fixture starts" "$(cat "$UDISKS_ROOT/err-smart-unsupported" 2>/dev/null)"
printf '%s\n' \
  '{"id":"i1","cmd":"deviceInfo","device":"/dev/fake0"}' \
  '{"id":"i2","cmd":"deviceInfo","device":"/dev/missing"}' \
  '{"id":"h1","cmd":"deviceHealth","device":"/dev/fake0"}' \
  > "$UDISKS_ROOT/req-smart-unsupported"
run_udisks_bin smart-unsupported "$UDISKS_ROOT/req-smart-unsupported"
t_eq "a drive without a SMART interface reports unsupported" "unsupported unsupported" \
  "$(jq -r 'select(.id == "i1" or .id == "h1") | if .id == "i1" then .result.health.state else .result.state end' "$UDISKS_ROOT/replies-smart-unsupported" | paste -sd' ' -)"
t_eq "deviceInfo without a label falls back to the raw device path" "/dev/missing" \
  "$(jq -r 'select(.id == "i2") | .result.title' "$UDISKS_ROOT/replies-smart-unsupported")"
stop_udisks_fake

t_section "SMART health decodes NVMe controller data and sampling"
start_udisks_fake smart-nvme 0 nvme 0 || t_no "NVMe SMART fixture starts" "$(cat "$UDISKS_ROOT/err-smart-nvme" 2>/dev/null)"
NVME_LOG="$UDISKS_ROOT/log-smart-nvme"
printf '%s\n' \
  '{"id":"i1","cmd":"deviceInfo","device":"/dev/fake0"}' \
  '{"id":"h1","cmd":"deviceHealth","device":"/dev/fake0","drive":"'"$DRIVE_OBJ"'","family":"nvme"}' \
  > "$UDISKS_ROOT/req-smart-nvme-info"
run_udisks_bin smart-nvme-info "$UDISKS_ROOT/req-smart-nvme-info"
t_eq "NVMe controller resolves to the physical drive" "ready nvme $DRIVE_OBJ" \
  "$(udisks_reply smart-nvme-info i1 '.result.health | "\(.state) \(.family) \(.drive)"')"
t_eq "NVMe cached health decodes temperature, power-on hours and empty critical warnings" \
  "ok healthy 37.9 °C 4321 h None 1769000100" \
  "$(udisks_reply smart-nvme-info h1 '.result | "\(.state) \(.status) \(.temperature) \(.powerOnHours) \(.criticalWarningText) \(.sampleUpdated)"')"
printf '%s\n' \
  '{"id":"a1","cmd":"deviceHealthAttributes","device":"/dev/fake0","drive":"'"$DRIVE_OBJ"'","family":"nvme"}' \
  '{"id":"p1","cmd":"deviceHealth","device":"/dev/fake0","drive":"'"$DRIVE_OBJ"'","family":"nvme"}' \
  > "$UDISKS_ROOT/req-smart-nvme-attrs"
run_udisks_bin smart-nvme-attrs "$UDISKS_ROOT/req-smart-nvme-attrs"
t_eq "NVMe attributes decode wear, spare, media errors and large counters" \
  "ok healthy 3% 100% 10% 0 27723431936000 22890461184000" \
  "$(udisks_reply smart-nvme-attrs a1 '.result as $r | "\($r.state) \($r.status) \($r.wearUsed) \($r.availableSpare) \($r.availableSpareThreshold) \($r.mediaErrors) \(($r.attributes[] | select(.id == "total_data_written") | .value)) \(($r.attributes[] | select(.id == "total_data_read") | .value))"')"
t_eq "NVMe attribute rows include decoded fields with a presence flag" "true 100" \
  "$(udisks_reply smart-nvme-attrs a1 '.result.attributes[] | select(.id == "avail_spare") | "\(.present) \(.value)"')"
t_eq "NVMe attribute rows omit the temperature sensor array" "0" \
  "$(udisks_reply smart-nvme-attrs a1 '[.result.attributes[] | select(.id == "temp_sensors")] | length')"
t_eq "a cached poll in the same backend reuses detailed NVMe fields without another attribute read" \
  "3% 100% 0 1" \
  "$(udisks_reply smart-nvme-attrs p1 '.result | "\(.wearUsed) \(.availableSpare) \(.mediaErrors)"') $(jq -r 'select(.method == "SmartGetAttributes") | .method' "$NVME_LOG" | wc -l | tr -d ' ')"
t_eq "the NVMe cached poll does not call SmartGetAttributes again" "1" \
  "$(jq -r 'select(.method == "SmartGetAttributes") | .method' "$NVME_LOG" | wc -l | tr -d ' ')"
printf '%s\n' \
  '{"id":"s1","cmd":"deviceHealthSample","device":"/dev/fake0","drive":"'"$DRIVE_OBJ"'","family":"nvme"}' \
  > "$UDISKS_ROOT/req-smart-nvme-sample"
run_udisks_bin smart-nvme-sample "$UDISKS_ROOT/req-smart-nvme-sample"
t_eq "opt-in NVMe sampling updates the sample timestamp" "true ok true 1769000117" \
  "$(jq -r 'select(.id == "s1") | "\(.ok) \(.result.state) \(.result.sampled) \(.result.sampleUpdated)"' "$UDISKS_ROOT/replies-smart-nvme-sample")"
t_eq "NVMe sampling asks UDisks without interactive authorization" "true" \
  "$(jq -r 'select(.method == "SmartUpdate" and .object == "'"$DRIVE_OBJ"'") | .options["auth.no_user_interaction"]' "$NVME_LOG" | tail -n 1)"
stop_udisks_fake

start_udisks_fake smart-nvme-warning 0 nvme-warning 0 || t_no "NVMe warning fixture starts" "$(cat "$UDISKS_ROOT/err-smart-nvme-warning" 2>/dev/null)"
printf '%s\n' \
  '{"id":"h1","cmd":"deviceHealth","device":"/dev/fake0","drive":"'"$DRIVE_OBJ"'","family":"nvme"}' \
  '{"id":"a1","cmd":"deviceHealthAttributes","device":"/dev/fake0","drive":"'"$DRIVE_OBJ"'","family":"nvme"}' \
  > "$UDISKS_ROOT/req-smart-nvme-warning"
run_udisks_bin smart-nvme-warning "$UDISKS_ROOT/req-smart-nvme-warning"
t_eq "NVMe critical warnings propagate to the status summary" "failing true Available spare below threshold" \
  "$(udisks_reply smart-nvme-warning h1 '.result | "\(.status) \(.criticalWarnings | length > 0) \(.criticalWarningText)"')"
t_eq "NVMe warning details preserve wear and large media error counters" "105% 5% 10% 9007199254740993 9007199254740993" \
  "$(udisks_reply smart-nvme-warning a1 '.result as $r | "\($r.wearUsed) \($r.availableSpare) \($r.availableSpareThreshold) \($r.mediaErrors) \(($r.attributes[] | select(.id == "media_errors") | .value))"')"
stop_udisks_fake

start_udisks_fake smart-nvme-missing 0 nvme-missing 0 || t_no "NVMe missing fixture starts" "$(cat "$UDISKS_ROOT/err-smart-nvme-missing" 2>/dev/null)"
printf '%s\n' \
  '{"id":"h1","cmd":"deviceHealth","device":"/dev/fake0","drive":"'"$DRIVE_OBJ"'","family":"nvme"}' \
  '{"id":"a1","cmd":"deviceHealthAttributes","device":"/dev/fake0","drive":"'"$DRIVE_OBJ"'","family":"nvme"}' \
  > "$UDISKS_ROOT/req-smart-nvme-missing"
run_udisks_bin smart-nvme-missing "$UDISKS_ROOT/req-smart-nvme-missing"
t_eq "NVMe missing temperature and zero hours stay distinct" "ok null 0 h None 1769000100" \
  "$(udisks_reply smart-nvme-missing h1 '.result | "\(.state) \(.temperature) \(.powerOnHours) \(.criticalWarningText) \(.sampleUpdated)"')"
t_eq "NVMe missing wear and threshold stay null while zero spare and media errors stay zero" \
  "null 0% null 0 0%" \
  "$(udisks_reply smart-nvme-missing a1 '.result as $r | "\($r.wearUsed) \($r.availableSpare) \($r.availableSpareThreshold) \($r.mediaErrors) \(($r.attributes[] | select(.id == "avail_spare") | .value) + "%")"')"
stop_udisks_fake

start_udisks_fake smart-nvme-denied 0 nvme-denied 0 || t_no "NVMe denied fixture starts" "$(cat "$UDISKS_ROOT/err-smart-nvme-denied" 2>/dev/null)"
printf '%s\n' \
  '{"id":"s1","cmd":"deviceHealthSample","device":"/dev/fake0","drive":"'"$DRIVE_OBJ"'","family":"nvme"}' \
  > "$UDISKS_ROOT/req-smart-nvme-denied"
run_udisks_bin smart-nvme-denied "$UDISKS_ROOT/req-smart-nvme-denied"
t_eq "denied NVMe sampling reports permission-denied and marks the denial" "true permission-denied true" \
  "$(jq -r 'select(.id == "s1") | "\(.ok) \(.result.state) \(.result.samplingDenied)"' "$UDISKS_ROOT/replies-smart-nvme-denied")"
t_eq "denied NVMe sampling still used non-interactive authorization" "true" \
  "$(jq -r 'select(.method == "SmartUpdate" and .object == "'"$DRIVE_OBJ"'") | .options["auth.no_user_interaction"]' "$UDISKS_ROOT/log-smart-nvme-denied" | tail -n 1)"
stop_udisks_fake

t_section "SMART health rejects an ambiguous physical target"
start_udisks_fake smart-ambiguous 0 ambiguous 0 || t_no "ambiguous SMART fixture starts" "$(cat "$UDISKS_ROOT/err-smart-ambiguous" 2>/dev/null)"
printf '%s\n' \
  '{"id":"u1","cmd":"unlock","device":"/dev/fake1","secret":"'"$UNLOCK_SECRET"'"}' \
  '{"id":"i1","cmd":"deviceInfo","device":"/dev/dm-9"}' \
  '{"id":"h1","cmd":"deviceHealth","device":"/dev/dm-9"}' \
  > "$UDISKS_ROOT/req-smart-ambiguous"
run_udisks_bin smart-ambiguous "$UDISKS_ROOT/req-smart-ambiguous"
t_eq "two encrypted parents with different drives make health unavailable" \
  "unavailable true unavailable true" \
  "$(jq -r 'select(.id == "i1") | "\(.result.health.state) \(.result.health.reason | contains("ambiguous"))"' "$UDISKS_ROOT/replies-smart-ambiguous") $(jq -r 'select(.id == "h1") | "\(.result.state) \(.result.reason | contains("ambiguous"))"' "$UDISKS_ROOT/replies-smart-ambiguous")"
stop_udisks_fake
