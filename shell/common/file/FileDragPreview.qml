pragma Singleton
pragma ComponentBehavior: Bound

import QtQml
import Quickshell
import qs.common

// Cross-window state for the external drag preview. The native drag
// itself carries the data (text/uri-list through Qt's Wayland drag);
// this singleton carries only the card that follows the pointer once
// the gesture leaves the originating window, where no in-window item
// can paint. One drag at a time exists, so the token is simply the
// originating window's key: only that owner may move or end the card,
// and a stale owner can never clear a newer drag's preview.
Singleton {
  id: root

  property bool active: false
  property string token: ""
  property string name: ""
  property string icon: "file"
  property bool isDir: false
  property int count: 0
  // Pointer position in global logical coordinates.
  property real x: 0
  property real y: 0
  // How many drop areas currently contain the drag. While this is
  // non-zero the DropArea publisher owns the position and the cursor
  // poller stays silent, so exactly one writer moves the card at a
  // time (competing publishers teleported it between coordinates).
  property int dropHover: 0

  function dropEnter() {
    root.dropHover += 1
  }

  function dropLeave() {
    root.dropHover = Math.max(0, root.dropHover - 1)
  }

  function begin(owner, dragName, dragIcon, dragIsDir, dragCount, globalX, globalY) {
    root.token = String(owner ?? "")
    root.name = String(dragName ?? "")
    root.icon = String(dragIcon ?? "file")
    root.isDir = dragIsDir === true
    root.count = Math.max(0, Number(dragCount) || 0)
    root.x = Number(globalX) || 0
    root.y = Number(globalY) || 0
    root.active = true
  }

  function move(owner, globalX, globalY) {
    if (!root.active || root.token !== String(owner ?? "")) return
    root.x = Number(globalX) || 0
    root.y = Number(globalY) || 0
  }

  function end(owner) {
    if (root.token !== String(owner ?? "")) return
    root.active = false
    root.token = ""
    root.dropHover = 0
  }
}
