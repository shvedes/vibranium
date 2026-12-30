pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import "TextEditorModel.mjs" as Model

// Settings popup for the text editor window: the shared centered SettingsCard
// with explicit toggle/field rows and the shared font Dropdown above it.
// Preferences, view state and commit logic stay owned by the window; the
// panel binds them through `host` and reports every control intent back to it.
Item {
  id: root

  required property var host

  readonly property bool fontMenuOpen: fontDropdown.open

  function focusCard() {
    settingsCard.forceActiveFocus()
  }

  function closeFontDropdown() {
    if (fontDropdown) fontDropdown.close()
  }

  // A settings row is declared once and instantiated explicitly below.
  // Each row wraps the shared SettingsToggleRow so the card matches the
  // File Manager and YT Music settings popups.
  component SettingsRow: SettingsToggleRow {
    id: settingBlock

    property string settingId: ""
    property string settingLabel: ""

    readonly property string settingSubtext: {
      if (settingId === "lineNumbers") return "Show line numbers in the gutter"
      if (settingId === "ruledLines") return "Draw ruled paper lines behind the text"
      if (settingId === "margin") return "Show the column guide line"
      if (settingId === "currentLine") return "Tint the line holding the caret"
      if (settingId === "wordWrap") return "Wrap long lines at the window edge"
      if (settingId === "statusBar") return "Show cursor, count and path at the bottom"
      if (settingId === "minimap") return "Show the document map on the right"
      if (settingId === "autoIndent") return "Copy leading spaces on Enter"
      if (settingId === "tabsAsSpaces") return "Insert spaces when Tab is pressed"
      if (settingId === "tabIndicators") return "Mark tab characters with dots"
      if (settingId === "autoSave") return "Save edited files automatically"
      if (settingId === "vim") return "Use Vim bindings in the editor"
      return ""
    }

    objectName: "textEditorSetting_" + settingBlock.settingId
    title: settingBlock.settingLabel
    subtext: settingBlock.settingSubtext
    checkedValue: root.host.settingChecked(settingBlock.settingId)
    toggleObjectName: "textEditorToggle_" + settingBlock.settingId
    animationsEnabled: MotionPolicy.enabled && root.host.chromeReady
    onToggled: root.host.toggleSetting(settingBlock.settingId)
  }

  // Settings is the shared centered popup used by File Manager and
  // YT Music: a dimming scrim over the window, a centered card with a
  // scrolling body, and a footer action.
  SettingsCard {
    id: settingsCard
    objectName: "textEditorSettings"

    anchors.fill: parent
    z: 490
    opened: root.host.settingsOpen
    titleText: "Settings"
    maxCardWidth: 600
    scrimObjectName: "textEditorSettingsScrim"
    cardObjectName: "textEditorSettingsCard"
    scrollObjectName: "textEditorSettingsScroll"
    onCloseRequested: root.host.closeSettings()
    footerComponent: Component {
      Button {
        objectName: "textEditorSettingsDone"
        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
        height: 28
        variant: "primary"
        animationsEnabled: MotionPolicy.enabled && settingsCard.reveal >= 0.999
        label: "Done"
        onClicked: root.host.closeSettings()
      }
    }

    SettingsSection { text: "VIEW" }

        SettingsRow {
          settingId: "lineNumbers"
          settingLabel: "Line numbers"
        }

        SettingsRow {
          settingId: "ruledLines"
          settingLabel: "Ruled lines"
        }

        SettingsRow {
          settingId: "margin"
          settingLabel: "Show margin"
        }

        // The character count belongs to Show margin, not to a detached
        // row at the bottom of the card. It stays adjustable whether or
        // not the guide is on, so the width can be chosen before enabling
        // it.
        SettingsFieldRow {
          id: marginFieldRow
          objectName: "textEditorMarginRow"
          title: "Margin column"
          subtext: "Guide width in columns (60-120)"
          value: String(root.host.marginColumns)
          fieldObjectName: "textEditorMarginInput"
          longestValue: "120"
          fieldHeight: 26
          fontSize: Ui.fontS
          clearable: false
          wheelAdjustable: true
          input.maximumLength: 3
          input.horizontalAlignment: TextInput.AlignHCenter
          onCommitted: function(text) {
            root.host.setMarginColumns(parseInt(text, 10))
          }
          onStepped: function(direction) {
            root.host.adjustMargin(direction > 0 ? 2 : -2)
          }
          Connections {
            target: marginFieldRow.field
            function onAccepted(text) {
              root.host._releaseSettingField()
            }
          }
        }

        SettingsRow {
          settingId: "currentLine"
          settingLabel: "Highlight current line"
        }

        SettingsRow {
          settingId: "wordWrap"
          settingLabel: "Word wrap"
        }

        SettingsRow {
          settingId: "statusBar"
          settingLabel: "Status bar"
        }

        SettingsRow {
          settingId: "minimap"
          settingLabel: "Minimap"
        }

        SettingsSection { text: "EDITING" }

        SettingsRow {
          settingId: "autoIndent"
          settingLabel: "Auto indent"
        }

        SettingsRow {
          settingId: "tabsAsSpaces"
          settingLabel: "Replace tabs with spaces"
        }

        SettingsRow {
          settingId: "tabIndicators"
          settingLabel: "Indicate tabs"
        }

        SettingsRow {
          settingId: "autoSave"
          settingLabel: "Auto Save"
        }

        SettingsFieldRow {
          id: undoFieldRow
          objectName: "textEditorUndoRow"
          title: "Undo steps"
          subtext: "History depth for every document"
          value: String(root.host.undoLimit)
          fieldObjectName: "textEditorUndoInput"
          longestValue: "500"
          fieldHeight: 26
          fontSize: Ui.fontS
          clearable: false
          wheelAdjustable: true
          input.maximumLength: 3
          input.horizontalAlignment: TextInput.AlignHCenter
          onCommitted: function(text) {
            root.host.setUndoLimit(parseInt(text, 10))
          }
          onStepped: function(direction) {
            root.host.setUndoLimit(
              root.host.undoLimit + (direction > 0 ? 10 : -10))
          }
          Connections {
            target: undoFieldRow.field
            function onAccepted(text) {
              root.host._releaseSettingField()
            }
          }
        }

        SettingsSection { text: "VIM" }

        SettingsRow {
          settingId: "vim"
          settingLabel: "Vim mode"
        }

        // Scrolloff belongs to Vim, so it sits directly under it. The
        // value stays adjustable while the mode is off, so it can be
        // chosen before enabling Vim.
        SettingsFieldRow {
          id: scrolloffFieldRow
          objectName: "textEditorScrolloffRow"
          title: "Scrolloff"
          subtext: "Lines kept visible around the cursor"
          value: String(root.host.vimScrolloff)
          fieldObjectName: "textEditorScrolloffInput"
          longestValue: "50"
          fieldHeight: 26
          fontSize: Ui.fontS
          clearable: false
          wheelAdjustable: true
          input.maximumLength: 2
          input.horizontalAlignment: TextInput.AlignHCenter
          onCommitted: function(text) {
            root.host.setVimScrolloff(parseInt(text, 10))
          }
          onStepped: function(direction) {
            root.host.setVimScrolloff(
              root.host.vimScrolloff + (direction > 0 ? 1 : -1))
          }
          Connections {
            target: scrolloffFieldRow.field
            function onAccepted(text) {
              root.host._releaseSettingField()
            }
          }
        }

        SettingsSection { text: "EDITOR" }

        // The shared dropdown field names the current family; the shared
        // list (fontDropdown) overlays the card and owns selection.
        Item {
          id: fontSettingRow
          objectName: "textEditorFontRow"

          width: parent.width
          height: 34

          Column {
            anchors.left: parent.left
            anchors.leftMargin: Ui.s
            anchors.right: fontField.left
            anchors.rightMargin: Ui.s
            anchors.verticalCenter: parent.verticalCenter
            spacing: 0

            Text {
              width: parent.width
              text: "Editor font"
              color: Ui.solid("foreground_0")
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontM
              elide: Text.ElideRight
            }

            Text {
              width: parent.width
              text: "Monospace face for the editor"
              color: Ui.tint("foreground_1", 0.55)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontXs
              elide: Text.ElideRight
            }
          }

          DropdownField {
            id: fontField
            objectName: "textEditorFontField"

            anchors.right: parent.right
            anchors.rightMargin: Ui.s
            anchors.verticalCenter: parent.verticalCenter
            width: 220
            compact: true
            value: root.host.fontLabel
            dropdown: fontDropdown
          }
        }
  }

  // Shared choice list for Editor font. It sits above the settings card
  // and anchors to the dropdown field that opened it.
  Dropdown {
    id: fontDropdown
    objectName: "textEditorFontMenu"

    anchors.fill: parent
    z: 540
    minWidth: 220
    maxWidth: 480
    maxHeight: 320
    listObjectName: "textEditorFontList"
    title: "Editor font"
    entries: root.host.fontMenuEntries
    currentId: root.host.fontFamily
    onActivated: entry => root.host.setFontFamily(
      String(entry?.id ?? Model.DEFAULT_FONT_FAMILY))
  }
}
