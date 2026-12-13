#!/bin/bash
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

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/nativebuild.sh"

t_init "text-editor-native" "Text Editor document service: prepared artifact, protocol and client wiring"

require_tools python3 grep find readelf

EDITOR="$SHELL_DIR/features/apps/textEditor"
BACKEND_QML="$EDITOR/TextEditorBackend.qml"
WINDOW="$EDITOR/TextEditorWindow.qml"
APP="$EDITOR/TextEditorApp.qml"
NATIVE="$VIBRANIUM_DIR/native/apps/text-editor"
FIXTURE="$TESTS_SHELL_DIR/suites/static/fixtures/text-editor-native.py"

TMP="$(mktemp -d)"
trap_add 'rm -rf "$TMP"'
t_section "the component contract"
t_file "the component Makefile exists" "$NATIVE/Makefile"
t_file "the service has a main" "$NATIVE/src/main.cpp"
t_contains "it declares the text editor component" "COMPONENT_ID := apps/text-editor" "$(<"$NATIVE/Makefile")"
t_contains "it builds one executable" "COMPONENT_EXECUTABLES := vb-text-editor" "$(<"$NATIVE/Makefile")"
t_contains "the component speaks protocol 2" "COMPONENT_PROTOCOL := 2" "$(<"$NATIVE/Makefile")"
t_contains "the probe validates a ready handshake" "COMPONENT_PROBE := 1" "$(<"$NATIVE/Makefile")"
t_eq "Qt6Core is the only package dependency" "PKG_DEPS := Qt6Core" \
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
    t_block "vb-text-editor: declared text-editor artifact unset under runner"
  fi
  t_ok "the service artifact is prepared" "$BUILD_ROOT"
  t_eq "the artifact env resolves to the prepared executable" \
    "$BUILD_ROOT/bin/vb-text-editor" "${VIBRANIUM_TEXT_EDITOR_BACKEND:-}"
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
BIN="$BUILD_ROOT/bin/vb-text-editor"
t_file "the executable is produced" "$BIN"
t_eq "the build produces one executable" "$BIN" "$(find "$BUILD_ROOT/bin" -type f)"
t_file "the IPC static archive is produced" "$BUILD_ROOT/obj/libvb-native-ipc.a"
t_empty "the component installs no library payload" "$(find "$BUILD_ROOT/lib" -type f 2>/dev/null)"
if readelf -d "$BIN" | grep -Eq 'NEEDED.*libQt6Core'; then
  t_ok "the service links Qt6Core dynamically" "$(readelf -d "$BIN" | grep NEEDED | paste -sd' ' -)"
else
  t_no "the service links Qt6Core dynamically" "$(readelf -d "$BIN")"
fi
t_contains "the ready event identifies the protocol" 'QStringLiteral("protocol"), 2' "$(<"$NATIVE/src/main.cpp")"
if "$BIN" --ping | grep -qx idle; then
  t_ok "--ping reports an idle service" "idle"
else
  t_no "--ping reports an idle service" "$("$BIN" --ping)"
fi

t_section "the document protocol"
if timeout 60s python3 "$FIXTURE" "$BIN" >"$TMP/protocol.log" 2>&1; then
  t_ok "seeding, splices, stats, diff, search, saves, history and shutdown" "protocol fixture passed"
else
  t_no "seeding, splices, stats, diff, search, saves, history and shutdown" "$(tail -30 "$TMP/protocol.log")"
fi

t_section "the document model stays bounded"
DOC="$NATIVE/src/document.cpp"
DIFF="$NATIVE/src/linediff.cpp"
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
t_contains "saves replace the target atomically" "QSaveFile" "$(<"$SERVICE")"
t_contains "deferred writes answer on the event thread" "Qt::QueuedConnection" "$(<"$SERVICE")"
t_contains "EOF waits for an in-flight write" "requestEof" "$(<"$SERVICE")"
t_contains "the save command is routed" 'QLatin1String("save")' "$(<"$SERVICE")"
t_not_contains "the document map has no per-request thread" "QThread::create" "$(<"$SERVICE")"

t_section "the updater can ask about unsaved work"
t_contains "the service listens on a control socket" '"--control"' "$(<"$NATIVE/src/main.cpp")"
t_contains "the control socket is the editor's own" "text-editor.sock" "$(<"$NATIVE/src/controlservice.cpp")"
t_contains "unsaved state is derived from document state" "bool Service::busy()" "$(<"$SERVICE")"
t_not_contains "the window no longer reports unsaved state" "setUnsaved" "$(<"$WINDOW")"
t_contains "the updater asks the editor before touching the runtime" \
  "vb::text_editor_busy" "$(<"$VIBRANIUM_DIR/bin/vb-update")"
t_contains "the updater asks again before reloading" \
  "The update is installed, but the Text Editor is busy" "$(<"$VIBRANIUM_DIR/bin/vb-update")"
t_contains "the shared helper exposes the editor check" \
  "vb::text_editor_busy" "$(<"$VIBRANIUM_DIR/bin/vb-lib-core")"

t_section "the QML client owns the lifecycle"
t_file "the client is a module type" "$BACKEND_QML"
t_contains "it is a singleton" "pragma Singleton" "$(<"$BACKEND_QML")"
t_contains "it extends the shared native transport" "NativeBackend {" "$(<"$BACKEND_QML")"
t_contains "it resolves the checkout override" "VIBRANIUM_TEXT_EDITOR_BACKEND" "$(<"$BACKEND_QML")"
t_contains "it uses the installed native root" "VIBRANIUM_NATIVE_ROOT" "$(<"$BACKEND_QML")"
t_contains "it runs the text editor executable" "/current/bin/vb-text-editor" "$(<"$BACKEND_QML")"
t_contains "it requires protocol 2" "requiredProtocol: 2" "$(<"$BACKEND_QML")"
t_contains "it opens the control socket" 'root.backendPath, "--control"' "$(<"$BACKEND_QML")"
t_not_contains "unsaved state is not pushed by the window" "setUnsaved" "$(<"$BACKEND_QML")"
t_contains "seeding is chunked" "readonly property int chunkChars" "$(<"$BACKEND_QML")"
t_contains "chunks never split a surrogate pair" "0xDC00 && low <= 0xDFFF" "$(<"$BACKEND_QML")"
t_contains "the load carries the saved snapshot" "function loadDoc(docId, text, saved, path, onOk, onFail)" "$(<"$BACKEND_QML")"
t_contains "edits are revision-checked splices" 'root.request("edit"' "$(<"$BACKEND_QML")"
t_contains "analysis is a request" 'root.request("analyse"' "$(<"$BACKEND_QML")"
t_contains "search is a request" 'root.request("findAll"' "$(<"$BACKEND_QML")"
t_contains "the journal flush rides the service" 'root.request("flushHistory"' "$(<"$BACKEND_QML")"
t_contains "saves ride the service" 'root.request("save"' "$(<"$BACKEND_QML")"
t_contains "a pending save keeps the service alive" "TextEditorBackend.savePending" "$(<"$APP")"
t_contains "the facade starts the service with the window" "TextEditorBackend.startSession()" "$(<"$APP")"
t_contains "the facade ends the service after the window unloads" "TextEditorBackend.endSession()" "$(<"$APP")"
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
