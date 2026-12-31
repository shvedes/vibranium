#!/bin/bash
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../../.. && pwd)"
  export VB_REPO_ROOT
fi
# Suite: yt-music-contract - the wiring of the YouTube Music app that
# behavior suites cannot see: the QML module declaration, the AppHost
# allowlist and dispatch closure, the IPC catalog row, the desktop
# entry, the native component declaration, and the invariants the
# design rests on (no spawned process in the backend except the
# argv-only JS solver in decipher.cpp, the bridge hosts the service
# in-process, playback goes through libavformat + native PipeWire,
# never a helper process).

source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"

t_init "yt-music-contract" "YouTube Music registration and native component invariants"

require_tools awk sed grep sort wc cut

APP="$VIBRANIUM_DIR/src/apps/yt-music/qml/YtMusic"
QMLDIR="$APP/qmldir"
VB_SHELL="$VIBRANIUM_DIR/src/commands/vb-shell"
CATALOG="$VIBRANIUM_DIR/src/commands/vb-shell"
DESKTOP="$VIBRANIUM_DIR/src/apps/yt-music/share/org.vibranium.YtMusic.desktop"
NATIVE="$VIBRANIUM_DIR/src/apps/yt-music"
MAKEFILE="$NATIVE/Makefile"

t_section "the module and its public types"
t_file "the ytMusic qmldir exists" "$QMLDIR"
t_contains "it declares the ytMusic module" "module YtMusic" "$(<"$QMLDIR")"

DECLARED="$(awk '$1 == "singleton" { print $2 } $1 != "singleton" && $1 != "internal" && NF && $1 != "module" { print $1 }' "$QMLDIR" | LC_ALL=C sort | paste -sd' ' -)"
t_eq "the qmldir declares exactly the fourteen public types" \
  "AppWindow AppWindowLoader Exec Icons Log Paths PlaybackClock PlaybackClockHold ShellState TimeFormat YtMusicApp YtMusicBackend YtMusicController YtMusicWindow" "$DECLARED"
t_eq "every entry is version 1.0" "0" \
  "$(awk '$1 == "singleton" && $3 != "1.0" { n++ } $1 != "singleton" && $1 != "internal" && NF && $1 != "module" && $2 != "1.0" { n++ } END { print n + 0 }' "$QMLDIR")"

for file in YtMusicApp YtMusicBackend YtMusicController YtMusicWindow HomePage \
            LibraryPage SearchPage DetailPage DownloadsPanel SettingsPage ExplorePage PagePage LikedPage \
            CreatePlaylistPopup EditPlaylistPopup CreditsDialog DeletePlaylistDialog PodcastPage EpisodePage; do
  t_file "$file.qml exists" "$APP/$file.qml"
done
# The shared music components live in Vibranium.Common.Music now.
for file in PlaybackBar QueuePanel LyricsPanel TrackRow MediaCard LoadMoreCard DetailsHeader SectionHeading ArtistLine StickyPageTitle; do
  t_file "kit $file.qml exists" "$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Music/$file.qml"
  t_not_contains "the ytMusic qmldir no longer declares $file" "$file" \
    "$(grep -E "^$file |^internal $file " "$QMLDIR" || true)"
done
t_eq "the shim and backend singletons are exactly the seven declared" \
  "singleton Paths 1.0 Paths.qml
singleton ShellState 1.0 ShellState.qml
singleton Exec 1.0 Exec.qml
singleton Icons 1.0 Icons.qml
singleton Log 1.0 Log.qml
singleton TimeFormat 1.0 TimeFormat.qml
singleton PlaybackClock 1.0 PlaybackClock.qml" \
  "$(grep -E '^singleton ' "$QMLDIR")"
t_eq "the window is a QtObject holder, not a second Window root" "QtObject {" \
  "$(grep -m1 '^[A-Z]' "$APP/YtMusicWindow.qml" | sed 's/ *$//')"

t_section "the vb-shell client and catalog registration"
t_contains "the client knows the ytMusic bus name" '"org.vibranium.YtMusic"' "$(<"$VB_SHELL")"
YT_SPEC="$(sed -n '/_APP_CALL_SPEC = {/,/^}/p' "$VB_SHELL" | sed -n '/    "ytMusic": {/,$p')"
t_contains "status has a dispatch spec" '"status": {"usage": "status", "description": "YT Music status"' "$YT_SPEC"
t_contains "openUri has a dispatch spec" '"openUri": {' "$YT_SPEC"
t_contains "the catalog lists the app id" '"org.vibranium.YtMusic"' "$(<"$CATALOG")"
t_contains "the catalog documents status" '"description": "YT Music status"' "$(<"$CATALOG")"
t_contains "the catalog documents openUri" '"usage": "openUri [<URI>]"' "$(<"$CATALOG")"

t_section "the desktop entry opens the player"
t_file "the desktop entry exists" "$DESKTOP"
t_contains "it activates the standalone app with the opened URI" "Exec=@EXECUTABLE@ %u" "$(<"$DESKTOP")"
t_contains "it is D-Bus activatable" "DBusActivatable=true" "$(<"$DESKTOP")"
t_contains "it advertises the ytmusic URI scheme" "MimeType=x-scheme-handler/ytmusic;" "$(<"$DESKTOP")"

t_section "the native component declaration"
t_file "the component Makefile exists" "$MAKEFILE"
t_contains "the component id is apps/yt-music" "COMPONENT_ID := apps/yt-music" "$(<"$MAKEFILE")"
t_contains "the executable is vb-app-yt-music" "COMPONENT_EXECUTABLES := vb-app-yt-music" "$(<"$MAKEFILE")"
t_contains "the shared IPC archive is linked" "lib/ipc/build.mk" "$(<"$MAKEFILE")"
t_contains "the shared image archive is linked" "lib/image/build.mk" "$(<"$MAKEFILE")"
t_contains "the component probe is on" "COMPONENT_PROBE := 1" "$(<"$MAKEFILE")"
t_contains "the unit test target exists" "test: \$(TEST_BIN)" "$(<"$MAKEFILE")"
t_file "the unit test source exists" "$NATIVE/tests/unit_main.cpp"
t_file "the component architecture doc exists" "$NATIVE/ARCHITECTURE.md"
t_file "the provider research doc exists" "$NATIVE/PROVIDER-RESEARCH.md"

t_section "the backend spawns nothing and owns its audio path"
t_eq "no system(), popen or exec spawn helpers in the native sources" "0" \
  "$(grep -rEc 'std::system\(|[^_]system\(|popen\(|execl|posix_spawn' "$NATIVE/src" | awk -F: '{ s += $2 } END { print s + 0 }')"
t_eq "the backend service spawns no shell activator or process" "0" \
  "$(cat $(find "$NATIVE/src" -maxdepth 1 -name 'service*.cpp' | sort) | grep -cE 'startDetached|shellActivator|QProcess')"
t_eq "QProcess appears only in the JS solver sources" "0" \
  "$(grep -rEc 'QProcess' "$NATIVE/src" --exclude=decipher.cpp --exclude=decipher.h | awk -F: '{ s += $2 } END { print s + 0 }')"
t_contains "the JS solver spawns argv-only, never detached" "QProcess" "$(<"$NATIVE/src/decipher.cpp")"
t_eq "the JS solver uses no shell or detached launch" "0" \
  "$(grep -cE 'startDetached|startCommand|setNativeArguments' "$NATIVE/src/decipher.cpp")"
t_contains "the test harness transport is the shared JSON channel" "#include <vb/ipc/jsonchannel.h>" \
  "$(<"$NATIVE/tests/backend_harness.cpp")"
t_file "the shipped app entry point exists" "$NATIVE/app/main.cpp"
t_not_contains "the shipped app has no backend daemon main" "vbBackendMain" "$(<"$NATIVE/app/main.cpp")"
t_not_contains "the shipped app resolves no backend executable" "resolveBackendPath" "$(<"$NATIVE/app/main.cpp")"
t_file "the socket backend bridge exists" "$NATIVE/app/ytmusicbackendbridge.cpp"
t_contains "the owner embeds the service in owner mode" "setOwnerMode(true)" \
  "$(<"$NATIVE/app/ytmusicowner.cpp")"
t_not_contains "the presentation bridge owns no Service" "service.h" \
  "$(<"$NATIVE/app/ytmusicbackendbridge.cpp")"
t_not_contains "the presentation bridge launches no process" "QProcess" \
  "$(<"$NATIVE/app/ytmusicbackendbridge.cpp")"
t_contains "demultiplexing is libavformat in-process" "avformat_open_input" \
  "$(<"$NATIVE/src/decoder.cpp")"
t_contains "decoding uses the send/receive API" "avcodec_send_packet" \
  "$(<"$NATIVE/src/decoder.cpp")"
t_contains "output is a native PipeWire stream" "pw_stream_connect" \
  "$(<"$NATIVE/src/pipewireout.cpp")"
t_not_contains "read-only status never launches the daemon" "ensureStarted" "$(grep -A6 'function status' "$APP/YtMusicApp.qml")"
t_contains "the facade owns the backend, not the window" "YtMusicBackend" \
  "$(<"$APP/YtMusicApp.qml")"
t_contains "shell destruction only disconnects the facade" "disconnectOnly()" \
  "$(grep -A8 "Component.onDestruction" "$APP/YtMusicApp.qml")"
t_not_contains "the facade never starts a process" "VbProcess" "$(<"$APP/YtMusicBackend.qml")"
t_not_contains "the facade owns no socket client" "SplitParser" "$(<"$APP/YtMusicBackend.qml")"
t_not_contains "the service owns no socket listener" "QLocalServer" "$(cat $(find "$NATIVE/src" -maxdepth 1 -name 'service*.cpp' | sort))"
t_contains "the owner owns the local socket listener" "QLocalServer" \
  "$(<"$NATIVE/app/ytmusicowner.cpp")"
t_contains "the owner launches the presentation child without a shell" "setProgram" \
  "$(<"$NATIVE/app/ytmusicowner.cpp")"
t_not_contains "the service has no systemd-run launcher" "systemd-run" "$(cat $(find "$NATIVE/src" -maxdepth 1 -name 'service*.cpp' | sort))"
t_contains "the owner advertises forceFetch" 'QStringLiteral("forceFetch")' \
  "$(<"$NATIVE/app/ytmusicowner.cpp")"
t_contains "the frontend force-fetches through the backend" 'root._call("forceFetch"' \
  "$(<"$APP/YtMusicController.qml")"
t_contains "the window binds Ctrl+Shift+R to a force fetch" 'sequence: "Ctrl+Shift+R"' \
  "$(<"$APP/YtMusicWindow.qml")"
t_contains "closing the window hints the tray" 'VbHost.notify("YouTube Music"' \
  "$(<"$APP/YtMusicApp.qml")"

t_summary
