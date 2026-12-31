pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// The shared bookmark list: reorderable folder rows with the star-to-remove
// affordance, used by the File Manager sidebar and the File Picker. Row
// activation/navigation stays with the caller through signals; settle
// state for animated insert/remove arrives as plain path properties.
// Rows are declared through the column's rowContent path, so the shared
// engine owns the row slots, the shift animation and the insertion line;
// this type owns only the row artwork and the public drag forwarding.
FileSidebarReorderColumn {
  id: column

  property string currentPath: ""
  property string removePath: ""
  property string newPath: ""
  property string rowRole: ""
  property bool bookmarksReady: true
  property Item hostItem: null
  property bool suppressed: false

  signal activated(string path)
  signal middleClicked(string path)
  signal contextMenu(var row, point p)
  signal starClicked(string path)

  rowHeight: 30
  rowGap: 1
  emptyHeight: 34
  collapseCheck: row => column.removePath !== ""
    && column.removePath === String(row?.path ?? "")

  // The declarative wrapper for a row (its slot geometry), for callers
  // hit-testing the bookmark slots; see ReorderableColumn.rowWrapper.
  function rowItem(index) { return column.rowWrapper(index) }

  rowContent: Component {
    Item {
      id: bookmarkRow

      property int rowIndex: -1
      property var rowData: ({})

      anchors.fill: parent

      FileSidebarRow {
        width: parent.width
        rowRole: column.rowRole
        hostItem: column.hostItem
        suppressed: column.suppressed
        iconName: "file-folder"
        iconColorKey: "foreground_1"
        bookmarkStar: true
        label: String(bookmarkRow.rowData?.label ?? "") !== ""
          ? String(bookmarkRow.rowData?.label ?? "")
          : String(bookmarkRow.rowData?.path ?? "").replace(/\/+$/, "")
            .split("/").pop()
        path: String(bookmarkRow.rowData?.path ?? "")
        active: column.currentPath !== ""
          && column.currentPath === bookmarkRow.rowData?.path
        settleInsert: column.newPath !== ""
          && column.newPath === bookmarkRow.rowData?.path
        settleRemove: column.removePath !== ""
          && column.removePath === bookmarkRow.rowData?.path
        reorderable: true
        reorderIndex: bookmarkRow.rowIndex
        onActivated: column.activated(bookmarkRow.rowData?.path)
        onMiddleClicked: column.middleClicked(bookmarkRow.rowData?.path)
        onContextMenu: (point) => column.contextMenu(bookmarkRow.rowData, point)
        onBookmarkStarClicked: column.starClicked(bookmarkRow.rowData?.path)
        onReorderBegin: (at, sceneY) => column.beginDrag(at, sceneY)
        onReorderDrag: (at, sceneY) => column.updateDrag(sceneY)
        onReorderDrop: (at, sceneY) => {
          column.updateDrag(sceneY)
          column.endDrag()
        }
        onReorderCancel: column.cancelDrag()
      }
    }
  }

  Item {
    visible: column.rows.length === 0
    width: parent.width
    height: 34
    Text {
      anchors.left: parent.left
      anchors.leftMargin: Ui.s
      anchors.verticalCenter: parent.verticalCenter
      text: column.bookmarksReady ? "No bookmarks" : "Reading bookmarks..."
      color: Ui.tint("foreground_1", 0.45)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontXs
      textFormat: Text.PlainText
    }
  }
}
