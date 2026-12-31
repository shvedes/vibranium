pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import "DocumentViewerGeometry.js" as Geo
import "DocumentViewerSidebarModel.js" as Model
import "DocumentViewerUtils.js" as Utils

// Sidebar "Pages" tab: thumbnail list with a gliding focus highlight,
// drag-to-reorder and the page operation footer. The sidebar root owns
// pagesModel, focus span and drag state; this component owns the visuals and
// routes every pointer action back to the window holder.
Item {
  id: pagesTab

  property var win: null
  property var sidebar: null
  property alias pagesList: pagesList
  required property var pagesModel

  clip: true

  // One focus highlight glides between page rows instead of jumping.
  // The clip container is the list viewport; the highlight itself uses
  // content-row coordinates and translates with the list scroll.
  Item {
    id: pageFocusTrack

    x: 0
    width: pagesList.width
    height: pagesList.height
    clip: true
    visible: !sidebar._dragActive

    Rectangle {
      objectName: "documentViewerPageFocusHighlight"
      width: parent.width
      height: sidebar._focusRowCount * sidebar.rowPitch - 10
      radius: 0
      color: Ui.tint("accent", 0.15)
      border.width: 1
      border.color: Ui.tint("accent", 0.45)
      y: sidebar._focusPageStart * sidebar.rowPitch + 4
      transform: Translate { y: -pagesList.contentY }

      Behavior on y {
        enabled: MotionPolicy.enabled && !sidebar._dragActive
        Glide { ms: Ui.normalMs }
      }
      Behavior on height {
        enabled: MotionPolicy.enabled && !sidebar._dragActive
        Glide { ms: Ui.normalMs }
      }
    }
  }

  ListView {
    id: pagesList
    objectName: "documentViewerPagesList"

    anchors.left: parent.left
    anchors.right: parent.right
    anchors.rightMargin: sidebar.scrollLane
    anchors.top: parent.top
    anchors.bottom: footer.top
    clip: true
    cacheBuffer: 600
    spacing: sidebar.rowSpacing
    boundsBehavior: Flickable.StopAtBounds
    model: pagesModel

    moveDisplaced: Transition {
      NumberAnimation {
        properties: "y"
        duration: 180
        easing.type: Easing.OutCubic
      }
    }

    displaced: Transition {
      NumberAnimation {
        properties: "y"
        duration: 180
        easing.type: Easing.OutCubic
      }
    }

    WheelHandler {
      acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
      onWheel: event => sidebar._scrollWheel(pagesList, event)
    }

    delegate: Item {
      id: thumbRow

      required property int index
      required property int pageNo
      readonly property bool selected: sidebar.win !== null
        && Model.isFocusPage(pageNo,
          { start: sidebar._focusPageStart, count: sidebar._focusRowCount })
      readonly property bool dragging: sidebar._dragActive && sidebar._dragPage === pageNo
      readonly property string thumbKey: sidebar.win !== null
        && sidebar.win.thumbReady[pageNo] ? String(sidebar.win.thumbReady[pageNo]) : ""
      property string shownThumbKey: ""
      property int observedLayoutRev: sidebar.win.layoutRev
      property string observedDocKey: sidebar.win.documentKey

      width: pagesList.width
      height: sidebar.rowHeight
      opacity: dragging ? 0.82 : 1.0

      onThumbKeyChanged: if (thumbKey !== "") shownThumbKey = thumbKey
      onObservedDocKeyChanged: shownThumbKey = ""
      onObservedLayoutRevChanged: sidebar.win.ensureThumbRender(pageNo)
      Component.onCompleted: {
        if (thumbKey !== "") shownThumbKey = thumbKey
        sidebar.win.ensureThumbRender(pageNo)
      }

      Rectangle {
        anchors.fill: parent
        anchors.margins: 4
        radius: RoundingPolicy.radius
        color: thumbRow.dragging ? Ui.tint("accent", 0.14)
          : (thumbHover.hovered ? Ui.tint("foreground_1", 0.06) : "transparent")
        border.width: thumbRow.dragging ? 1 : 0
        border.color: Ui.tint("accent", 0.55)

        Row {
          anchors.fill: parent
          anchors.margins: 6
          spacing: 10

          Item {
            width: 64
            height: 70
            readonly property var preview: Model.previewGeometry(
              sidebar.win !== null ? sidebar.win.pageSizes : [],
              thumbRow.pageNo,
              sidebar.win !== null ? sidebar.win.viewRotation : 0,
              Geo, 64, 70)

            Rectangle {
              objectName: "documentViewerPagePreview"
              anchors.centerIn: parent
              width: parent.preview.w
              height: parent.preview.h
              radius: 0
              color: Utils.paperColor(sidebar.win !== null && sidebar.win.invertMode)
              border.width: 1
              border.color: Ui.tint("foreground_1", 0.22)

              Image {
                anchors.fill: parent
                anchors.margins: 1
                source: thumbRow.shownThumbKey !== ""
                  ? "image://documentviewer/" + thumbRow.shownThumbKey : ""
                cache: true
                asynchronous: true
                smooth: true
                fillMode: Image.PreserveAspectFit
              }

              Text {
                anchors.centerIn: parent
                visible: thumbRow.shownThumbKey === ""
                text: String(thumbRow.pageNo + 1)
                color: Utils.mutedPageTextColor(sidebar.win !== null && sidebar.win.invertMode)
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontS
              }
            }
          }

          Column {
            anchors.verticalCenter: parent.verticalCenter
            width: parent.width - 78
            spacing: 3

            Item {
              width: parent.width
              height: pageTitleLabel.implicitHeight

              Row {
                id: pageTitleRow
                anchors.left: parent.left
                width: parent.width
                spacing: 5

                Text {
                  id: pageTitleLabel
                  anchors.verticalCenter: parent.verticalCenter
                  width: Math.min(implicitWidth,
                    pageTitleRow.width - (pageEditedMark.visible ? pageEditedMark.width + pageTitleRow.spacing : 0))
                  text: "Page " + (thumbRow.index + 1)
                  color: thumbRow.selected ? Ui.solid("accent") : Ui.solid("foreground_0")
                  font.family: Ui.fontFamily
                  font.pixelSize: Ui.fontM
                  font.bold: thumbRow.selected
                  elide: Text.ElideRight
                }

                Icon {
                  id: pageEditedMark
                  objectName: "documentViewerPageEditedMark"
                  visible: sidebar.win !== null && sidebar.win.isPageEdited(thumbRow.pageNo)
                  anchors.verticalCenter: parent.verticalCenter
                  name: "pencil"
                  size: 11
                  colorKey: "#f1ac4b"
                }
              }
            }

            Text {
              width: parent.width
              text: sidebar.win._pageSizeLabel(thumbRow.pageNo)
              color: Ui.tint("foreground_1", 0.65)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontXs
              elide: Text.ElideRight
            }
          }
        }
      }

      MouseArea {
        anchors.fill: parent
        acceptedButtons: Qt.LeftButton | Qt.RightButton
        cursorShape: Qt.PointingHandCursor

        onPressed: mouse => {
          const gp = thumbRow.mapToItem(null, mouse.x, mouse.y)
          if (mouse.button === Qt.RightButton) {
            sidebar._suppressClick = true
            if (sidebar.win) sidebar.win._openSidebarPageMenu(thumbRow.pageNo, gp.x, gp.y)
            mouse.accepted = true
            return
          }
          if (mouse.button !== Qt.LeftButton) return
          sidebar._suppressClick = false
          sidebar._dragPage = thumbRow.pageNo
          sidebar._dragRow = thumbRow.index
          sidebar._dragStartY = gp.y
          sidebar._dragActive = false
        }

        onPositionChanged: mouse => {
          if (!pressed || mouse.button !== Qt.LeftButton || sidebar._dragPage < 0) return
          const gp = thumbRow.mapToItem(null, mouse.x, mouse.y)
          if (!sidebar._dragActive) {
            if (Math.abs(gp.y - sidebar._dragStartY) < 4) return
            sidebar._dragActive = true
            sidebar._suppressClick = true
          }
          const target = sidebar._rowForGlobalY(gp.y)
          if (target >= 0 && target < pagesModel.count && target !== sidebar._dragRow) {
            const from = sidebar._dragRow
            sidebar._dragRow = target
            pagesModel.move(from, target, 1)
          }
        }

        onReleased: mouse => {
          if (mouse.button !== Qt.LeftButton) return
          if (!sidebar._dragActive) {
            sidebar._dragPage = -1
            sidebar._dragRow = -1
            return
          }
          const fromPage = sidebar._dragPage
          const to = sidebar._dragRow
          sidebar._dragActive = false
          sidebar._dragPage = -1
          sidebar._dragRow = -1
          if (sidebar.win && fromPage !== to && fromPage >= 0 && to >= 0) {
            if (sidebar.win.editableDocument) {
              sidebar.win.movePageTo(fromPage, to)
              sidebar._syncPageRoles()
              sidebar._revealCurrentPage()
            } else {
              sidebar._syncPagesModel(true)
            }
          } else {
            sidebar._syncPageRoles()
          }
        }

        onCanceled: {
          if (sidebar._dragActive) {
            sidebar._dragActive = false
            sidebar._dragPage = -1
            sidebar._dragRow = -1
            sidebar._syncPagesModel(true)
          }
        }

        onClicked: mouse => {
          if (mouse.button === Qt.LeftButton && !sidebar._suppressClick && sidebar.win)
            sidebar.win.goToPage(thumbRow.pageNo)
          sidebar._suppressClick = false
        }
      }

      HoverHandler { id: thumbHover }
    }
  }

  ScrollBar {
    objectName: "documentViewerPagesScrollBar"
    anchors.right: parent.right
    anchors.rightMargin: 8
    anchors.top: pagesList.top
    anchors.topMargin: 4
    anchors.bottom: pagesList.bottom
    anchors.bottomMargin: 4
    thickness: 3
    restingOpacity: 0.38
    flickable: pagesList
    z: 6
  }

  Rectangle {
    id: footer

    anchors.left: parent.left
    anchors.right: parent.right
    anchors.bottom: parent.bottom
    height: 38
    color: "transparent"
    border.width: 1
    border.color: Ui.mix("background_1", "foreground_1", 0.08)

    Row {
      anchors.centerIn: parent
      width: parent.width - 8
      spacing: 4

      IconButton {
        width: (parent.width - 20) / 6
        height: 28
        name: "rotate-ccw"
        tipText: "Rotate page counter-clockwise"
        tipSide: "top"
        slotSize: 27
        iconSize: 14
        flat: true
        takesFocus: false
        enabled: sidebar.win !== null && sidebar.win.editableDocument
        onClicked: if (sidebar.win) sidebar.win.rotatePageBy(-90)
      }
      IconButton {
        width: (parent.width - 20) / 6
        height: 28
        name: "rotate-cw"
        tipText: "Rotate page clockwise"
        tipSide: "top"
        slotSize: 27
        iconSize: 14
        flat: true
        takesFocus: false
        enabled: sidebar.win !== null && sidebar.win.editableDocument
        onClicked: if (sidebar.win) sidebar.win.rotatePageBy(90)
      }
      IconButton {
        width: (parent.width - 20) / 6
        height: 28
        name: "plus"
        tipText: "Insert blank page after"
        tipSide: "top"
        slotSize: 27
        iconSize: 14
        flat: true
        takesFocus: false
        enabled: sidebar.win !== null && sidebar.win.editableDocument
        onClicked: if (sidebar.win) sidebar.win.insertBlankPage()
      }
      IconButton {
        width: (parent.width - 20) / 6
        height: 28
        name: "arrow-down"
        rotation: 180
        tipText: "Move page up"
        tipSide: "top"
        slotSize: 27
        iconSize: 14
        flat: true
        takesFocus: false
        enabled: sidebar.win !== null && sidebar.win.editableDocument && sidebar.win.currentPage > 0
        onClicked: if (sidebar.win) sidebar.win.movePageBy(-1)
      }
      IconButton {
        width: (parent.width - 20) / 6
        height: 28
        name: "arrow-down"
        tipText: "Move page down"
        tipSide: "top"
        slotSize: 27
        iconSize: 14
        flat: true
        takesFocus: false
        enabled: sidebar.win !== null && sidebar.win.editableDocument
          && sidebar.win.currentPage < sidebar.win.pageCount - 1
        onClicked: if (sidebar.win) sidebar.win.movePageBy(1)
      }
      IconButton {
        width: (parent.width - 20) / 6
        height: 28
        name: "trash"
        colorKey: "red"
        tipText: "Delete current page"
        tipSide: "top"
        slotSize: 27
        iconSize: 14
        flat: true
        takesFocus: false
        enabled: sidebar.win !== null && sidebar.win.editableDocument && sidebar.win.pageCount > 1
        onClicked: if (sidebar.win) sidebar.win.deleteCurrentPage()
      }
    }
  }
}
