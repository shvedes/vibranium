pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// The editor's modal dialog layer: Vim onboarding, unsaved-changes prompt,
// external-modification conflict and the portal picker shield. Presentation
// only — every decision calls back into `host`; all state stays with the
// window. This layer sits above the settings card (host z 700 > settings z 490).
Item {
  id: root

  required property var host
  required property var surface

  function focusVimPrompt() {
    Qt.callLater(function() { vimPromptField.input.forceActiveFocus() })
  }

  // ---- Vim onboarding prompt ----
  Rectangle {
    id: vimPromptScrim
    objectName: "textEditorVimScrim"

    anchors.fill: parent
    visible: root.host.vimPromptOpen
    z: 555
    color: Ui.tint("background_0", 0.62)

    MouseArea {
      anchors.fill: parent
      acceptedButtons: Qt.AllButtons
      onClicked: root.host.cancelVimPrompt()
      onWheel: function(wheel) { wheel.accepted = true }
    }
  }

  Card {
    id: vimPromptCard
    objectName: "textEditorVimPrompt"

    visible: root.host.vimPromptOpen
    z: 556
    width: Math.min(400, root.surface.width - 32)
    anchors.centerIn: parent
    height: vimPromptColumn.implicitHeight + 2 * Ui.outerPad

    WheelHandler {
      blocking: true
      onWheel: function(wheel) { wheel.accepted = true }
    }

    Column {
      id: vimPromptColumn

      anchors.fill: parent.contentArea
      spacing: 10

      Text {
        width: parent.width
        text: "Enable Vim mode"
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontCardTitle
        font.bold: true
      }
      Text {
        width: parent.width
        text: "Vim commands are now active. Type the command that quits without changes to confirm."
        color: Ui.tint("foreground_1", 0.8)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
        wrapMode: Text.WordWrap
      }
      InputField {
        id: vimPromptField
        objectName: "textEditorVimPromptField"

        width: parent.width
        fontSize: Ui.fontS
        placeholder: "Type it here"
        value: root.host.vimPromptValue
        onEdited: function(value) {
          root.host.vimPromptValue = value
          root.host.vimPromptError = ""
        }
        onAccepted: root.host.confirmVimPrompt()
        onEscaped: root.host.cancelVimPrompt()
      }
      Text {
        width: parent.width
        visible: root.host.vimPromptError !== ""
        text: root.host.vimPromptError
        color: Ui.solid("yellow")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontXs
        wrapMode: Text.WordWrap
      }
      Row {
        width: parent.width
        height: 30
        layoutDirection: Qt.RightToLeft
        spacing: 8

        Button {
          label: "Cancel"
          height: 28
          tabStop: false
          onClicked: root.host.cancelVimPrompt()
        }
        Button {
          label: "Enable Vim"
          height: 28
          variant: "primary"
          tabStop: false
          onClicked: root.host.confirmVimPrompt()
        }
      }
    }
  }

  // ---- unsaved-changes prompt ----
  Rectangle {
    id: closeScrim

    anchors.fill: parent
    visible: root.host.closePromptOpen || closeScrim.opacity > 0.001
    opacity: root.host.closePromptOpen ? 1 : 0
    z: 220
    color: Ui.tint("background_0", 0.62)

    Behavior on opacity {
      enabled: MotionPolicy.enabled
      NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
    }

    MouseArea {
      anchors.fill: parent
      acceptedButtons: Qt.AllButtons
      onWheel: function(wheel) { wheel.accepted = true }
    }
  }

  Card {
    id: closeCard

    visible: root.host.closePromptOpen || closeCard.opacity > 0.001
    opacity: root.host.closePromptOpen ? 1 : 0
    z: 501
    width: 380
    anchors.centerIn: parent
    height: closeColumn.implicitHeight + 2 * Ui.outerPad

    WheelHandler {
      blocking: true
      onWheel: function(wheel) { wheel.accepted = true }
    }

    Behavior on opacity {
      enabled: MotionPolicy.enabled
      NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
    }

    Column {
      id: closeColumn

      anchors.fill: parent.contentArea
      spacing: 12

      Text {
        text: root.host.pendingAction === "close" ? "Save this file?"
          : "Save your changes first?"
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontCardTitle
        font.bold: true
      }

      Text {
        width: parent.width
        text: "Your changes will be lost otherwise"
        color: Ui.tint("foreground_1", 0.75)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
        wrapMode: Text.WordWrap
      }

      Row {
        width: parent.width
        spacing: 8

        Button {
          width: (parent.width - 2 * parent.spacing) / 3
          label: "Cancel"
          tabStop: false
          onClicked: root.host.cancelPrompt()
        }
        Button {
          width: (parent.width - 2 * parent.spacing) / 3
          label: "Discard"
          danger: true
          tabStop: false
          onClicked: root.host.confirmDiscard()
        }
        Button {
          width: (parent.width - 2 * parent.spacing) / 3
          label: "Save"
          variant: "primary"
          tabStop: false
          onClicked: root.host.confirmSave()
        }
      }
    }
  }

  Card {
    id: conflictCard
    objectName: "textEditorConflict"

    visible: root.host.conflictOpen || conflictCard.opacity > 0.001
    opacity: root.host.conflictOpen ? 1 : 0
    z: 501
    width: 420
    anchors.centerIn: parent
    height: conflictColumn.implicitHeight + 2 * Ui.outerPad

    WheelHandler {
      blocking: true
      onWheel: function(wheel) { wheel.accepted = true }
    }

    Behavior on opacity {
      enabled: MotionPolicy.enabled
      NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
    }

    Column {
      id: conflictColumn

      anchors.fill: parent.contentArea
      spacing: 12

      Text {
        text: "File changed on disk"
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontCardTitle
        font.bold: true
      }

      Text {
        width: parent.width
        text: root.host._conflictPath === "" ? ""
          : root.host.displayPath
        color: Ui.tint("foreground_1", 0.75)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
        elide: Text.ElideRight
      }

      Text {
        width: parent.width
        text: root.host._conflictDirty
          ? "This file was changed by another program while you were editing. Reloading discards your changes; overwriting replaces the disk version with yours. Keeping yours leaves the disk version untouched and pauses Auto Save for this file until you save or overwrite."
          : "This file was changed by another program. Reload to see its version, or keep editing — a later save will overwrite it."
        color: Ui.tint("foreground_1", 0.75)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
        wrapMode: Text.WordWrap
      }

      Row {
        width: parent.width
        spacing: 8

        Button {
          width: (parent.width - 2 * parent.spacing) / 3
          label: "Keep mine"
          variant: "primary"
          tabStop: false
          onClicked: root.host._conflictAction("keep")
        }
        Button {
          width: (parent.width - 2 * parent.spacing) / 3
          label: "Reload"
          danger: root.host._conflictDirty
          tabStop: false
          onClicked: root.host._conflictAction("reload")
        }
        Button {
          width: (parent.width - 2 * parent.spacing) / 3
          label: "Save As..."
          tabStop: false
          onClicked: {
            root.host.conflictOpen = false
            root.host._conflictSaveAsPending = true
            root.host.openSavePicker()
          }
        }
      }

      Button {
        width: parent.width
        label: "Overwrite disk version"
        danger: true
        tabStop: false
        onClicked: root.host._conflictAction("overwrite")
      }
    }
  }

  // ---- external picker shield ----
  Rectangle {
    objectName: "textEditorPickerShield"

    anchors.fill: parent
    visible: root.host.externalPickerOpen
    z: 700
    color: Ui.tint("background_0", 0.45)

    MouseArea {
      anchors.fill: parent
      acceptedButtons: Qt.AllButtons
    }
  }
}
