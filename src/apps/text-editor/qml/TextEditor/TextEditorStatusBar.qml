pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import "TextEditorModel.mjs" as Model

// The editor's status bar: Vim command line or cursor/count/path readouts,
// with a slide-on-show margin that never re-lays out the document.
// Presentation only: the window owns the document state, and every value
// shown here is read through `host` and recomputed from its bindings.

  Rectangle {
    id: statusBar

    required property var host
    required property bool barShown
    required property bool barChromeReady

    readonly property bool barHovered: statusBarHover.hovered

    objectName: "textEditorStatusBar"

    anchors.left: parent.left
    anchors.right: parent.right
    anchors.bottom: parent.bottom
    visible: statusBar.host.showStatusBar || statusBar.host.vimCommandMode
    z: 40
    height: 26
    color: Ui.solid("background_1")
    border.width: 1
    border.color: Ui.mix("background_1", "foreground_1", 0.08)

    // The bar slides over the editor; the editor area reserves this
    // height with a margin rather than following the live edge, so the
    // slide never re-lays out the document. The bottom edge itself is
    // anchored to the parent, so a resize keeps the bar pinned on
    // every intermediate frame; only the show/hide margin animates.
    property real _bottomMargin: statusBar.barShown ? 0 : -height
    anchors.bottomMargin: _bottomMargin
    Behavior on _bottomMargin {
      enabled: MotionPolicy.enabled && statusBar.barChromeReady
      NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
    }

    HoverHandler {
      id: statusBarHover
      objectName: "textEditorStatusBarHover"
    }

    Row {
      objectName: "textEditorVimCommandRow"
      visible: statusBar.host.vimCommandMode
      anchors.left: parent.left
      anchors.leftMargin: 12
      anchors.verticalCenter: parent.verticalCenter
      spacing: 10
      z: 2

      Text {
        text: statusBar.host.vimModeLabel
        color: statusBar.host.vimModeColor
        font.family: statusBar.host.editorFont
        font.pixelSize: Ui.fontS
        font.bold: true

        Behavior on color { ColorAnim {} }
      }

      Row {
        spacing: 0
        anchors.verticalCenter: parent.verticalCenter

        Text {
          text: statusBar.host.vimState.commandPrefix
          color: Ui.tint("accent", 0.85)
          font.family: statusBar.host.editorFont
          font.pixelSize: Ui.fontS
        }

        Item {
          id: vimCommandBox

          width: vimCommandText.implicitWidth
          height: 16
          anchors.verticalCenter: parent.verticalCenter

          TextMetrics {
            id: vimBeforeMetrics
            font.family: statusBar.host.editorFont
            font.pixelSize: Ui.fontS
            text: statusBar.host.vimState.command.slice(0, statusBar.host.vimState.commandCursor)
          }

          Text {
            id: vimCommandText
            text: statusBar.host.vimState.command
            color: Ui.solid("foreground_0")
            font.family: statusBar.host.editorFont
            font.pixelSize: Ui.fontS
          }

          // A text caret, not the normal-mode block: the query starts
          // literally after the `/` or `:` and the beam marks the edit
          // position inside it.
          Rectangle {
            width: 1
            height: 15
            y: 0
            x: Math.max(0, Math.min(vimCommandBox.width, vimBeforeMetrics.width))
            color: Ui.solid("foreground_0")
          }
        }
      }
    }

    Row {
      id: statusLeft
      visible: !statusBar.host.vimCommandMode
      anchors.left: parent.left
      anchors.leftMargin: 12
      anchors.verticalCenter: parent.verticalCenter
      spacing: 7

      Text {
        visible: statusBar.host.vimEnabled
        text: statusBar.host.vimModeLabel
        color: statusBar.host.vimModeColor
        font.family: statusBar.host.editorFont
        font.pixelSize: Ui.fontS
        font.bold: true

        Behavior on color { ColorAnim {} }
      }

      Text {
        objectName: "textEditorVimPending"
        visible: statusBar.host.vimEnabled && statusBar.host.vimPendingKeys !== ""
        text: statusBar.host.vimPendingKeys
        color: Ui.solid("yellow")
        font.family: statusBar.host.editorFont
        font.pixelSize: Ui.fontS
        font.bold: true
      }
    }

    // The document path gets every pixel the two groups leave, so the
    // full relative (or absolute outside home) path stays readable and
    // only elides when the window itself is too narrow.
    Item {
      id: statusPath
      anchors.left: statusLeft.right
      anchors.leftMargin: 10
      anchors.right: statusRight.left
      anchors.rightMargin: 10
      anchors.verticalCenter: parent.verticalCenter
      height: 16
      visible: !statusBar.host.vimCommandMode

      Text {
        objectName: "textEditorPath"
        anchors.fill: parent
        text: statusBar.host.currentPath === "" ? "Untitled" : statusBar.host.displayPath
        elide: Text.ElideMiddle
        verticalAlignment: Text.AlignVCenter
        color: Ui.tint("foreground_1", 0.8)
        opacity: statusBar.host.statusMessage === "" ? 1 : 0
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS

        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }
      }

      // Command errors replace the filename for three seconds. The
      // crossfade follows MotionPolicy, so both lines settle instantly
      // when animations are off.
      Text {
        anchors.fill: parent
        text: statusBar.host.statusMessage
        elide: Text.ElideRight
        verticalAlignment: Text.AlignVCenter
        color: Ui.solid("yellow")
        opacity: statusBar.host.statusMessage !== "" ? 1 : 0
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS

        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }
      }
    }

    Row {
      id: statusRight
      visible: !statusBar.host.vimCommandMode
      anchors.right: parent.right
      anchors.rightMargin: 12
      anchors.verticalCenter: parent.verticalCenter
      spacing: 10

      // A match module, not a query adornment: it appears only while the
      // active search has at least one hit and reads the same match list
      // the highlight canvas paints. Only the current index is accented.
      Row {
        objectName: "textEditorSearchMatches"
        visible: statusBar.host.searchStatusMatches.length > 0
        spacing: 0

        Text {
          objectName: "textEditorSearchMatchCurrent"
          text: statusBar.host.searchStatusIndex
          color: Ui.tint("accent", 0.9)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontS
        }
        Text {
          objectName: "textEditorSearchMatchLabel"
          text: "/" + statusBar.host.searchStatusMatches.length
            + (statusBar.host.searchStatusMatches.length >= 600 ? "+" : "")
          color: Ui.tint("foreground_1", 0.75)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontS
        }
      }

      Text {
        text: "Ln " + statusBar.host.cursorLine + ", Col " + statusBar.host.cursorColumn
        color: Ui.tint("foreground_1", 0.75)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
      }
      Text {
        visible: statusBar.host.selectedChars > 0
        text: statusBar.host.selectedChars + " selected"
        color: Ui.tint("accent", 0.9)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
      }
      Text {
        text: statusBar.host.lineCount + (statusBar.host.lineCount === 1 ? " line" : " lines")
        color: Ui.tint("foreground_1", 0.75)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
      }
      Text {
        text: statusBar.host.wordCount + (statusBar.host.wordCount === 1 ? " word" : " words")
        color: Ui.tint("foreground_1", 0.75)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
      }
      Text {
        objectName: "textEditorFileSize"
        text: Model.formatBytes(statusBar.host.documentBytes)
        color: Ui.tint("foreground_1", 0.75)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
      }
      Text {
        text: "UTF-8"
        color: Ui.tint("foreground_1", 0.55)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
      }
      Text {
        text: "LF"
        color: Ui.tint("foreground_1", 0.55)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
      }
      Text {
        text: statusBar.host.wordWrap ? "Wrap" : "No wrap"
        color: Ui.tint("foreground_1", 0.55)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
      }
    }
  }
