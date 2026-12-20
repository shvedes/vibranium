pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import "MediaPlayerInfo.js" as Info
import "MediaPlayerMeta.js" as Meta

// The viewer's optional MediaInfo column. It is deliberately read-only: the
// window owns the asynchronous probe and passes the parsed payload down, so
// this file has no process state and can be opened and closed without spawning
// anything itself. The two insets keep the header and the last row clear of
// pinned chrome; an auto-hide bar is an overlay, exactly as on the edit dock.
Rectangle {
  id: root

  property real topInset: 0
  property real bottomInset: 0
  property string fileName: ""
  property string fileIcon: "file-image"
  property string fileTypeKey: ""
  property bool busy: false
  property string error: ""
  property var info: null
  // Only a landed answer builds sections. While the probe is out the body is
  // one centered line (see busyState below), not a table of placeholder rows:
  // the old groups cannot be shown as if they described this file, and an
  // empty skeleton table is noise where a single sentence is enough.
  readonly property var groups: root.info !== null ? Info.sections(root.info) : []
  // The dock keeps this panel mounted behind an animated clip. `visible` on
  // the panel stays true in that state, so the marquee and the row delegates
  // would keep working while the rail is fully off screen. Follow the parent
  // dock's own visibility instead.
  readonly property bool onScreen: root.visible
    && (root.parent === null || root.parent.visible === true)

  // The dock clamps wheel input and forwards it here. Keeping the scroll
  // position on the Flickable (instead of duplicating it in the window) lets
  // a drag and the wheel share one offset, and lets the panel swallow every
  // notch so it cannot fall through to the picture's zoom underneath.
  // Notches glide instead of jumping; the target starts from the live offset,
  // so rapid notches retarget the same animation instead of stacking tweens.
  function scrollBy(dy) {
    const max = Math.max(0, flick.contentHeight - flick.height)
    const to = Math.max(0, Math.min(max, flick.contentY + dy))
    scrollAnim.stop()
    if (!MotionPolicy.enabled) {
      flick.contentY = to
      return
    }
    scrollAnim.from = flick.contentY
    scrollAnim.to = to
    scrollAnim.start()
  }

  // Opaque like the edit dock: this panel covers the picture, so a
  // translucent surface would read as a smudge rather than a panel.
  color: Ui.solid("background_1")
  border.width: 0

  Rectangle {
    anchors.right: parent.right
    anchors.top: parent.top
    anchors.bottom: parent.bottom
    width: 1
    color: Ui.tint("foreground_0", 0.14)
  }

  Item {
    id: header

    anchors.left: parent.left
    anchors.right: parent.right
    anchors.top: parent.top
    anchors.topMargin: root.topInset + 14
    anchors.leftMargin: 14
    anchors.rightMargin: 14
    height: 58

    Rectangle {
      id: iconPlate

      width: 40
      height: 40
      anchors.verticalCenter: parent.verticalCenter
      radius: RoundingPolicy.radius
      color: Ui.tint(root.fileTypeKey || "accent", 0.16)

      Icon {
        anchors.centerIn: parent
        name: root.fileIcon
        size: 19
        colorKey: root.fileTypeKey || "accent"
      }

      HoverHandler {
        id: fileIconHover
        enabled: root.fileTypeKey !== ""
      }
    }

    Column {
      anchors.left: iconPlate.right
      anchors.leftMargin: 10
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      spacing: 3

      Text {
        text: "FILE INFO"
        color: Ui.tint("foreground_0", 0.52)
        font.pixelSize: Ui.fontS
        font.family: Ui.fontFamily
        font.weight: Font.DemiBold
        font.letterSpacing: 1.1
      }

      ScrollLabel {
        width: parent.width
        height: implicitHeight
        scrolling: root.onScreen
        text: root.fileName === "" ? "No file" : root.fileName
        textFormat: Text.PlainText
        color: Ui.solid("foreground_0")
        fontSize: Ui.fontM
        fontFamily: Ui.fontFamily
        fontBold: true
        opticalCenter: false
      }
    }
  }

  Rectangle {
    id: headerRule

    anchors.left: parent.left
    anchors.right: parent.right
    anchors.top: header.bottom
    anchors.topMargin: 12
    anchors.leftMargin: 14
    anchors.rightMargin: 14
    height: 1
    color: Ui.tint("foreground_0", 0.10)
  }

  Flickable {
    id: flick

    anchors.left: parent.left
    anchors.right: parent.right
    anchors.top: headerRule.bottom
    anchors.topMargin: 12
    anchors.bottom: parent.bottom
    anchors.bottomMargin: root.bottomInset + 12
    anchors.leftMargin: 14
    anchors.rightMargin: 14
    contentWidth: width
    contentHeight: content.height
    clip: true
    boundsBehavior: Flickable.StopAtBounds
    // A drag owns the offset as soon as it starts; leaving the wheel tween
    // running would fight the hand.
    onMovementStarted: scrollAnim.stop()

    NumberAnimation {
      id: scrollAnim

      target: flick
      property: "contentY"
      duration: Ui.normalMs
      easing.type: Easing.OutCubic
    }

    Column {
      id: content

      width: flick.width
      spacing: 16
      // The sections and the gathering placeholder trade places through a
      // fade, so a ready answer replaces the wait instead of cutting into it.
      opacity: root.busy ? 0 : 1
      visible: opacity > 0
      Behavior on opacity {
        enabled: MotionPolicy.enabled
        NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
      }

      Item {
        width: parent.width
        height: 92
        visible: !root.busy && root.groups.length === 0

        Column {
          anchors.centerIn: parent
          width: parent.width
          spacing: 8

          Icon {
            anchors.horizontalCenter: parent.horizontalCenter
            name: "info"
            size: 22
            colorKey: root.error === "" ? "foreground_0" : "red"
          }

          Text {
            width: parent.width
            horizontalAlignment: Text.AlignHCenter
            text: root.error !== "" ? root.error
              : (root.fileName === "" ? "Open a file to see its details"
                : "No details available")
            color: Ui.tint("foreground_0", 0.62)
            font.pixelSize: Ui.fontM
            font.family: Ui.fontFamily
            wrapMode: Text.WordWrap
          }
        }
      }

      Repeater {
        model: root.onScreen ? root.groups : null

        delegate: Column {
          id: group

          required property var modelData

          width: content.width
          spacing: 8

          Text {
            text: group.modelData.title.toUpperCase()
            textFormat: Text.PlainText
            color: Ui.tint("foreground_0", 0.52)
            font.pixelSize: Ui.fontS
            font.family: Ui.fontFamily
            font.weight: Font.DemiBold
            font.letterSpacing: 1.1
          }

          Rectangle {
            width: parent.width
            height: rows.height + 8
            radius: RoundingPolicy.radius
            color: Ui.tint("background_2", 0.72)
            border.width: 1
            border.color: Ui.tint("foreground_0", 0.10)

            Column {
              id: rows

              x: 10
              y: 4
              width: parent.width - 20

              Repeater {
                model: group.modelData.rows

                delegate: Item {
                  id: rowItem

                  required property var modelData
                  required property int index

                  width: rows.width
                  height: Math.max(30, 14 + Math.max(labelText.implicitHeight, valueText.implicitHeight))

                  Text {
                    id: labelText

                    anchors.left: parent.left
                    anchors.verticalCenter: parent.verticalCenter
                    // A fixed 82px column elided "Display aspect ratio" even
                    // though the row had room. The label takes what it needs
                    // and leaves the value its own width and the left gap.
                    // Long values still get a label floor: a wrapped Title
                    // reports its full unwrapped width as implicitWidth, and
                    // subtracting that once collapsed the label to zero and
                    // let the value paint over it.
                    width: Math.max(0, Math.min(implicitWidth, rowItem.width - 8,
                      Math.max(Math.min(64, rowItem.width * 0.4),
                        rowItem.width - 8 - valueText.implicitWidth)))
                    text: rowItem.modelData.label
                    textFormat: Text.PlainText
                    color: Ui.tint("foreground_0", 0.58)
                    font.pixelSize: Ui.fontS
                    font.family: Ui.fontFamily
                    wrapMode: Text.Wrap
                  }

                  Text {
                    id: valueText

                    anchors.left: labelText.right
                    anchors.leftMargin: 8
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    text: rowItem.modelData.value
                    textFormat: Text.PlainText
                    color: Ui.solid("foreground_0")
                    font.pixelSize: Ui.fontM
                    font.family: Ui.fontFamily
                    horizontalAlignment: Text.AlignRight
                    wrapMode: Text.Wrap
                  }

                  Rectangle {
                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.bottom: parent.bottom
                    height: 1
                    color: Ui.tint("foreground_0", 0.07)
                    visible: rowItem.index < group.modelData.rows.length - 1
                  }
                }
              }
            }
          }
        }
      }

      Item { width: parent.width; height: 2 }
    }
  }

  // The wait owns the body: one sentence, centered in the space the sections
  // will fill, fading in and out against them. It is a sibling of the
  // Flickable rather than a row inside it, so it cannot be scrolled or clipped
  // by content that is not there yet.
  Item {
    id: busyState

    anchors.left: flick.left
    anchors.right: flick.right
    anchors.top: flick.top
    anchors.bottom: flick.bottom
    opacity: root.busy ? 1 : 0
    visible: opacity > 0
    z: 2

    Behavior on opacity {
      enabled: MotionPolicy.enabled
      NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
    }

    Text {
      anchors.centerIn: parent
      width: Math.min(parent.width - 16, 230)
      horizontalAlignment: Text.AlignHCenter
      text: "Gathering file details…"
      color: Ui.tint("foreground_0", 0.62)
      font.pixelSize: Ui.fontM
      font.family: Ui.fontFamily
      wrapMode: Text.WordWrap
    }
  }

  ScrollBar {
    anchors.right: parent.right
    anchors.rightMargin: 3
    anchors.top: flick.top
    anchors.bottom: flick.bottom
    flickable: flick
    visible: flick.contentHeight > flick.height
  }

  // The header icon opens the format legend above the scrollable rows.
  Rectangle {
    id: legendCard

    opacity: fileIconHover.enabled && fileIconHover.hovered ? 1 : 0
    visible: opacity > 0
    z: 60
    width: 220
    height: legendGrid.implicitHeight + 20

    Behavior on opacity {
      enabled: MotionPolicy.enabled
      NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
    }
    x: header.x
    y: Math.max(8, Math.min(header.y + iconPlate.y + iconPlate.height + 8,
      root.height - height - 8))
    radius: RoundingPolicy.radius
    color: Ui.solid("background_1")
    border.width: 1
    border.color: Ui.tint("foreground_0", 0.24)

    Grid {
      id: legendGrid

      x: 12
      y: 10
      width: parent.width - 24
      columns: 3
      columnSpacing: 8
      rowSpacing: 6

      Repeater {
        model: Meta.typeLegend()

        delegate: Row {
          id: legendRow

          required property var modelData

          width: Math.floor((legendGrid.width - 16) / 3)
          spacing: 6

          Rectangle {
            anchors.verticalCenter: parent.verticalCenter
            width: 7
            height: 7
            radius: 4
            color: Ui.solid(legendRow.modelData.key)
          }

          Text {
            width: Math.max(0, parent.width - 13)
            text: legendRow.modelData.label
            color: Ui.tint("foreground_0", 0.78)
            font.pixelSize: Ui.fontS
            font.family: Ui.fontFamily
            elide: Text.ElideRight
          }
        }
      }
    }
  }
}
