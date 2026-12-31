#!/bin/bash
# Offscreen behavioral probe for the FileManagerPromptCard focus contract:
# the window opens a create prompt through the real card, and the card's
# focusField/selectName/selectAll/focusCard helpers must reach the shared
# input field. Reads product QML through QQmlEngine, not source assertions.
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../../.. && pwd)"
  export VB_REPO_ROOT
fi
source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"
t_init "file-manager-prompt" "prompt card focus and name selection wiring"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/fm-prompt-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

STAGE="$WORK/stage"
mkdir -p "$STAGE/Vibranium/Host"
cp -a "$VB_REPO_ROOT/src/ui-kit/Vibranium/Common" "$STAGE/Vibranium/Common"
cp "$VB_REPO_ROOT/src/apps/file-manager/qml/FileManager/FileManagerPromptCard.qml" "$STAGE/PromptCard.qml"
cp "$_HERE/file-manager-prompt-probe.qml" "$STAGE/probe.qml"

cat > "$STAGE/Vibranium/Host/qmldir" <<'QMLDIR'
module Vibranium.Host
singleton VbPaths 1.0 VbPaths.qml
singleton VbHost 1.0 VbHost.qml
VbFileView 1.0 VbFileView.qml
QMLDIR
cat > "$STAGE/Vibranium/Host/VbPaths.qml" <<'QML'
pragma Singleton
import QtQml
QtObject {
  readonly property string home: "/tmp"
  readonly property string configHome: "/tmp"
  readonly property string cacheHome: "/tmp"
  readonly property string vibraniumState: "/tmp"
  readonly property string vibraniumRuntime: "/tmp"
  function asset(name) { return "" }
}
QML
cat > "$STAGE/Vibranium/Host/VbHost.qml" <<'QML'
pragma Singleton
import QtQml
QtObject {
  readonly property var screens: []
  readonly property string fontFamily: "Sans"
  function env(name) { return "" }
}
QML
cat > "$STAGE/Vibranium/Host/VbFileView.qml" <<'QML'
import QtQml
QtObject {
  property string path: ""
  property bool watchChanges: false
  property bool printErrors: false
  property bool atomicWrites: true
  signal fileChanged()
  signal loaded()
  signal loadFailed(string error)
  function reload() { loaded() }
  function text() { return "{}" }
  function write(value) {}
}
QML

CXX="${CXX:-clang++}"
if ! command -v "$CXX" >/dev/null 2>&1; then CXX=g++; fi
if ! "$CXX" -std=c++17 -fPIC \
  $(pkg-config --cflags Qt6Core Qt6Gui Qt6Qml Qt6Quick) \
  -o "$WORK/qmlprobe" "$_HERE/file-manager-qmlprobe.cpp" \
  $(pkg-config --libs Qt6Core Qt6Gui Qt6Qml Qt6Quick); then
  t_no "qmlprobe build" "failed to compile the offscreen QML harness"
  t_summary
fi

OUT="$("$WORK/qmlprobe" "$STAGE" "$STAGE/probe.qml" 2>"$WORK/probe.err")" || true
if [[ "$OUT" == "OK" ]]; then
  t_ok "a create prompt focuses its field and selects the suggested name"
else
  t_no "a create prompt focuses its field and selects the suggested name" \
    "$OUT $(tail -n 5 "$WORK/probe.err")"
fi
t_summary
