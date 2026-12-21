pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// Shared compact hover overlay reveal for a side panel.
//
// The host anchors this item over the body and gives it the panel's configured
// width, the animated docked layout width and which edge the panel belongs to.
// In compact layout the panel keeps its full width, sits outside the listing,
// and slides in after the pointer dwells on its 24 px edge trigger. The same
// reveal drives the left sidebar and the right preview panel, so their timing,
// hover containment and menu blocking stay identical.
//
// `panelX` is the panel's x position within this host for either edge:
// left panels extend from the left edge and right panels extend from the right.
Item {
  id: root

  // "left" or "right": which window edge owns the trigger and glow.
  property string side: "left"
  // The layout is compact and the panel is requested but cannot dock.
  property bool compact: false
  // The compact transition has settled, so the edge trigger can be armed.
  property bool settled: true
  // The user wants this panel visible (the persisted preference).
  property bool requested: false
  // A modal surface, drag or rename blocks the edge activation.
  property bool inputBlocked: false
  // An open menu blocks activation until the pointer leaves the edge.
  property bool menuOpen: false
  // Owned by the panel's own HoverHandler.
  property bool panelHovered: false
  // The panel's configured width and the width reserved in the layout.
  property real panelWidth: 0
  property real layoutWidth: 0
  // Stable names for the hover trigger and its activation glow.
  property string triggerObjectName: ""
  property string glowObjectName: ""

  property bool overlayOpen: false
  property bool _edgeHovered: false
  property bool _hoverBlocked: false
  readonly property bool _right: root.side === "right"
  // The reveal interpolates between the docked edge and the full panel width
  // without reserving any additional listing space.
  property real reveal: root.overlayOpen ? 1 : 0
  Behavior on reveal {
    enabled: MotionPolicy.enabled
    NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
  }
  // In the docked layout this is the docked width; in compact it grows to the
  // panel width as the pointer dwell reveal opens.
  readonly property real visibleWidth: root.layoutWidth
    + (root.panelWidth - root.layoutWidth) * root.reveal
  readonly property real panelX: root._right
    ? root.width - root.visibleWidth : root.visibleWidth - root.panelWidth
  readonly property bool _triggerShown: root.compact && root.settled && root.requested

  function close() {
    root.overlayOpen = false
  }

  function _reconcile() {
    if (root.overlayOpen && !root._edgeHovered && !root.panelHovered)
      root.overlayOpen = false
    if (!root._edgeHovered && !root.menuOpen)
      root._hoverBlocked = false
  }

  onCompactChanged: {
    root.overlayOpen = false
    root._edgeHovered = false
    root._hoverBlocked = false
  }
  onRequestedChanged: {
    if (root.requested) return
    root.overlayOpen = false
    root._edgeHovered = false
    root._hoverBlocked = false
  }
  onMenuOpenChanged: {
    if (root.menuOpen) {
      // A menu opened from the edge cancels activation; the pointer has to
      // leave the trigger and come back before the overlay can arm again.
      root._hoverBlocked = true
      root.overlayOpen = false
    } else if (!root._edgeHovered) {
      root._hoverBlocked = false
    }
  }
  onPanelHoveredChanged: root._reconcile()

  // The edge dwell is interaction scheduling, not an animation clock: the
  // reveal itself runs on the shared presence Behavior above.
  Timer {
    interval: 500
    repeat: false
    running: root.compact && root.requested && root._edgeHovered
      && !root.inputBlocked && !root._hoverBlocked && !root.overlayOpen
    onTriggered: root.overlayOpen = true
  }

  // Non-interactive activation cue painted under the trigger: a faint accent
  // wash from the edge while the pointer dwells there. It takes no input and
  // fades out as soon as the panel opens or the hover is cancelled.
  Rectangle {
    objectName: root.glowObjectName
    x: root._right ? root.width - width : 0
    anchors.top: parent.top
    anchors.bottom: parent.bottom
    width: 28
    z: 55
    visible: root.compact && root.requested && !root.overlayOpen
    opacity: root._edgeHovered
      ? (edgeHover.hovered
        ? Math.max(0, Math.min(1, root._right
          ? edgeHover.point.position.x / 24
          : 1 - edgeHover.point.position.x / 24)) : 1)
      : 0
    gradient: Gradient {
      orientation: Gradient.Horizontal
      GradientStop {
        position: 0
        color: root._right ? "transparent" : Ui.tint("accent", 0.22)
      }
      GradientStop {
        position: root._right ? 0.55 : 0.45
        color: Ui.tint("accent", 0.07)
      }
      GradientStop {
        position: 1
        color: root._right ? Ui.tint("accent", 0.22) : "transparent"
      }
    }
    Behavior on opacity {
      enabled: MotionPolicy.enabled
      NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
    }
  }

  // The compact layout's edge dwell region. It only observes hover: clicks
  // still reach the panel or the file view underneath, and the dwell timer
  // arms the reveal from the real pointer position.
  Item {
    objectName: root.triggerObjectName
    x: root._right ? root.width - width : 0
    anchors.top: parent.top
    anchors.bottom: parent.bottom
    // Wide enough to reach without hunting the exact border pixel, but still
    // short of the panel's own first column.
    width: 24
    z: 60
    visible: root._triggerShown
    onVisibleChanged: {
      if (visible) return
      root._edgeHovered = false
      root._reconcile()
    }
    HoverHandler {
      id: edgeHover
      onHoveredChanged: {
        root._edgeHovered = hovered
        root._reconcile()
      }
    }
  }
}
