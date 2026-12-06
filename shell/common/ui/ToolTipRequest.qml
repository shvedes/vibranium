import QtQuick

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
  property string text: ""
  property var lines: []
  property bool markup: false
  property int maxWidth: 260

  function _push() {
    if (!root.host || typeof root.host._serve !== "function") return
    root.host._serve(root, {
      anchor: root.anchor,
      window: root.window,
      text: root.text,
      lines: root.lines,
      markup: root.markup,
      maxWidth: root.maxWidth
    })
  }
  function _drop() {
    if (!root.host || typeof root.host._retire !== "function") return
    root.host._retire(root)
  }

  onActiveChanged: root.active ? root._push() : root._drop()
  onTextChanged: if (root.active) root._push()
  onLinesChanged: if (root.active) root._push()
  onMarkupChanged: if (root.active) root._push()
  onMaxWidthChanged: if (root.active) root._push()
  onAnchorChanged: if (root.active) root._push()
  onWindowChanged: if (root.active) root._push()
  onHostChanged: if (root.active) root._push()
  Component.onDestruction: root._drop()
}
