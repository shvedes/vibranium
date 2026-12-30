pragma ComponentBehavior: Bound

// The in-window drag card for the File Manager. It keeps the dragged entry's
// real row identity under the pointer: the same icon and filename the listing
// shows, plus the pending action. All drag and drop state stays owned by
// `window`; this component only renders it and sits at z 94 between the
// dialog overlays and the close prompt.
import QtQuick
import Vibranium.Common.Ui 1.0

Item {
  id: root

  required property var window
  required property var content
  required property int viewFont

  z: 94

  Rectangle {
    objectName: "fileManagerDragOverlay"
    // Stay mapped for the fade-out; the card keeps the last pointer
    // position because a drag reset never rewrites the content point.
    visible: root.window._dragActive || opacity > 0.001
    x: Math.min(root.content.width - width - 8,
      Math.max(8, root.window._dragContentX - width / 2))
    // Sit above the pointer: centered on it, the card hides the very
    // row it names. The gap keeps the cursor visible over the top edge.
    y: Math.max(8, root.window._dragContentY - height - Ui.m)
    width: Math.min(260, Math.max(190,
      Math.max(120, dragOverlayName.implicitWidth + 92)))
    height: 48
    radius: RoundingPolicy.radius
    color: Ui.solid("background_0")
    opacity: root.window._dragActive ? 0.96 : 0
    Behavior on opacity {
      enabled: MotionPolicy.enabled
      NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
    }
    border.width: 1
    border.color: root.window._bookmarkDragHot
      || root.window._dragDropPane !== ""
      || root.window._dragDropFolder !== ""
      ? Ui.tint("accent", 0.55) : Ui.tint("foreground_1", 0.2)
    Row {
      anchors.fill: parent
      anchors.leftMargin: Ui.m
      anchors.rightMargin: Ui.m
      spacing: Ui.s
      Icon {
        objectName: "fileManagerDragOverlayIcon"
        width: 26
        height: 26
        anchors.verticalCenter: parent.verticalCenter
        size: 26
        name: root.window._dragIcon
        colorKey: root.window._dragIsDir ? "accent" : "foreground_1"
      }
      Column {
        anchors.verticalCenter: parent.verticalCenter
        width: parent.width - 26 - Ui.s
        spacing: 1
        Text {
          id: dragOverlayName
          objectName: "fileManagerDragOverlayName"
          width: parent.width
          text: root.window._dragName !== "" ? root.window._dragName
            : root.window._dragPaths.length + " items"
          color: Ui.solid("foreground_0")
          font.family: Ui.fontFamily
          font.pixelSize: root.viewFont
          elide: Text.ElideMiddle
          textFormat: Text.PlainText
        }
        Text {
          width: parent.width
          text: root.window._dragDropPane !== ""
            || root.window._dragDropFolder !== ""
            ? root.window._dragLabel
            : root.window._bookmarkDragHot ? "Drop on Bookmarks"
            : root.window._dragPaths.length > 1
              ? root.window._dragPaths.length + " items" : "Drag to the other pane"
          color: root.window._dragDropPane !== ""
            || root.window._dragDropFolder !== ""
            || root.window._bookmarkDragHot
            ? Ui.tint("accent", 0.85) : Ui.tint("foreground_1", 0.5)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontXs
          elide: Text.ElideMiddle
          textFormat: Text.PlainText
        }
      }
    }
  }
}
