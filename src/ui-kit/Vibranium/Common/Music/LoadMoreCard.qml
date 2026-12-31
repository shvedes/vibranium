pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Context 1.0
import Vibranium.Common.Music 1.0

// "Load more" as a square card-button for card views: same 1:1
// geometry, ground and hover treatment as MediaCard (border
// brightens, picture tint becomes a surface tint), so it flows
// into the card grid as one more cell instead of a stray button
// under it. List views keep the regular Button footer.
Rectangle {
  id: root

  property int cardWidth: 168
  property bool loading: false
  // Label/icon are overridable so the same cell/button geometry
  // serves empty-section action cards ("Create new playlist").
  property string label: ""
  property string iconName: "arrow-down"
  // Soft refusal (the login-gated tile case): greyed, blocked
  // cursor, click refused, disabledTip shown while hovered — the
  // same contract IconButton/Button carry.
  property bool unavailable: false
  property string disabledTip: ""

  signal clicked

  readonly property bool hovered: cardHover.hovered && !root.loading
    && !root.unavailable && !VbContext.contextMenu.hoverBlocked

  width: root.cardWidth
  height: root.cardWidth
  radius: RoundingPolicy.radius
  color: Ui.solid("background_2")
  border.width: 1
  border.color: Ui.tint("foreground_0", root.hovered ? 0.30 : 0.12)
  clip: true

  Behavior on border.color {
    enabled: MotionPolicy.enabled
    ColorAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
  }

  HoverHandler {
    id: cardHover
    enabled: !VbContext.contextMenu.hoverBlocked
  }

  Rectangle {
    anchors.fill: parent
    color: Ui.tint("foreground_0", 0.10)
    opacity: root.hovered ? 1 : 0

    Behavior on opacity {
      enabled: MotionPolicy.enabled
      NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
    }
  }

  Column {
    anchors.centerIn: parent
    spacing: Ui.s
    opacity: root.unavailable ? Ui.disabledOpacity
      : root.loading ? 0.55 : 1

    Icon {
      anchors.horizontalCenter: parent.horizontalCenter
      name: root.iconName
      size: 26
      colorKey: root.hovered ? "foreground_0" : "foreground_1"
    }
    Text {
      anchors.horizontalCenter: parent.horizontalCenter
      text: root.loading ? "Loading…" : (root.label !== "" ? root.label : "Load more")
      color: Ui.tint("foreground_0", root.hovered ? 0.92 : 0.75)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontM
      font.bold: true
    }
  }

  MouseArea {
    anchors.fill: parent
    cursorShape: root.loading || root.unavailable
      ? Qt.ForbiddenCursor : Qt.ArrowCursor
    onClicked: if (!root.loading && !root.unavailable) root.clicked()
  }

  ToolTip {
    anchorItem: root
    text: root.disabledTip
    side: "bottom"
    open: root.unavailable && root.hovered && root.disabledTip !== ""
    maxWidth: 240
  }
}
