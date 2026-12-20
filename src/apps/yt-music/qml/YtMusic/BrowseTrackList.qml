pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Music 1.0

// A browse shelf owns its sort and selection. Its displayed order is
// also the order used when playing the shelf from one of its rows.
Column {
  id: root

  required property YtMusicController controller
  required property var tracks
  required property Flickable viewport
  property var metadata: null

  property string sortColumn: ""
  property bool sortDescending: false
  property int selectedIndex: -1

  // Keep the loaded index through sorting so duplicate tracks retain
  // individual row identity without making a second copy of every track.
  readonly property var displayTracks: root.metadata === null ? root.tracks
    : root.tracks.map(track => root.withMetadata(track))
  readonly property var sortedOrder: root.controller !== null
    ? root.controller.trackOrder(root.displayTracks, root.sortColumn, root.sortDescending)
    : Array.from({ length: root.displayTracks.length }, (_, index) => index)
  readonly property var sortedTracks: root.sortColumn === "" ? root.displayTracks
    : root.sortedOrder.map(index => root.displayTracks[index])
  // Playback siblings exclude in-place hidden rows; the delegate
  // model itself is untouched (hidden rows collapse in their slot).
  readonly property var visibleSortedTracks: root.controller !== null
    ? root.controller.visibleItems(root.sortedTracks) : root.sortedTracks
  // Column set computed once for the whole list (rows/header read
  // it; deriving per row would be O(n^2) on resident lists).
  readonly property var listColumns: root.controller !== null
    ? root.controller.trackColumns(root.displayTracks, root.width) : null

  spacing: Ui.m
  visible: root.tracks.length > 0

  onTracksChanged: root.selectedIndex = -1

  function withMetadata(track) {
    const facts = root.metadata[track.id]
    if (!facts)
      return track
    const merged = Object.assign({}, track)
    const sameRelease = !track.albumId || !facts.albumId || track.albumId === facts.albumId
    if (sameRelease && !track.album && facts.album) {
      merged.album = facts.album
      merged.albumId = track.albumId || facts.albumId
    } else if (!track.albumId && track.album === facts.album && facts.albumId) {
      merged.albumId = facts.albumId
    }
    if (sameRelease && !(Number(track.year) > 0) && Number(facts.year) > 0)
      merged.year = facts.year
    if (!(Number(track.durationSec) > 0) && Number(facts.durationSec) > 0)
      merged.durationSec = facts.durationSec
    return merged
  }

  function toggleSort(column) {
    if (column === "index") {
      root.sortColumn = ""
      root.sortDescending = false
    } else if (root.sortColumn === column) {
      root.sortDescending = !root.sortDescending
    } else {
      root.sortColumn = column
      root.sortDescending = false
    }
  }

  DetailsHeader {
    width: root.width
    ctrl: root.controller
    tracks: root.displayTracks
    sortColumn: root.sortColumn
    sortDescending: root.sortDescending
    onSortRequested: column => root.toggleSort(column)
  }

  Column {
    id: rows

    width: root.width
    spacing: 0
    // Measure against the content item so scrolling does not invalidate
    // the ancestor geometry of every track list.
    readonly property real topInContent: {
      const content = root.viewport.contentItem
      let offset = 0
      for (let item = rows; item !== null && item !== content; item = item.parent)
        offset += item.y
      return offset
    }
    readonly property real viewportTop: root.viewport.contentY - rows.topInContent
    property bool positioned: false
    onPositioningComplete: positioned = true

    Repeater {
      model: root.sortedOrder
      onModelChanged: rows.positioned = false

      delegate: Item {
        id: slot

        required property int modelData
        required property int index

        readonly property int loadedIndex: slot.modelData
        readonly property var track: root.displayTracks[slot.loadedIndex]
        readonly property bool hiddenItem: root.controller !== null
          && root.controller.isItemHidden(slot.track)

        width: root.width
        height: slot.hiddenItem ? 0
          : (String(slot.track?.itemType ?? "") === "episode"
              || String(slot.track?.videoType ?? "") === "episode"
              ? 84 : 52)
        visible: !slot.hiddenItem
        clip: true
        opacity: slot.hiddenItem ? 0 : 1

        Loader {
          anchors.fill: parent
          active: rows.positioned && !slot.hiddenItem
            && slot.y + slot.height >= rows.viewportTop - 240
            && slot.y <= rows.viewportTop + root.viewport.height + 240

          sourceComponent: TrackRow {
            controller: root.controller
            siblings: root.visibleSortedTracks
            modelData: slot.track
            index: slot.index
            detailsMode: true
            columns: root.listColumns
            sortedActive: root.sortColumn !== ""
            originalIndex: slot.loadedIndex
            selected: root.selectedIndex === slot.loadedIndex
            onSelectRequested: root.selectedIndex = slot.loadedIndex
          }
        }
      }
    }
  }
}
