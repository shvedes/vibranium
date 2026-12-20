pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Host 1.0
import Vibranium.Common.Music 1.0

// The downloads page: counted sections (active with progress,
// queued, failed, done) projected from the controller's
// downloads{} reply and kept live by downloadsChanged. Cancel is
// per active/queued job plus cancel-all; removal is a two-step
// choice (keep the file, or delete it with the entry).
Item {
  id: root

  property YtMusicController controller: null

  readonly property var flickItem: flick

  Component.onCompleted: if (root.controller !== null) root.controller.loadDownloads()

  readonly property bool nothingDownloaded: root.controller !== null
    && !root.controller.downloadsLoading
    && root.controller.activeDownloads.length === 0
    && root.controller.queuedDownloads.length === 0
    && root.controller.failedDownloads.length === 0
    && root.controller.doneDownloadsTotal === 0

  // Done-list sorting (local to this section, BrowseTrackList-style).
  property string doneSortColumn: ""
  property bool doneSortDescending: false

  function toggleDoneSort(column) {
    if (column === "index") {
      root.doneSortColumn = ""
      root.doneSortDescending = false
    } else if (root.doneSortColumn === column) {
      root.doneSortDescending = !root.doneSortDescending
    } else {
      root.doneSortColumn = column
      root.doneSortDescending = false
    }
  }

  function _trackOf(job) {
    const t = job !== null && job !== undefined ? job.track : null
    if (t !== null && t !== undefined && typeof t === "object")
      return t
    return { id: String(job?.trackId ?? ""), title: String(job?.title ?? ""),
      artist: String(job?.artist ?? ""), kind: "track" }
  }

  function _shortPath(p) {
    const s = String(p ?? "")
    const home = String(VbPaths.home ?? "").replace(/\/+$/, "")
    if (home !== "" && (s === home || s.startsWith(home + "/")))
      return "~" + s.slice(home.length)
    return s
  }

  readonly property var doneJobs: root.controller !== null
    ? root.controller.doneDownloads : []
  readonly property var doneTracksAll: root.doneJobs.map(j => root._trackOf(j))
  readonly property var doneIndexedTracks: root.doneTracksAll.map(
    (t, i) => Object.assign({}, t, { loadedIndex: i }))
  readonly property var doneSortedRows: root.controller !== null
    ? root.controller.sortTrackItems(root.doneIndexedTracks,
        root.doneSortColumn, root.doneSortDescending)
    : root.doneIndexedTracks
  readonly property var doneDisplayJobs: root.doneSortedRows.map(
    r => root.doneJobs[r.loadedIndex])
  readonly property var doneDisplayTracks: root.doneSortedRows.map(
    r => root.doneTracksAll[r.loadedIndex])
  readonly property var doneColumns: root.controller !== null
    ? root.controller.trackColumns(root.doneTracksAll, root.width) : null

  function _countsText() {
    if (root.controller === null) return ""
    const c = root.controller.downloadCounts
    return c.active + " active · " + c.queued + " queued · "
      + c.done + " done · " + c.failed + " failed"
  }

  Text {
    id: titleText

    anchors.left: parent.left
    anchors.top: parent.top
    anchors.leftMargin: 24
    anchors.topMargin: 16
    text: "Downloads"
    color: Ui.solid("foreground_0")
    font.family: Ui.fontFamily
    font.pixelSize: 22
    font.bold: true
  }

  Text {
    anchors.left: titleText.right
    anchors.leftMargin: Ui.m
    anchors.verticalCenter: titleText.verticalCenter
    text: root._countsText()
    color: Ui.tint("foreground_1", 0.55)
    font.family: Ui.fontFamily
    font.pixelSize: Ui.fontM
  }

  Row {
    anchors.right: parent.right
    anchors.rightMargin: 24
    anchors.verticalCenter: titleText.verticalCenter
    spacing: Ui.s

    Button {
      label: "Cancel all"
      visible: (root.controller?.downloadCounts.active ?? 0)
        + (root.controller?.downloadCounts.queued ?? 0) > 0
      onClicked: root.controller.cancelDownload("")
    }
    Button {
      label: "Retry failed"
      visible: (root.controller?.downloadCounts.failed ?? 0) > 0
      onClicked: root.controller.retryDownload("")
    }
    Button {
      icon: "clear"
      label: "Clear finished"
      visible: (root.controller?.downloadCounts.done ?? 0) > 0
      onClicked: root.controller.clearFinishedDownloads()
    }
  }

  WheelBoost {
    speed: 0.7
    scrollTarget: flick
  }

  Flickable {
    id: flick

    anchors.left: parent.left
    anchors.right: parent.right
    anchors.bottom: parent.bottom
    anchors.leftMargin: 24
    anchors.rightMargin: 24 + downloadsScrollBar.insetNeeded
    anchors.top: titleText.bottom
    anchors.topMargin: 12
    anchors.bottomMargin: 24
    clip: true
    interactive: false
    boundsBehavior: Flickable.StopAtBounds
    contentHeight: downloadsColumn.implicitHeight + 8

    Column {
      id: downloadsColumn

      width: parent.width
      spacing: 20

      Column {
        readonly property var batch: root.controller?.downloadBatch ?? ({})

        width: parent.width
        spacing: Ui.s
        visible: batch.running === true

        Text {
          text: (parent.batch.finished ?? 0) + "/" + (parent.batch.total ?? 0)
            + " finished · " + (parent.batch.failed ?? 0) + " failed"
          color: Ui.solid("foreground_0")
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontM
        }
        ProgressBar {
          objectName: "downloadBatchProgress"
          width: parent.width
          value: Number(parent.batch.progress ?? 0) * 100
          dimWhenEmpty: false
        }
      }

      Text {
        visible: root.controller !== null && root.controller.downloadsLoading
        text: "Loading downloads…"
        color: Ui.tint("foreground_1", 0.6)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontM
      }

      Column {
        width: parent.width
        spacing: Ui.s
        visible: root.controller !== null
          && root.controller.activeDownloads.length > 0

        Text {
          text: "Active (" + (root.controller !== null
            ? root.controller.activeDownloads.length : 0) + ")"
          color: Ui.solid("foreground_0")
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontL
          font.bold: true
        }
        Repeater {
          model: root.controller !== null ? root.controller.activeDownloads : []

          delegate: JobRow {
            sectionKind: "active"
          }
        }
      }

      Column {
        width: parent.width
        spacing: Ui.s
        visible: root.controller !== null
          && root.controller.queuedDownloads.length > 0

        Text {
          text: "Queued (" + (root.controller !== null
            ? root.controller.queuedDownloads.length : 0) + ")"
          color: Ui.solid("foreground_0")
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontL
          font.bold: true
        }
        Repeater {
          model: root.controller !== null ? root.controller.queuedDownloads : []

          delegate: JobRow {
            sectionKind: "queued"
          }
        }
      }

      Column {
        width: parent.width
        spacing: Ui.s
        visible: root.controller !== null
          && root.controller.failedDownloads.length > 0

        Text {
          text: "Failed (" + (root.controller !== null
            ? root.controller.failedDownloads.length : 0) + ")"
          color: Ui.solid("foreground_0")
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontL
          font.bold: true
        }
        Repeater {
          model: root.controller !== null ? root.controller.failedDownloads : []

          delegate: JobRow {
            sectionKind: "failed"
          }
        }
      }

      Column {
        width: parent.width
        spacing: Ui.s
        visible: root.controller !== null
          && root.controller.doneDownloadsTotal > 0

        Text {
          text: "Done (" + (root.controller !== null
            ? root.controller.doneDownloadsTotal : 0) + ")"
          color: Ui.solid("foreground_0")
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontL
          font.bold: true
        }
        DetailsHeader {
          width: parent.width
          ctrl: root.controller
          tracks: root.doneTracksAll
          sortColumn: root.doneSortColumn
          sortDescending: root.doneSortDescending
          onSortRequested: column => root.toggleDoneSort(column)
        }
        Repeater {
          model: root.doneDisplayJobs

          delegate: Item {
            id: doneRowWrap

            required property var modelData
            required property int index

            readonly property var job: doneRowWrap.modelData ?? ({})
            readonly property var trackObj: root._trackOf(doneRowWrap.job)
            readonly property string trackId: String(
              doneRowWrap.job.trackId ?? doneRowWrap.trackObj.id ?? "")
            property bool removeArmed: false

            width: parent ? parent.width : 0
            height: 52

            TrackRow {
              anchors.fill: parent
              controller: root.controller
              index: doneRowWrap.index
              modelData: doneRowWrap.trackObj
              siblings: root.doneDisplayTracks
              detailsMode: true
              downloadsMode: true
              columns: root.doneColumns
              detailSubText: root._shortPath(String(doneRowWrap.job.path ?? ""))
              sortedActive: root.doneSortColumn !== ""
              originalIndex: root.doneJobs.indexOf(doneRowWrap.job)
            }
            IconButton {
              anchors.right: parent.right
              anchors.rightMargin: 8
              anchors.verticalCenter: parent.verticalCenter
              visible: !doneRowWrap.removeArmed
              name: "trash"
              slotSize: 28
              iconSize: 16
              flat: true
              colorKey: "foreground_1"
              hoverColorKey: "red"
              takesFocus: false
              tipText: "Delete file"
              tipSide: "bottom"
              onClicked: doneRowWrap.removeArmed = true
            }
            Row {
              anchors.right: parent.right
              anchors.rightMargin: 8
              anchors.verticalCenter: parent.verticalCenter
              spacing: Ui.s
              visible: doneRowWrap.removeArmed

              Button {
                focusRing: false
                anchors.verticalCenter: parent.verticalCenter
                width: implicitWidth
                variant: "outline"
                label: "Keep file"
                onClicked: if (root.controller !== null) {
                  doneRowWrap.removeArmed = false
                  root.controller.removeDownload(doneRowWrap.trackId, false)
                }
              }
              Button {
                focusRing: false
                anchors.verticalCenter: parent.verticalCenter
                width: implicitWidth
                variant: "outline"
                danger: true
                label: "Delete file"
                onClicked: if (root.controller !== null) {
                  doneRowWrap.removeArmed = false
                  root.controller.removeDownload(doneRowWrap.trackId, true)
                }
              }
              Button {
                focusRing: false
                anchors.verticalCenter: parent.verticalCenter
                width: implicitWidth
                variant: "ghost"
                label: "Back"
                onClicked: doneRowWrap.removeArmed = false
              }
            }
          }
        }
        Button {
          focusRing: false
          width: implicitWidth
          label: "Load more"
          visible: root.controller !== null && !root.controller.downloadsLoading
            && root.controller.doneDownloads.length < root.controller.doneDownloadsTotal
          onClicked: if (root.controller !== null) root.controller.loadMoreDownloads()
        }
      }
    }
  }

  ScrollBar {
    id: downloadsScrollBar

    flickable: flick
    anchors.right: parent.right
    anchors.rightMargin: 1
    anchors.top: parent.top
    anchors.topMargin: 8
    anchors.bottom: parent.bottom
    anchors.bottomMargin: 8
    thickness: 3
  }

  EmptyState {
    anchors.centerIn: parent
    visible: root.nothingDownloaded
    iconName: "download"
    text: "Nothing downloaded yet"
  }

  component JobRow: Item {
    id: jobRow

    required property var modelData
    required property int index
    property string sectionKind: ""

    readonly property var job: jobRow.modelData !== null
      && jobRow.modelData !== undefined ? jobRow.modelData : ({})
    readonly property string trackId: String(jobRow.job.trackId ?? "")
    readonly property var patch: root.controller?.downloadChanges[jobRow.trackId] ?? ({})
    readonly property string stateText: String(jobRow.patch.state ?? jobRow.job.state ?? jobRow.sectionKind)
    readonly property real progress01: Math.max(0, Math.min(1,
      Number(jobRow.patch.progress ?? jobRow.job.progress ?? 0) || 0))
    readonly property string errorText: jobRow.job.error !== null
      && jobRow.job.error !== undefined
      && typeof jobRow.job.error === "object"
      ? String(jobRow.job.error.message ?? "") : ""
    readonly property string pathText: String(jobRow.job.path ?? "")
    // Two-step removal: armed rows trade the single Remove button
    // for the keep/delete choice instead of deleting on first click.
    property bool removeArmed: false

    width: parent ? parent.width : 0
    height: 58

    Rectangle {
      anchors.fill: parent
      color: jobRow.index % 2 === 0 ? Ui.tint("foreground_1", 0.045) : "transparent"
    }

    Column {
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.leftMargin: 8
      // The text column yields to the action row (wider while armed).
      anchors.rightMargin: actionsRow.implicitWidth + Ui.m
      anchors.verticalCenter: parent.verticalCenter
      spacing: 2

      Text {
        width: parent.width
        text: String(jobRow.job.title ?? jobRow.trackId)
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontM
        font.bold: true
        elide: Text.ElideRight
        maximumLineCount: 1
      }
      Text {
        width: parent.width
        visible: jobRow.sectionKind === "active" || jobRow.sectionKind === "queued"
        text: String(jobRow.job.artist ?? "") + (String(jobRow.job.artist ?? "") !== "" ? " · " : "")
          + jobRow.stateText
          + (jobRow.sectionKind === "active"
            ? " · " + Math.round(jobRow.progress01 * 100) + "%" : "")
        color: Ui.tint("foreground_1", 0.55)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
        elide: Text.ElideRight
        maximumLineCount: 1
      }
      Text {
        width: parent.width
        visible: jobRow.sectionKind === "failed" && jobRow.errorText !== ""
        text: jobRow.errorText
        color: Ui.solid("red")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
        elide: Text.ElideRight
        maximumLineCount: 1
      }
      Text {
        width: parent.width
        visible: jobRow.sectionKind === "done" && jobRow.pathText !== ""
        text: jobRow.pathText
        color: Ui.tint("foreground_1", 0.5)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
        elide: Text.ElideRight
        maximumLineCount: 1
      }
      ProgressBar {
        objectName: "downloadRowProgress"
        width: parent.width
        visible: jobRow.sectionKind === "active"
        value: jobRow.progress01 * 100
        dimWhenEmpty: false
      }
    }

    Row {
      id: actionsRow

      anchors.right: parent.right
      anchors.rightMargin: 8
      anchors.verticalCenter: parent.verticalCenter
      spacing: Ui.s

      Button {
        anchors.verticalCenter: parent.verticalCenter
        label: "Retry"
        visible: jobRow.sectionKind === "failed" && !jobRow.removeArmed
        onClicked: root.controller.retryDownload(jobRow.trackId)
      }
      Button {
        focusRing: false
        anchors.verticalCenter: parent.verticalCenter
        width: implicitWidth
        variant: "ghost"
        danger: true
        label: "Cancel"
        visible: jobRow.sectionKind === "active" || jobRow.sectionKind === "queued"
        onClicked: if (root.controller !== null)
          root.controller.cancelDownload(jobRow.trackId)
      }
      IconButton {
        anchors.verticalCenter: parent.verticalCenter
        visible: jobRow.sectionKind === "failed" && !jobRow.removeArmed
        name: "trash"
        slotSize: 28
        iconSize: 16
        flat: true
        colorKey: "foreground_1"
        hoverColorKey: "red"
        takesFocus: false
        tipText: "Delete"
        tipSide: "bottom"
        onClicked: jobRow.removeArmed = true
      }
      Button {
        focusRing: false
        anchors.verticalCenter: parent.verticalCenter
        width: implicitWidth
        variant: "outline"
        label: "Keep file"
        visible: jobRow.removeArmed
        onClicked: if (root.controller !== null) {
          jobRow.removeArmed = false
          root.controller.removeDownload(jobRow.trackId, false)
        }
      }
      Button {
        focusRing: false
        anchors.verticalCenter: parent.verticalCenter
        width: implicitWidth
        variant: "outline"
        danger: true
        label: "Delete file"
        visible: jobRow.removeArmed
        onClicked: if (root.controller !== null) {
          jobRow.removeArmed = false
          root.controller.removeDownload(jobRow.trackId, true)
        }
      }
      Button {
        focusRing: false
        anchors.verticalCenter: parent.verticalCenter
        width: implicitWidth
        variant: "ghost"
        label: "Back"
        visible: jobRow.removeArmed
        onClicked: jobRow.removeArmed = false
      }
    }
  }
}
