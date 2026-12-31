#!/bin/bash
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../../.. && pwd)"
  export VB_REPO_ROOT
fi
# Suite: mpd-player-contract - the wiring of the MPD Player that behavior
# suites cannot see: the QML module declaration, the vb-shell dispatch
# table, the desktop entry, the native component declaration, and the
# two invariants the design rests on (no spawned process anywhere in
# the backend, shared components reused in the frontend instead of copies).

source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"

t_init "mpd-player-contract" "MPD Player registration, native component and no-spawn invariant"

require_tools awk sed grep sort wc cut

APP="$VIBRANIUM_DIR/src/apps/mpd-player/qml/MpdPlayer"
QMLDIR="$APP/qmldir"
VB_SHELL="$VIBRANIUM_DIR/src/commands/vb-shell"
CATALOG="$VIBRANIUM_DIR/src/commands/vb-shell"
DESKTOP="$VIBRANIUM_DIR/src/apps/mpd-player/share/org.vibranium.MpdPlayer.desktop"
NATIVE="$VIBRANIUM_DIR/src/apps/mpd-player"
MAKEFILE="$NATIVE/Makefile"

t_section "the module and its public types"
t_file "the mpdPlayer qmldir exists" "$QMLDIR"
t_contains "it declares the mpdPlayer module" "module MpdPlayer" "$(<"$QMLDIR")"

DECLARED="$(awk '$1 == "singleton" { print $2 } $1 != "singleton" && NF && $1 != "module" { print $1 }' "$QMLDIR" | LC_ALL=C sort | paste -sd' ' -)"
t_eq "the qmldir declares exactly the thirteen public types" \
  "AppWindow AppWindowLoader Exec Icons Log MpdPlayerApp MpdPlayerBackend MpdPlayerController MpdPlayerSettings MpdPlayerWindow Paths ShellState TimeFormat" "$DECLARED"
t_eq "every entry is version 1.0" "0" \
  "$(awk '$1 == "singleton" && $3 != "1.0" { n++ } $1 != "singleton" && NF && $1 != "module" && $2 != "1.0" { n++ } END { print n + 0 }' "$QMLDIR")"

for file in MpdPlayerApp MpdPlayerBackend MpdPlayerController MpdPlayerSettings MpdPlayerWindow; do
  t_file "$file.qml exists" "$APP/$file.qml"
done
t_eq "the shim and backend singletons are exactly the seven declared" \
  "singleton Paths 1.0 Paths.qml
singleton ShellState 1.0 ShellState.qml
singleton Exec 1.0 Exec.qml
singleton Icons 1.0 Icons.qml
singleton Log 1.0 Log.qml
singleton TimeFormat 1.0 TimeFormat.qml
singleton MpdPlayerBackend 1.0 MpdPlayerBackend.qml" \
  "$(grep -E '^singleton ' "$QMLDIR")"
t_eq "the window is a QtObject holder, not a second Window root" "QtObject {" \
  "$(grep -m1 '^[A-Z]' "$APP/MpdPlayerWindow.qml" | sed 's/ *$//')"
t_contains "the window exposes the real Window through a property" "property Window window:" \
  "$(<"$APP/MpdPlayerWindow.qml")"

t_section "the vb-shell client and catalog registration"
t_contains "the client knows the mpdPlayer bus name" '"org.vibranium.MpdPlayer"' "$(<"$VB_SHELL")"
MPD_SPEC="$(sed -n '/_APP_CALL_SPEC = {/,/^}/p' "$VB_SHELL" | sed -n '/    "mpdPlayer": {/,/    "ytMusic": {/p')"
t_contains "status has a dispatch spec" '"status": {"usage": "status", "description": "MPD Player status"' "$MPD_SPEC"
t_contains "the client documents status" '"description": "MPD Player status"' "$(<"$CATALOG")"

t_section "the desktop entry opens the player"
t_file "the desktop entry exists" "$DESKTOP"
t_contains "it activates the standalone app" "Exec=@EXECUTABLE@" "$(<"$DESKTOP")"
t_contains "it is D-Bus activatable" "DBusActivatable=true" "$(<"$DESKTOP")"
t_contains "it needs mpd" "TryExec=mpd" "$(<"$DESKTOP")"

t_section "the native component declaration"
t_file "the component Makefile exists" "$MAKEFILE"
t_contains "the component id is apps/mpd-player" "COMPONENT_ID := apps/mpd-player" "$(<"$MAKEFILE")"
t_contains "the executable is the single app binary" "COMPONENT_EXECUTABLES := vb-app-mpd-player" "$(<"$MAKEFILE")"
t_contains "the shared IPC archive is linked" "lib/ipc/build.mk" "$(<"$MAKEFILE")"
t_contains "the shared MediaInfo archive is linked" "lib/mediainfo/build.mk" "$(<"$MAKEFILE")"
t_contains "the component probe is on" "COMPONENT_PROBE := 1" "$(<"$MAKEFILE")"
t_contains "the unit test target exists" "test: \$(TEST_BIN)" "$(<"$MAKEFILE")"
t_file "the unit test source exists" "$NATIVE/tests/unit_main.cpp"
t_file "the component architecture doc exists" "$NATIVE/ARCHITECTURE.md"

t_section "the backend spawns nothing"
t_eq "no QProcess, system() or popen in the native sources" "0" \
  "$(grep -rEc 'QProcess|std::system\(|[^_]system\(|popen\(|execl|posix_spawn' "$NATIVE/src" | awk -F: '{ s += $2 } END { print s + 0 }')"
t_file "the shipped app entry exists" "$NATIVE/app/main.cpp"
t_file_not_contains "the GUI entry has no backend dispatch" "vbBackendMain" "$NATIVE/app/main.cpp"
t_file_not_contains "the GUI entry resolves no backend executable" "resolveBackendPath" "$NATIVE/app/main.cpp"
t_file "the in-process bridge exists" "$NATIVE/app/mpdbackendbridge.cpp"
t_contains "the bridge runs the service on a worker thread" "moveToThread" "$(<"$NATIVE/app/mpdbackendbridge.cpp")"
t_contains "the harness transport is the shared JSON channel" "#include <vb/ipc/jsonchannel.h>" \
  "$(<"$NATIVE/tests/backend_harness.cpp")"
t_contains "in-file lyric tags go through the shared MediaInfo wrapper" "mediaInfoFullJson" \
  "$(<"$NATIVE/src/service.cpp")"
t_contains "online lyrics use QNetworkAccessManager, not a fetcher process" "_net.get(request)" \
  "$(<"$NATIVE/src/service.cpp")"
t_contains "the network manager is a member, not a process" "QNetworkAccessManager _net" \
  "$(<"$NATIVE/src/service.h")"
t_contains "the client speaks the idle protocol" "idleChanged" "$(<"$NATIVE/src/mpdclient.h")"
t_contains "artwork bytes never ride the JSON channel (file paths only)" "**file paths**, never bytes" \
  "$(<"$NATIVE/ARCHITECTURE.md")"

t_section "the frontend reuses the shared components"
t_contains "the backend client talks to the in-process bridge" "vbMpdBackend" \
  "$(<"$APP/MpdPlayerBackend.qml")"
t_not_contains "the backend client spawns no process" "VbProcess" \
  "$(<"$APP/MpdPlayerBackend.qml")"
t_not_contains "the backend client resolves no backend executable" "VIBRANIUM_MPD_PLAYER_BACKEND" \
  "$(<"$APP/MpdPlayerBackend.qml")"
t_contains "settings persist through ShellState" "ShellState.section(\"mpdPlayer\")" \
  "$(<"$APP/MpdPlayerController.qml")"
t_contains "lyrics render through the shared kit LyricsPanel" "LyricsPanel {" \
  "$(<"$APP/MpdPlayerWindow.qml")"
t_contains "the kit lyrics panel hosts the shared LyricsPane" "LyricsPane {" \
  "$(<"$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Music/LyricsPanel.qml")"
t_contains "the right panel hosts the shared kit QueuePanel" "QueuePanel {" \
  "$(<"$APP/MpdPlayerWindow.qml")"
t_contains "the transport is the shared kit PlaybackBar" "PlaybackBar {" \
  "$(<"$APP/MpdPlayerWindow.qml")"
t_eq "the window has no inline PanelQueueRow copy" "0" \
  "$(grep -c 'PanelQueueRow' "$APP/MpdPlayerWindow.qml")"
t_eq "the window has no now-playing card" "0" \
  "$(grep -c 'Now playing' "$APP/MpdPlayerWindow.qml")"
t_eq "the controller has no queueModel mirror" "0" \
  "$(grep -c 'queueModel\|_syncQueueModel\|_queueMirror' "$APP/MpdPlayerController.qml")"
t_contains "the settings page uses the shared Toggle" "Toggle {" \
  "$(<"$APP/MpdPlayerSettings.qml")"
t_contains "the settings page uses the shared SliderRow" "SliderRow {" \
  "$(<"$APP/MpdPlayerSettings.qml")"
t_contains "track rows use the shared ContextMenu" "ContextMenu {" \
  "$(<"$APP/MpdPlayerWindow.qml")"
t_contains "empty views use the shared EmptyState" "EmptyState {" \
  "$(<"$APP/MpdPlayerWindow.qml")"
t_eq "the window has no local SeekLane copy" "0" \
  "$(grep -c 'SeekLane' "$APP/MpdPlayerWindow.qml")"
t_eq "the window imports no QtQuick.Controls alias" "0" \
  "$(grep -c 'QtQuick.Controls as Ctl' "$APP/MpdPlayerWindow.qml")"
t_eq "the window has no favorite button" "0" \
  "$(grep -c 'heart' "$APP/MpdPlayerWindow.qml")"
t_eq "the window has no speaker button" "0" \
  "$(grep -c 'speaker' "$APP/MpdPlayerWindow.qml")"
t_eq "the window has no topbar view title" "0" \
  "$(grep -c 'viewTitle' "$APP/MpdPlayerWindow.qml")"
t_eq "both transport lanes opt out of the SliderRow focus ring" "2" \
  "$(grep -c 'showFocusRing: false' "$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Music/PlaybackBar.qml")"
t_contains "the controller browses folders through lsinfo" '"lsinfo"' \
  "$(<"$APP/MpdPlayerController.qml")"
t_eq "the rail has no playlists column" "0" \
  "$(grep -c 'PLAYLISTS' "$APP/MpdPlayerWindow.qml")"
t_contains "playlists are their own rail tab" 'key: "playlists"' \
  "$(<"$APP/MpdPlayerWindow.qml")"
t_eq "the panel has no lyrics preview" "0" \
  "$(grep -c '_embeddedLyricsText' "$APP/MpdPlayerWindow.qml" "$APP/MpdPlayerController.qml" | awk -F: '{ s += $2 } END { print s + 0 }')"


t_section "refactor invariants: startup gate, demand views, sole lyrics"
# Startup loads must wait for configure completion (the onCompleted block
# starts the session only; _enterView fires from configure callbacks).
t_contains "controller gates first view entry on configure" \
  "_enterView(root.view)" "$(<"$APP/MpdPlayerController.qml")"
t_contains "backend client wires cancelRead supersession" \
  'cancelReadCommand: "cancelRead"' "$(<"$APP/MpdPlayerBackend.qml")"
# Demand-loaded views: each primary view is a Loader gated on the active
# view, so inactive views mint no delegates or artwork requests.
for view in home search library collection folders playlists; do
  t_contains "view $view is demand-loaded" \
    "active: root.controller && root.controller.view === \"$view\"" \
    "$(<"$APP/MpdPlayerWindow.qml")"
done
t_contains "lyrics pane runs under external acquisition" \
  "externalLyrics: true" "$(<"$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Music/LyricsPanel.qml")"
t_contains "MPD lyrics view embeds the shared panel" \
  "embedded: true" "$(<"$APP/MpdPlayerWindow.qml")"
t_contains "shared pane supports external acquisition mode" \
  "property bool externalLyrics: false" "$(<"$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/LyricsPane.qml")"
t_contains "controller publishes lyrics acquisition state" \
  'property string lyricsState: "idle"' "$(<"$APP/MpdPlayerController.qml")"
# Backend protocol truths the refactor depends on.
t_contains "idle wakeups normalized at the protocol boundary" \
  'startsWith(QLatin1String("changed:"))' "$(<"$NATIVE/src/mpdclient.cpp")"
t_contains "binarylimit negotiated on the artwork lane" \
  "binarylimit 4194304" "$(<"$NATIVE/src/mpdclient.cpp")"
t_contains "queue sync bracketed server-side" \
  "plchanges" "$(<"$NATIVE/src/service.cpp")"
t_contains "backend tracks recently played" \
  "recentlyPlayed" "$(<"$NATIVE/src/service.cpp")"
t_contains "backend serves artist banners" \
  "artistBanner" "$(<"$NATIVE/src/service.cpp")"

t_summary
