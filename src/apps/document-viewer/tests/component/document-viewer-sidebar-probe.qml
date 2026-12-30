pragma ComponentBehavior: Bound

import QtQml
import QtQuick
import Vibranium.Common.Ui 1.0
import DocumentViewer 1.0

// Offscreen behavioral probe for the split DocumentViewer sidebar tabs. The
// fake window is a QtObject with typed properties so QML bindings re-evaluate
// exactly as they do against DocumentViewerWindow. The probe asserts that the
// sidebar aliases still resolve, the shared focus/spread geometry follows the
// window state, pagesModel tracks pageCount, and every tab panel exposes its
// expected controls.
QtObject {
  id: probe

  property QtObject fakeWin: QtObject {
    property int pageCount: 4
    property int currentPage: 2
    property bool twoPageView: false
    property bool invertMode: false
    property bool editableDocument: true
    property string sidebarTab: "pages"
    property string documentKey: "doc-1"
    property int layoutRev: 1
    property var thumbReady: ({})
    property var pageSizes: [
      { width: 595, height: 842 },
      { width: 842, height: 595 },
      { width: 595, height: 842 },
      { width: 595, height: 842 }
    ]
    property var viewRotation: 0
    property var outlineFlat: [
      { title: "Chapter 1", depth: 0, page: 0 },
      { title: "Section 1.1", depth: 1, page: 1 }
    ]
    property int outlineHighlightIndex: 0
    property string searchQuery: "fitz"
    property bool searching: false
    property bool searchTruncated: false
    property int searchCount: 2
    property int activeMatch: 1
    property var searchMatches: [{ page: 0 }, { page: 2 }]
    property var pageOverlays: ({
      2: { widgets: [
        { name: "Given", type: "text", value: "Ada" },
        { name: "", type: "checkbox", checked: true }
      ] }
    })

    function isPageEdited(page) { return page === 1 }
    function _pageSizeLabel(page) { return "595 x 842 pt" }
    function ensureThumbRender(page) {}
    function openSidebarTab(tab) { sidebarTab = tab }
    function rotatePageBy(delta) {}
    function insertBlankPage() {}
    function movePageBy(delta) {}
    function deleteCurrentPage() {}
    function movePageTo(from, to) {}
    function goToPage(page) { currentPage = page }
    function _openSidebarPageMenu(page, x, y) {}
    function openOutlineEntry(entry, index) { currentPage = entry.page }
    function onSearchEdited(text) { searchQuery = text }
    function onSearchAccepted(text) { searchQuery = text }
    function onSearchEscape() {}
    function prevMatch() {}
    function nextMatch() {}
    function goToMatch(index) { activeMatch = index }
    function activateWidget(page, index) {}
  }

  function _find(obj, name, out) {
    if (obj.objectName === name) out.push(obj)
    for (const child of obj.children)
      _find(child, name, out)
    return out
  }

  function _count(root, name) {
    return _find(root, name, []).length
  }

  function run() {
    // Snap visual transitions so geometry assertions see their target values.
    MotionPolicy._localDebugDisabled = true
    const holder = Qt.createQmlObject('
      import QtQuick
      import DocumentViewer 1.0
      Item {
        property QtObject win: null
        DocumentViewerSidebar { anchors.fill: parent; win: parent.win }
      }
    ', probe, "sidebarProbe")
    holder.win = fakeWin
    const sidebar = holder.children[0]
    const failures = []

    if (sidebar.pagesList.count !== 4)
      failures.push("pagesModel expected 4 rows, got " + sidebar.pagesList.count)
    if (sidebar.searchInput === null || sidebar.searchInput === undefined
        || sidebar.searchInput.objectName !== "documentViewerSearchField")
      failures.push("searchInput alias does not resolve to the search field")
    if (sidebar.pagesList.objectName !== "documentViewerPagesList")
      failures.push("pagesList alias does not resolve to the pages list")

    const names = [
      "documentViewerPageFocusHighlight", "documentViewerPagesScrollBar",
      "documentViewerOutlineScrollBar", "documentViewerSearchField",
      "documentViewerSearchScrollBar", "documentViewerFieldsScrollBar"
    ]
    for (const name of names) {
      if (_count(holder, name) !== 1)
        failures.push(name + " expected 1, got " + _count(holder, name))
    }

    if (sidebar._focusPageStart !== 2 || sidebar._focusRowCount !== 1)
      failures.push("single-page focus expected 2/1, got "
        + sidebar._focusPageStart + "/" + sidebar._focusRowCount)
    const highlight = _find(holder, "documentViewerPageFocusHighlight", [])[0]
    const singleHeight = highlight.height
    fakeWin.twoPageView = true
    if (sidebar._focusPageStart !== 2 || sidebar._focusRowCount !== 2)
      failures.push("two-page focus expected 2/2, got "
        + sidebar._focusPageStart + "/" + sidebar._focusRowCount)
    if (highlight.height <= singleHeight)
      failures.push("focus highlight did not expand for a spread")
    fakeWin.twoPageView = false

    for (const tab of ["outline", "search", "fields", "pages"]) {
      fakeWin.sidebarTab = tab
      if (sidebar.pagesList.visible !== (tab === "pages"))
        failures.push("pages visible mismatch for tab " + tab)
      if (sidebar.searchInput.visible !== (tab === "search"))
        failures.push("search visible mismatch for tab " + tab)
    }

    fakeWin.pageCount = 6
    if (sidebar.pagesList.count !== 6)
      failures.push("pagesModel did not follow pageCount, got " + sidebar.pagesList.count)

    holder.destroy()
    return failures.length === 0 ? "OK" : "FAIL " + failures.join("; ")
  }
}
