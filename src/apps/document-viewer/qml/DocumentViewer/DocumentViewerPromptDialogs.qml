pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// Transactional modal dialogs (password, unsaved changes, confirm,
// error and shortcuts). The window holder owns activeDialog and the
// pending action; each card only binds to holder state and calls its
// commit/cancel actions.
Item {
  id: root

  required property var win

  Loader {
    anchors.fill: parent
    z: 1
    active: root.win !== null && root.win.activeDialog === "password"
    sourceComponent: Component {
      // Full-size host Item: Loader resizes its direct item to its own
      // size, so the fixed-size Card must sit inside this item.
      Item {
        anchors.fill: parent

  Card {
    id: passwordCard

    objectName: "documentViewerPasswordCard"
    visible: root.win !== null && root.win.activeDialog === "password"
    anchors.centerIn: parent
    width: 370
    height: passwordCol.implicitHeight + 2 * Ui.outerPad
    z: 1

    Component.onCompleted: Qt.callLater(() => passwordField.forceActiveFocus())

    Column {
      id: passwordCol

      anchors.fill: parent.contentArea
      spacing: 10

      Text {
        text: "Password required"
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontCardTitle
        font.bold: true
      }
      Text {
        width: parent.width
        text: root.win !== null ? root.win._fileName(root.win.dialogData.path) : ""
        color: Ui.tint("foreground_1", 0.75)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
        elide: Text.ElideMiddle
      }
      InputField {
        id: passwordField
        width: parent.width
        height: 34
        placeholder: "Enter password"
        echoMode: TextInput.Password
        clearable: false
        emacsKeys: false
        value: root.win !== null ? root.win.passwordDraft : ""
        onEdited: text => { if (root.win) root.win.passwordDraft = text }
        onAccepted: text => { if (root.win) root.win.submitPassword() }
      }
      Text {
        width: parent.width
        visible: root.win !== null && String(root.win.dialogData.error ?? "") !== ""
        text: root.win !== null ? String(root.win.dialogData.error ?? "") : ""
        color: Ui.solid("red")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
        wrapMode: Text.WordWrap
      }
      Item {
        width: parent.width
        height: 28
        Row {
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          spacing: 8
          Button {
            label: "Cancel"
            tabStop: false
            onClicked: if (root.win) root.win.cancelDialog()
          }
          Button {
            label: "Unlock"
            variant: "primary"
            tabStop: false
            onClicked: if (root.win) root.win.submitPassword()
          }
        }
      }
    }
  }
      }
    }
  }

  Loader {
    anchors.fill: parent
    z: 1
    active: root.win !== null && root.win.activeDialog === "unsaved"
    sourceComponent: Component {
      // Full-size host Item: Loader resizes its direct item to its own
      // size, so the fixed-size Card must sit inside this item.
      Item {
        anchors.fill: parent

  Card {
    id: unsavedCard

    objectName: "documentViewerUnsavedCard"
    visible: root.win !== null && root.win.activeDialog === "unsaved"
    anchors.centerIn: parent
    width: 400
    height: unsavedCol.implicitHeight + 2 * Ui.outerPad
    z: 1

    Column {
      id: unsavedCol

      anchors.fill: parent.contentArea
      spacing: 10

      Text {
        text: "Save changes?"
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontCardTitle
        font.bold: true
      }
      Text {
        width: parent.width
        wrapMode: Text.WordWrap
        textFormat: Text.StyledText
        text: {
          if (root.win === null) return ""
          const suffix = " has unsaved changes. Your changes will be lost if you don't save them."
          if (root.win.currentPath === "") return "This document" + suffix
          const safe = String(root.win._fileName(root.win.currentPath))
            .replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;")
          return "<font color=\"" + String(Ui.solid("accent")) + "\">" + safe + "</font>" + suffix
        }
        color: Ui.tint("foreground_1", 0.78)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
      }
      Item {
        width: parent.width
        height: 28
        Row {
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          spacing: 8
          Button {
            label: "Cancel"
            tabStop: false
            takesFocus: false
            onClicked: if (root.win) root.win.cancelDialog()
          }
          Button {
            label: "Discard"
            danger: true
            tabStop: false
            takesFocus: false
            onClicked: if (root.win) root.win.discardPending()
          }
          Button {
            label: "Save"
            variant: "primary"
            tabStop: false
            takesFocus: false
            onClicked: if (root.win) root.win.confirmSaveFromPrompt()
          }
        }
      }
    }
  }
      }
    }
  }

  Loader {
    anchors.fill: parent
    z: 1
    active: root.win !== null && root.win.activeDialog === "confirm"
    sourceComponent: Component {
      // Full-size host Item: Loader resizes its direct item to its own
      // size, so the fixed-size Card must sit inside this item.
      Item {
        anchors.fill: parent

  Card {
    id: confirmCard

    objectName: "documentViewerConfirmCard"
    visible: root.win !== null && root.win.activeDialog === "confirm"
    anchors.centerIn: parent
    width: 430
    height: confirmCol.implicitHeight + 2 * Ui.outerPad
    z: 1

    Column {
      id: confirmCol

      anchors.fill: parent.contentArea
      spacing: 10

      Text {
        width: parent.width
        text: root.win !== null ? String(root.win.dialogData.title ?? "Confirm") : ""
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontCardTitle
        font.bold: true
        wrapMode: Text.WordWrap
      }
      Text {
        width: parent.width
        text: root.win !== null ? String(root.win.dialogData.message ?? "") : ""
        color: Ui.tint("foreground_1", 0.78)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
        wrapMode: Text.WordWrap
      }
      Item {
        width: parent.width
        height: 28
        Row {
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          spacing: 8
          Button {
            objectName: "documentViewerConfirmCancel"
            label: "Cancel"
            tabStop: false
            onClicked: if (root.win) root.win.cancelDialog()
          }
          Button {
            objectName: "documentViewerConfirmAccept"
            label: root.win !== null
              ? String(root.win.dialogData.confirmLabel ?? "Confirm") : "Confirm"
            danger: true
            tabStop: false
            onClicked: if (root.win) root.win.confirmAccepted()
          }
        }
      }
    }
  }
      }
    }
  }

  Loader {
    anchors.fill: parent
    z: 1
    active: root.win !== null && root.win.activeDialog === "error"
    sourceComponent: Component {
      // Full-size host Item: Loader resizes its direct item to its own
      // size, so the fixed-size Card must sit inside this item.
      Item {
        anchors.fill: parent

  Card {
    id: errorCard

    objectName: "documentViewerErrorCard"
    visible: root.win !== null && root.win.activeDialog === "error"
    anchors.centerIn: parent
    width: 420
    height: errorCol.implicitHeight + 2 * Ui.outerPad
    z: 1

    Column {
      id: errorCol

      anchors.fill: parent.contentArea
      spacing: 10

      Text {
        width: parent.width
        text: root.win !== null ? String(root.win.dialogData.title ?? "Something went wrong") : ""
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontCardTitle
        font.bold: true
        wrapMode: Text.WordWrap
      }
      Text {
        width: parent.width
        text: root.win !== null ? String(root.win.dialogData.message ?? "") : ""
        color: Ui.tint("foreground_1", 0.78)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
        wrapMode: Text.WordWrap
      }
      Item {
        width: parent.width
        height: 28
        Row {
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          Button {
            label: "OK"
            variant: "primary"
            tabStop: false
            onClicked: if (root.win) root.win.cancelDialog()
          }
        }
      }
    }
  }
      }
    }
  }

  Loader {
    anchors.fill: parent
    z: 1
    active: root.win !== null && root.win.activeDialog === "shortcuts"
    sourceComponent: Component {
      // Full-size host Item: Loader resizes its direct item to its own
      // size, so the fixed-size Card must sit inside this item.
      Item {
        anchors.fill: parent

  Card {
    id: shortcutsCard

    objectName: "documentViewerShortcutsCard"
    visible: root.win !== null && root.win.activeDialog === "shortcuts"
    anchors.centerIn: parent
    width: 470
    height: shortcutsCol.implicitHeight + 2 * Ui.outerPad
    z: 1

    Column {
      id: shortcutsCol

      anchors.fill: parent.contentArea
      spacing: 8

      Text {
        text: "Keyboard shortcuts"
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontCardTitle
        font.bold: true
      }

      Column {
        width: parent.width
        spacing: 4

        Repeater {
          model: [
            { k: "Ctrl+O", d: "Open document" },
            { k: "Ctrl+S / Ctrl+Shift+S", d: "Save / Save as" },
            { k: "Ctrl+F", d: "Search the document" },
            { k: "F3 / Ctrl+G", d: "Next search match" },
            { k: "PgUp / PgDn", d: "Previous / next page" },
            { k: "Ctrl+= / Ctrl+-", d: "Zoom in / out" },
            { k: "Ctrl+0", d: "Fit page" },
            { k: "Ctrl+Z / Ctrl+Shift+Z", d: "Undo / redo" },
            { k: "V H M U S G D E", d: "Select, hand, markup, draw, erase" },
            { k: "T N K I R X", d: "Text, note, sign, image, shape, redact" },
            { k: "Space + drag", d: "Temporary hand tool" },
            { k: "Ctrl+,", d: "Toggle settings" },
            { k: "Ctrl+D", d: "Toggle two-page view" },
            { k: "Ctrl+W", d: "Close the current tab" },
            { k: "Ctrl+I", d: "Document properties" },
            { k: "Ctrl+/", d: "Toggle keyboard shortcuts" },
            { k: "Ctrl+?", d: "Toggle keyboard shortcuts" },
            { k: "Alt+1 - Alt+0", d: "Switch to tab 1-10" },
            { k: "F9", d: "Toggle sidebar" },
            { k: "Delete", d: "Remove selected annotation" },
            { k: "Esc", d: "Cancel tool, selection or dialog" }
          ]
          delegate: Row {
            required property var modelData
            width: shortcutsCol.width - 2 * Ui.outerPad
            spacing: 10
            Text {
              width: 156
              text: modelData.k
              color: Ui.solid("accent")
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontS
              elide: Text.ElideRight
            }
            Text {
              width: parent.width - 166
              text: modelData.d
              color: Ui.tint("foreground_1", 0.78)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontS
              elide: Text.ElideRight
            }
          }
        }
      }

      Item {
        width: parent.width
        height: 28
        Row {
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          Button {
            label: "Close"
            variant: "primary"
            tabStop: false
            onClicked: if (root.win) root.win.cancelDialog()
          }
        }
      }
    }
  }
      }
    }
  }

}
