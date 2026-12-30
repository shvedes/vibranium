pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// File listing viewport for the portal file picker.
//
// Extracted from FilePickerWindow.qml: the three view projections (details,
// conventional list, icons), their delegates, column headers, rubber-band
// selection surface and scrollbars. Selection, navigation and loading stay
// owned by the window and its controllers; only geometry ids are exposed so
// the window's wheel, reveal and scroll plumbing keeps working unchanged.
Item {
  id: root

  required property var picker

  readonly property Item listingAreaItem: listingArea
  readonly property Item rubberBandItem: rubberBand
  readonly property Item listViewItem: listView
  readonly property Item listGridItem: listGrid
  readonly property Item gridViewItem: gridView
  readonly property Item horizontalBarItem: horizontalBar

  component ColumnHeader: Item {
    id: column
    property string label: ""
    property string key: ""
    property int colWidth: 100
    property bool alignRight: false
    property bool resizable: false
    readonly property bool sorted: column.key !== "" && column.key === picker.prefs.sortKey
    width: column.colWidth

    Item {
      id: sortGlyphSlot

      width: column.sorted ? 20 : 0
      anchors.top: parent.top
      anchors.bottom: parent.bottom
      anchors.right: column.alignRight ? undefined : parent.right
      anchors.left: column.alignRight ? parent.left : undefined
      clip: true

      Behavior on width {
        enabled: MotionPolicy.enabled
        NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
      }

      Icon {
        anchors.centerIn: parent
        size: 11
        name: "chevron-right"
        colorKey: "foreground_1"
        rotation: picker.prefs.sortDescending ? -90 : 90
      }
    }

    Text {
      anchors.top: parent.top
      anchors.bottom: parent.bottom
      anchors.left: column.alignRight ? sortGlyphSlot.right : parent.left
      anchors.right: column.alignRight ? parent.right : sortGlyphSlot.left
      verticalAlignment: Text.AlignVCenter
      text: column.label
      color: Ui.solid("foreground_0")
      font.family: Ui.fontFamily
      font.pixelSize: picker.viewFont
      font.bold: column.sorted
      horizontalAlignment: column.alignRight ? Text.AlignRight : Text.AlignLeft
      rightPadding: column.alignRight ? 7 : 0
      elide: Text.ElideRight
      textFormat: Text.PlainText
    }
    MouseArea {
      anchors.fill: parent
      acceptedButtons: Qt.LeftButton | Qt.RightButton
      cursorShape: Qt.ArrowCursor
      onClicked: (mouse) => {
        if (mouse.button === Qt.RightButton)
          picker._openColumnsMenu(mapToItem(picker.contentItem, mouse.x, mouse.y))
        else
          picker._setSort(column.key)
      }
    }
    MouseArea {
      id: columnHandle
      visible: column.resizable
      width: 7
      anchors.right: parent.right
      anchors.top: parent.top
      anchors.bottom: parent.bottom
      cursorShape: Qt.SplitHCursor
      onPressed: (mouse) => picker._beginColumnResize(column.key,
        mapToItem(picker.contentItem, mouse.x, 0).x, column.width)
      onPositionChanged: (mouse) => {
        if (pressed) picker._moveColumnResize(mapToItem(picker.contentItem, mouse.x, 0).x)
      }
      onReleased: picker._endColumnResize()
      onCanceled: picker._endColumnResize()
    }
    Rectangle {
      width: 1
      anchors.right: parent.right
      anchors.top: parent.top
      anchors.bottom: parent.bottom
      visible: column.resizable
      color: columnHandle.containsMouse || columnHandle.pressed
        ? Ui.solid("accent") : Ui.tint("foreground_1", 0.16)
    }
  }

  component FileRow: Rectangle {
    id: row
    required property int index
    required property var modelData
    readonly property bool picked: picker._selectedLookup[modelData.path] === true
    readonly property bool abovePicked: row.picked && row.index > 0
      && picker._pathSelected(picker._viewPathAt(row.index - 1))
    readonly property bool belowPicked: row.picked
      && row.index + 1 < picker.rows.length
      && picker._pathSelected(picker._viewPathAt(row.index + 1))
    readonly property bool hiddenName: modelData.hidden === true
      || String(modelData.name).startsWith(".")
    width: picker.rowWidth
    height: picker.rowHeight
    radius: RoundingPolicy.radius
    clip: true
    color: row.picked ? Ui.tint("accent", 0.16)
      : !picker.menusOpen && rowHover.containsMouse
        ? Ui.tint("accent", 0.07)
        : row.modelData.stripe === 1 ? Ui.tint("foreground_1", 0.035) : "transparent"
    Row {
      anchors.left: parent.left
      anchors.leftMargin: Ui.s
      anchors.right: parent.right
      anchors.rightMargin: Ui.s
      anchors.verticalCenter: parent.verticalCenter
      spacing: Ui.s
      // Dot entries stay reachable but read as secondary in every mode.
      opacity: row.hiddenName ? 0.7 : 1
      FileRowArtwork {
        anchors.verticalCenter: parent.verticalCenter
        entry: row.modelData
        iconSize: picker.rowIconSize
        zoom: picker.zoom
        thumbnailsActive: row.visible
        viewMode: picker.prefs.view === "list" ? "list" : "details"
        engine: picker._backend
        kindEnabled: row.modelData.kind === "image"
          || row.modelData.kind === "video" || row.modelData.kind === "audio"
        iconName: row.modelData.icon
        iconColorKey: row.modelData.isDir ? "accent" : "foreground_1"
      }
      Text {
        width: Math.max(60, picker.nameColumnWidth)
        anchors.verticalCenter: parent.verticalCenter
        text: row.modelData.name
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: picker.viewFont
        font.italic: row.modelData.isSymlink === true
        elide: Text.ElideMiddle
        textFormat: Text.PlainText
      }
      Repeater {
        model: picker._visibleColumns
        delegate: Text {
          required property var modelData
          readonly property string colKey: String(modelData.key ?? "")
          width: picker._colW(colKey)
          anchors.verticalCenter: parent.verticalCenter
          readonly property string cellText: picker._cellText(colKey, row.modelData)
          text: cellText
          color: Ui.tint("foreground_1", 0.68)
          font.family: Ui.fontFamily
          font.pixelSize: picker.viewFont
          horizontalAlignment: cellText === "" ? Text.AlignHCenter
            : colKey === "size" ? Text.AlignRight : Text.AlignLeft
          rightPadding: cellText !== "" && colKey === "size" ? 7 : 0
          elide: cellText === "" ? Text.ElideNone
            : colKey === "type" ? Text.ElideMiddle : Text.ElideRight
          clip: true
          wrapMode: Text.NoWrap
          textFormat: Text.PlainText
        }
      }
    }
    // One outline per contiguous run of selected rows (the shared
    // FileSelectionOutline owns the run edges and the isolated border).
    FileSelectionOutline {
      selected: row.picked
      joinAbove: row.abovePicked && row.picked
      joinBelow: row.belowPicked && row.picked
    }
    MouseArea {
      id: rowHover
      anchors.fill: parent
      hoverEnabled: true
      // Left clicks, double clicks and rubber-band drags belong to the
      // full-surface rubberBand overlay; each row only owns its context
      // menu. Keeping a second left-click path here made the two surfaces
      // disagree about double clicks.
      acceptedButtons: Qt.RightButton
      onClicked: (mouse) => {
        if (mouse.button === Qt.RightButton)
          picker._openFolderMenu(row.modelData, mapToItem(picker.contentItem, mouse.x, mouse.y))
      }
    }
  }

  component CompactRow: FileListRow {
    id: compactRow
    required property int index
    required property var modelData
    readonly property bool hiddenName: modelData.hidden === true
      || String(modelData.name).startsWith(".")

    width: listGrid.cellWidth
    height: listGrid.cellHeight
    entry: compactRow.modelData
    engine: picker._backend
    iconSize: picker.rowIconSize
    fontSize: picker.viewFont
    zoom: picker.zoom
    picked: picker._selectedLookup[modelData.path] === true
    dimmed: compactRow.hiddenName
    thumbnailsActive: listGrid.visible
    kindEnabled: modelData.kind === "image"
      || modelData.kind === "video" || modelData.kind === "audio"
    iconName: modelData.icon
    iconColorKey: modelData.isDir ? "accent" : "foreground_1"
    onContextMenuAt: (x, y) => {
      picker._openFolderMenu(compactRow.modelData, compactRow.mapToItem(picker.contentItem, x, y))
    }
  }

  component GridCell: Item {
    id: cell
    required property int index
    required property var modelData
    readonly property bool picked: picker._selectedLookup[modelData.path] === true
    readonly property bool hiddenName: modelData.hidden === true
      || String(modelData.name).startsWith(".")
    readonly property real artSize: FileListLayout.artSize(picker.zoom)
    width: gridView.cellWidth
    height: gridView.cellHeight
    // The cell keeps the grid's measure; the tile inside it is inset so
    // neighbouring entries have air between them. The inset never changes
    // the cell height the grid lays out.
    Rectangle {
      id: cellBody
      anchors.fill: parent
      anchors.margins: 3
      radius: RoundingPolicy.radius
      color: cell.picked ? Ui.tint("accent", 0.16)
        : !picker.menusOpen && cellHover.containsMouse
          ? Ui.tint("accent", 0.07) : "transparent"
      border.width: cell.picked ? 1 : 0
      border.color: Ui.tint("accent", 0.5)
      Column {
        anchors.top: parent.top
        // The selection fill fills the whole cell, so the preview needs
        // its own inset or the top edge crowds the image.
        anchors.topMargin: Ui.s
        anchors.horizontalCenter: parent.horizontalCenter
        spacing: 6
        opacity: cell.hiddenName ? 0.7 : 1
        FileArtTile {
          anchors.horizontalCenter: parent.horizontalCenter
          artObjectName: "filePickerGridArt"
          thumbnailObjectName: "filePickerGridThumbnail"
          iconObjectName: "filePickerGridIcon"
          entry: cell.modelData
          artSize: cell.artSize
          zoom: picker.zoom
          engine: picker._backend
          thumbnailActive: gridView.visible
          thumbnailPriority: 1
          kindEnabled: cell.modelData.kind === "image"
            || cell.modelData.kind === "video" || cell.modelData.kind === "audio"
          iconName: cell.modelData.icon
          iconColorKey: cell.modelData.isDir ? "accent" : "foreground_1"
        }
        // The label keeps its fixed three-line slot, so a long name
        // wraps then elides on the third line instead of growing the
        // cell or pushing the next grid row around.
        Item {
          width: gridView.cellWidth - 20
          height: FileListLayout.gridLabelLineHeight(Ui.fontS, picker.zoom) * 3
          anchors.horizontalCenter: parent.horizontalCenter
          Text {
            anchors.fill: parent
            text: cell.modelData.name
            color: Ui.solid("foreground_0")
            font.family: Ui.fontFamily
            font.pixelSize: FileListLayout.gridLabelFont(Ui.fontS, picker.zoom)
            font.italic: cell.modelData.isSymlink === true
            horizontalAlignment: Text.AlignHCenter
            verticalAlignment: Text.AlignTop
            elide: Text.ElideRight
            maximumLineCount: 3
            wrapMode: Text.WrapAtWordBoundaryOrAnywhere
            textFormat: Text.PlainText
          }
        }
      }
    }
    MouseArea {
      id: cellHover
      anchors.fill: parent
      hoverEnabled: true
      // As with rows, rubberBand owns left input; the cell keeps the
      // context menu and hover state.
      acceptedButtons: Qt.RightButton
      onClicked: (mouse) => {
        if (mouse.button === Qt.RightButton)
          picker._openFolderMenu(cell.modelData, mapToItem(picker.contentItem, mouse.x, mouse.y))
      }
    }
  }

  Rectangle {
    id: listingArea

    anchors.fill: parent
    color: Ui.solid("background_0")
    clip: true

    MouseArea {
      anchors.fill: parent
      acceptedButtons: Qt.LeftButton | Qt.RightButton
      onClicked: (mouse) => {
        if (mouse.button === Qt.RightButton)
          picker._openEmptyMenu(mapToItem(picker.contentItem, mouse.x, mouse.y))
        else
          picker._focusView()
      }
    }

    Row {
      id: detailsHeader

      visible: picker.prefs.view === "details"
      anchors.left: parent.left
      anchors.top: parent.top
      anchors.leftMargin: picker.leftViewMargin + Ui.s - listView.contentX
      anchors.topMargin: 0
      width: picker.tableWidth - 2 * Ui.s
      height: picker.rowHeight
      spacing: Ui.s
      z: 4

      WheelHandler {
        acceptedModifiers: Qt.NoModifier
        onWheel: (wheel) => {
          picker._wheelScroll(wheel)
          wheel.accepted = true
        }
      }
      WheelHandler {
        acceptedModifiers: Qt.ControlModifier
        onWheel: (wheel) => {
          picker._zoomBy(wheel.angleDelta.y > 0 ? 1 : -1)
          wheel.accepted = true
        }
      }

      Item { width: Ui.s; height: 1 }
      Item { width: picker.rowIconSize; height: 1 }
      ColumnHeader {
        label: "Name"
        key: "name"
        colWidth: picker.nameColumnWidth
        height: detailsHeader.height
      }
      Repeater {
        model: picker._visibleColumns
        delegate: ColumnHeader {
          required property var modelData
          label: String(modelData.label ?? "")
          key: String(modelData.key ?? "")
          colWidth: picker._colW(key)
          height: detailsHeader.height
          alignRight: key === "size"
          resizable: true
        }
      }
    }

    MouseArea {
      id: rubberBand

      objectName: "filePickerRubberBand"
      anchors.fill: parent
      z: 2
      acceptedButtons: Qt.LeftButton
      preventStealing: true
      onPressed: (mouse) => {
        const index = picker._rowIndexAt(mouse.x, mouse.y)
        if (index >= 0) {
          picker._clickRow(index, mouse.modifiers)
          return
        }
        if (picker.prefs.view === "details" && mouse.y < listView.y) {
          mouse.accepted = false
          return
        }
        picker._rubberBegin(mouse.x, mouse.y)
      }
      onPositionChanged: (mouse) => picker._rubberMove(mouse.x, mouse.y)
      onReleased: picker._rubberEnd()
      onCanceled: picker._rubberEnd()
      onWheel: (wheel) => {
        if ((wheel.modifiers & Qt.ControlModifier) !== 0)
          picker._zoomBy(wheel.angleDelta.y > 0 ? 1 : -1)
        else
          picker._wheelScroll(wheel)
        wheel.accepted = true
      }
      onDoubleClicked: (mouse) => {
        if (mouse.button !== Qt.LeftButton) return
        const index = picker._rowIndexAt(mouse.x, mouse.y)
        if (index < 0) return
        const row = picker.rows[index]
        picker._activateRow(row)
      }
    }

    Rectangle {
      visible: picker._rubberActive
      opacity: picker.viewOpacity
      z: 5
      x: Math.min(picker._rubberStartX, picker._rubberX)
      y: Math.min(picker._rubberStartY, picker._rubberY)
      width: Math.abs(picker._rubberX - picker._rubberStartX)
      height: Math.abs(picker._rubberY - picker._rubberStartY)
      color: Ui.tint("accent", 0.1)
      border.width: 1
      border.color: Ui.tint("accent", 0.55)
    }

    ListView {
      id: listView

      visible: picker.prefs.view === "details"
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.top: detailsHeader.bottom
      anchors.bottom: parent.bottom
      anchors.leftMargin: picker.leftViewMargin
      anchors.rightMargin: picker.rightViewMargin
      anchors.topMargin: 0
      anchors.bottomMargin: picker.viewInset
      clip: true
      model: picker.viewModel
      reuseItems: false
      boundsBehavior: Flickable.StopAtBounds
      // Dragging is reserved for rubber-band selection; wheel and the
      // scrollbars remain the scrolling paths.
      interactive: false
      flickableDirection: Flickable.HorizontalAndVerticalFlick
      contentWidth: Math.max(width, picker.rowWidth)
      opacity: picker.viewOpacity
      delegate: FileRow {}
      onContentYChanged: {
        if (picker._page.hasMore && !picker._page.loading
            && contentY > contentHeight - height * 2)
          picker._loadMore()
      }
    }

    // Conventional list: each row is a small icon and its name,
    // filled down the current column and then into the next one.
    // No header and no per-item column strip; the only overflow
    // is horizontal.
    GridView {
      id: listGrid

      objectName: "filePickerListGrid"
      visible: picker.prefs.view === "list"
      anchors.fill: parent
      anchors.leftMargin: picker.leftViewMargin
      anchors.rightMargin: picker.rightViewMargin
      anchors.topMargin: picker.viewInset
      anchors.bottomMargin: picker.viewInset
      clip: true
      model: picker.viewModel
      flow: GridView.FlowTopToBottom
      cellWidth: picker.listColumnWidth
      cellHeight: picker.rowHeight
      reuseItems: false
      boundsBehavior: Flickable.StopAtBounds
      interactive: false
      opacity: picker.viewOpacity
      delegate: CompactRow {}
      onContentYChanged: {
        if (picker._page.hasMore && !picker._page.loading
            && contentY > contentHeight - height * 2)
          picker._loadMore()
      }
    }

    GridView {
      id: gridView

      visible: picker.prefs.view === "icons"
      anchors.fill: parent
      anchors.leftMargin: picker.leftViewMargin
      anchors.rightMargin: picker.rightViewMargin
      anchors.topMargin: picker.viewInset
      anchors.bottomMargin: picker.viewInset
      clip: true
      model: picker.viewModel
      cellWidth: picker.cellWidth
      cellHeight: picker.cellHeight
      reuseItems: false
      boundsBehavior: Flickable.StopAtBounds
      interactive: false
      opacity: picker.viewOpacity
      delegate: GridCell {}
      onContentYChanged: {
        if (picker._page.hasMore && !picker._page.loading
            && contentY > contentHeight - height * 2)
          picker._loadMore()
      }
    }

    Item {
      anchors.right: parent.right
      anchors.rightMargin: 1
      anchors.top: picker.prefs.view === "list" ? listGrid.top : listView.top
      anchors.topMargin: 4
      anchors.bottom: parent.bottom
      anchors.bottomMargin: 4
      width: 3
      z: 4
      opacity: picker.viewOpacity
      visible: listView.visible || listGrid.visible
      ScrollBar {
        anchors.fill: parent
        flickable: picker.prefs.view === "list" ? listGrid : listView
        thickness: 3
        restingOpacity: 0.38
      }
    }

    Item {
      anchors.right: parent.right
      anchors.rightMargin: 1
      anchors.top: parent.top
      anchors.topMargin: 4
      anchors.bottom: parent.bottom
      anchors.bottomMargin: 4
      width: 3
      z: 4
      opacity: picker.viewOpacity
      visible: gridView.visible
      ScrollBar { anchors.fill: parent; flickable: gridView; thickness: 3; restingOpacity: 0.38 }
    }

    Item {
      id: horizontalBar

      // Details rows and conventional-list columns both overflow
      // horizontally, so one hairline bar serves whichever is
      // visible, exactly as the File Manager's does.
      readonly property var targetView: picker.prefs.view === "list" ? listGrid : listView

      anchors.left: parent.left
      anchors.right: parent.right
      anchors.bottom: parent.bottom
      anchors.bottomMargin: 4
      height: 4
      z: 5
      opacity: picker.viewOpacity * (horizontalHover.containsMouse
        || horizontalHover.pressed || horizontalBar.targetView.moving ? 1 : 0)
      Behavior on opacity {
        enabled: MotionPolicy.enabled
        NumberAnimation { duration: Ui.fastMs; easing.type: Easing.InOutQuad }
      }
      visible: picker.prefs.view !== "icons"
        && horizontalBar.targetView.contentWidth > horizontalBar.targetView.width + 0.5

      Rectangle {
        anchors.fill: parent
        radius: RoundingPolicy.radius
        color: Ui.tint("foreground_1", 0.08)
      }
      Rectangle {
        id: horizontalThumb
        height: parent.height
        width: Math.max(24, horizontalBar.width * horizontalBar.targetView.width
          / Math.max(1, horizontalBar.targetView.contentWidth))
        x: Math.max(0, Math.min(horizontalBar.width - width,
          (horizontalBar.width - width) * horizontalBar.targetView.contentX
          / Math.max(1, horizontalBar.targetView.contentWidth
            - horizontalBar.targetView.width)))
        radius: RoundingPolicy.radius
        color: horizontalHover.containsMouse || horizontalHover.pressed
          ? Ui.tint("accent", 0.75) : Ui.tint("foreground_1", 0.4)
      }
      MouseArea {
        id: horizontalHover
        anchors.fill: parent
        hoverEnabled: true
        cursorShape: Qt.PointingHandCursor
        onPressed: (mouse) => picker._seekHorizontal(mouse.x)
        onPositionChanged: (mouse) => {
          if (pressed) picker._seekHorizontal(mouse.x)
        }
      }
    }

    EmptyState {
      anchors.centerIn: parent
      opacity: picker.viewOpacity
      visible: picker.rows.length === 0 && picker._streamRows === null
      iconName: picker.loadError !== "" ? "circle-alert" : "file-folder"
      text: picker.loading ? "Loading" : picker.loadError !== ""
        ? picker.loadError : "This folder is empty"
      textSize: Ui.fontS
      iconSize: 42
    }

    Text {
      anchors.left: parent.left
      anchors.leftMargin: Ui.m
      anchors.bottom: parent.bottom
      anchors.bottomMargin: Ui.s
      visible: picker.truncated || picker._page.hasMore
      opacity: picker.viewOpacity
      text: picker.truncated ? "Showing the first 250,000 entries"
        : "Showing the first 5,000 entries — scroll for more"
      color: Ui.tint("foreground_1", 0.45)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontXs
      textFormat: Text.PlainText
    }
  }
}
