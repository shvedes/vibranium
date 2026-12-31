pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Io 1.0
import Vibranium.Common.Ui 1.0

// The File Manager status bar. It reads the focused pane summary and reports
// a focus request; the window owns the listing and selection state.
Rectangle {
  id: statusBar
  required property bool focusListingPending
  required property bool focusTrashOpen
  required property var focusRows
  required property int focusSelectedCount
  required property bool focusDirIsRemote
  required property var focusStats
  required property real focusFreeBytes
  required property string focusDirOwner
  required property bool focusFiltering
  required property bool focusSearchOpen
  required property bool focusSearching
  required property var selectedStatusParts
  required property bool loading
  required property bool splitLoading
  required property bool remotePathProbeActive

  signal focusRequested()
  objectName: "fileManagerStatusBar"

  anchors.left: parent.left
  anchors.right: parent.right
  anchors.bottom: parent.bottom
  height: 26
  color: Ui.solid("background_1")
  MouseArea {
    anchors.fill: parent
    onClicked: statusBar.focusRequested()
  }
  Divider {
    anchors.left: parent.left
    anchors.right: parent.right
    anchors.top: parent.top
  }
  Text {
    anchors.left: parent.left
    anchors.leftMargin: Ui.m
    anchors.verticalCenter: parent.verticalCenter
    visible: statusBar.focusListingPending || statusBar.focusTrashOpen
    text: statusBar.focusListingPending ? "Loading…"
      : statusBar.focusRows.length + (statusBar.focusRows.length === 1
        ? " item in the Trash" : " items in the Trash")
    color: Ui.tint("foreground_1", 0.58)
    font.family: Ui.fontFamily
    font.pixelSize: Ui.fontXs
    textFormat: Text.PlainText
  }
  Row {
    id: statusLeftRow
    visible: !statusBar.focusTrashOpen && !statusBar.focusListingPending
    anchors.left: parent.left
    anchors.leftMargin: Ui.m
    anchors.right: statusBar.focusSelectedCount > 0 ? selectedStatusModule.left : parent.right
    anchors.rightMargin: Ui.m
    anchors.verticalCenter: parent.verticalCenter
    spacing: 6
    Icon {
      objectName: "fileManagerStatusDirIcon"
      size: 12
      // A network location is a link, not a folder, but only here in the
      // status bar: rows, the sidebar and the path bar keep their own
      // file-network vocabulary.
      name: statusBar.focusDirIsRemote ? "link" : "file-folder"
      colorKey: "foreground_1"
    }
    Text {
      text: statusBar.focusStats.folders
        + (statusBar.focusStats.folders === 1 ? " folder" : " folders")
      color: Ui.tint("foreground_1", 0.58)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontXs
      textFormat: Text.PlainText
    }
    Text {
      text: "|"
      color: Ui.tint("foreground_1", 0.22)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontXs
      textFormat: Text.PlainText
    }
    Icon { size: 12; name: "file"; colorKey: "foreground_1" }
    Text {
      text: statusBar.focusStats.files
        + (statusBar.focusStats.files === 1 ? " file" : " files")
        + (statusBar.focusStats.files > 0
          ? ": " + FilePickerModel.formatSize(statusBar.focusStats.bytes) : "")
      color: Ui.tint("foreground_1", 0.58)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontXs
      textFormat: Text.PlainText
    }
    Text {
      visible: statusBar.focusFreeBytes >= 0
      text: "|"
      color: Ui.tint("foreground_1", 0.22)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontXs
      textFormat: Text.PlainText
    }
    Icon {
      visible: statusBar.focusFreeBytes >= 0
      size: 12
      name: "hard-drive"
      colorKey: "foreground_1"
    }
    Text {
      visible: statusBar.focusFreeBytes >= 0
      text: "Free space: " + FilePickerModel.formatSize(statusBar.focusFreeBytes)
      color: Ui.tint("foreground_1", 0.58)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontXs
      textFormat: Text.PlainText
    }
    Text {
      objectName: "fileManagerStatusOwnerSeparator"
      visible: statusBar.focusDirOwner !== ""
      text: "|"
      color: Ui.tint("foreground_1", 0.22)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontXs
      textFormat: Text.PlainText
    }
    Icon {
      objectName: "fileManagerStatusOwnerIcon"
      visible: statusBar.focusDirOwner !== ""
      size: 12
      name: "music-artist"
      colorKey: "foreground_1"
    }
    Text {
      objectName: "fileManagerStatusOwner"
      visible: statusBar.focusDirOwner !== ""
      text: statusBar.focusDirOwner
      color: Ui.tint("foreground_1", 0.58)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontXs
      textFormat: Text.PlainText
    }
    Text {
      visible: statusBar.focusSearchOpen
      text: "|"
      color: Ui.tint("foreground_1", 0.22)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontXs
      textFormat: Text.PlainText
    }
    Icon {
      visible: statusBar.focusSearchOpen
      size: 12
      name: "search"
      colorKey: "foreground_1"
    }
    Text {
      // Streaming hits paint before the walk ends, so the count appears
      // with the first batch instead of waiting for the final reply.
      visible: statusBar.focusSearchOpen
        && (!statusBar.focusSearching || statusBar.focusRows.length > 0)
      text: statusBar.focusRows.length
        + (statusBar.focusFiltering
          ? (statusBar.focusRows.length === 1 ? " entry" : " entries")
          : (statusBar.focusRows.length === 1 ? " result" : " results"))
      color: Ui.tint("accent", 0.75)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontXs
      textFormat: Text.PlainText
    }
  }
  Row {
    id: selectedStatusModule
    objectName: "fileManagerStatusSelection"
    readonly property real room: Math.max(0, statusBar.width
      - statusLeftRow.implicitWidth - 3 * Ui.m)
    // Right-side modules carry no leading glyph, so their text gets
    // the width that glyph and its spacing used to reserve.
    readonly property real partWidth: Math.max(0,
      (room - Math.max(0, statusBar.selectedStatusParts.length - 1) * 13)
      / Math.max(1, statusBar.selectedStatusParts.length))
    width: Math.min(room, implicitWidth)
    anchors.right: statusBar.focusSelectedCount > 0 && statusLoading.visible
      ? statusLoading.left : parent.right
    anchors.rightMargin: Ui.m
    anchors.verticalCenter: parent.verticalCenter
    spacing: 6
    clip: true
    visible: statusBar.focusSelectedCount > 0

    Repeater {
      // Selection status has at most four parts. Keep the labels
      // mounted as live byte counts change.
      model: 4
      delegate: Row {
        id: statusPart
        required property int index
        readonly property var part: statusBar.selectedStatusParts[index] ?? null
        visible: part !== null
        spacing: 6
        Text {
          objectName: statusPart.part !== null && statusPart.index > 0 && statusPart.part.target !== true
            ? "fileManagerStatusSeparator" : ""
          // The symlink target is a suffix of the filename, not a
          // second metadata column, so it gets no pipe before it.
          visible: objectName !== ""
          text: "|"
          color: Ui.tint("foreground_1", 0.22)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontXs
          textFormat: Text.PlainText
        }
        Text {
          objectName: statusPart.part === null ? "" : statusPart.part.target === true
            ? "fileManagerStatusSelectedTarget" : statusPart.index === 0 ? "fileManagerStatusSelectedLabel" : ""
          width: Math.min(implicitWidth, selectedStatusModule.partWidth)
          text: String(statusPart.part?.text ?? "")
          color: statusPart.part?.broken === true ? Ui.tint("red", 0.6)
            : statusPart.index === 0 ? Ui.tint("foreground_0", 0.78)
            : Ui.tint("foreground_1", 0.58)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontXs
          font.italic: statusPart.part?.italic === true
          horizontalAlignment: Text.AlignRight
          elide: statusPart.index === 0 || statusPart.part?.target === true
            ? Text.ElideMiddle : Text.ElideRight
          textFormat: Text.PlainText
        }
      }
    }
  }

  BusySpinner {
    id: statusLoading
    objectName: "fileManagerStatusLoading"
    anchors.right: parent.right
    anchors.rightMargin: Ui.m
    anchors.verticalCenter: parent.verticalCenter
    size: 12
    colorKey: "foreground_1"
    // Folder loads and searches both report here. The spinner keeps
    // turning while the opacity eases out, then the rotation stops only
    // once the glyph is fully invisible.
    running: opacity > 0.001
    opacity: statusBar.focusListingPending || statusBar.loading || statusBar.splitLoading
      || statusBar.focusSearching || statusBar.remotePathProbeActive ? 1 : 0
    visible: opacity > 0.001
    Behavior on opacity {
      enabled: MotionPolicy.enabled
      NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
    }
  }
}
