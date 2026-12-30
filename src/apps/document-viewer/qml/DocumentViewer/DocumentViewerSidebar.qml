pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import "DocumentViewerSidebarModel.js" as Model

// Left sidebar shell: tab header, shared scroll/focus/drag state and the four
// tab panels. The window holder is the single owner of sidebarTab, currentPage,
// pageCount and all document data; this component owns only presentation state
// (pagesModel ordering, drag session, scroll animation) and releases it with
// the Loader that hosts the sidebar.
Rectangle {
  id: sidebar

  property var win: null
  property alias searchInput: searchTab.searchInput
  property alias pagesList: pagesTab.pagesList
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

  readonly property var _focusSpan:
    Model.focusSpan(sidebar.win ? sidebar.win.currentPage : 0,
      sidebar.win ? sidebar.win.pageCount : 0,
      sidebar.win ? sidebar.win.twoPageView === true : false)
  readonly property int _focusPageStart: sidebar._focusSpan.start
  readonly property int _focusRowCount: sidebar._focusSpan.count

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
    return Model.rowAtGlobalY(pagesList.count, sidebar.rowPitch,
      pagesList.contentY, pagesList.mapToItem(null, 0, 0).y, globalY)
  }

  function _scrollWheel(list, event) {
    if (Model.wheelDelta(event) === 0) return
    event.accepted = true
    const step = Model.scrollStep(list, event, sidebar.listScrollAnim.running,
      sidebar._listScrollTo, sidebar._listScrollTarget)
    if (step === null) return
    sidebar.listScrollAnim.stop()
    sidebar._listScrollTarget = list
    sidebar._listScrollTo = step.to
    sidebar.listScrollAnim.target = list
    sidebar.listScrollAnim.property = "contentY"
    sidebar.listScrollAnim.from = step.from
    sidebar.listScrollAnim.to = step.to
    sidebar.listScrollAnim.restart()
  }

  property NumberAnimation listScrollAnim: NumberAnimation {
    duration: 110
    easing.type: Easing.OutCubic
    onFinished: sidebar._listScrollTarget = null
  }

  function _isFocusPage(pageNo) {
    return Model.isFocusPage(pageNo,
      { start: sidebar._focusPageStart, count: sidebar._focusRowCount })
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

  onWinChanged: sidebar._syncPagesModel(true)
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

  DocumentViewerSidebarPages {
    id: pagesTab

    anchors.left: parent.left
    anchors.right: parent.right
    anchors.top: header.bottom
    anchors.bottom: parent.bottom
    visible: sidebar.win !== null && sidebar.win.sidebarTab === "pages"
    win: sidebar.win
    sidebar: sidebar
    pagesModel: pagesModel
  }

  DocumentViewerSidebarOutline {
    id: outlineTab

    anchors.fill: parent
    anchors.topMargin: header.height
    visible: sidebar.win !== null && sidebar.win.sidebarTab === "outline"
    win: sidebar.win
    sidebar: sidebar
  }

  DocumentViewerSidebarSearch {
    id: searchTab

    anchors.fill: parent
    anchors.topMargin: header.height
    visible: sidebar.win !== null && sidebar.win.sidebarTab === "search"
    win: sidebar.win
    sidebar: sidebar
  }

  DocumentViewerSidebarFields {
    id: fieldsTab

    anchors.fill: parent
    anchors.topMargin: header.height
    visible: sidebar.win !== null && sidebar.win.sidebarTab === "fields"
    win: sidebar.win
    sidebar: sidebar
  }
}
