#!/bin/bash
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../../.. && pwd)"
  export VB_REPO_ROOT
fi
# Suite: text-editor-native - the Text Editor's C++ document service.
#
# The backend comes from the declared `text-editor` artifact (the same
# prepared build the QML suite and the unit binary consume; under the
# runner this suite never compiles anything itself, and a preparation
# failure BLOCKs it before it starts). Clean compilation of the
# component is verified by the clean-build profile (see
# ARCHITECTURE.md: --profile clean-build --cache-mode cold), which
# forces artifact preparation to build from source.
# The prepared binary is driven over stdin/stdout, so this suite
# exercises the real protocol: chunked seeding, UTF-16 splices, word
# and byte counts, change runs, search, the durable undo journal and
# the shutdown handshake. The static half pins the wiring the runtime
# cannot: the component contract, the QML client, and the absence of
# the Node subprocesses the service replaced.

source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"
source "$VB_REPO_ROOT/tests/shell/lib/nativebuild.sh"

t_init "text-editor-native" "Text Editor document service: prepared artifact, protocol and client wiring"

require_tools python3 grep find readelf

EDITOR="$VIBRANIUM_DIR/src/apps/text-editor/qml/TextEditor"
BACKEND_QML="$EDITOR/TextEditorBackend.qml"
WINDOW="$EDITOR/TextEditorWindow.qml"
APP="$EDITOR/TextEditorController.qml"
NATIVE="$VIBRANIUM_DIR/src/apps/text-editor"
FIXTURE="$TESTS_SHELL_DIR/fixtures/static/fixtures/text-editor-native.py"

TMP="$(mktemp -d)"
trap_add 'rm -rf "$TMP"'
t_section "the component contract"
t_file "the component CMake project exists" "$NATIVE/CMakeLists.txt"
t_contains "CMake registers the QML module" "qt_add_qml_module(vb-app-text-editor" "$(<"$NATIVE/CMakeLists.txt")"
t_contains "CMake identifies the module URI" "URI TextEditor" "$(<"$NATIVE/CMakeLists.txt")"
t_contains "the typed bridge is a registered QML singleton" "QML_NAMED_ELEMENT(TextEditorNativeBackend)" "$(<"$NATIVE/app/texteditorbackendbridge.h")"
t_contains "the bridge registers a QML singleton factory" "QML_SINGLETON" "$(<"$NATIVE/app/texteditorbackendbridge.h")"
t_file "the legacy Makefile is still retained until proof" "$NATIVE/Makefile"
t_file "the test backend harness source exists" "$NATIVE/tests/backend_harness.cpp"
t_file "the shipped app entry exists" "$NATIVE/app/main.cpp"
t_file_not_contains "the GUI entry resolves no backend executable" "resolveBackendPath" "$NATIVE/app/main.cpp"
t_file_not_contains "the GUI entry has no backend dispatch" "vbBackendMain" "$NATIVE/app/main.cpp"
t_contains "it declares the text editor component" "COMPONENT_ID := apps/text-editor" "$(<"$NATIVE/Makefile")"
t_contains "it builds the single-binary app" "COMPONENT_EXECUTABLES := vb-app-text-editor" "$(<"$NATIVE/Makefile")"
t_contains "the component speaks protocol 2" "COMPONENT_PROTOCOL := 2" "$(<"$NATIVE/Makefile")"
t_contains "the probe validates a ready handshake" "COMPONENT_PROBE := 1" "$(<"$NATIVE/Makefile")"
t_eq "the package dependencies are the Qt set the app links" "PKG_DEPS := Qt6Core Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Network Qt6Concurrent" \
  "$(grep -E '^PKG_DEPS :=' "$NATIVE/Makefile")"
t_eq "there are no optional system packages" "PKG_DEPS_OPTIONAL :=" \
  "$(grep -E '^PKG_DEPS_OPTIONAL :=' "$NATIVE/Makefile")"
t_contains "the IPC archive is linked statically" "VB_NATIVE_IPC_LIBRARY" "$(<"$NATIVE/Makefile")"
t_not_contains "no private shared library is produced" "libvb-text-editor.so" "$(<"$NATIVE/Makefile")"

t_section "the prepared service artifact"
# Under the runner the artifact plan owns compilation (fail-closed:
# VB_TEST_ARTIFACT_TEXT_EDITOR is set only for the declared artifact).
# Standalone, native_build prepares/copies through the same artifact
# manager - still no suite-local compilation.
if [[ -n ${VB_TEST_RUN_ID:-} ]]; then
  BUILD_ROOT="${VB_TEST_ARTIFACT_TEXT_EDITOR:-}"
  if [[ -z $BUILD_ROOT || ! -d $BUILD_ROOT/bin ]]; then
    t_block "vb-app-text-editor: declared text-editor artifact unset under runner"
  fi
  t_ok "the service artifact is prepared" "$BUILD_ROOT"
  t_eq "the artifact env resolves to the prepared executable" \
    "$BUILD_ROOT/bin/vb-app-text-editor" "${VIBRANIUM_TEXT_EDITOR_BACKEND:-}"
else
  if native_build "$NATIVE" "$TMP/build" >"$TMP/build.log" 2>&1; then
    BUILD_ROOT="$TMP/build"
    t_ok "the service artifact is prepared" "native_build into $TMP/build"
  else
    t_no "the service artifact is prepared" "$(cat "$TMP/build.log")"
    t_summary
    exit 1
  fi
fi
BIN="$BUILD_ROOT/bin/vb-app-text-editor"
t_file "the executable is produced" "$BIN"
t_eq "the build produces the single app binary"   "$BUILD_ROOT/bin/vb-app-text-editor" "$(find "$BUILD_ROOT/bin" -type f | LC_ALL=C sort)"
t_contains "the CMake target links the IPC archive" "add_library(vb-ipc STATIC" "$(<"$NATIVE/CMakeLists.txt")"
t_empty "the component installs no library payload" "$(find "$BUILD_ROOT/lib" -type f 2>/dev/null)"
if readelf -d "$BIN" | grep -Eq 'NEEDED.*libQt6Core'; then
  t_ok "the service links Qt6Core dynamically" "$(readelf -d "$BIN" | grep NEEDED | paste -sd' ' -)"
else
  t_no "the service links Qt6Core dynamically" "$(readelf -d "$BIN")"
fi
t_contains "the harness ready event identifies the protocol" 'QStringLiteral("protocol"), 2' "$(<"$NATIVE/tests/backend_harness.cpp")"

t_section "the document protocol"
HARNESS_BIN="${VB_TEXT_EDITOR_HARNESS_BIN:-$BUILD_ROOT/tests/te-backend-harness}"
if [[ ! -x "$HARNESS_BIN" ]]; then
  make -s -C "$NATIVE" BUILD_DIR="$BUILD_ROOT" backend-harness >"$TMP/harness.log" 2>&1 || true
fi
t_file "the test backend harness is produced" "$HARNESS_BIN"
if timeout 60s python3 "$FIXTURE" "$HARNESS_BIN" >"$TMP/protocol.log" 2>&1; then
  t_ok "seeding, splices, stats, diff, search, saves, history and shutdown" "protocol fixture passed"
else
  t_no "seeding, splices, stats, diff, search, saves, history and shutdown" "$(tail -30 "$TMP/protocol.log")"
fi
if timeout 60s "$HARNESS_BIN" --document-parity >"$TMP/parity.log" 2>&1; then
  t_ok "the typed document path matches the JSON boundary" "$(cat "$TMP/parity.log")"
else
  t_no "the typed document path matches the JSON boundary" "$(tail -30 "$TMP/parity.log")"
fi

t_section "the document model stays bounded"
DOC="$NATIVE/src/document.cpp"
DIFF="$NATIVE/src/linediff.cpp"
FILEIO="$NATIVE/src/fileio.cpp"
SERVICE="$NATIVE/src/service.cpp"
t_contains "line lookup uses Fenwick prefix sums" "fenwickPrefix" "$(<"$DOC")"
t_contains "blocks carry a newline index" "buildNewlineIndex" "$(<"$DOC")"
t_contains "words use the editor's whitespace set" "bool isSpace(ushort code)" "$(<"$DOC")"
t_contains "bytes count a surrogate pair as four" "bytes += 4" "$(<"$DOC")"
t_contains "the diff trims the common head and tail" "tail < beforeLines - head" "$(<"$DIFF")"
t_contains "the diff caps its alignment work" "constexpr int MiddleLimit = 1200" "$(<"$DIFF")"
t_contains "the diff caps the edit distance" "constexpr int EditLimit = 300" "$(<"$DIFF")"
t_contains "the service rejects request lines over the channel limit" "BlobLimit" "$(<"$SERVICE")"
t_contains "the history write is atomic" "::rename(name.constData()" "$(<"$SERVICE")"
t_contains "the history temp file is private from creation" "mkstemp" "$(<"$SERVICE")"
t_contains "the history payload is capped" "history::DiskLimit" "$(<"$SERVICE")"
t_contains "file writes use one bounded worker" "setMaxThreadCount(1)" "$(<"$SERVICE")"
t_contains "saves replace the target atomically" "QSaveFile" "$(<"$FILEIO")"
t_contains "deferred writes answer on the event thread" "Qt::QueuedConnection" "$(<"$SERVICE")"
t_contains "EOF waits for an in-flight write" "requestEof" "$(<"$SERVICE")"
t_contains "the save command is routed" 'QLatin1String("save")' "$(<"$NATIVE/src/backendtypes.cpp")"
t_contains "the service dispatches the save command" 'DocumentCommand::Save' "$(<"$SERVICE")"
t_not_contains "the document map has no per-request thread" "QThread::create" "$(<"$SERVICE")"

t_section "the updater can ask about unsaved work"
t_file_not_contains "the running app hosts no control socket" "ControlServer" "$NATIVE/app/texteditorbackendbridge.cpp"
t_file_not_contains "the shipped app starts no backend worker mode" "--control" "$NATIVE/app/main.cpp"
t_file_not_contains "the app has no CLI ping mode" "--ping" "$NATIVE/app/main.cpp"
t_file_not_contains "the Makefile lists no control service" "controlservice" "$NATIVE/Makefile"
t_contains "the bridge reports service busy detail" "busyDetail()" "$(<"$NATIVE/app/texteditorbackendbridge.cpp")"
t_contains "the status provider merges service busy" "backend->busyDetail()" "$(<"$NATIVE/app/main.cpp")"
t_contains "unsaved state is derived from document state" "bool Service::busy()" "$(<"$SERVICE")"
t_not_contains "the window no longer reports unsaved state" "setUnsaved" "$(<"$WINDOW")"
t_contains "the updater asks the editor before touching the runtime" \
  "vb::text_editor_busy" "$(<"$VIBRANIUM_DIR/src/commands/vb-update")"
t_contains "the updater asks again before reloading" \
  "The update is installed, but the Text Editor is busy" "$(<"$VIBRANIUM_DIR/src/commands/vb-update")"
t_contains "the shared helper exposes the editor check" \
  "vb::text_editor_busy" "$(<"$VIBRANIUM_DIR/src/commands/vb-lib-core")"
t_contains "the shared helper queries AppControl1 Status" \
  "org.vibranium.AppControl1 Status" "$(<"$VIBRANIUM_DIR/src/commands/vb-lib-core")"

t_section "the QML client owns the lifecycle"
t_file "the client is a module type" "$BACKEND_QML"
t_contains "it is a singleton" "pragma Singleton" "$(<"$BACKEND_QML")"
t_contains "it uses the registered typed singleton" "TextEditorNativeBackend" "$(<"$BACKEND_QML")"
t_contains "it talks to the typed bridge singleton" "TextEditorNativeBackend" "$(<"$BACKEND_QML")"
t_not_contains "the backend is not a context property" "vbTextEditorBackend" "$(<"$NATIVE/app/main.cpp")"
t_not_contains "the QML facade no longer sends string commands" "function request(command, args" "$(<"$BACKEND_QML")"
t_not_contains "the QML facade no longer calls a string request" 'request("' "$(<"$BACKEND_QML")"
t_not_contains "it extends no process transport" "NativeBackend {" "$(<"$BACKEND_QML")"
t_not_contains "it never spawns a backend process" "VbProcess" "$(<"$BACKEND_QML")"
t_not_contains "it resolves no backend executable" "VIBRANIUM_TEXT_EDITOR_BACKEND" "$(<"$BACKEND_QML")"
t_not_contains "it starts no backend command" "backendPath" "$(<"$BACKEND_QML")"
t_contains "it requires protocol 2" "requiredProtocol: 2" "$(<"$BACKEND_QML")"
t_not_contains "it opens no control socket command" "--control" "$(<"$BACKEND_QML")"
t_contains "the bridge runs the service on a worker thread" "moveToThread" "$(<"$NATIVE/app/texteditorbackendbridge.cpp")"
t_not_contains "unsaved state is not pushed by the window" "setUnsaved" "$(<"$BACKEND_QML")"
t_contains "seeding is chunked" "readonly property int chunkChars" "$(<"$BACKEND_QML")"
t_contains "chunks never split a surrogate pair" "0xDC00 && low <= 0xDFFF" "$(<"$BACKEND_QML")"
t_contains "the load carries the saved snapshot" "function loadDoc(docId, text, saved, path, onOk, onFail)" "$(<"$BACKEND_QML")"
t_contains "edits are revision-checked splices" 'root._backendBridge.editDoc(' "$(<"$BACKEND_QML")"
t_contains "analysis is a request" 'root._backendBridge.analyse(' "$(<"$BACKEND_QML")"
t_contains "search is a request" 'root._backendBridge.findAll(' "$(<"$BACKEND_QML")"
t_contains "the journal flush rides the service" 'root._backendBridge.flushHistory(' "$(<"$BACKEND_QML")"
t_contains "saves ride the service" 'root._backendBridge.saveDoc(' "$(<"$BACKEND_QML")"
t_contains "a pending save keeps the service alive" "TextEditorBackend.savePending" "$(<"$APP")"
t_contains "the controller starts the service with the window" "TextEditorBackend.startSession()" "$(<"$APP")"
t_contains "the controller ends the service after the window unloads" "TextEditorBackend.endSession()" "$(<"$APP")"
t_not_contains "the facade no longer queues journal text" "queueHistory" "$(<"$APP")"
t_not_contains "unloading publishes no unsaved flag" "publishUnsaved" "$(<"$APP")"
t_not_contains "the facade spawns no Node history writer" "TextEditorWriteHistory.mjs" "$(<"$APP")"
t_not_contains "the window derives no unsaved answer" "_anyUnsaved" "$(<"$WINDOW")"
t_contains "the window analyses through the service" "TextEditorBackend.analyse(" "$(<"$WINDOW")"
t_contains "the window keeps the document current through the pipeline" "_enqueueMutation" "$(<"$WINDOW")"
t_contains "a restarted backend reseeds every tab" "generation++" "$(<"$EDITOR/TextEditorPipeline.qml")"
t_contains "large search reads the cache" "function _largeMatch(" "$(<"$WINDOW")"
t_not_contains "the window keeps no Node analysis process" "TextEditorAnalysis.mjs" "$(<"$WINDOW")"
t_eq "the window spawns no process for the document" "0" \
  "$(grep -c 'analysisProcess\|historyWriter' "$WINDOW")"

t_summary
