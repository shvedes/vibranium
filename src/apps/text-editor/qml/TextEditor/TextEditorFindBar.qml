pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import "TextEditorModel.mjs" as Model

// Find, Replace and Go-to-line card for the text editor window.
// The bar owns the search-tool state (open/mode/queries) and its action
// logic; the window owns the document projection and all backend mutation
// queues. Everything crossing the boundary goes through `host`, so this
// component never reaches into the window's scope or keeps a second copy of
// document state. The window reads the bar's state for chrome and status
// readouts and calls its functions for shortcuts and menu actions.
Card {
  id: root

  required property var host
  required property var surface
  required property real topBarHeight

  property bool findOpen: false
  property string findMode: "find"
  property string findQuery: ""
  property string replaceQuery: ""
  property string gotoQuery: ""

  objectName: "textEditorFindBar"

  onFindQueryChanged: root.host._refreshLargeSearch()

  visible: root.findOpen
  z: 300
  width: root.findMode === "goto" ? 250
    : root.findMode === "replace" ? 390 : 330
  height: findColumn.implicitHeight + 2 * Ui.outerPad
  x: Math.max(8, root.surface.width - width - 12)
  y: root.topBarHeight + 10

  function openFind(mode) {
    root.findMode = mode === "goto" ? "goto" : mode === "replace" ? "replace" : "find"
    root.host._closeChrome()
    root.findOpen = true
    if (root.findMode === "goto") root.gotoQuery = String(root.host.cursorLine)
    Qt.callLater(function() {
      findField.input.forceActiveFocus()
      findField.input.selectAll()
    })
  }

  function closeFind() {
    root.findOpen = false
    root.host._focusEditor()
  }

  function findNext() {
    if (root.findQuery === "") {
      root.openFind("find")
      return false
    }
    const editor = root.host.editor
    const from = editor.selectedText.length > 0 ? editor.selectionEnd : editor.cursorPosition
    const cached = root.host._largeMatch(from, false)
    if (cached === undefined) {
      root.host._refreshLargeSearch()
      return false
    }
    return root._selectMatch(cached)
  }

  function findPrevious() {
    if (root.findQuery === "") {
      root.openFind("find")
      return false
    }
    const editor = root.host.editor
    const from = editor.selectedText.length > 0 ? editor.selectionStart : editor.cursorPosition
    const cached = root.host._largeMatch(from, true)
    if (cached === undefined) {
      root.host._refreshLargeSearch()
      return false
    }
    return root._selectMatch(cached)
  }

  function _selectMatch(match) {
    if (match === null) {
      root.host.notify("No matches for \"" + root.findQuery + "\"")
      return false
    }
    root.host.editor.select(match.start, match.start + match.length)
    Qt.callLater(root.host._revealCursor)
    return true
  }

  function _selectionMatches() {
    const editor = root.host.editor
    if (editor.selectedText === "" || root.findQuery === "") return false
    // Read the service's match list instead of rescanning the selection on the
    // UI thread. A miss falls through to findNext, which refreshes the cache.
    const start = editor.selectionStart
    const length = editor.selectedText.length
    const list = root.host._searchMatches(root.findQuery, false)
    for (let i = 0; i < list.length; i++) {
      if (list[i].start === start && list[i].length === length) return true
    }
    return false
  }

  function replaceOne() {
    if (root.findQuery === "") return false
    if (!root._selectionMatches()) return root.findNext()
    const editor = root.host.editor
    const start = editor.selectionStart
    const length = editor.selectedText.length
    root.host._replaceRange(start, start + length, root.replaceQuery,
      start + root.replaceQuery.length, true)
    root.findNext()
    return true
  }

  // Replace-all is one backend transaction. The scan and the apply share
  // the service's revision discipline: if the document changed since the
  // snapshot, the reply comes back stale and nothing is replaced.
  function replaceAll() {
    if (root.findQuery === "" || root.host._replacePending) return false
    const replacement = root.replaceQuery.replace(/\r\n?/g, "\n")
    root.host._replacePending = true
    root.host._replaceCount = 0
    root.host._enqueueMutation({
      kind: "replaceAll", doc: root.host.activeTabId,
      query: root.findQuery, replacement: replacement,
      cursor: root.host.editor.cursorPosition
    })
    return true
  }

  function goToLine() {
    const line = parseInt(String(root.gotoQuery), 10)
    if (!isFinite(line) || line < 1) {
      root.host.notify("Enter a line number")
      return false
    }
    const target = Math.min(root.host.lineCount, line)
    const editor = root.host.editor
    editor.cursorPosition = Model.offsetForLineStarts(root.host._lineStarts, target)
    editor.deselect()
    root.findOpen = false
    root.host._focusEditor()
    Qt.callLater(root.host._revealCursor)
    return true
  }

  // Find, Replace and Go-to are in-place tools: they must not dim the
  // document they operate on, and they stay open while the editor is
  // used. Escape or the card's close button dismisses them.
  WheelHandler {
    blocking: true
    onWheel: function(wheel) { wheel.accepted = true }
  }

  Column {
    id: findColumn

    anchors.fill: parent.contentArea
    spacing: 8

    Item {
      width: parent.width
      height: findField.height

      InputField {
        id: findField
        objectName: "textEditorFindField"

        anchors.left: parent.left
        anchors.right: findTools.left
        anchors.rightMargin: 6
        height: Ui.inputHeight
        fontSize: Ui.fontS
        inputRole: root.findMode === "goto" ? "none" : "search"
        placeholder: root.findMode === "goto" ? "Line number" : "Find text"
        value: root.findMode === "goto" ? root.gotoQuery : root.findQuery
        onEdited: function(value) {
          if (root.findMode === "goto") root.gotoQuery = value
          else root.findQuery = value
        }
        onAccepted: function(value) {
          if (root.findMode === "goto") {
            root.gotoQuery = value
            root.goToLine()
          } else {
            root.findQuery = value
            root.findNext()
          }
        }
        onEscaped: root.closeFind()
      }

      Row {
        id: findTools

        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
        spacing: 2

        // Vertical match order: up is previous, down is next. Each slot
        // takes the field's full height, like the replace buttons.
        Item {
          objectName: "textEditorFindPrevious"
          visible: root.findMode !== "goto"
          width: findField.height
          height: findField.height

          Chevron {
            anchors.centerIn: parent
            width: 18
            height: 18
            thickness: 2
            direction: "up"
            color: previousMouse.containsMouse
              ? Ui.solid("foreground_0") : Ui.tint("foreground_1", 0.65)
          }

          MouseArea {
            id: previousMouse
            anchors.fill: parent
            hoverEnabled: true
            cursorShape: Qt.ArrowCursor
            onClicked: root.findPrevious()
          }
        }

        Item {
          objectName: "textEditorFindNext"
          visible: root.findMode !== "goto"
          width: findField.height
          height: findField.height

          Chevron {
            anchors.centerIn: parent
            width: 18
            height: 18
            thickness: 2
            direction: "down"
            color: nextMouse.containsMouse
              ? Ui.solid("foreground_0") : Ui.tint("foreground_1", 0.65)
          }

          MouseArea {
            id: nextMouse
            anchors.fill: parent
            hoverEnabled: true
            cursorShape: Qt.ArrowCursor
            onClicked: root.findNext()
          }
        }

        IconButton {
          name: "xmark"
          tipText: "Close"
          tipSide: "bottom"
          slotSize: findField.height
          iconSize: 13
          flat: true
          takesFocus: false
          onClicked: root.closeFind()
        }
      }
    }

    Row {
      width: parent.width
      visible: root.findMode === "replace"
      spacing: 6

      InputField {
        id: replaceField
        objectName: "textEditorReplaceField"

        anchors.verticalCenter: parent.verticalCenter
        height: Ui.inputHeight
        width: parent.width - replaceButton.width - replaceAllButton.width
          - 2 * parent.spacing
        fontSize: Ui.fontS
        placeholder: "Replace with"
        value: root.replaceQuery
        onEdited: function(value) { root.replaceQuery = value }
        onAccepted: root.replaceOne()
        onEscaped: root.closeFind()
      }

      Button {
        id: replaceButton
        objectName: "textEditorReplaceButton"
        label: "Replace"
        height: replaceField.height
        tabStop: false
        onClicked: root.replaceOne()
      }

      Button {
        id: replaceAllButton
        label: "All"
        height: replaceField.height
        variant: "primary"
        tabStop: false
        onClicked: root.replaceAll()
      }
    }
  }
}
