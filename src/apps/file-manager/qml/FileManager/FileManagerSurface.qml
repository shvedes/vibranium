pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import "FileManagerLayout.js" as Layout

AppWindow {
  id: root

  title: "File Manager"
  // The startup status bar below is the loading chrome: it carries the
  // spinner, the loading text and the same fade as the content, so the
  // window paints no separate label.
  loadingLabel: ""
  fadeColdContent: true
  width: 1180
  height: 760
  // Seven Icons View columns at the reference zoom plus the grid's side
  // insets. The compact layout keeps the file view full width, so the panels
  // do not add to this floor; see FileManagerLayout.js for the geometry.
  minimumWidth: Layout.minimumWindowWidth(Ui.s)
  minimumHeight: 560

  // The loading chrome is armed only after a short grace period. With the
  // generation's precompiled QML (vb-native --vb-precompile) the content is
  // revealed about 180 ms after the surface maps, so a warm or first launch
  // shows the window background and then the content, never a flashed
  // "Loading" bar. A slow start (no compiled cache, a cold disk) still gets
  // the spinner once the grace period has passed.
  property bool _loadingChromeArmed: false

  Timer {
    interval: 300
    running: root.presented && root.loadingContent && !root._loadingChromeArmed
    onTriggered: root._loadingChromeArmed = true
  }

  Rectangle {
    objectName: "fileManagerLoadingStatusBar"
    visible: root.presented && root._loadingChromeArmed && root.loadingOpacity > 0.001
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

      objectName: "fileManagerStartupSpinner"
      anchors.left: parent.left
      anchors.leftMargin: Ui.m
      anchors.verticalCenter: parent.verticalCenter
      size: 12
      colorKey: "foreground_1"
      asynchronous: false
      running: root.loadingContent && root.visible
    }

    Text {
      objectName: "fileManagerStartupLabel"
      anchors.left: startupSpinner.right
      anchors.leftMargin: Ui.s
      anchors.verticalCenter: parent.verticalCenter
      text: "Loading File Manager..."
      color: Ui.solid("foreground_1")
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontS
    }
  }
}
