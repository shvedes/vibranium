pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import "DocumentViewerGeometry.js" as Geo
import "DocumentViewerUtils.js" as Utils

// Left sidebar: page thumbnails with page operations, document outline,
// search results and the current page's form fields.
Rectangle {
  id: sidebar

  property var win: null
  property alias searchInput: searchField
  property alias pagesList: pagesList
  property Item _listScrollTarget: null
  property real _listScrollTo: 0
  readonly property real scrollLane: 14
  readonly property real rowHeight: 92
  readonly property real rowSpacing: 2
  readonly property real rowPitch: sidebar.rowHeight + sidebar.rowSpacing
  property int _dragPage: -1
  property int _dragRow: -1
  property int _dragStartY: 0
  property bool _dragActive: false
  property bool _suppressClick: false

  ListModel { id: pagesModel }

  function _syncPageRoles() {
    for (let i = 0; i < pagesModel.count; i++)
      pagesModel.setProperty(i, "pageNo", i)
  }

  function _syncPagesModel(force) {
    const n = sidebar.win !== null ? Math.max(0, Number(sidebar.win.pageCount) || 0) : 0
    if (!force && pagesModel.count === n) {
      sidebar._syncPageRoles()
      return
    }
    pagesModel.clear()
    for (let i = 0; i < n; i++) pagesModel.append({ pageNo: i })
  }

  function _rowForGlobalY(globalY) {
    if (pagesList.count <= 0) return -1
    const top = pagesList.mapToItem(null, 0, 0).y
    const cy = pagesList.contentY + (Number(globalY) - top)
    return Math.max(0, Math.min(pagesList.count - 1, Math.floor(cy / sidebar.rowPitch)))
  }

  function _scrollWheel(list, event) {
    if (list === null || list === undefined) return
    const px = Number(event.pixelDelta.y) || 0
    const ag = Number(event.angleDelta.y) || 0
    if (px === 0 && ag === 0) return
    const delta = px !== 0 ? px * 9.6 : ag * 5.7
    const maxY = Math.max(0, list.contentHeight - list.height)
    const base = (sidebar.listScrollAnim.running
      && sidebar._listScrollTarget === list) ? sidebar._listScrollTo : list.contentY
    const target = Math.max(0, Math.min(maxY, base - delta))
    if (Math.abs(target - base) > 0.01) {
      sidebar.listScrollAnim.stop()
      sidebar._listScrollTarget = list
      sidebar._listScrollTo = target
      sidebar.listScrollAnim.target = list
      sidebar.listScrollAnim.property = "contentY"
      sidebar.listScrollAnim.from = list.contentY
      sidebar.listScrollAnim.to = target
      sidebar.listScrollAnim.restart()
    }
    event.accepted = true
  }

  property NumberAnimation listScrollAnim: NumberAnimation {
    duration: 110
    easing.type: Easing.OutCubic
    onFinished: sidebar._listScrollTarget = null
  }

  // In two-page view the focused entry is the whole spread: the highlight
  // covers both page rows of the pair containing the current page.
  readonly property int _focusPageStart: {
    if (sidebar.win === null || sidebar.win === undefined) return 0
    const p = Math.max(0, Number(sidebar.win.currentPage) || 0)
    return sidebar.win.twoPageView === true ? p - (p % 2) : p
  }
  readonly property int _focusRowCount: {
    if (sidebar.win === null || sidebar.win === undefined) return 1
    if (sidebar.win.twoPageView !== true) return 1
    return sidebar._focusPageStart + 1 < (Number(sidebar.win.pageCount) || 0) ? 2 : 1
  }

  function _isFocusPage(pageNo) {
    if (sidebar.win === null || sidebar.win === undefined) return false
    const p = Number(pageNo)
    return p >= sidebar._focusPageStart
      && p < sidebar._focusPageStart + sidebar._focusRowCount
  }

  function _revealCurrentPage() {
    if (sidebar.win === null || pagesList.count <= 0) return
    const p = Math.max(0, Math.min(pagesList.count - 1, sidebar._focusPageStart))
    pagesList.positionViewAtIndex(p, ListView.Contain)
  }

  Connections {
    target: sidebar.win
    function onCurrentPageChanged() { sidebar._revealCurrentPage() }
    function onTwoPageViewChanged() {
      if (sidebar.win !== null && sidebar.win.sidebarTab === "pages")
        sidebar._revealCurrentPage()
    }
    function onSidebarTabChanged() {
      if (sidebar.win !== null && sidebar.win.sidebarTab === "pages")
        sidebar._revealCurrentPage()
    }
    function onPageCountChanged() {
      sidebar._syncPagesModel(true)
      sidebar._revealCurrentPage()
    }
  }

  Component.onCompleted: sidebar._syncPagesModel(true)

  width: 256
  color: Ui.solid("background_1")
  border.width: 1
  border.color: Ui.mix("background_1", "foreground_1", 0.08)

  MouseArea {
    anchors.fill: parent
    acceptedButtons: Qt.AllButtons
    onWheel: wheel => wheel.accepted = true
  }

  Rectangle {
    id: header

    anchors.left: parent.left
    anchors.right: parent.right
    anchors.top: parent.top
    height: 38
    color: "transparent"
    border.width: 1
    border.color: Ui.mix("background_1", "foreground_1", 0.08)

    Row {
      anchors.fill: parent
      anchors.margins: 4
      spacing: 2

      Repeater {
        model: [
          { id: "pages", icon: "images", tip: "Pages" },
          { id: "outline", icon: "list", tip: "Outline" },
          { id: "search", icon: "search", tip: "Search" },
          { id: "fields", icon: "text-input", tip: "Form fields" }
        ]
        delegate: IconButton {
          required property var modelData
          width: (parent.width - 3 * parent.spacing) / 4
          height: parent.height
          name: modelData.icon
          tipText: modelData.tip
          tipSide: "bottom"
          slotSize: 27
          iconSize: 14
          flat: true
          takesFocus: false
          selected: sidebar.win !== null && sidebar.win.sidebarTab === modelData.id
          onClicked: if (sidebar.win) sidebar.win.openSidebarTab(modelData.id)
        }
      }
    }
  }

  // ---------------------------------------------------------------- pages

  Item {
    id: pagesPage

    anchors.left: parent.left
    anchors.right: parent.right
    anchors.top: header.bottom
    anchors.bottom: parent.bottom
    visible: sidebar.win !== null && sidebar.win.sidebarTab === "pages"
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
        readonly property bool selected: sidebar._isFocusPage(pageNo)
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
              readonly property var previewDims: {
                const sizes = sidebar.win !== null ? sidebar.win.pageSizes : []
                const ps = thumbRow.pageNo >= 0 && thumbRow.pageNo < sizes.length && sizes[thumbRow.pageNo]
                  ? sizes[thumbRow.pageNo] : { width: 595, height: 842 }
                return Geo.rotatedDims(Number(ps.width) || 595, Number(ps.height) || 842,
                  sidebar.win !== null ? sidebar.win.viewRotation : 0)
              }
              readonly property real aspect: previewDims[1] > 0
                ? previewDims[0] / previewDims[1] : 0.75
              readonly property real previewW: aspect >= 64 / 70 ? 64 : Math.max(1, 70 * aspect)
              readonly property real previewH: aspect >= 64 / 70 ? Math.max(1, 64 / aspect) : 70

              Rectangle {
                objectName: "documentViewerPagePreview"
                anchors.centerIn: parent
                width: parent.previewW
                height: parent.previewH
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

  // ---------------------------------------------------------------- outline

  Item {
    id: outlinePage

    anchors.fill: parent
    anchors.topMargin: header.height
    visible: sidebar.win !== null && sidebar.win.sidebarTab === "outline"

    ListView {
      id: outlineList

      anchors.fill: parent
      anchors.leftMargin: 4
      anchors.topMargin: 4
      anchors.bottomMargin: 4
      anchors.rightMargin: 4 + sidebar.scrollLane
      clip: true
      cacheBuffer: 400
      spacing: 1
      boundsBehavior: Flickable.StopAtBounds
      model: sidebar.win !== null ? sidebar.win.outlineFlat : []

      WheelHandler {
        acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
        onWheel: event => sidebar._scrollWheel(outlineList, event)
      }

      delegate: Item {
        id: outlineRow

        required property var modelData
        required property int index

        width: ListView.view.width
        height: 34

        readonly property bool highlighted: sidebar.win !== null
          && sidebar.win.outlineHighlightIndex === outlineRow.index

        Rectangle {
          anchors.fill: parent
          radius: RoundingPolicy.radius
          color: outlineHover.hovered ? Ui.tint("foreground_1", 0.07)
            : (outlineRow.highlighted ? Ui.tint("accent", 0.10) : "transparent")
        }

        Text {
          anchors.left: parent.left
          anchors.leftMargin: 10 + Math.min(8, Number(outlineRow.modelData.depth) || 0) * 13
          anchors.right: parent.right
          anchors.rightMargin: 8
          anchors.verticalCenter: parent.verticalCenter
          text: outlineRow.modelData.title
          color: outlineRow.highlighted
            ? Ui.solid("accent") : Ui.solid("foreground_0")
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontS
          elide: Text.ElideRight
        }

        MouseArea {
          anchors.fill: parent
          cursorShape: Qt.PointingHandCursor
          onClicked: sidebar.win.openOutlineEntry(outlineRow.modelData, outlineRow.index)
        }

        HoverHandler { id: outlineHover }
      }
    }

    ScrollBar {
      objectName: "documentViewerOutlineScrollBar"
      anchors.right: parent.right
      anchors.rightMargin: 8
      anchors.top: outlineList.top
      anchors.topMargin: 4
      anchors.bottom: outlineList.bottom
      anchors.bottomMargin: 4
      thickness: 3
      restingOpacity: 0.38
      flickable: outlineList
      z: 6
    }

    Text {
      anchors.centerIn: parent
      visible: sidebar.win !== null && sidebar.win.outlineFlat.length === 0
      text: "No outline in this document"
      color: Ui.tint("foreground_1", 0.6)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontS
    }
  }

  // ---------------------------------------------------------------- search

  Item {
    id: searchPage

    anchors.fill: parent
    anchors.topMargin: header.height
    visible: sidebar.win !== null && sidebar.win.sidebarTab === "search"

    InputField {
      id: searchField
      objectName: "documentViewerSearchField"

      anchors.left: parent.left
      anchors.right: parent.right
      anchors.top: parent.top
      anchors.margins: 8
      height: 32
      placeholder: "Search document"
      inputRole: "search"
      emacsKeys: false
      clearable: true
      value: sidebar.win !== null ? sidebar.win.searchQuery : ""
      onEdited: text => { if (sidebar.win) sidebar.win.onSearchEdited(text) }
      onAccepted: text => { if (sidebar.win) sidebar.win.onSearchAccepted(text) }
      onEscaped: if (sidebar.win) sidebar.win.onSearchEscape()
    }

    Row {
      id: searchStatusRow

      anchors.left: parent.left
      anchors.right: parent.right
      anchors.top: searchField.bottom
      anchors.leftMargin: 10
      anchors.rightMargin: 6
      height: 30
      spacing: 4

      Text {
        anchors.verticalCenter: parent.verticalCenter
        width: parent.width - 64
        elide: Text.ElideRight
        text: {
          if (sidebar.win === null) return ""
          if (sidebar.win.searching) return "Searching"
          if (sidebar.win.searchMatches.length > 0) {
            const extra = sidebar.win.searchTruncated ? "+" : ""
            const active = sidebar.win.activeMatch >= 0
              ? " · " + (sidebar.win.activeMatch + 1) : ""
            return sidebar.win.searchCount + extra + " matches" + active
          }
          return String(sidebar.win.searchQuery).trim() !== "" ? "No matches" : "Search this document"
        }
        color: Ui.tint("foreground_1", 0.72)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
      }

      IconButton {
        name: "chevron-left"
        tipText: "Previous match"
        tipSide: "top"
        slotSize: 26
        iconSize: 13
        flat: true
        takesFocus: false
        enabled: sidebar.win !== null && sidebar.win.searchMatches.length > 0
        onClicked: if (sidebar.win) sidebar.win.prevMatch()
      }
      IconButton {
        name: "chevron-right"
        tipText: "Next match"
        tipSide: "top"
        slotSize: 26
        iconSize: 13
        flat: true
        takesFocus: false
        enabled: sidebar.win !== null && sidebar.win.searchMatches.length > 0
        onClicked: if (sidebar.win) sidebar.win.nextMatch()
      }
    }

    ListView {
      id: searchList

      anchors.left: parent.left
      anchors.right: parent.right
      anchors.top: searchStatusRow.bottom
      anchors.bottom: parent.bottom
      anchors.leftMargin: 6
      anchors.bottomMargin: 6
      anchors.rightMargin: 6 + sidebar.scrollLane
      anchors.topMargin: 2
      clip: true
      cacheBuffer: 400
      spacing: 2
      boundsBehavior: Flickable.StopAtBounds
      model: sidebar.win !== null ? sidebar.win.searchMatches : []

      WheelHandler {
        acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
        onWheel: event => sidebar._scrollWheel(searchList, event)
      }

      delegate: Item {
        id: matchRow

        required property var modelData
        required property int index
        readonly property bool active: sidebar.win.activeMatch === index

        width: searchList.width
        height: 34

        Rectangle {
          anchors.fill: parent
          radius: RoundingPolicy.radius
          color: matchRow.active ? Ui.tint("accent", 0.16)
            : (matchHover.hovered ? Ui.tint("foreground_1", 0.06) : "transparent")
          border.width: matchRow.active ? 1 : 0
          border.color: Ui.tint("accent", 0.45)
        }

        Row {
          anchors.left: parent.left
          anchors.leftMargin: 10
          anchors.right: parent.right
          anchors.rightMargin: 8
          anchors.verticalCenter: parent.verticalCenter
          spacing: 8

          Rectangle {
            anchors.verticalCenter: parent.verticalCenter
            width: 42
            height: 20
            radius: 0
            color: Ui.tint("accent", 0.14)
            Text {
              anchors.centerIn: parent
              text: "p. " + (Number(matchRow.modelData.page) + 1)
              color: Ui.solid("accent")
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontXs
            }
          }

          Text {
            anchors.verticalCenter: parent.verticalCenter
            width: parent.width - 60
            text: "Match " + (matchRow.index + 1)
            color: Ui.solid("foreground_0")
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
            elide: Text.ElideRight
          }
        }

        MouseArea {
          anchors.fill: parent
          cursorShape: Qt.PointingHandCursor
          onClicked: sidebar.win.goToMatch(matchRow.index)
        }

        HoverHandler { id: matchHover }
      }
    }

    ScrollBar {
      objectName: "documentViewerSearchScrollBar"
      anchors.right: parent.right
      anchors.rightMargin: 8
      anchors.top: searchList.top
      anchors.topMargin: 2
      anchors.bottom: searchList.bottom
      anchors.bottomMargin: 2
      thickness: 3
      restingOpacity: 0.38
      flickable: searchList
      z: 6
    }
  }

  // ---------------------------------------------------------------- fields

  Item {
    id: fieldsPage

    anchors.fill: parent
    anchors.topMargin: header.height
    visible: sidebar.win !== null && sidebar.win.sidebarTab === "fields"

    Text {
      id: fieldsHeader

      anchors.left: parent.left
      anchors.right: parent.right
      anchors.top: parent.top
      anchors.margins: 10
      text: sidebar.win !== null
        ? "Form fields on page " + (sidebar.win.currentPage + 1) : ""
      color: Ui.tint("foreground_1", 0.72)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontS
    }

    ListView {
      id: fieldsList

      anchors.left: parent.left
      anchors.right: parent.right
      anchors.top: fieldsHeader.bottom
      anchors.bottom: parent.bottom
      anchors.leftMargin: 6
      anchors.bottomMargin: 6
      anchors.rightMargin: 6 + sidebar.scrollLane
      clip: true
      cacheBuffer: 400
      spacing: 2
      boundsBehavior: Flickable.StopAtBounds
      model: {
        if (sidebar.win === null) return []
        const ov = sidebar.win.pageOverlays[sidebar.win.currentPage]
        if (ov === undefined || ov === null || ov.widgets === undefined || ov.widgets === null || typeof ov.widgets.length !== "number") return []
        return Array.prototype.slice.call(ov.widgets)
      }

      WheelHandler {
        acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
        onWheel: event => sidebar._scrollWheel(fieldsList, event)
      }

      delegate: Item {
        id: fieldRow

        required property var modelData
        required property int index

        width: ListView.view.width
        height: 38

        Rectangle {
          anchors.fill: parent
          radius: RoundingPolicy.radius
          color: fieldHover.hovered ? Ui.tint("foreground_1", 0.07) : "transparent"
          border.width: 1
          border.color: Ui.tint("foreground_1", 0.1)
        }

        Row {
          anchors.left: parent.left
          anchors.leftMargin: 8
          anchors.right: parent.right
          anchors.rightMargin: 8
          anchors.verticalCenter: parent.verticalCenter
          spacing: 8

          Icon {
            name: "text-input"
            size: 14
            colorKey: fieldRow.modelData.readonly ? "foreground_1" : "accent"
            anchors.verticalCenter: parent.verticalCenter
          }

          Column {
            anchors.verticalCenter: parent.verticalCenter
            width: parent.width - 26
            spacing: 1

            Text {
              width: parent.width
              text: {
                const w = fieldRow.modelData
                const name = String(w.name ?? "")
                return name !== "" ? name : ("Unnamed " + String(w.type ?? "field"))
              }
              color: Ui.solid("foreground_0")
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontS
              elide: Text.ElideRight
            }

            Text {
              width: parent.width
              text: {
                const w = fieldRow.modelData
                if (w.readonly === true) return "Read-only · " + String(w.type ?? "")
                if (w.checked === true) return "Checked"
                const v = String(w.value ?? "")
                return v !== "" ? v : String(w.type ?? "field")
              }
              color: Ui.tint("foreground_1", 0.62)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontXs
              elide: Text.ElideRight
            }
          }
        }

        MouseArea {
          anchors.fill: parent
          cursorShape: Qt.PointingHandCursor
          onClicked: sidebar.win.activateWidget(sidebar.win.currentPage, fieldRow.index)
        }

        HoverHandler { id: fieldHover }
      }

      ScrollBar {
        objectName: "documentViewerFieldsScrollBar"
        anchors.right: parent.right
        anchors.rightMargin: 8
        anchors.top: fieldsList.top
        anchors.topMargin: 2
        anchors.bottom: fieldsList.bottom
        anchors.bottomMargin: 2
        thickness: 3
        restingOpacity: 0.38
        flickable: fieldsList
        z: 6
      }

      Text {
        anchors.centerIn: parent
        width: parent.width - 24
        horizontalAlignment: Text.AlignHCenter
        wrapMode: Text.WordWrap
        visible: sidebar.win !== null && fieldsList.count === 0
        text: "No form fields on this page.\nClick an editable field on the page to fill it in."
        color: Ui.tint("foreground_1", 0.6)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
      }
    }
  }
}
