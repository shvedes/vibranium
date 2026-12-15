#!/bin/bash
# Suite: mpd-player-contract - the wiring of the MPD Player that behavior
# suites cannot see: the QML module declaration, the AppHost allowlist and
# dispatch closure, the IPC catalog row, the desktop entry, the native
# component declaration, and the two invariants the design rests on (no
# spawned process anywhere in the backend, shared components reused in the
# frontend instead of copies).

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"

t_init "mpd-player-contract" "MPD Player registration, native component and no-spawn invariant"

require_tools awk sed grep sort wc cut

APP="$SHELL_DIR/features/apps/mpdPlayer"
QMLDIR="$APP/qmldir"
APP_HOST="$SHELL_DIR/features/apps/AppHost.qml"
CATALOG="$SHELL_DIR/common/text/IpcCatalog.js"
DESKTOP="$VIBRANIUM_DIR/applications/mpd-player.desktop"
NATIVE="$VIBRANIUM_DIR/native/apps/mpd-player"
MAKEFILE="$NATIVE/Makefile"

t_section "the module and its public types"
t_file "the mpdPlayer qmldir exists" "$QMLDIR"
t_contains "it declares the mpdPlayer module" "module qs.features.apps.mpdPlayer" "$(<"$QMLDIR")"

DECLARED="$(awk '$1 == "singleton" { print $2 } $1 != "singleton" && NF && $1 != "module" { print $1 }' "$QMLDIR" | LC_ALL=C sort | paste -sd' ' -)"
t_eq "the qmldir declares exactly the five public types" \
  "MpdPlayerApp MpdPlayerBackend MpdPlayerController MpdPlayerSettings MpdPlayerWindow" "$DECLARED"
t_eq "every entry is version 1.0" "0" \
  "$(awk '$1 == "singleton" && $3 != "1.0" { n++ } $1 != "singleton" && NF && $1 != "module" && $2 != "1.0" { n++ } END { print n + 0 }' "$QMLDIR")"

for file in MpdPlayerApp MpdPlayerBackend MpdPlayerController MpdPlayerSettings MpdPlayerWindow; do
  t_file "$file.qml exists" "$APP/$file.qml"
done
t_eq "MpdPlayerApp is the one singleton" "singleton MpdPlayerApp 1.0 MpdPlayerApp.qml" \
  "$(grep -E '^singleton ' "$QMLDIR")"
t_eq "the window is a QtObject holder, not a second Window root" "QtObject {" \
  "$(grep -m1 '^[A-Z]' "$APP/MpdPlayerWindow.qml" | sed 's/ *$//')"
t_contains "the window exposes the real Window through a property" "property Window window:" \
  "$(<"$APP/MpdPlayerWindow.qml")"

t_section "the AppHost and catalog registration"
t_contains "the host imports the module" "import qs.features.apps.mpdPlayer" "$(<"$APP_HOST")"
t_contains "the facade materializes lazily" '"mpdPlayer"' "$(<"$APP_HOST")"
t_contains "the facade-ready touch is named" "MpdPlayerApp.facadeReady" "$(<"$APP_HOST")"
t_contains "the app row names the player" 'id: "mpdPlayer"' "$(<"$APP_HOST")"
t_contains "status has a dispatch closure" '"app.call.mpdPlayer.status"' "$(<"$APP_HOST")"
t_contains "the catalog lists the app id" '"mpdPlayer"' "$(<"$CATALOG")"
t_contains "the catalog documents status" '"app.call.mpdPlayer.status"' "$(<"$CATALOG")"

t_section "the desktop entry opens the player"
t_file "the desktop entry exists" "$DESKTOP"
t_contains "it launches through the app host" "Exec=vb-shell app open mpdPlayer" "$(<"$DESKTOP")"
t_contains "it needs mpd" "TryExec=mpd" "$(<"$DESKTOP")"

t_section "the native component declaration"
t_file "the component Makefile exists" "$MAKEFILE"
t_contains "the component id is apps/mpd-player" "COMPONENT_ID := apps/mpd-player" "$(<"$MAKEFILE")"
t_contains "the executable is vb-mpd-player" "COMPONENT_EXECUTABLES := vb-mpd-player" "$(<"$MAKEFILE")"
t_contains "the shared IPC archive is linked" "lib/ipc/build.mk" "$(<"$MAKEFILE")"
t_contains "the shared MediaInfo archive is linked" "lib/mediainfo/build.mk" "$(<"$MAKEFILE")"
t_contains "the component probe is on" "COMPONENT_PROBE := 1" "$(<"$MAKEFILE")"
t_contains "the unit test target exists" "test: \$(TEST_BIN)" "$(<"$MAKEFILE")"
t_file "the unit test source exists" "$NATIVE/tests/unit_main.cpp"
t_file "the component architecture doc exists" "$NATIVE/ARCHITECTURE.md"

t_section "the backend spawns nothing"
t_eq "no QProcess, system() or popen in the native sources" "0" \
  "$(grep -rEc 'QProcess|std::system\(|[^_]system\(|popen\(|execl|posix_spawn' "$NATIVE/src" | awk -F: '{ s += $2 } END { print s + 0 }')"
t_contains "the transport is the shared JSON channel" "#include <vb/ipc/jsonchannel.h>" \
  "$(<"$NATIVE/src/main.cpp")"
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
t_contains "the backend client is a NativeBackend" "NativeBackend {" \
  "$(<"$APP/MpdPlayerBackend.qml")"
t_contains "settings persist through ShellState" "ShellState.section(\"mpdPlayer\")" \
  "$(<"$APP/MpdPlayerController.qml")"
t_contains "lyrics render through the shared kit LyricsPanel" "LyricsPanel {" \
  "$(<"$APP/MpdPlayerWindow.qml")"
t_contains "the kit lyrics panel hosts the shared LyricsPane" "LyricsPane {" \
  "$(<"$SHELL_DIR/common/music/LyricsPanel.qml")"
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
  "$(grep -c 'showFocusRing: false' "$SHELL_DIR/common/music/PlaybackBar.qml")"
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
  "externalLyrics: true" "$(<"$SHELL_DIR/common/music/LyricsPanel.qml")"
t_contains "MPD lyrics view embeds the shared panel" \
  "embedded: true" "$(<"$APP/MpdPlayerWindow.qml")"
t_contains "shared pane supports external acquisition mode" \
  "property bool externalLyrics: false" "$(<"$SHELL_DIR/common/LyricsPane.qml")"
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
