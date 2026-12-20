pragma Singleton
pragma ComponentBehavior: Bound

import QtQml

// Standalone stand-in for the shell's cross-output drag preview
// card. The real host maps one click-through layer surface per
// output (Quickshell PanelWindows), which a plain Qt host cannot
// do; the in-window drag preview inside FileManagerWindow is
// unaffected, and the shared API surface here keeps every call
// site working as a no-op (begin/end/move never activate).
QtObject {
  id: root

  property bool active: false
  property string token: ""
  property string name: ""
  property string icon: "file"
  property bool isDir: false
  property int count: 0
  property real x: 0
  property real y: 0
  property int dropHover: 0

  function begin(owner, dragName, dragIcon, dragIsDir, dragCount, globalX, globalY) {
  }

  function move(owner, globalX, globalY) {
  }

  function end(owner) {
  }
}
