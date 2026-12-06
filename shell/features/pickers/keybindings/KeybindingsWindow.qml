pragma ComponentBehavior: Bound

import QtQuick
import qs.common
import "../../../common/text/SearchLib.js" as SearchLib

Window {
  id: root

  required property var rows
  required property bool scanError
  required property bool scanning

  title: "Keybindings"
  width: 800
  height: 600
  minimumWidth: 420
  minimumHeight: 240
  color: Ui.solid("background_0")

  readonly property string query: SearchLib.normalizeQuery(searchField.text)
  readonly property var filteredRows: SearchLib.filterRows(root.rows,
    root.query.replace(/\s*\+\s*/g, " + ").trim(),
    row => row.combo + " " + (row.submap ? "[" + row.submap + "] " : "") + row.action)

  onVisibleChanged: {
    if (root.visible) {
      bindings.forceActiveFocus()
      bindings.settle(0, true)
    } else {
      searchField.clear()
    }
  }

  Shortcut {
    sequence: "Ctrl+F"
    onActivated: {
      searchField.grabFocus()
      searchField.input.selectAll()
    }
  }

  Shortcut {
    sequence: "Escape"
    enabled: !searchField.focused
    onActivated: {
      if (searchField.text !== "") searchField.clear()
      else root.close()
    }
  }

  component WarningIcon: Icon {
    id: indicator

    required property string tipText

    name: "circle-alert"
    colorKey: Ui.mix("background_0", "foreground_1", 0.24)
    size: 16
    visible: indicator.tipText !== ""

    HoverHandler { id: warningHover }

    ToolTip {
      anchorItem: indicator
      text: indicator.tipText
      open: indicator.visible && warningHover.hovered
      side: "right"
    }
  }

  component TableRow: Rectangle {
    id: row
    required property string shortcutText
    required property string actionText
    property var keys: []
    property string submap: ""
    property bool striped: false
    property bool heading: false
    property string warningText: ""
    property string specialKey: ""

    width: table.width
    height: cellContents.height + 2 * Ui.s

    color: row.heading ? Ui.tint("foreground_1", 0.09)
      : row.striped ? Ui.tint("foreground_1", 0.025) : "transparent"

    Rectangle {
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.bottom: parent.bottom
      height: 1
      color: Ui.tint("foreground_1", row.heading ? 0.18 : 0.08)
    }

    Row {
      id: cellContents

      x: Ui.m
      y: Ui.s
      width: parent.width - 2 * Ui.m
      spacing: Ui.m

      readonly property real textWidth: width - warningSlot.width - 2 * spacing
      readonly property int shortcutWidth: Math.max(0, Math.min(248, Math.round(textWidth * 0.34)))

      Row {
        id: warningSlot

        width: 36
        height: 18
        spacing: 4
        anchors.verticalCenter: parent.verticalCenter

        WarningIcon {
          accentKey: row.submap !== "" ? "yellow" : "red"
          tipText: row.warningText
        }

        WarningIcon {
          accentKey: "blue"
          tipText: row.specialKey === "" ? ""
            : row.specialKey + " usually maps to a media or special key."
        }
      }

      Flow {
        id: keycaps

        width: cellContents.shortcutWidth
        spacing: 4
        anchors.verticalCenter: parent.verticalCenter

        BodyText {
          visible: row.heading
          text: row.shortcutText
          color: Ui.solid("foreground_0")
          font.bold: true
        }

        Repeater {
          model: row.keys

          delegate: Rectangle {
            id: keycap

            required property string modelData

            width: Math.min(keycaps.width, Math.max(22, keyLabel.implicitWidth + 12))
            height: keyLabel.height + 6
            radius: Math.min(5, RoundingPolicy.radius)
            color: Ui.tint("foreground_1", 0.045)
            border.color: Ui.tint("foreground_1", 0.18)

            BodyText {
              id: keyLabel

              anchors.centerIn: parent
              width: Math.max(0, keycap.width - 12)
              horizontalAlignment: Text.AlignHCenter
              text: keycap.modelData
              color: Ui.solid("foreground_0")
              font.pixelSize: Ui.fontXs
              font.bold: true
              wrapMode: Text.Wrap
            }
          }
        }
      }

      Flow {
        id: actionCell

        width: Math.max(0, cellContents.textWidth - cellContents.shortcutWidth)
        spacing: Ui.s
        anchors.verticalCenter: parent.verticalCenter

        BodyText {
          width: Math.min(implicitWidth, actionCell.width)
          height: Math.max(implicitHeight, submapChip.visible ? submapChip.height : 0)
          verticalAlignment: Text.AlignVCenter
          text: row.actionText
          color: Ui.tint("foreground_0", row.heading ? 1 : 0.85)
          font.bold: row.heading
          wrapMode: Text.Wrap
        }

        TextMetrics {
          id: submapMetrics

          text: row.submap
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontXs
          elide: Text.ElideRight
          elideWidth: Math.max(0, actionCell.width - 2 * Ui.s)
        }

        Chip {
          id: submapChip

          visible: row.submap !== ""
          text: submapMetrics.elidedText
          fontSize: Ui.fontXs
          colorKey: "foreground_1"
        }
      }
    }
  }

  Item {
    id: table

    anchors.fill: parent
    anchors.margins: Ui.outerPad

    InputField {
      id: searchField

      anchors.top: parent.top
      anchors.left: parent.left
      anchors.right: resultCount.visible ? resultCount.left : table.right
      anchors.rightMargin: resultCount.visible ? Ui.m : 0
      inputRole: "search"
      placeholder: searchField.focused ? "Search shortcuts and actions" : "Press / to search"
      clearable: false
      input.activeFocusOnTab: false
      onAccepted: bindings.forceActiveFocus()
      onBackspaceEmpty: bindings.forceActiveFocus()
      onEscaped: {
        searchField.clear()
        bindings.forceActiveFocus()
      }
    }

    MouseArea {
      anchors.fill: searchField
      acceptedButtons: Qt.AllButtons
    }

    BodyText {
      id: resultCount

      anchors.right: table.right
      anchors.verticalCenter: searchField.verticalCenter
      visible: root.query !== ""
      text: root.filteredRows.length + " of " + root.rows.length
    }

    TableRow {
      id: tableHeader

      anchors.top: searchField.bottom
      anchors.topMargin: Ui.m

      shortcutText: "Shortcut"
      actionText: "Action"
      heading: true
    }

    BodyText {
      id: statusText

      anchors.top: tableHeader.bottom
      anchors.topMargin: Ui.m
      anchors.left: table.left
      anchors.right: table.right
      anchors.leftMargin: Ui.m
      visible: root.scanError || root.filteredRows.length === 0
      text: {
        if (root.scanError) return "Could not read Hyprland keybindings"
        if (root.scanning && root.rows.length === 0) return "Loading keybindings…"
        if (root.rows.length > 0) return "No matching keybindings"
        return "No keybindings found"
      }
    }

    List {
      id: bindings

      anchors.top: statusText.visible ? statusText.bottom : tableHeader.bottom
      anchors.topMargin: Ui.s
      anchors.left: table.left
      anchors.right: table.right
      anchors.bottom: statusBar.top
      anchors.bottomMargin: Ui.s
      centerFollow: false
      smoothScroll: MotionPolicy.enabled
      selectionHighlight: bindings.activeFocus
      spacing: 0
      wrap: false
      model: root.filteredRows

      onModelChanged: {
        if (root.filteredRows.length > 0) bindings.settle(0, true)
        else bindings.seat(-1, "land")
      }

      function movePage(direction) {
        if (bindings.count === 0) return

        let next = Math.max(0, bindings.currentIndex)
        let distance = 0
        while (distance < bindings.height) {
          const adjacent = next + direction
          if (adjacent < 0 || adjacent >= bindings.count) break
          distance += bindings.rowHeightAt(direction > 0 ? next : adjacent)
          next = adjacent
        }
        bindings.seat(next, "step")
      }

      Keys.onPressed: event => {
        if (event.modifiers & (Qt.ControlModifier | Qt.AltModifier | Qt.MetaModifier)) return
        if (event.text === "/" || event.key === Qt.Key_Slash) {
          searchField.grabFocus()
          event.accepted = true
          return
        }

        switch (event.key) {
          case Qt.Key_Tab: {
            const direction = (event.modifiers & Qt.ShiftModifier) !== 0 ? -1 : 1
            bindings.move(direction, undefined, event.isAutoRepeat)
            break
          }
          case Qt.Key_Backtab: bindings.move(-1, undefined, event.isAutoRepeat); break
          case Qt.Key_J:
          case Qt.Key_Down: bindings.move(1, undefined, event.isAutoRepeat); break
          case Qt.Key_K:
          case Qt.Key_Up: bindings.move(-1, undefined, event.isAutoRepeat); break
          case Qt.Key_PageDown: bindings.movePage(1); break
          case Qt.Key_PageUp: bindings.movePage(-1); break
          case Qt.Key_G: {
            const last = event.text === "G" || (event.modifiers & Qt.ShiftModifier) !== 0
            bindings.jumpEnd(last)
            break
          }
          case Qt.Key_Home: bindings.jumpEnd(false); break
          case Qt.Key_End: bindings.jumpEnd(true); break
          default: return
        }
        event.accepted = true
      }

      delegate: TableRow {
        required property int index
        required property var modelData

        shortcutText: modelData.combo
        actionText: modelData.action
        keys: modelData.keys
        submap: modelData.submap
        warningText: modelData.warning
        specialKey: modelData.specialKey
        striped: index % 2 === 0
      }
    }

    Rectangle {
      id: statusBar

      anchors.left: parent.left
      anchors.right: parent.right
      anchors.bottom: parent.bottom
      height: shortcutHints.implicitHeight + 2 * Ui.s
      color: Ui.mix("background_0", "background_1", 0.65)

      readonly property string escapeHint: searchField.focused ? "Cancel search"
        : searchField.text !== "" ? "Clear filter" : "Close"

      Rectangle {
        width: parent.width
        height: 1
        color: Ui.tint("foreground_1", 0.11)
      }

      Flow {
        id: shortcutHints

        x: Ui.m
        y: Ui.s
        width: statusBar.width - 2 * Ui.m
        spacing: Ui.s

        Repeater {
          model: [
            { keys: "j · ↓ · Tab", action: "Next" },
            { keys: "k · ↑ · Shift+Tab", action: "Previous" },
            { keys: "PgUp · PgDn", action: "Page up/down" },
            { keys: "g · Home", action: "First" },
            { keys: "G · End", action: "Last" },
            { keys: "/ · Ctrl+F", action: "Search" },
            { keys: "Enter", action: "Keep filter" },
            { keys: "Backspace", action: "Leave empty search" },
            { keys: "Esc" }
          ]

          delegate: Row {
            id: hint

            required property var modelData

            spacing: 4
            rightPadding: Ui.s

            BodyText {
              text: hint.modelData.keys
              color: Ui.solid("foreground_1")
              font.pixelSize: Ui.fontXs
              font.bold: true
            }

            BodyText {
              text: hint.modelData.action ?? statusBar.escapeHint
              font.pixelSize: Ui.fontXs
            }
          }
        }
      }
    }

    ScrollBar {
      enabled: false
      anchors.top: bindings.top
      anchors.bottom: bindings.bottom
      anchors.right: bindings.right
      flickable: bindings
    }
  }
}
