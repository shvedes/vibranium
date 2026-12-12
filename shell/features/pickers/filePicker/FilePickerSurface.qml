pragma ComponentBehavior: Bound

import QtQuick
// qmllint disable import
import Quickshell.Hyprland
// qmllint enable import
import qs.common

// The picker's toplevel surface, hosted by FilePickerHost's
// AppWindowLoader. It maps with its loading status bar while the
// retained content component compiles/attaches and the first listing
// page settles, then fades the content in (the File Manager's cold
// presentation contract). The title is deliberately stable — the
// Hyprland float/center window rule matches it exactly.
AppWindow {
  id: root

  // The loader creates this surface only while presented and destroys
  // it afterwards, so presentation is unconditionally on while alive.
  presented: true
  title: "Vibranium File Picker"
  width: 1220
  height: 700
  minimumWidth: 780
  minimumHeight: 520
  // The requesting app's monitor cannot be derived from the portal
  // parent-window string (an opaque Wayland surface id), but the output
  // holding keyboard focus can: Hyprland's focused monitor tracks it.
  // Falls back to the primary screen everywhere else.
  screen: WindowScreen.forScreen(Hyprland.focusedMonitor ?? Ui.primaryScreen)
  // The loading status bar below is the loading chrome: it carries the
  // spinner, the loading text and the same fade as the content, so the
  // window paints no separate label.
  loadingLabel: ""
  fadeColdContent: true
  firstFrameReady: root.contentView !== null && root.contentView.firstPageReady === true

  Rectangle {
    objectName: "filePickerLoadingStatusBar"
    visible: root.presented && root.loadingOpacity > 0.001
    opacity: root.loadingOpacity
    anchors.left: parent.left
    anchors.right: parent.right
    anchors.bottom: parent.bottom
    height: 26
    color: Ui.solid("background_1")

    Divider {
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.top: parent.top
    }

    BusySpinner {
      id: startupSpinner

      anchors.left: parent.left
      anchors.leftMargin: Ui.m
      anchors.verticalCenter: parent.verticalCenter
      size: 12
      colorKey: "foreground_1"
      asynchronous: false
      running: root.loadingContent && root.visible
    }

    Text {
      anchors.left: startupSpinner.right
      anchors.leftMargin: Ui.s
      anchors.verticalCenter: parent.verticalCenter
      text: "Loading…"
      color: Ui.solid("foreground_1")
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontS
    }
  }
}
