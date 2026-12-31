pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Io 1.0

// Detail preview pane for the portal file picker.
//
// Extracted from FilePickerWindow.qml: the thumbnail/video surface, name,
// size, type, symlink target, media-info rows and text excerpt for the
// selected row. Preview text and media info stay owned by the window's
// generation-guarded probes; this component only renders them.
Item {
  id: root

  required property var picker

  width: picker._previewRequested && !picker.compactLayout ? 256 : 0

  Behavior on width {
    enabled: MotionPolicy.enabled
    NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
  }

  Divider {
    anchors.left: parent.left
    anchors.top: parent.top
    anchors.bottom: parent.bottom
    width: 1
    visible: previewPane.width > 0.5
  }

  Rectangle {
    id: previewPane

    anchors.fill: parent
    visible: width > 0.5
    clip: true
    color: Ui.solid("background_1")

    Rectangle {
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.bottom: parent.bottom
      height: 1
      color: Ui.tint("foreground_1", 0.1)
    }

    TapHandler { onTapped: picker._focusView() }

    Column {
      anchors.fill: parent
      anchors.margins: Ui.m
      spacing: Ui.m

      Rectangle {
        id: previewFrame

        width: parent.width
        height: previewThumb.hasThumbnail && previewThumb.implicitWidth > 0
          ? Math.max(90, Math.min(260, width * previewThumb.implicitHeight
            / previewThumb.implicitWidth))
          : 138
        radius: RoundingPolicy.radius
        color: Ui.solid("background_2")
        clip: true

        FileThumbnail {
          id: previewThumb
          anchors.fill: parent
          entry: picker.selectedRow
          active: previewPane.visible
          priority: 2
          zoom: picker.zoom
          edge: 512
          engine: picker._backend
          remoteMaxBytes: 0
          localMaxBytes: -1
          kindEnabled: picker.selectedRow !== null
            && (picker.selectedRow.kind === "image" || picker.selectedRow.kind === "video"
              || picker.selectedRow.kind === "audio")
          fillMode: Image.PreserveAspectFit
        }
        Loader {
          id: previewVideoLoader
          anchors.fill: parent
          // The multimedia backend is created only for a local video
          // row in a visible preview pane (the File Manager's rule).
          active: previewPane.visible && picker.selectedRow !== null
            && String(picker.selectedRow.kind ?? "") === "video"
            && String(picker.selectedRow.path ?? "").startsWith("/")
          sourceComponent: FilePreviewVideo {
            entry: picker.selectedRow
            surfaceObjectName: "filePickerPreviewVideoSurface"
            transportObjectName: "filePickerPreviewTransport"
            seekObjectName: "filePickerPreviewSeek"
            durationObjectName: "filePickerPreviewDuration"
          }
        }
        Icon {
          anchors.centerIn: parent
          visible: !previewThumb.hasThumbnail
            && !(previewVideoLoader.item?.hasVideo ?? false)
          size: 48
          name: picker.selectedRow !== null ? picker.selectedRow.icon : "file"
          colorKey: "foreground_1"
        }
      }

      ScrollLabel {
        visible: picker.selectedRow !== null
        width: parent.width
        height: implicitHeight
        text: picker.selectedRow !== null ? picker.selectedRow.name : ""
        color: Ui.solid("foreground_0")
        fontSize: Ui.fontM
        fontBold: true
        idleElide: Text.ElideMiddle
        opticalCenter: false
        startPauseMs: 900
        textFormat: Text.PlainText
      }

      Text {
        width: parent.width
        visible: picker.selectedRow !== null
        text: {
          const row = picker.selectedRow
          if (row === null) return ""
          const size = row.isDir ? "Folder" : FilePickerModel.formatSize(row.size)
          const modified = picker._modifiedLabel(row.modified)
          return size + (modified !== "" ? "  -  " + modified : "")
        }
        color: Ui.tint("foreground_1", 0.6)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontXs
        textFormat: Text.PlainText
      }

      Text {
        width: parent.width
        visible: picker.selectedRow !== null
        text: picker.selectedRow !== null ? picker.selectedRow.typeLabel : ""
        color: Ui.tint("foreground_1", 0.6)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontXs
        textFormat: Text.PlainText
      }

      Text {
        width: parent.width
        visible: picker.selectedRow !== null && picker.selectedRow.isSymlink === true
        text: "-> " + (picker.selectedRow !== null ? picker.selectedRow.target : "")
        color: Ui.tint("accent", 0.9)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontXs
        elide: Text.ElideMiddle
        textFormat: Text.PlainText
      }

      Divider { width: parent.width; visible: picker.mediaRows.length > 0 }

      Column {
        width: parent.width
        visible: picker.mediaRows.length > 0
        spacing: 3

        Repeater {
          model: picker.mediaRows

          delegate: Item {
            id: mediaRow
            required property var modelData
            width: parent.width
            height: 17

            Icon {
              width: 12
              height: 12
              anchors.left: parent.left
              anchors.verticalCenter: parent.verticalCenter
              size: 12
              name: mediaRow.modelData.icon
              colorKey: "foreground_1"
            }
            Text {
              anchors.left: parent.left
              anchors.leftMargin: 20
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              text: mediaRow.modelData.label + ": " + mediaRow.modelData.value
              color: Ui.tint("foreground_1", 0.68)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontXs
              elide: Text.ElideRight
              textFormat: Text.PlainText
            }
          }
        }
      }

      Divider { width: parent.width; visible: picker.previewText !== "" }

      Flickable {
        width: parent.width
        height: Math.max(0, parent.height - previewFrame.height - Ui.m * 3 - 66)
        visible: picker.previewText !== ""
        clip: true
        contentHeight: previewTextBlock.height
        boundsBehavior: Flickable.StopAtBounds

        Text {
          id: previewTextBlock
          width: parent.width
          text: picker.previewText
          color: Ui.tint("foreground_1", 0.75)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontXs
          wrapMode: Text.Wrap
          textFormat: Text.PlainText
        }
      }

      Text {
        width: parent.width
        visible: picker.selectedRow === null
        text: "Select a file or a folder to see its detailed information."
        color: Ui.tint("foreground_1", 0.6)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
        wrapMode: Text.WordWrap
        textFormat: Text.PlainText
      }
    }
  }
}
