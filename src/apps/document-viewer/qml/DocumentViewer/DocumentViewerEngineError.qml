pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// Shown when the executable starts without the MuPDF-backed engine plugin.
// The rest of the app stays stopped, but this compact dialog tells the user
// what to install instead of leaving them with a dynamic-loader error.
//
// The title is a stable marker matched by the Hyprland window rule in
// default/hypr/window-rules.lua so the notice floats at the size below
// instead of opening as a tiling document window.
QtObject {
  id: root

  property string message: typeof documentViewerEngineError !== "undefined"
    ? String(documentViewerEngineError) : ""

  property Window window: Window {
    id: errorWindow

    // Map after the fixed size is set so the first frame already has the
    // dialog geometry, rather than opening at the compositor's default size.
    visible: false
    title: "Document Viewer Error"
    flags: Qt.Dialog
    width: 500
    height: 240
    minimumWidth: width
    minimumHeight: height
    maximumWidth: width
    maximumHeight: height
    color: Ui.solid("background_0")

    onClosing: Qt.quit()

    Shortcut {
      sequence: "Escape"
      context: Qt.WindowShortcut
      onActivated: Qt.quit()
    }

    Item {
      anchors.fill: parent

      Column {
        anchors.top: parent.top
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.topMargin: Ui.xl
        anchors.leftMargin: Ui.xl
        anchors.rightMargin: Ui.xl
        spacing: Ui.m

        Text {
          width: parent.width
          text: "Document Viewer can't open documents"
          color: Ui.solid("foreground_0")
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontL
          font.bold: true
          wrapMode: Text.WordWrap
        }

        Text {
          width: parent.width
          text: root.message !== ""
            ? root.message
            : "MuPDF is not installed. Install the mupdf package, then start Document Viewer again."
          color: Ui.tint("foreground_1", 0.78)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontS
          wrapMode: Text.WordWrap
          lineHeight: 18
          lineHeightMode: Text.FixedHeight
        }
      }

      Row {
        anchors.right: parent.right
        anchors.bottom: parent.bottom
        anchors.rightMargin: Ui.xl
        anchors.bottomMargin: Ui.xl
        spacing: Ui.s

        Button {
          label: "Close"
          variant: "primary"
          onClicked: Qt.quit()
        }
      }
    }
  }

  Component.onCompleted: Qt.callLater(function() {
    errorWindow.show()
    errorWindow.requestActivate()
  })
}
