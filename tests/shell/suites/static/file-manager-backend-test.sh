#!/bin/bash
# Suite: file-manager-backend - the JSON-lines native backend that owns every
# filesystem mutation, driven as a real subprocess with an isolated HOME.
#
# Split from file-manager-contract so the protocol runtime (build, list/rename/
# copy/trash, streamed search, cancellation, mounts, archives, thumbnails) can
# run independently of the 900 static wiring assertions. The binary is built
# through lib/nativebuild.sh: the compile is parallel, cached across runs, and
# keyed on every input, so neither suite pays for the other's build.

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/nativebuild.sh"

t_init "file-manager-backend" "the native File Manager protocol and its runtime guarantees"

require_tools awk c++ cc dbus-daemon grep jq make mkfifo pkg-config python3 readelf sed seq sort timeout truncate

FM_BACKEND="$VIBRANIUM_DIR/native/apps/file-manager"
BUILD="$VIBRANIUM_DIR/bin/vb-native"

t_section "the native backend builds cleanly"
TMP="$(mktemp -d)"
trap_add 'rm -rf "$TMP"'
if native_build "$FM_BACKEND" "$TMP/build" \
    "$VIBRANIUM_DIR/native/lib/ipc" "$VIBRANIUM_DIR/native/build" \
    >"$TMP/build.log" 2>&1; then
  t_ok "the backend compiles" "make BUILD_DIR=$TMP/build"
else
  t_no "the backend compiles" "$(cat "$TMP/build.log")"
  t_summary
  exit 1
fi
BIN="$TMP/build/bin/vb-file-manager"
t_file "the binary is produced" "$BIN"
t_file "the IPC static archive is produced" "$TMP/build/obj/libvb-native-ipc.a"
t_file "the MediaInfo static archive is produced" "$TMP/build/obj/libvb-mediainfo.a"
t_file "the worker static archive is produced" "$TMP/build/obj/libvb-worker.a"
t_empty "the component installs no library payload" "$(find "$TMP/build/lib" -type f 2>/dev/null)"
t_eq "the backend is the only executable" "$BIN" "$(find "$TMP/build/bin" -type f)"
if readelf -d "$BIN" | grep -Eq 'NEEDED.*(libvips|libffmpegthumbnailer|libavformat|libavutil)'; then
  t_no "thumbnail codecs load only in worker mode" "the backend links a thumbnail codec"
else
  t_ok "thumbnail codecs load only in worker mode" "the backend can start without thumbnail libraries"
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

HOME="$TMP/home" XDG_DATA_HOME="$TMP/data" "$BIN" < "$TMP/requests" > "$TMP/replies" 2>"$TMP/errors"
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

t_section "a refreshed folder can continue in streamed pages"
mkdir -p "$TMP/pages/z"
touch "$TMP/pages/a" "$TMP/pages/b" "$TMP/pages/c"
first="$(printf '{"id":1,"cmd":"list","path":"%s","limit":2}\n' "$TMP/pages" |
  HOME="$TMP/home" "$BIN" | jq -c 'select(.ok).result')"
next="$(jq -c '{id:2,cmd:"list",path,stream:true,cursor,snapshot}' <<<"$first" |
  HOME="$TMP/home" "$BIN" | jq -c 'select(.event == "entries")')"
t_eq "mixed framing covers every child exactly once" "a b c z" \
  "$(printf '%s\n' "$first" "$next" | jq -r '.entries[].name' | sort | paste -sd' ' -)"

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
HOME="$TMP/home" XDG_DATA_HOME="$TMP/data" "$BIN" < "$TMP/search-requests" \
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
# drives lsblk/udisksctl fixtures); the monitor only has to start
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
HOME="$TMP/home" XDG_DATA_HOME="$TMP/data" "$BIN" < "$TMP/network-requests" > "$TMP/network-replies" 2>"$TMP/network-errors"
t_empty "the network inventory writes no stderr" "$(<"$TMP/network-errors")"
t_eq "the network inventory answers with a scheme list and live mounts" "true" \
  "$(jq -r 'select(.id == "networks") | (.ok == true) and (.result.available | type == "boolean") and (.result.schemes | type == "array") and (.result.connected | type == "array")' "$TMP/network-replies")"
printf '{"id":"diag","cmd":"diagnostics"}\n' > "$TMP/diagnostic-requests"
DBUS_SESSION_BUS_ADDRESS="$VB_FM_SESSBUS_ADDR" \
DBUS_SYSTEM_BUS_ADDRESS="$VB_FM_SYSBUS_ADDR" \
CUPS_SERVER="127.0.0.1:$VB_FM_CLOSED_CUPS_PORT" \
HOME="$TMP/home" XDG_DATA_HOME="$TMP/data" "$BIN" < "$TMP/diagnostic-requests" > "$TMP/diagnostic-replies" 2>"$TMP/diagnostic-errors"
t_empty "the diagnostics read writes no stderr" "$(<"$TMP/diagnostic-errors")"
t_eq "the handshake exposes the thumbnail worker budget" "true" \
  "$(jq -r 'select(.event == "ready") | ((.thumbnailWorkers | type == "number" and . >= 1) and (has("startupMs") | not))' "$TMP/diagnostic-replies")"
t_eq "diagnostics include thumbnail, archive, desktop-entry and print libraries" "gvfs,gvfs-mtp,glib,mediainfo,libvips,libffmpegthumbnailer,libarchive,liblzma,libzip,cups,cupsd,cups-default" \
  "$(jq -r 'select(.id == "diag") | .result.daemons | map(.name) | join(",")' "$TMP/diagnostic-replies")"
# The documented state vocabulary (native/apps/file-manager/src/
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
HOME="$TMP/home" XDG_DATA_HOME="$TMP/data" "$BIN" \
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
  HOME="$TMP/home" XDG_DATA_HOME="$TMP/data" "$BIN" \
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
  HOME="$TMP/home" XDG_DATA_HOME="$TMP/data" "$BIN" \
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
HOME="$TMP/home" XDG_DATA_HOME="$TMP/data" "$BIN" \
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
HOME="$TMP/home" XDG_DATA_HOME="$TMP/data" "$BIN" < "$TMP/empty" > "$TMP/empty-replies" 2>/dev/null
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
    "$TESTS_SHELL_DIR/suites/static/fixtures/file-manager-copy-stall.c" \
    -ldl 2>"$TMP/copy-stall-build.log"; then
  mkdir -p "$TMP/cancel-src" "$TMP/cancel-dst" "$TMP/runtime"
  truncate -s 8M "$TMP/cancel-src/big.bin"
  printf 'small\n' > "$TMP/cancel-src/small.txt"
  mkfifo "$TMP/cancel-in" "$TMP/cancel-out"
  : > "$TMP/copy-gate"
  rm -f "$TMP/copy-entered"
  VB_FM_COPY_GATE="$TMP/copy-gate" VB_FM_COPY_ENTERED="$TMP/copy-entered" \
  LD_PRELOAD="$TMP/file-manager-copy-stall.so" \
  HOME="$TMP/home" XDG_DATA_HOME="$TMP/data" VIBRANIUM_RUNTIME="$TMP/runtime" "$BIN" --control \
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
  BUSY_REPORT=$(VIBRANIUM_RUNTIME="$TMP/runtime" "$BIN" --ping 2>/dev/null) || BUSY_REPORT=""
  t_contains "the control ping reports a running mutation" "busy" "$BUSY_REPORT"
  t_contains "the busy report names the operation" "copy" "$BUSY_REPORT"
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
  IDLE_REPORT=$(VIBRANIUM_RUNTIME="$TMP/runtime" "$BIN" --ping 2>/dev/null) || IDLE_REPORT=""
  t_eq "the control ping returns to idle after the mutation" "idle" "$IDLE_REPORT"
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
  exec 7>&- 8<&-
  wait "$CANCEL_PID" 2>/dev/null || true
  t_empty "the cancellable backend writes no stderr" "$(<"$TMP/cancel-err")"
  t_eq "cancel answers immediately" "true" \
    "$(jq -r 'select(.id == "cancel-1") | .result.cancelled' "$TMP/cancel-replies" | head -1)"
  t_eq "the copy reports that it was cancelled" "true" \
    "$(jq -r 'select(.id == "copy-1" and has("ok")) | .result.cancelled' "$TMP/cancel-replies" | head -1)"
  t_eq "a cancelled copy leaves no partial target" "0" "$cancel_partial_count"
  t_status "a missing control socket is not busy" 1 \
    env VIBRANIUM_RUNTIME="$TMP/no-runtime" "$BIN" --ping
  NONE_REPORT=$(VIBRANIUM_RUNTIME="$TMP/no-runtime" "$BIN" --ping 2>/dev/null || true)
  t_empty "a missing control socket prints nothing" "$NONE_REPORT"
else
  t_no "the copy stall fixture builds" "$(cat "$TMP/copy-stall-build.log")"
fi

t_section "interactive work stays responsive during a slow mount"
if timeout 30s python3 "$TESTS_SHELL_DIR/suites/static/fixtures/file-manager-identity.py" "$BIN"; then
  t_ok "byte-exact identity and listing continuation hold" "file-manager-identity.py"
else
  t_no "byte-exact identity and listing continuation hold" "file-manager-identity.py"
fi

if timeout 30s python3 "$TESTS_SHELL_DIR/suites/static/fixtures/file-manager-cups-timeout.py" "$BIN"; then
  t_ok "a silent CUPS endpoint has a deadline and does not block shutdown" "file-manager-cups-timeout.py"
else
  t_no "a silent CUPS endpoint has a deadline and does not block shutdown" "file-manager-cups-timeout.py"
fi

if pkg-config --exists cups; then
  if timeout 90s python3 "$TESTS_SHELL_DIR/suites/static/fixtures/file-manager-cups.py" "$BIN"; then
    t_ok "CUPS status, capabilities, jobs and cancellation stay bounded" \
      "file-manager-cups.py"
  else
    t_no "CUPS status, capabilities, jobs and cancellation stay bounded" \
      "file-manager-cups.py"
  fi
fi

if timeout 60s python3 "$TESTS_SHELL_DIR/suites/static/fixtures/file-manager-bulk-safety.py" "$BIN"; then
  t_ok "Bulk Rename protects names, permissions and its captured directory" \
    "file-manager-bulk-safety.py"
else
  t_no "Bulk Rename protects names, permissions and its captured directory" \
    "file-manager-bulk-safety.py"
fi

if timeout 30s python3 "$TESTS_SHELL_DIR/suites/static/fixtures/file-manager-concurrency.py" "$BIN"; then
  t_ok "navigation, pane watches, stalled output and safe replacement" "protocol fixture passed"
else
  t_no "navigation, pane watches, stalled output and safe replacement" "protocol fixture failed"
fi

if timeout 15s python3 "$TESTS_SHELL_DIR/suites/static/fixtures/file-manager-watch-membership.py" "$BIN"; then
  t_ok "watcher create, rename and delete report entries and raw removed keys" "protocol fixture passed"
else
  t_no "watcher create, rename and delete report entries and raw removed keys" "protocol fixture failed"
fi

if pkg-config --exists gio-2.0 gio-unix-2.0; then
  t_section "network browsing and transfers stay responsive and recoverable"
  FIXTURES="$TESTS_SHELL_DIR/suites/static/fixtures"
  if cc -shared -fPIC -o "$TMP/file-manager-gio.so" "$FIXTURES/file-manager-gio.c" \
      $(pkg-config --cflags --libs gio-2.0) -ldl &&
      timeout 30s python3 "$FIXTURES/file-manager-network.py" "$BIN" "$TMP/file-manager-gio.so"; then
    t_ok "remote streaming, cancellation, path escaping and safe overwrite" "protocol fixture passed"
  else
    t_no "remote streaming, cancellation, path escaping and safe overwrite" "protocol fixture failed"
  fi
fi

t_section "open with discovers, associates and launches applications"
if timeout 30s python3 "$TESTS_SHELL_DIR/suites/static/fixtures/file-manager-open-with.py" "$BIN"; then
  t_ok "inventory filters, MIME associations, field codes and live invalidation" \
    "protocol fixture passed"
else
  t_no "inventory filters, MIME associations, field codes and live invalidation" \
    "protocol fixture failed"
fi

t_section "thumbnail decoders and cache"
if timeout 30s python3 "$TESTS_SHELL_DIR/suites/static/fixtures/file-manager-thumbnails.py" "$BIN"; then
  t_ok "optional decoders, parallel results, zoom variants and cache clearing" "protocol fixture passed"
else
  t_no "optional decoders, parallel results, zoom variants and cache clearing" "protocol fixture failed"
fi

t_section "archive creation and extraction"
if timeout 30s python3 "$TESTS_SHELL_DIR/suites/static/fixtures/file-manager-archives.py" "$BIN"; then
  t_ok "archive formats, permissions, passwords, conflicts and cancellation" "protocol fixture passed"
else
  t_no "archive formats, permissions, passwords, conflicts and cancellation" "protocol fixture failed"
fi
if pkg-config --exists libarchive; then
  if cc -shared -fPIC -o "$TMP/file-manager-archive-stall.so" \
      "$TESTS_SHELL_DIR/suites/static/fixtures/file-manager-archive-stall.c" \
      $(pkg-config --cflags libarchive) -ldl &&
      timeout 30s python3 "$TESTS_SHELL_DIR/suites/static/fixtures/file-manager-archives.py" \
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
PATH="$TMP/terminal-bin:$PATH" HOME="$TMP/home" XDG_DATA_HOME="$TMP/data" "$BIN" \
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
mkdir -p "$TMP/bin"
cat > "$TMP/bin/lsblk" <<'EOF'
#!/bin/bash
cat <<'JSON'
{"blockdevices":[{"name":"sda","path":"/dev/sda","type":"disk","fstype":"btrfs","label":"Vibranium Root","size":1000,"mountpoints":["/"],"rm":false,"hotplug":false,"tran":"sata","model":null},{"name":"fake0","path":"/dev/fake0","type":"disk","fstype":"ext4","label":"Backup","size":2000,"mountpoints":[],"rm":true,"hotplug":true,"tran":"usb","model":"TravelDrive"},{"name":"fake1","path":"/dev/fake1","type":"part","fstype":"crypto_LUKS","label":"Vault","size":3000,"mountpoints":[],"rm":true,"hotplug":true,"tran":"usb","model":null,"children":[{"name":"dm-9","path":"/dev/dm-9","type":"crypt","fstype":"ext4","label":"Vault","size":3000,"mountpoints":[],"rm":false,"hotplug":false,"tran":null,"model":null}]}]}
JSON
EOF
cat > "$TMP/bin/findmnt" <<'EOF'
#!/bin/bash
printf '/run/media/test/Backup\n'
EOF
cat > "$TMP/bin/udisksctl" <<'EOF'
#!/bin/bash
if [[ "$1" == "mount" ]]; then
  printf 'Mounted %s at /run/media/test/Backup\n' "$3"
  exit 0
fi
if [[ "$1" == "unmount" ]]; then
  printf 'Unmounted %s\n' "$3"
  exit 0
fi
exit 1
EOF
chmod +x "$TMP/bin/lsblk" "$TMP/bin/findmnt" "$TMP/bin/udisksctl"
printf '{"id":"1","cmd":"places"}\n' > "$TMP/device-requests"
printf '{"id":"2","cmd":"mount","device":"/dev/fake0"}\n' >> "$TMP/device-requests"
printf '{"id":"3","cmd":"unmount","device":"/dev/fake0"}\n' >> "$TMP/device-requests"
PATH="$TMP/bin:$PATH" HOME="$TMP/home" XDG_DATA_HOME="$TMP/data" "$BIN" \
  < "$TMP/device-requests" > "$TMP/device-replies" 2>/dev/null
t_eq "an unmounted filesystem is listed" "Backup" \
  "$(jq -r 'select(.id == "1") | .result.devices[] | select(.device == "/dev/fake0") | .label' "$TMP/device-replies")"
t_eq "the device row carries its device path" "/dev/fake0" \
  "$(jq -r 'select(.id == "1") | .result.devices[] | select(.device == "/dev/fake0") | .device' "$TMP/device-replies")"
t_eq "the removable bit reaches the UI" "true" \
  "$(jq -r 'select(.id == "1") | .result.devices[] | select(.device == "/dev/fake0") | .removable' "$TMP/device-replies")"
t_eq "an unlocked encrypted volume stays in the list" "/dev/dm-9 true" \
  "$(jq -r 'select(.id == "1") | .result.devices[] | select(.device == "/dev/dm-9") | "\(.device) \(.removable)"' "$TMP/device-replies")"
t_eq "the root device is mounted at /" "/ true" \
  "$(jq -r 'select(.id == "1") | .result.devices[] | select(.system == true) | "\(.path) \(.mounted)"' "$TMP/device-replies")"
t_eq "the root device carries a visible label" "true" \
  "$(jq -r 'select(.id == "1") | .result.devices[] | select(.system == true) | (.label | length > 0)' "$TMP/device-replies")"
t_eq "mount returns the UDisks2 mount point" "/run/media/test/Backup" \
  "$(jq -r 'select(.id == "2") | .result.path' "$TMP/device-replies")"
t_eq "unmount succeeds through the same tool" "false" \
  "$(jq -r 'select(.id == "3") | .result.mounted' "$TMP/device-replies")"

