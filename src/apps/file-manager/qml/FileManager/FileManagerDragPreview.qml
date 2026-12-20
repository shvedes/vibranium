pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import Quickshell.Io
import qs.common

// The floating selection card for a native (external) drag. Qt's
// Wayland drag carries no client-drawn icon surface, so once the
// gesture leaves the originating File Manager window its in-window
// preview cannot follow. This host maps one click-through hud surface
// per output and draws the same card on the output under the pointer,
// positioned from the global coordinates the drag participants publish
// (the source window's grab and every File Manager window's DropArea).
// Over surfaces no File Manager window owns, neither channel fires, so
// while a drag runs this host also asks Hyprland's IPC socket for the
// cursor position at drag frame rate — compositor-supported, scoped
// to the drag's lifetime, and silent where Hyprland is absent. The
// empty input region means it can never intercept the drop.
Item {
  id: root

  readonly property string _cursorSocketPath: {
    const signature = String(Quickshell.env("HYPRLAND_INSTANCE_SIGNATURE") ?? "")
    const runtime = String(Quickshell.env("XDG_RUNTIME_DIR") ?? "")
    return signature !== "" && runtime !== ""
      ? runtime + "/hypr/" + signature + "/.socket" : ""
  }

  Socket {
    id: cursorSocket

    path: root._cursorSocketPath
    connected: root._cursorSocketPath !== ""
    parser: SplitParser {
      onRead: (line) => {
        const parts = String(line).split(",")
        if (parts.length !== 2) return
        const x = Number(parts[0].trim())
        const y = Number(parts[1].trim())
        if (Number.isFinite(x) && Number.isFinite(y))
          FileDragPreview.move(FileDragPreview.token, x, y)
      }
    }
  }

  Timer {
    interval: 33
    repeat: true
    // The poller fills only the territory no File Manager DropArea
    // owns; over an FM window the DropArea publisher is authoritative
    // and this socket stays silent, so the card never fights between
    // two coordinate sources.
    running: cursorSocket.connected && FileDragPreview.dropHover === 0
    onTriggered: {
      cursorSocket.write("cursorpos\n")
      cursorSocket.flush()
    }
  }

  Variants {
    model: Ui.validScreens
    delegate: LayerSurface {
      id: win

      required property ShellScreen modelData

      screen: win.modelData
      visible: FileDragPreview.active && win.onThisScreen
      mask: Region { width: 0; height: 0 }
      surface: "vibranium:hud"

      readonly property var qtScreen: WindowScreen.forScreen(win.modelData)
      readonly property real originX: win.qtScreen?.virtualX ?? 0
      readonly property real originY: win.qtScreen?.virtualY ?? 0
      readonly property real screenW: win.modelData.width > 0 ? win.modelData.width : win.width
      readonly property real screenH: win.modelData.height > 0 ? win.modelData.height : win.height
      readonly property bool onThisScreen: FileDragPreview.x >= win.originX
        && FileDragPreview.x < win.originX + win.screenW
        && FileDragPreview.y >= win.originY
        && FileDragPreview.y < win.originY + win.screenH

      Rectangle {
        id: card

        x: Math.max(8, Math.min(Math.max(8, win.screenW - width - 8),
          FileDragPreview.x - win.originX - width / 2))
        // Above the pointer, as the in-window preview sits.
        y: Math.max(8, Math.min(Math.max(8, win.screenH - height - 8),
          FileDragPreview.y - win.originY - height - 12))
        width: Math.min(260, Math.max(190,
          Math.max(120, cardName.implicitWidth + 92)))
        height: 48
        radius: RoundingPolicy.radius
        color: Ui.solid("background_0")
        opacity: FileDragPreview.active ? 0.96 : 0
        border.width: 1
        border.color: Ui.tint("foreground_1", 0.2)

        Row {
          anchors.fill: parent
          anchors.leftMargin: Ui.m
          anchors.rightMargin: Ui.m
          spacing: Ui.s

          Icon {
            width: 26
            height: 26
            anchors.verticalCenter: parent.verticalCenter
            size: 26
            name: FileDragPreview.icon
            colorKey: FileDragPreview.isDir ? "accent" : "foreground_1"
          }
          Column {
            anchors.verticalCenter: parent.verticalCenter
            width: parent.width - 26 - Ui.s
            spacing: 1

            Text {
              id: cardName

              width: parent.width
              text: FileDragPreview.name !== "" ? FileDragPreview.name
                : FileDragPreview.count + " items"
              color: Ui.solid("foreground_0")
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontS
              elide: Text.ElideMiddle
              textFormat: Text.PlainText
            }
            Text {
              width: parent.width
              visible: FileDragPreview.count > 1
              text: FileDragPreview.count + " items"
              color: Ui.tint("foreground_1", 0.5)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontXs
              elide: Text.ElideMiddle
              textFormat: Text.PlainText
            }
          }
        }
      }
    }
  }
}
