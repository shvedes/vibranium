#!/bin/bash
# Offscreen behavioral probe for the extracted DocumentViewer window chrome
# and shortcut layers. Stages the app QML module with the pinned
# Vibranium.Common and minimal Vibranium.Host stubs, compiles the small Qt QML
# harness and instantiates the real DocumentViewerWindow holder with a fake
# engine context bridge. Reads product QML only through QQmlEngine.
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../../.. && pwd)"
  export VB_REPO_ROOT
fi
# shellcheck source=tests/shell/lib/lib.sh
source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
# shellcheck source=tests/shell/lib/harness.sh
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"
t_init "document-viewer-window"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/dv-window-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

STAGE="$WORK/stage"
mkdir -p "$STAGE/Vibranium/Host"
cp -a "$VB_REPO_ROOT/src/apps/document-viewer/qml/DocumentViewer" "$STAGE/DocumentViewer"
cp -a "$VB_REPO_ROOT/src/ui-kit/Vibranium/Common" "$STAGE/Vibranium/Common"

cat > "$STAGE/Vibranium/Host/qmldir" <<'EOF'
module Vibranium.Host
singleton VbPaths 1.0 VbPaths.qml
singleton VbHost 1.0 VbHost.qml
VbFileView 1.0 VbFileView.qml
VbChooser 1.0 VbChooser.qml
EOF
cat > "$STAGE/Vibranium/Host/VbChooser.qml" <<'EOF'
import QtQml
QtObject {
  property var parentWindow: null
  signal finished(int requestId, var result)
  function open(options) {}
}
EOF
cat > "$STAGE/Vibranium/Host/VbPaths.qml" <<'EOF'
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
EOF
cat > "$STAGE/Vibranium/Host/VbHost.qml" <<'EOF'
pragma Singleton
import QtQml
QtObject {
  readonly property var screens: []
  readonly property string fontFamily: "Sans"
  function env(name) { return "" }
}
EOF
cat > "$STAGE/Vibranium/Host/VbFileView.qml" <<'EOF'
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
  function setText(value) {}
  function write(value) {}
}
EOF

CXX="${CXX:-clang++}"
if ! command -v "$CXX" >/dev/null 2>&1; then
  CXX=g++
fi
if ! "$CXX" -std=c++17 -fPIC \
  $(pkg-config --cflags Qt6Core Qt6Gui Qt6Qml Qt6Quick) \
  -o "$WORK/qmlprobe" "$_HERE/document-viewer-qmlprobe.cpp" \
  $(pkg-config --libs Qt6Core Qt6Gui Qt6Qml Qt6Quick); then
  t_no "qmlprobe build" "failed to compile the offscreen QML harness"
  t_summary
fi

OUT="$("$WORK/qmlprobe" "$STAGE" "$_HERE/document-viewer-window-probe.qml" vbDocumentViewer 2>"$WORK/probe.err")" || true
if [[ "$OUT" == "OK" ]]; then
  t_ok "window chrome, shortcuts and focus routing"
else
  t_no "window chrome, shortcuts and focus routing" "$OUT $(tail -n 12 "$WORK/probe.err")"
fi
t_summary
