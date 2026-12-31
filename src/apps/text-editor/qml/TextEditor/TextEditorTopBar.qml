pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import "TextEditorModel.mjs" as Model

// The editor's top bar: the tab strip and the action toolbar. The window
// owns tab records, document state and preferences; the bar renders them
// through `host` and calls back for every user intent. The find bar is
// passed explicitly so the Find/Replace/Go-to toolbar buttons mirror its
// mode without reaching into the window's scope.

  Rectangle {
    id: topBar

    required property var host
    required property var findBar
    required property bool barShown
    required property bool barChromeReady

    readonly property bool barHovered: topBarHover.hovered

    objectName: "textEditorTopBar"

    function revealActiveTab() {
      try {
        if (tabsScroll === null || tabsScroll === undefined) return
        const kids = tabsRow.children
        for (let i = 0; i < kids.length; i++) {
          const chip = kids[i]
          if (chip === null || chip === undefined || chip.current !== true) continue
          const left = chip.x
          const right = left + chip.width
          if (left < tabsScroll.contentX) tabsScroll.contentX = left
          else if (right + 26 > tabsScroll.contentX + tabsScroll.width) {
            tabsScroll.contentX = Math.max(0, Math.min(
              tabsScroll.contentWidth - tabsScroll.width,
              right + 26 - tabsScroll.width))
          }
          return
        }
      } catch (e) { }
    }

    anchors.left: parent.left
    anchors.right: parent.right
    y: topBar.barShown ? 0 : -height
    height: 46
    z: 40
    color: Ui.solid("background_1")
    border.width: 1
    border.color: Ui.mix("background_1", "foreground_1", 0.08)

    HoverHandler {
      id: topBarHover
      objectName: "textEditorTopBarHover"
    }

    Behavior on y {
      enabled: MotionPolicy.enabled && topBar.barChromeReady
      NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
    }

    // Open documents own the left edge of the bar. The window title stays
    // in the native titlebar; repeating the app name here only steals room
    // from the documents.
    Item {
      id: tabsBar
      objectName: "textEditorTabs"

      // The first tab starts flush at the window's left edge, so the
      // tabs read as built into the bar; the label keeps its own padding.
      anchors.left: parent.left
      anchors.right: controls.left
      anchors.rightMargin: 10
      // The tabs span the whole bar, from its top edge to its bottom
      // edge, instead of floating as inset chips in the middle of it.
      anchors.top: parent.top
      anchors.bottom: parent.bottom

      Flickable {
        id: tabsScroll
        objectName: "textEditorTabsScroll"

        anchors.fill: parent
        contentWidth: Math.max(width, tabsRow.width)
        contentHeight: height
        clip: true
        flickableDirection: Flickable.HorizontalFlick
        boundsBehavior: Flickable.StopAtBounds
        onWidthChanged: Qt.callLater(topBar.revealActiveTab)
        onContentWidthChanged: Qt.callLater(topBar.revealActiveTab)

        Row {
          id: tabsRow
          objectName: "textEditorTabsRow"

          width: implicitWidth
          height: tabsScroll.height
          // Tabs touch, so the only lines in the strip are the separators
          // each tab draws on its right edge.
          spacing: 0
          onWidthChanged: Qt.callLater(topBar.revealActiveTab)

          Repeater {
            // An integer model keeps the delegates alive when the tab
            // records array is replaced; a JS-array model rebuilds every
            // chip on each dirty/name snapshot.
            model: topBar.host._closing ? 0 : topBar.host.tabs.length

            delegate: Rectangle {
              id: tabChip
              objectName: "textEditorTab"

              required property int index
              readonly property var tabData: topBar.host.tabs[index] || ({
                id: "", path: "", dirty: false
              })
              readonly property bool current: topBar.host.activeTabId === tabChip.tabData.id

              // Horizontal padding inside a tab, from the spacing scale:
              // the title sits Ui.l from the tab's left edge, and the
              // close button's slot sits Ui.s from the separator on its
              // right, with Ui.s between the title and the close slot.
              readonly property int padTitle: Ui.l
              readonly property int padEdge: Ui.s
              readonly property int closeSlot: 18
              width: Math.min(182, Math.max(96, tabLabel.implicitWidth + padTitle + padEdge + closeSlot + padEdge))
              height: tabsRow.height
              radius: 0
              // No chip fill or outline: a tab is part of the bar's own
              // surface. Only a faint wash on hover marks the pointer.
              color: !tabChip.current && tabMouse.containsMouse
                ? Ui.tint("foreground_1", 0.04) : "transparent"

              Behavior on color { ColorAnim {} }

              // Separator after every tab, inset from the edges, so the strip
              // is divided by lines rather than by tile edges.
              Rectangle {
                objectName: "textEditorTabSeparator"
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                // Inset from the bar's top and bottom edges (about 9px
                // each), so it reads as a soft divider, not a cut.
                height: Math.max(1, parent.height - 18)
                width: 1
                color: Ui.tint("foreground_1", 0.14)
              }

              Text {
                id: tabLabel
                objectName: "textEditorTabLabel"

                anchors.left: parent.left
                anchors.leftMargin: tabChip.padTitle
                anchors.right: parent.right
                anchors.rightMargin: tabChip.padEdge + tabChip.closeSlot + tabChip.padEdge
                anchors.verticalCenter: parent.verticalCenter
                text: Model.titleForPath(tabChip.tabData.path)
                // With no box around it, the active tab is told apart by
                // its label: bright and bold, where the others are dimmed.
                color: tabChip.tabData.dirty ? Ui.solid("accent")
                  : tabChip.current ? Ui.solid("foreground_0")
                  : tabMouse.containsMouse ? Ui.tint("foreground_1", 0.9)
                  : Ui.tint("foreground_1", 0.6)
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontM
                font.bold: tabChip.current
                elide: Text.ElideMiddle

                Behavior on color { ColorAnim {} }
              }

              MouseArea {
                id: tabMouse
                anchors.fill: parent
                hoverEnabled: true
                acceptedButtons: Qt.LeftButton | Qt.MiddleButton
                cursorShape: Qt.ArrowCursor
                onClicked: function(mouse) {
                  if (mouse.button === Qt.MiddleButton) topBar.host.closeTabAt(tabChip.tabData.id)
                  else {
                    topBar.host._activateTab(topBar.host.tabs.findIndex(function(tab) {
                      return tab.id === tabChip.tabData.id
                    }))
                  }
                }
              }

              IconButton {
                objectName: "textEditorTabClose"

                anchors.right: parent.right
                anchors.rightMargin: tabChip.padEdge
                anchors.verticalCenter: parent.verticalCenter
                name: "xmark"
                hoverColorKey: "red"
                animationsEnabled: MotionPolicy.enabled
                slotSize: 18
                iconSize: 11
                flat: true
                takesFocus: false
                visible: tabChip.current || tabMouse.containsMouse
                onClicked: topBar.host.closeTabAt(tabChip.tabData.id)
              }
            }
          }

          // The row is now as tall as the bar; the wrapper keeps the
          // small "+" button centred in it instead of stuck to the top.
          Item {
            // Breathing room on both sides of the "+", so it neither
            // crowds the last tab's separator nor ends abruptly.
            width: textEditorNewTab.slotSize + 2 * Ui.s
            height: tabsRow.height

            IconButton {
              id: textEditorNewTab
              objectName: "textEditorNewTab"
              anchors.centerIn: parent
              glyph: "+"
              slotSize: 26
              iconSize: 18
              flat: true
              takesFocus: false
              tipText: "New tab"
              tipSide: "bottom"
              onClicked: topBar.host.newDocument()
            }
          }
        }
      }
    }

    Row {
      id: controls

      anchors.right: parent.right
      anchors.rightMargin: 10
      anchors.verticalCenter: parent.verticalCenter
      spacing: 3

      IconButton {
        objectName: "textEditorSaveButton"
        name: "save"
        tipText: "Save"
        tipSide: "bottom"
        slotSize: 30
        iconSize: 16
        flat: true
        takesFocus: false
        enabled: topBar.host.canSave
        onClicked: topBar.host.save()
      }
      IconButton {
        objectName: "textEditorSaveAsButton"
        name: "save-all"
        tipText: "Save as"
        tipSide: "bottom"
        slotSize: 30
        iconSize: 16
        flat: true
        takesFocus: false
        onClicked: topBar.host.saveAs()
      }
      IconButton {
        objectName: "textEditorUndoButton"
        name: "undo-2"
        tipText: "Undo"
        tipSide: "bottom"
        slotSize: 30
        iconSize: 16
        flat: true
        takesFocus: false
        enabled: topBar.host.canUndo
        onClicked: topBar.host.undo()
      }
      IconButton {
        objectName: "textEditorRedoButton"
        name: "redo-2"
        tipText: "Redo"
        tipSide: "bottom"
        slotSize: 30
        iconSize: 16
        flat: true
        takesFocus: false
        enabled: topBar.host.canRedo
        onClicked: topBar.host.redo()
      }

      Rectangle {
        width: 1
        height: 18
        anchors.verticalCenter: parent.verticalCenter
        color: Ui.tint("foreground_1", 0.14)
      }

      IconButton {
        objectName: "textEditorFindButton"
        name: "text-search"
        tipText: "Find text"
        tipSide: "bottom"
        slotSize: 30
        iconSize: 16
        flat: true
        takesFocus: false
        bright: topBar.findBar.findOpen && topBar.findBar.findMode === "find"
        onClicked: topBar.findBar.findOpen && topBar.findBar.findMode === "find"
          ? topBar.findBar.closeFind() : topBar.findBar.openFind("find")
      }
      IconButton {
        objectName: "textEditorReplaceActionButton"
        name: "replace"
        tipText: "Replace text"
        tipSide: "bottom"
        slotSize: 30
        iconSize: 16
        flat: true
        takesFocus: false
        bright: topBar.findBar.findOpen && topBar.findBar.findMode === "replace"
        onClicked: topBar.findBar.findOpen && topBar.findBar.findMode === "replace"
          ? topBar.findBar.closeFind() : topBar.findBar.openFind("replace")
      }
      IconButton {
        objectName: "textEditorGoToLineButton"
        name: "arrow-right-to-line"
        tipText: "Go to line"
        tipSide: "bottom"
        slotSize: 30
        iconSize: 16
        flat: true
        takesFocus: false
        bright: topBar.findBar.findOpen && topBar.findBar.findMode === "goto"
        onClicked: topBar.findBar.findOpen && topBar.findBar.findMode === "goto"
          ? topBar.findBar.closeFind() : topBar.findBar.openFind("goto")
      }

      Rectangle {
        width: 1
        height: 18
        anchors.verticalCenter: parent.verticalCenter
        color: Ui.tint("foreground_1", 0.14)
      }

      IconButton {
        objectName: "textEditorFocusButton"
        name: topBar.host.focusMode ? "eye-closed" : "eye"
        tipText: topBar.host.focusMode ? "Show chrome" : "Focus mode"
        tipSide: "bottom"
        slotSize: 30
        iconSize: 16
        flat: true
        takesFocus: false
        bright: topBar.host.focusMode
        onClicked: topBar.host.toggleFocusMode()
      }
      IconButton {
        objectName: "textEditorSettingsButton"
        name: "settings-general"
        tipText: "Settings"
        tipSide: "bottom"
        slotSize: 30
        iconSize: 16
        flat: true
        takesFocus: false
        bright: topBar.host.settingsOpen
        onClicked: topBar.host.settingsOpen ? topBar.host.closeSettings() : topBar.host.openSettings()
      }

      Rectangle {
        width: 1
        height: 18
        anchors.verticalCenter: parent.verticalCenter
        color: Ui.tint("foreground_1", 0.14)
      }

      IconButton {
        id: menuButton
        objectName: "textEditorMenuButton"
        name: "list"
        tipText: "Menu"
        tipSuppressed: topBar.host.menuOpen
        tipSide: "bottom"
        slotSize: 30
        iconSize: 16
        flat: true
        takesFocus: false
        bright: topBar.host.menuOpen
        onClicked: topBar.host.toggleMenu()
      }
    }
  }
