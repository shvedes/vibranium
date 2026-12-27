pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import "DocumentViewerGeometry.js" as Geo
import "DocumentViewerUtils.js" as Utils

// The reading viewport: a non-interactive Flickable driven by wheel events
// and the Hand tool, hosting only the instantiated visible pages (a
// Repeater over the window's visible-page index list). This gives vertical
// and horizontal panning for oversized zoom while keeping per-page QML
// objects bounded for very long documents.
Item {
  id: frame

  property var win: null

  property alias contentX: flick.contentX
  property alias contentY: flick.contentY
  property alias contentWidth: flick.contentWidth
  property alias contentHeight: flick.contentHeight
  readonly property real viewWidth: flick.width
  readonly property real viewHeight: flick.height
  readonly property int slotCount: 48

  // Stable page slots: a page keeps the same delegate while it stays near the
  // viewport, so crossing a page boundary does not destroy and rebuild every
  // visible page (which caused image reload flicker while scrolling).
  function pageForSlot(slot) {
    if (frame.win === null || frame.win === undefined || frame.win.hasDoc !== true) return -1
    const list = frame.win.slotPageIndices
    if (!Utils.isList(list) || list.length === 0) return -1
    if (list.length > frame.slotCount)
      return slot < list.length ? Number(list[slot]) : -1
    for (let i = 0; i < list.length; i++) {
      const p = Number(list[i])
      if (((p % frame.slotCount) + frame.slotCount) % frame.slotCount === slot) return p
    }
    return -1
  }

  clip: true

  onWidthChanged: if (frame.win) frame.win.onViewportResized(frame.width, frame.height)
  onHeightChanged: if (frame.win) frame.win.onViewportResized(frame.width, frame.height)
  Component.onCompleted: if (frame.win) frame.win.onViewportResized(frame.width, frame.height)

  Rectangle {
    anchors.fill: parent
    color: Ui.solid("background_0")
  }

  Flickable {
    id: flick

    anchors.fill: parent
    visible: frame.win !== null && frame.win.hasDoc
    interactive: false
    boundsBehavior: Flickable.StopAtBounds
    clip: true
    contentWidth: width
    contentHeight: height
    flickableDirection: Flickable.AutoFlickDirection
    onContentXChanged: if (frame.win) frame.win.onViewportScrolled()
    onContentYChanged: if (frame.win) frame.win.onViewportScrolled()

    Item {
      id: pagesLayer

      width: flick.contentWidth
      height: flick.contentHeight

      Repeater {
        model: frame.slotCount

        delegate: Item {
          id: pageSlot

          required property int index
          readonly property int page: frame.pageForSlot(index)
          readonly property var layoutRect: page >= 0
            && frame.win !== null && frame.win !== undefined
            ? frame.win.pageLayoutRect(page) : null
          readonly property var layoutVisual: page >= 0
            && frame.win !== null && frame.win !== undefined
            ? frame.win.pageVisualTransform(page) : null

          visible: page >= 0
          x: layoutVisual !== null ? Number(layoutVisual.x) || 0 : 0
          y: layoutVisual !== null ? Number(layoutVisual.y) || 0 : 0
          width: layoutRect !== null ? Number(layoutRect.w) || 0 : 0
          height: layoutRect !== null ? Number(layoutRect.h) || 0 : 0

          transform: Scale {
            origin.x: 0
            origin.y: 0
            xScale: pageSlot.layoutVisual !== null
              ? Number(pageSlot.layoutVisual.sx) || 1 : 1
            yScale: pageSlot.layoutVisual !== null
              ? Number(pageSlot.layoutVisual.sy) || 1 : 1
          }

          Loader {
            anchors.fill: parent
            active: pageSlot.page >= 0

            sourceComponent: DocumentViewerPageView {
              win: frame.win
              page: pageSlot.page
              width: pageSlot.width
              height: pageSlot.height
            }
          }
        }
      }
    }
  }

  // Wheel handling: Ctrl+wheel zooms, Shift+wheel scrolls horizontally,
  // plain wheel scrolls vertically. Touchpad pixel deltas are used when
  // present.
  WheelHandler {
    id: wheelHandler

    enabled: frame.win !== null && frame.win.hasDoc && !frame.win.modalOpen
    acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
    onWheel: event => {
      if (frame.win)
        frame.win.handleWheel(event)
    }
  }

  // Hand-tool / space-drag panning layer above the pages.
  MouseArea {
    id: panArea

    anchors.fill: parent
    z: 40
    visible: frame.win !== null && frame.win.hasDoc && !frame.win.modalOpen
      && (frame.win.tool === "hand" || frame.win.spaceHeld)
    acceptedButtons: Qt.LeftButton
    preventStealing: true
    cursorShape: panArea.pressed ? Qt.ClosedHandCursor : Qt.OpenHandCursor

    onPressed: mouse => { if (frame.win) frame.win.panPressed(mouse.x, mouse.y) }
    onPositionChanged: mouse => {
      if (panArea.pressed && frame.win)
        frame.win.panMoved(mouse.x, mouse.y)
    }
    onReleased: if (frame.win) frame.win.panReleased()
    onCanceled: if (frame.win) frame.win.panReleased()
  }

  // Vertical scrollbar: the shared shell ScrollBar, like other apps.
  ScrollBar {
    objectName: "documentViewerVerticalScrollbar"
    anchors.right: parent.right
    anchors.rightMargin: 1
    anchors.top: parent.top
    anchors.topMargin: 4
    anchors.bottom: parent.bottom
    anchors.bottomMargin: 4
    thickness: 3
    restingOpacity: 0.38
    flickable: flick
    z: 45
  }

  // Horizontal twin with the same hairline thumb as the shared bar.
  Item {
    id: hScroll

    objectName: "documentViewerHorizontalScrollbar"
    readonly property bool active: frame.win !== null && frame.win.hasDoc
      && flick.contentWidth > flick.width + 1
    readonly property real maxScroll: Math.max(1, flick.contentWidth - flick.width)
    readonly property real thumbW: Math.max(28,
      width * flick.width / Math.max(1, flick.contentWidth))

    function scrollToThumbX(x) {
      const travel = Math.max(1, width - thumbW)
      flick.contentX = Math.max(0, Math.min(maxScroll,
        (Number(x) / travel) * maxScroll))
    }

    visible: active
    z: 45
    x: 4
    y: frame.height - height - 3
    width: frame.width - 8
    height: 8
    opacity: hDrag.containsMouse || hDrag.pressed || flick.moving ? 1 : 0.55

    Behavior on opacity {
      enabled: MotionPolicy.enabled
      NumberAnimation { duration: Ui.fastMs; easing.type: Easing.InOutQuad }
    }

    Rectangle {
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      height: 4
      radius: 2
      color: Ui.tint("foreground_1", 0.08)
    }
    Rectangle {
      width: hScroll.thumbW
      height: 4
      radius: 2
      anchors.verticalCenter: parent.verticalCenter
      x: (parent.width - width) * (flick.contentX / hScroll.maxScroll)
      color: Ui.tint("foreground_1", hDrag.pressed ? 0.65 : 0.42)
    }

    MouseArea {
      id: hDrag

      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.ArrowCursor
      preventStealing: true
      property real grabOffset: 0

      onPressed: mouse => {
        if (frame.win) frame.win._stopScrollAnim()
        const left = hScroll.thumbW > 0
          ? (hScroll.width - hScroll.thumbW) * (flick.contentX / hScroll.maxScroll) : 0
        if (mouse.x >= left && mouse.x <= left + hScroll.thumbW)
          grabOffset = mouse.x - left
        else {
          grabOffset = hScroll.thumbW / 2
          hScroll.scrollToThumbX(mouse.x - grabOffset)
        }
      }
      onPositionChanged: mouse => {
        if (pressed)
          hScroll.scrollToThumbX(mouse.x - grabOffset)
      }
    }
  }

  // Empty state and recents when no document is open. Loaded only while
  // the homepage is shown so the rows are not created for an open document.
  Loader {
    anchors.fill: parent
    z: 10
    active: frame.win !== null && frame.win !== undefined && frame.win.hasDoc !== true
    sourceComponent: Component {
      Item {
        anchors.fill: parent

        Column {
          anchors.centerIn: parent
          spacing: 12
          width: Math.min(460, parent.width - 48)

          Icon {
            anchors.horizontalCenter: parent.horizontalCenter
            name: "book"
            size: 46
            colorKey: "accent"
          }

          Text {
            anchors.horizontalCenter: parent.horizontalCenter
            text: "Open a document"
            color: Ui.solid("foreground_0")
            font.family: Ui.fontFamily
            font.pixelSize: 20
            font.bold: true
          }

          Text {
            width: parent.width
            horizontalAlignment: Text.AlignHCenter
            wrapMode: Text.WordWrap
            text: "Read PDF, EPUB, comics, XPS, images and more. Highlight, comment, sign, fill forms, redact and reorganise PDF pages — all offline with the native MuPDF engine."
            color: Ui.tint("foreground_1", 0.72)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontM
            lineHeight: 1.25
          }

          Row {
            anchors.horizontalCenter: parent.horizontalCenter
            spacing: 10
            topPadding: 4

            Button {
              objectName: "documentViewerEmptyOpenButton"
              label: "Open file"
              icon: "file"
              variant: "primary"
              tabStop: false
              takesFocus: false
              onClicked: if (frame.win) frame.win.requestOpenPicker()
            }
          }

          Text {
            anchors.horizontalCenter: parent.horizontalCenter
            topPadding: 4
            text: "Ctrl+O to open · Drop a file anywhere in this window"
            color: Ui.tint("foreground_1", 0.55)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
          }

          Column {
            objectName: "documentViewerRecentsSection"
            visible: frame.win !== null && Utils.isList(frame.win.recentFiles)
              && frame.win.recentFiles.length > 0
            width: parent.width
            topPadding: 14
            spacing: 6

            Text {
              text: "Recents"
              color: Ui.tint("foreground_1", 0.72)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontS
              font.bold: true
            }

            Column {
              objectName: "documentViewerRecentsList"
              width: parent.width
              spacing: 4

              Repeater {
                model: frame.win !== null && Utils.isList(frame.win.recentFiles)
                  ? frame.win.recentFiles : []

                delegate: Rectangle {
                  id: recentRow

                  required property string modelData
                  required property int index
                  readonly property string path: String(modelData ?? "")

                  objectName: "documentViewerRecentItem"
                  width: parent.width
                  height: 40
                  radius: RoundingPolicy.radius
                  color: recentHover.hovered ? Ui.tint("foreground_1", 0.08) : Ui.tint("foreground_1", 0.04)
                  border.width: 1
                  border.color: Ui.tint("foreground_1", 0.12)

                  Row {
                    anchors.fill: parent
                    anchors.leftMargin: 10
                    anchors.rightMargin: 10
                    spacing: 9

                    Icon {
                      anchors.verticalCenter: parent.verticalCenter
                      name: "file"
                      size: 15
                      colorKey: "accent"
                    }

                    Column {
                      anchors.verticalCenter: parent.verticalCenter
                      width: parent.width - 24
                      spacing: 1

                      ScrollLabel {
                        objectName: "documentViewerRecentNameLabel"
                        width: parent.width
                        height: implicitHeight
                        text: frame.win !== null ? frame.win._fileName(recentRow.path) : recentRow.path
                        color: Ui.solid("foreground_0")
                        fontFamily: Ui.fontFamily
                        fontSize: Ui.fontS
                        fontBold: true
                        idleElide: Text.ElideNone
                        startPauseMs: 800
                        scrolling: recentHover.hovered
                        textFormat: Text.PlainText
                      }
                      Text {
                        width: parent.width
                        text: frame.win !== null ? frame.win._displayPath(recentRow.path) : recentRow.path
                        color: Ui.tint("foreground_1", 0.58)
                        font.family: Ui.fontFamily
                        font.pixelSize: Ui.fontXs
                        elide: Text.ElideMiddle
                      }
                    }
                  }

                  MouseArea {
                    anchors.fill: parent
                    cursorShape: Qt.PointingHandCursor
                    onClicked: if (frame.win) frame.win.requestOpenPath(recentRow.path)
                  }

                  HoverHandler { id: recentHover }
                }
              }
            }
          }
        }
      }
    }
  }
}
