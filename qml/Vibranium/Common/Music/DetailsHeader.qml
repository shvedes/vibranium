pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Music 1.0

// Details-mode column header: cells mirror TrackRow's details
// columns through the controller's shared width contract, so
// header and rows align pixel-perfectly. "#" restores the loaded
// order. Columns are self-derived: the header computes which data
// columns the track list actually carries (controller.trackColumns)
// and shows exactly those - no per-page show/hide patches.
Item {
  id: headerShell

  property var adapter: null
  property alias ctrl: headerShell.adapter
  property alias controller: headerShell.adapter
  property string sortColumn: ""
  property bool sortDescending: false
  // The list this header heads; column visibility derives from it.
  property var tracks: []
  // Width of the reorder-grip lane before the thumbnail (0 = none,
  // the default). Owned-playlist lists set it so header cells keep
  // the rows' pixel alignment when grips show.
  property int gripW: 0
  signal sortRequested(string column)

  readonly property var columns: adapter !== null
    && typeof adapter.trackColumns === "function"
    ? adapter.trackColumns(headerShell.tracks, headerShell.width)
    : ({ album: false, year: false, streams: false, duration: false })
  readonly property int numW: adapter !== null ? adapter.detailsNumW : 28
  readonly property int thumbW: adapter !== null ? adapter.detailsThumbW : 40
  readonly property int albumW: adapter !== null ? adapter.detailsAlbumW : 150
  readonly property int durationW: adapter !== null ? adapter.detailsDurationW : 48
  readonly property int buttonsW: adapter !== null ? adapter.detailsButtonsW : 68
  readonly property int streamsW: adapter !== null ? adapter.detailsStreamsW : 84
  readonly property int yearW: adapter !== null ? adapter.detailsYearW : 52
  readonly property int titleW: adapter !== null
    && typeof adapter.detailsTitleWidth === "function"
    ? adapter.detailsTitleWidth(headerShell.width, headerShell.columns,
        headerShell.gripW > 0 ? headerShell.gripW + 12 : 0) : 120

  // Hairline separators between the data columns, centered in the
  // 12px gaps the Row leaves between cells. Positions walk the same
  // widths (and the same visibility rules) as the cells below, so a
  // separator always sits mid-gap between two visible columns -
  // the index/thumbnail cluster leads, then Title | Album |
  // Year | Streams | Duration as the width allows.
  readonly property var separatorXs: {
    const xs = []
    let cursor = 8 + headerShell.numW + 12
      + (headerShell.gripW > 0 ? headerShell.gripW + 12 : 0)
      + headerShell.thumbW
    xs.push(cursor + 6)
    cursor += 12 + headerShell.titleW
    if (headerShell.columns.album === true) {
      xs.push(cursor + 6)
      cursor += 12 + headerShell.albumW
    }
    if (headerShell.columns.year === true) {
      xs.push(cursor + 6)
      cursor += 12 + headerShell.yearW
    }
    if (headerShell.columns.streams === true) {
      xs.push(cursor + 6)
      cursor += 12 + headerShell.streamsW
    }
    if (headerShell.columns.duration === true)
      xs.push(cursor + 6)
    return xs
  }

  objectName: "detailsHeader"
  height: 24

  Row {
    anchors.left: parent.left
    anchors.right: parent.right
    anchors.leftMargin: 8
    anchors.rightMargin: 8
    spacing: 12

    HeaderCell {
      width: headerShell.numW
      label: "#"
      column: "index"
      onRequested: function(column) { headerShell.sortRequested(column) }
    }
    Item {
      visible: headerShell.gripW > 0
      width: headerShell.gripW
      height: 24
    }
    Item {
      width: headerShell.thumbW
      height: 24
    }
    HeaderCell {
      width: headerShell.titleW
      label: "Title"
      column: "title"
      active: headerShell.sortColumn === "title"
      descending: headerShell.sortDescending
      onRequested: function(column) { headerShell.sortRequested(column) }
    }
    HeaderCell {
      visible: headerShell.columns.album === true
      width: headerShell.albumW
      label: "Album"
      column: "album"
      active: headerShell.sortColumn === "album"
      descending: headerShell.sortDescending
      onRequested: function(column) { headerShell.sortRequested(column) }
    }
    HeaderCell {
      visible: headerShell.columns.year === true
      width: headerShell.yearW
      label: "Year"
      column: "year"
      active: headerShell.sortColumn === "year"
      descending: headerShell.sortDescending
      onRequested: function(column) { headerShell.sortRequested(column) }
    }
    HeaderCell {
      visible: headerShell.columns.streams === true
      width: headerShell.streamsW
      label: "Streams"
      column: "streams"
      active: headerShell.sortColumn === "streams"
      descending: headerShell.sortDescending
      onRequested: function(column) { headerShell.sortRequested(column) }
    }
    HeaderCell {
      visible: headerShell.columns.duration === true
      width: headerShell.durationW
      label: "Duration"
      column: "duration"
      active: headerShell.sortColumn === "duration"
      descending: headerShell.sortDescending
      onRequested: function(column) { headerShell.sortRequested(column) }
    }
    Item {
      width: headerShell.buttonsW
      height: 24
    }
  }

  Repeater {
    model: headerShell.separatorXs

    delegate: Rectangle {
      required property var modelData
      required property int index

      x: Math.round(Number(modelData ?? 0))
      y: 5
      width: 1
      height: 14
      color: Ui.tint("foreground_1", 0.16)
    }
  }

  component HeaderCell: Item {
    id: cell

    property string label: ""
    property string column: ""
    property bool active: false
    property bool descending: false
    signal requested(string column)

    height: 24

    Text {
      anchors.left: parent.left
      anchors.verticalCenter: parent.verticalCenter
      text: cell.label + (cell.active
        ? (cell.descending ? " \u2193" : " \u2191") : "")
      color: cell.active ? Ui.solid("accent")
        : Ui.tint("foreground_1", 0.6)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontS
      font.bold: cell.active
      elide: Text.ElideRight
      maximumLineCount: 1
    }
    MouseArea {
      anchors.fill: parent
      cursorShape: Qt.PointingHandCursor
      onClicked: cell.requested(cell.column)
    }
  }
}
