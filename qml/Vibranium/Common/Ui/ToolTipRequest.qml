import QtQuick
import Vibranium.Common.Ui 1.0

// A declarative tooltip request for a surface-backed host. The host owns the
// window (a bar's hints cannot live inside the bar's own strip), the placement
// and the fade; this object holds the bindings a per-module tooltip window
// would hold and pushes a snapshot to the host on every relevant change, so
// dependency tracking stays in bindings and the host only arbitrates.
//
// `window` is the surface the anchor lives in. The host reads its screen and
// content item; a request with a null anchor or window is never elected.
//
// `lines` is the icon-led row list the shared ToolTip renders: one
// { icon, text } object per row, with the optional fields documented on
// common/ui/ToolTip.qml.
//
// The request retires itself on destruction, so a dying module or delegate
// never leaves a stale bubble behind.
QtObject {
  id: root

  property var host: null
  property Item anchor: null
  property var window: null
  property bool active: false
  // The shared ToolTip suppression contract, carried in the snapshot: while
  // set, the host's bubble cancels any pending reveal and hides a shown one,
  // without retiring the request. Clearing it re-arms the host's delay.
  property bool suppressed: false
  property string text: ""
  property var lines: []
  property bool markup: false
  property int maxWidth: 260
  // The host this request was last served on. Not the same as `host`: a bar
  // reload can swap the host while a request is still active, and the old
  // surface must retire its snapshot or it would keep serving a request that
  // now belongs elsewhere.
  property var _lastHost: null

  function _retireFrom(host) {
    if (!host) return
    try {
      if (typeof host._retire === "function") host._retire(root)
    } catch (e) {}
  }

  function _push() {
    const host = root.host
    if (!host || typeof host._serve !== "function") return
    if (root._lastHost !== null && root._lastHost !== host)
      root._retireFrom(root._lastHost)
    root._lastHost = host
    try {
      host._serve(root, {
        anchor: root.anchor,
        window: root.window,
        suppressed: root.suppressed,
        text: root.text,
        lines: root.lines,
        markup: root.markup,
        maxWidth: root.maxWidth
      })
    } catch (e) {}
  }
  function _drop() {
    const host = root._lastHost !== null ? root._lastHost : root.host
    root._lastHost = null
    root._retireFrom(host)
  }

  onActiveChanged: root.active ? root._push() : root._drop()
  onSuppressedChanged: if (root.active) root._push()
  onTextChanged: if (root.active) root._push()
  onLinesChanged: if (root.active) root._push()
  onMarkupChanged: if (root.active) root._push()
  onMaxWidthChanged: if (root.active) root._push()
  onAnchorChanged: if (root.active) root._push()
  onWindowChanged: if (root.active) root._push()
  onHostChanged: {
    if (!root.active) return
    if (root.host === null) root._drop()
    else root._push()
  }
  Component.onDestruction: root._drop()
}
