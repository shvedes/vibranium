pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// One File Manager toolbar action. The window supplies whether its menu is
// open and handles the focus request before the button emits its click.
Rectangle {
  id: tool
  required property bool menuOpen

  property string iconName: ""
  property string tip: ""
  property bool active: false
  property bool usable: true
  property bool middleClickable: false
  property bool middleUsable: tool.usable
  property bool danger: false
  // A conditional toolbar action owns its footprint, not just its
  // paint: presence collapses the button and the rhythm gap after it
  // together, so the neighbouring buttons glide with it exactly like
  // the media player's toolbar (see IconBtn.presence there).
  property bool present: true
  property real presence: tool.present ? 1 : 0
  readonly property real slotWidth: 30
  readonly property real slotGap: 3
  // The face reads hover through the root: a child binding that
  // names the later MouseArea sibling evaluates before it exists
  // and dies, leaving the face at Rectangle's default lightgray.
  readonly property bool mouseHovered: hover.containsMouse
  signal focusRequested()
  signal clicked()
  signal alternateClicked()
  signal middleClicked()
  width: (tool.slotWidth + tool.slotGap) * tool.presence
  height: 30
  // Transparent: the face below paints the slot; a Rectangle's
  // default fill would paint the whole footprint white.
  color: "transparent"
  visible: tool.presence > 0.001
  clip: true
  opacity: tool.presence * (tool.usable ? 1 : 0.38)
  Behavior on presence {
    enabled: MotionPolicy.enabled
    Glide { ms: Ui.normalMs }
  }
  Behavior on opacity {
    enabled: MotionPolicy.enabled
    NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
  }
  // The face paints only the slot; the trailing gap in the footprint
  // is transparent spacing, so the glyph sits dead center of the
  // hover/active pill and of the hit area (both are the slot).
  Rectangle {
    width: tool.slotWidth * tool.presence
    height: parent.height
    radius: RoundingPolicy.radius
    color: tool.danger && tool.mouseHovered && tool.usable
        ? Ui.tint("red", 0.16)
      : tool.active ? Ui.tint("accent", 0.2)
      : tool.mouseHovered && tool.usable ? Ui.tint("foreground_1", 0.1) : "transparent"

    Behavior on color {
      enabled: MotionPolicy.enabled
      ColorAnim {}
    }
  }
  CrossfadeIcon {
    anchors.horizontalCenter: parent.left
    anchors.horizontalCenterOffset: tool.slotWidth * tool.presence / 2
    anchors.verticalCenter: parent.verticalCenter
    size: 16
    name: tool.iconName
    colorKey: tool.danger ? "red" : tool.active ? "accent" : "foreground_1"
    animate: MotionPolicy.enabled
  }
  MouseArea {
    id: hover
    width: tool.slotWidth * tool.presence
    height: parent.height
    hoverEnabled: true
    enabled: (tool.usable || (tool.middleClickable && tool.middleUsable))
      && tool.presence > 0.999
    acceptedButtons: Qt.LeftButton | Qt.RightButton
      | (tool.middleClickable ? Qt.MiddleButton : 0)
    cursorShape: Qt.ArrowCursor
    onClicked: (mouse) => {
      if (mouse.button === Qt.MiddleButton) {
        if (tool.middleUsable) {
          tool.focusRequested()
          tool.middleClicked()
        }
        return
      }
      if (!tool.usable) return
      tool.focusRequested()
      if (mouse.button === Qt.RightButton) tool.alternateClicked()
      else tool.clicked()
    }
  }
  ToolTip {
    anchorItem: tool
    text: tool.tip
    open: hover.containsMouse && tool.usable && tool.tip !== "" && !tool.menuOpen
    side: "bottom"
    maxWidth: 220
  }
}
