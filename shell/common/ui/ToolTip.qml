pragma ComponentBehavior: Bound

import QtQuick
import qs.common

// A one-line hover hint that fades instead of blinking. The shell had a
// hand-rolled bubble in every surface that needed one, and the ones that got
// the close edge right were the exception: a hint whose `visible` follows the
// request disappears in the same frame the pointer leaves, so there is nothing
// left to animate. This keeps the item mounted until its opacity reaches zero,
// then retires the copied label.
//
// Placement is expressed against the anchored control rather than its own
// parent, so the same type works for a toolbar button (whose bubble is its
// child) and for a dock control inside a clipped scroller (whose bubble has to
// live on a panel-level layer). `host` is the rect the bubble must stay inside
// and the coordinate space the anchor is mapped into.
//
// The bubble takes no pointer input: a hint under the cursor is still a click
// on whatever is beneath it.
Rectangle {
  id: root

  property Item anchorItem: null
  // The control this bubble was last anchored to. Placeholder panels release
  // their anchor with the hover, but the bubble still has a fade to play: a
  // null anchor would snap it to the host's top-left corner for those few
  // frames, which is the flash the snapshot exists to prevent.
  property Item _placedOn: null
  onAnchorItemChanged: {
    if (root.anchorItem !== null) root._placedOn = root.anchorItem
  }
  readonly property Item _placeItem: root.anchorItem !== null
    ? root.anchorItem : root._placedOn
  property string label: ""
  property bool open: false
  // Preferred side. It flips when that side has no room, so a toolbar hint
  // opens below and a status-bar hint above, and neither leaves the window on
  // a narrow screen.
  property bool above: false
  // The clamping rect and coordinate space. Null falls back to the bubble's
  // own parent.
  property Item host: null
  property int maxWidth: 240
  // False pins the bubble's left edge to the control's left edge instead of
  // centring it, which is what a wide control wants.
  property bool centered: true

  readonly property Item bounds: root.host !== null ? root.host : root.parent
  // mapToItem() reads ancestor geometry internally. Read those properties
  // here as dependencies so a scroller, layout, or moving dock repositions
  // the bubble even when the anchor's own coordinates are unchanged.
  function _watchPosition(item, stop) {
    for (let ancestor = item; ancestor !== null && ancestor !== stop;
      ancestor = ancestor.parent) {
      const geometry = ancestor.x + ancestor.y + ancestor.width + ancestor.height
        + ancestor.scale + ancestor.rotation + ancestor.transformOrigin
      if (!Number.isFinite(geometry)) return false
    }
    return true
  }

  function _pointInBounds(item) {
    const bounds = root.bounds
    if (item === null || bounds === null || !root.visible) return Qt.point(0, 0)
    if (!root._watchPosition(item, bounds) || !root._watchPosition(bounds, item))
      return Qt.point(0, 0)
    return item.mapToItem(bounds, 0, 0)
  }

  readonly property point anchorPoint: root._pointInBounds(root._placeItem)
  readonly property point parentPoint: root._pointInBounds(root.parent)
  readonly property int gap: 6
  // Keep the bubble clear of the surface's edge. Two pixels still put a
  // right-aligned hint under the compositor's window border, which reads as a
  // clipped card; a real inset lets the outermost toolbar buttons show a whole
  // bubble.
  readonly property int edge: 10

  // Content outlives the fade-out. The request may clear its label the same
  // tick it closes the bubble; the snapshot is what the eye still reads while
  // the opacity falls.
  property string _label: ""
  onLabelChanged: {
    if (root.open && root.label !== "") root._label = root.label
  }
  onOpenChanged: {
    if (root.open) root._label = root.label
  }

  opacity: root.open && root.label !== "" ? 1 : 0
  visible: opacity > 0
  z: 100
  radius: RoundingPolicy.radius
  color: Ui.tint("background_0", 0.96)
  border.width: 1
  border.color: Ui.tint("foreground_0", 0.26)

  Behavior on opacity {
    enabled: MotionPolicy.enabled
    NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
  }
  onOpacityChanged: {
    if (opacity > 0) return
    root._label = ""
    root._placedOn = null
  }

  readonly property real _availableWidth: root.bounds !== null
    ? Math.max(0, root.bounds.width - 2 * root.edge) : root.maxWidth
  implicitWidth: Math.min(labelText.implicitWidth + 16, root.maxWidth, root._availableWidth)
  implicitHeight: labelText.implicitHeight + 10
  width: implicitWidth
  height: implicitHeight

  readonly property bool placeAbove: root._placeItem === null ? root.above
    : root.above
      ? root.anchorPoint.y - root.height - root.gap >= 0
      : root.bounds !== null
        && root.anchorPoint.y + root._placeItem.height + root.gap + root.height
          > root.bounds.height

  x: {
    if (root._placeItem === null || root.bounds === null) return 0
    const wanted = root.centered
      ? root.anchorPoint.x + Math.round((root._placeItem.width - root.width) / 2)
      : root.anchorPoint.x
    const maxX = Math.max(root.edge,
      root.bounds.width - root.width - root.edge)
    const clamped = Math.max(root.edge, Math.min(wanted, maxX))
    return clamped - root.parentPoint.x
  }
  readonly property real _wantedY: root._placeItem === null ? 0
    : root.placeAbove
      ? root.anchorPoint.y - root.height - root.gap
      : root.anchorPoint.y + root._placeItem.height + root.gap
  y: root._placeItem === null || root.bounds === null ? 0
    : Math.max(root.edge, Math.min(root._wantedY,
      Math.max(root.edge, root.bounds.height - root.height - root.edge)))
      - root.parentPoint.y

  Text {
    id: labelText

    anchors.centerIn: parent
    width: Math.max(0, root.width - 16)
    text: root._label
    color: Ui.solid("foreground_0")
    font.pixelSize: Ui.fontS
    font.family: Ui.fontFamily
    elide: Text.ElideRight
  }
}
