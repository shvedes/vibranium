pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// The shared sidebar row: places, bookmarks, devices and network entries
// in both the File Manager and the File Picker. Application policy arrives
// as properties (suppressed/hostItem stand in for the host window's modal
// state and content item); reorder drag is opt-in via `reorderable`.
Rectangle {
  id: side
  // Host-window policy passed in by the consuming window.
  property bool suppressed: false
  property Item hostItem: null
  objectName: side.rowRole !== "" ? side.rowRole
    : side.tall ? side.tallObjectName : ""
  property string rowRole: ""
  // Caller-owned probe names; neutral here so no application name is
  // baked into the shared row. The File Manager passes its FM names.
  property string tallObjectName: ""
  property string bookmarkStarObjectName: ""
  property string deviceProgressObjectName: ""
  property string deviceUsageObjectName: ""
  property string iconName: "file-folder"
  property string iconColorKey: ""
  // Per-row ink for the leading glyph (the Trash row reflects its own
  // contents). The row's hover/active opacity stays the outer frame.
  property real iconOpacity: 1
  property string label: ""
  // Italics mark a mounted remote location. The sidebar binds this to
  // the live mount state of the row it draws.
  property bool italic: false
  // A caller that owns its own vertical rhythm (the Disks-style device
  // and network columns) supplies the collapsed row height.
  property real rowHeight: 0
  property string path: ""
  property string tip: ""
  property string tipSide: "right"
  property var tipLines: []
  property real usageRatio: -1
  property bool recentMount: false
  property bool usageShown: usageRatio >= 0
  property bool active: false
  property bool usable: true
  // A placeholder row keeps normal ink instead of the disabled 0.38
  // frame, and takes the shared muted palette the "No bookmarks"
  // empty state uses, so informational text reads dim, not disabled.
  property bool muted: false
  property bool busy: false
  property bool dimmed: false
  property bool tall: false
  property bool settleInsert: false
  property bool settleRemove: false
  property bool _settledInsert: false
  property bool reorderable: false
  property int reorderIndex: -1
  property bool bookmarkStar: false
  property real _reveal: 1
  property real _dragPressSceneY: 0
  property bool _dragging: false
  property bool _dragged: false
  readonly property bool usageVisible: !busy && usageRatio >= 0
  signal activated()
  signal middleClicked()
  signal contextMenu(point p)
  // Scene-Y reorder gesture, forwarded to the owning column's public
  // beginDrag/updateDrag/endDrag/cancelDrag. Begin carries the press-point
  // scene Y (captured before the threshold), so the column derives the same
  // offset the old delta signals carried.
  signal reorderBegin(int index, real sceneY)
  signal reorderDrag(int index, real sceneY)
  signal reorderDrop(int index, real sceneY)
  signal reorderCancel()
  signal bookmarkStarClicked()
  width: parent ? parent.width : 0
  clip: true
  height: side.settleRemove ? 0
    : side.settleInsert && !side._settledInsert ? 0
    : side.rowHeight > 0 ? side.rowHeight
    : side.tall || side.usageVisible || side.busy ? 40 : 30
  Behavior on height {
    enabled: MotionPolicy.enabled && (side.settleInsert || side.settleRemove)
    NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
  }
  Component.onCompleted: {
    if (side.dimmed) {
      side._reveal = 0
      Qt.callLater(function() { side._reveal = 1 })
    }
    if (side.settleInsert)
      Qt.callLater(function() { side._settledInsert = true })
    if (!side.recentMount) return
    side.usageShown = false
    Qt.callLater(function() { side.usageShown = true })
  }
  Component.onDestruction: {
    // A row destroyed mid-drag (its model entry went away) gets no release
    // event, so it must retire the gesture it owns rather than leave the
    // column stuck in dragActive (the ReorderHandle guard shape).
    if (side._dragging) side.reorderCancel()
    side._dragging = false
  }
  radius: RoundingPolicy.radius
  opacity: (side.dimmed ? 0.5 : side.active ? 1
    : side.usable || side.muted ? 1 : 0.38) * side._reveal
  Behavior on _reveal {
    enabled: MotionPolicy.enabled && side.dimmed
    NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
  }
  color: side.active ? Ui.tint("accent", 0.16)
    : side.usable && (sideHover.containsMouse || bookmarkStarHover.containsMouse)
      ? Ui.tint("accent", 0.07) : "transparent"
  Behavior on opacity {
    enabled: MotionPolicy.enabled
    NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
  }
  Row {
    z: 2
    anchors.left: parent.left
    anchors.leftMargin: Ui.s
    anchors.right: parent.right
    anchors.rightMargin: Ui.s
    anchors.verticalCenter: parent.verticalCenter
    spacing: Ui.s
    Item {
      objectName: side.bookmarkStar ? side.bookmarkStarObjectName : ""
      visible: side.bookmarkStar
      width: visible ? 16 : 0
      height: 16
      anchors.verticalCenter: parent.verticalCenter
      z: 5
      // Two rasters crossfade so hover changes ink instead of snapping.
      Icon {
        anchors.centerIn: parent
        size: 15
        name: "star-filled"
        colorKey: "accent"
        opacity: bookmarkStarHover.containsMouse ? 0 : 1
        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation {
            duration: MotionPolicy.duration(Ui.fastMs)
            easing.type: Easing.OutCubic
          }
        }
      }
      Icon {
        anchors.centerIn: parent
        size: 15
        name: "star-filled"
        colorKey: "foreground_0"
        opacity: bookmarkStarHover.containsMouse ? 1 : 0
        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }
      }
      MouseArea {
        id: bookmarkStarHover
        anchors.fill: parent
        hoverEnabled: true
        cursorShape: Qt.PointingHandCursor
        // Leave wheel events to the sidebar Flickable; a MouseArea
        // otherwise accepts them and stops the sidebar scrolling.
        onWheel: (wheel) => wheel.accepted = false
        onClicked: side.bookmarkStarClicked()
      }
    }
    Item {
      width: 16
      height: 16
      anchors.verticalCenter: parent.verticalCenter
      Icon {
        anchors.fill: parent
        visible: !side.busy
        size: 16
        name: side.iconName
        colorKey: side.iconColorKey !== "" ? side.iconColorKey
          : side.active ? "accent" : "foreground_1"
        opacity: side.iconOpacity * (side.muted ? 0.55 : 1)
        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }
      }
      BusySpinner {
        width: 16
        height: 16
        visible: side.busy
        running: side.busy
        durationMs: 1800
        size: 16
        colorKey: "accent"
      }
    }
    Item {
      width: Math.max(0, parent.width - 40 - (side.bookmarkStar ? 24 : 0))
      height: sideLabel.implicitHeight + (side.usageShown || side.busy ? 9 : 0)
      anchors.verticalCenter: parent.verticalCenter
      Behavior on height {
        enabled: MotionPolicy.enabled && side.recentMount
        NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
      }
      Text {
        id: sideLabel
        width: parent.width
        y: 0
        text: side.label
        color: side.muted ? Ui.tint("foreground_1", 0.45)
          : side.busy ? Ui.tint("accent", 0.9)
          : side.active ? Ui.solid("foreground_0") : Ui.tint("foreground_1", 0.8)
        font.family: Ui.fontFamily
        font.pixelSize: side.muted ? Ui.fontXs : Ui.fontS
        font.italic: side.italic
        elide: Text.ElideMiddle
        textFormat: Text.PlainText
      }
      ProgressBar {
        objectName: side.busy ? side.deviceProgressObjectName : ""
        visible: side.busy
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.bottom: parent.bottom
        height: 3
        indeterminate: true
        dimWhenEmpty: false
        animationsEnabled: MotionPolicy.enabled
        fillColor: Ui.solid("accent")
      }
      // The usage meter sits under the entry title, inside the label
      // column: it clears the icon on the left and the row edge on the
      // right instead of running into either border.
      ProgressBar {
        objectName: side.deviceUsageObjectName
        visible: side.usageVisible
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: sideLabel.bottom
        anchors.topMargin: 2
        height: 3
        value: Math.max(0, side.usageRatio) * 100
        opacity: side.usageShown ? 1 : 0
        dimWhenEmpty: false
        fillColor: side.usageRatio > 0.9 ? Ui.solid("red")
          : side.usageRatio > 0.72 ? Ui.solid("orange") : Ui.solid("green")
        Behavior on opacity {
          enabled: MotionPolicy.enabled && side.recentMount
          NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
        }
      }
    }
  }
  MouseArea {
    id: sideHover
    anchors.fill: parent
    enabled: side.usable && !side.suppressed
    hoverEnabled: side.usable && !side.suppressed
    acceptedButtons: Qt.LeftButton | Qt.MiddleButton | Qt.RightButton
    preventStealing: side.reorderable
    // Rows cover nearly the whole sidebar, so swallowing the wheel here
    // made the sidebar look hard-capped at whatever fit on screen.
    onWheel: (wheel) => wheel.accepted = false
    cursorShape: side._dragging ? Qt.ClosedHandCursor
      : side.usable ? Qt.PointingHandCursor : Qt.ArrowCursor
    onPressed: (mouse) => {
      if (mouse.button !== Qt.LeftButton || !side.reorderable) return
      side._dragPressSceneY = mapToItem(null, mouse.x, mouse.y).y
      side._dragging = false
      side._dragged = false
    }
    onPositionChanged: (mouse) => {
      // A move event carries the held buttons, not always a `button`:
      // older Qt versions report NoButton here while the left button is
      // still down, which silently swallowed the drag start.
      if (!side.reorderable || !pressed
          || (mouse.buttons & Qt.LeftButton) === 0) return
      const sceneY = mapToItem(null, mouse.x, mouse.y).y
      if (!side._dragging && Math.abs(sceneY - side._dragPressSceneY) > 5) {
        side._dragging = true
        // Begin at the press point, not here: the column derives its press
        // offset from the scene Y it is given, and the threshold crossing
        // must not become a permanent lag behind the pointer.
        side.reorderBegin(side.reorderIndex, side._dragPressSceneY)
      }
      if (!side._dragging) return
      side.reorderDrag(side.reorderIndex, sceneY)
    }
    onReleased: (mouse) => {
      if (!side._dragging) return
      side._dragging = false
      side._dragged = true
      side.reorderDrop(side.reorderIndex,
        mapToItem(null, mouse.x, mouse.y).y)
    }
    onCanceled: {
      if (side._dragging) side.reorderCancel()
      side._dragging = false
      side._dragged = false
    }
    onClicked: (mouse) => {
      if (mouse.button === Qt.MiddleButton) {
        side.middleClicked()
        return
      }
      if (mouse.button === Qt.RightButton) {
        side.contextMenu(mapToItem(side.hostItem, mouse.x, mouse.y))
        return
      }
      if (side._dragged) {
        side._dragged = false
        return
      }
      side.activated()
    }
  }
  ToolTip {
    anchorItem: side
    text: side.tip
    lines: side.tipLines
    open: sideHover.containsMouse && !side.busy && !side._dragging
      && !side.suppressed && (side.tip !== "" || side.tipLines.length > 0)
    side: side.tipSide
    maxWidth: 320
  }
}
