pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Effects
import Vibranium.Common.Ui 1.0
import "../Vibranium/Common/Core/text/StringUtils.js" as SU

// Overlays above the Media Player chrome: the slideshow settings popover,
// the in-window context menu and the modal prompts/Save As card. All state
// and verbs stay with the holder; this item binds to `root.holder` and
// routes every action back, while the live toolbar geometry and content
// extent arrive through explicit required properties. The two Save As fields
// are aliased out so the holder can seed and focus them.
Item {
  id: root

  required property var holder
  required property var toolbar
  required property var toolbarRow
  required property var slideBtn
  required property var content

  readonly property alias saveFolderInput: folderField
  readonly property alias saveNameInput: nameField

  anchors.fill: parent

// ---- slideshow settings ----
//
// A popover under the toolbar, centred on its own button. It is a
// sibling of the chrome rather than a child of the button, so a short
// window cannot clip it and the dock below it is never covered by two
// surfaces at once. The x still maps from the button: anchoring the
// panel to the window's right edge put it nowhere near the icon it
// belongs to.
DismissNet {
  z: 24
  gate: root.holder.slideOpen
  onDismissed: root.holder.slideOpen = false
}

// While the settings are open the popover owns the pointer: no toolbar
// glyph lights up underneath. This catcher takes hover but no button,
// so clicks still fall through to the dismiss net and the panel above.
MouseArea {
  anchors.fill: parent
  z: 24.1
  enabled: root.holder.slideOpen && root.holder.topbarShown
  hoverEnabled: true
  acceptedButtons: Qt.NoButton
}

SoftShadow {
  host: slidePanel
  blur: 22
  color: "#80000000"
  visible: slidePanel.visible
  z: 24.5
}

Rectangle {
  id: slidePanel

  visible: root.holder.slideOpen && root.holder.topbarShown
  // The toolbar is a sibling of this overlay inside the window's content
  // item, not of the panel here, so follow its live edge through y rather
  // than an anchor chain that cannot resolve across components.
  y: root.toolbar.y + root.toolbar.height + 6
  width: 300
  x: {
    // The button is a direct child of the toolbar row. Summing the live
    // offsets keeps the panel under it when the toolbar's presence
    // changes; `mapToItem` here would capture the first layout point
    // because its x/y reads happen inside C++.
    const mid = root.toolbar.x + root.toolbarRow.x + root.slideBtn.x + root.slideBtn.width / 2
    return Math.max(12, Math.min(parent.width - width - 12,
      mid - width / 2))
  }
  height: slideColumn.implicitHeight + 28
  z: 25
  radius: RoundingPolicy.radius
  color: Ui.solid("background_1")
  border.width: 1
  border.color: Ui.tint("foreground_0", 0.24)

  Column {
    id: slideColumn

    x: 14
    y: 14
    width: parent.width - 28
    spacing: 10

    SliderRow {
      width: parent.width
      label: "Interval"
      value: root.holder.slideMs / 1000
      from: root.holder.slideMinMs / 1000
      to: root.holder.slideMaxMs / 1000
      step: 1
      resetValue: 5
      displayDecimals: 0
      displaySuffix: " s"
      onMoved: function(v) { root.holder.slideMs = Math.round(v) * 1000 }
    }

    Row {
      width: parent.width
      spacing: 5

      Text {
        id: slideFolderCaption
        text: "Folder"
        color: Ui.tint("foreground_0", 0.58)
        font.pixelSize: Ui.fontM
        font.family: Ui.fontFamily
      }
      Dot {
        id: slideFolderDot
        anchors.verticalCenter: parent.verticalCenter
        color: Ui.tint("foreground_0", 0.58)
      }
      Text {
        width: parent.width - slideFolderCaption.implicitWidth
          - slideFolderDot.implicitWidth - 10
        text: root.holder.slideFolderLabel
        color: root.holder.slideFolder !== "" ? Ui.solid("accent")
          : Ui.tint("foreground_0", 0.72)
        font.pixelSize: Ui.fontM
        font.family: Ui.fontFamily
        font.weight: root.holder.slideFolder !== "" ? Font.DemiBold : Font.Normal
        elide: Text.ElideMiddle
      }
    }

    Row {
      width: parent.width
      spacing: 8

      MediaPlayerDialogButton {
        animOn: root.holder.animOn
        width: (parent.width - parent.spacing) / 2
        label: root.holder.slideFolderBusy ? "Choosing…" : "Choose folder"
        enabled: !root.holder.slideFolderBusy
        onClicked: root.holder.chooseSlideFolder()
      }
      MediaPlayerDialogButton {
        animOn: root.holder.animOn
        width: (parent.width - parent.spacing) / 2
        label: "This folder"
        enabled: root.holder.slideFolder !== ""
        onClicked: root.holder.useCurrentFolder()
      }
    }

    Row {
      width: parent.width
      spacing: 8

      MediaPlayerDialogButton {
        animOn: root.holder.animOn
        width: (parent.width - parent.spacing) / 2
        label: root.holder.slideActive ? "Stop" : "Start"
        primary: !root.holder.slideActive
        enabled: root.holder.hasFile || root.holder.folderModel.count > 0
          || root.holder.slideFolder !== ""
        onClicked: {
          if (root.holder.slideActive) root.holder.stopSlideshow()
          else root.holder.startSlideshow()
        }
      }
      MediaPlayerDialogButton {
        animOn: root.holder.animOn
        width: (parent.width - parent.spacing) / 2
        label: "Close"
        onClicked: root.holder.slideOpen = false
      }
    }
  }
}

// ---- context menu ----
//
// In-window, not a popup surface: the viewer is a plain toplevel, so the
// menu is an item above the chrome and needs no second window to be
// reachable. The net underneath is what dismisses it - a press anywhere
// else closes the menu instead of reaching the picture behind it.
DismissNet {
  z: 20
  gate: root.holder.menuOpen
  onDismissed: root.holder.closeMenu()
}

ContextMenu {
  objectName: "mediaContextMenu"
  // The viewer owns the open flag and every entry closes it explicitly,
  // so activation must not break the `open` binding with its own close.
  autoClose: false
  open: root.holder.menuOpen
  point: Qt.point(root.holder.menuX, root.holder.menuY)
  boundWidth: root.content.width
  boundHeight: root.content.height
  z: 21
  entries: root.holder.menuEntries

  onActivated: entry => root.holder.runMenuEntry(entry.action)
}

// ---- in-window prompts and Save As ----
//
// A real in-window modal instead of QtQuick.Dialogs' FileDialog: the
// platform picker's fallback layout is not ours to align, and this form
// uses the same type scale and field chrome as the edit dock. It also
// gives the close and overwrite decisions one place to live.
Item {
  id: dialogLayer

  anchors.fill: parent
  // Input follows the open mode and the exit fade, never the mount
  // flag alone. A modal that has faded out but not yet been retired
  // must never eat a click meant for the toolbar; this is the layer
  // every control sits under. The mode term keeps the card focusable
  // on the frame it opens, before its entrance animation advances.
  enabled: root.holder.dialogMode !== "" || root.holder.dialogReveal > 0
  visible: root.holder._dialogMounted
  z: 40

  Rectangle {
    anchors.fill: parent
    color: Ui.tint("background_0", 0.62)
    opacity: root.holder.dialogReveal
  }

  MouseArea {
    anchors.fill: parent
    enabled: root.holder.dialogMode !== "" || root.holder.dialogReveal > 0
  }

  SoftShadow {
    host: dialogCard
    blur: 28
    color: "#90000000"
    // The backdrop and card fade on close; the halo must follow them or
    // it hangs over the picture for the rest of the close animation.
    opacity: root.holder.dialogReveal
    visible: root.holder.dialogReveal > 0
  }

  Rectangle {
    id: dialogCard

    anchors.centerIn: parent
    width: Math.min(root.holder.dialogKind === "save" ? 540 : 430,
      Math.max(280, root.content.width - 48))
    height: dialogColumn.implicitHeight + 40
    opacity: root.holder.dialogReveal
    scale: 0.97 + 0.03 * root.holder.dialogReveal
    radius: RoundingPolicy.radius
    color: Ui.solid("background_1")
    border.width: 1
    border.color: Ui.tint("foreground_0", 0.22)

    Column {
      id: dialogColumn

      x: 20
      y: 20
      width: parent.width - 40
      spacing: 12

      Text {
        width: parent.width
        text: root.holder.dialogKind === "close" ? "Unsaved changes"
          : root.holder.dialogKind === "overwrite" ? "Overwrite image?"
          : "Save edited image"
        color: Ui.solid("foreground_0")
        font.pixelSize: 17
        font.family: Ui.fontFamily
        font.weight: Font.DemiBold
      }

      Text {
        width: parent.width
        visible: root.holder.dialogKind !== "save"
        text: root.holder.dialogKind === "close"
          ? "Save your changes to "
            + (root.holder.currentFileName === "" ? "this image" : root.holder.currentFileName)
            + (root.holder._homePending ? " before leaving this image?"
              : " before closing?")
          : "Replace " + SU.basename(root.holder.pendingOverwriteTarget)
            + " with the edited image?"
        color: Ui.tint("foreground_0", 0.72)
        font.pixelSize: Ui.fontM
        font.family: Ui.fontFamily
        wrapMode: Text.WordWrap
      }

      Column {
        width: parent.width
        visible: root.holder.dialogKind === "save"
        spacing: 6

        Text {
          text: "Folder"
          color: Ui.tint("foreground_0", 0.68)
          font.pixelSize: Ui.fontS
          font.family: Ui.fontFamily
        }

        Rectangle {
          width: parent.width
          height: 36
          radius: RoundingPolicy.radius
          color: Ui.solid("background_2")
          border.width: 1
          border.color: folderField.activeFocus
            ? Ui.tint("accent", 0.7) : Ui.tint("foreground_0", 0.16)

          TextInput {
            id: folderField

            anchors.left: parent.left
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            anchors.leftMargin: 10
            anchors.rightMargin: 10
            text: root.holder.saveFolder
            color: Ui.solid("foreground_0")
            selectionColor: Ui.solid("accent")
            selectedTextColor: Ui.solid("background_0")
            font.pixelSize: Ui.fontM
            font.family: Ui.fontFamily
            selectByMouse: true
            clip: true
            onTextEdited: root.holder.saveFolder = text
          }
        }

        Text {
          text: "File name"
          color: Ui.tint("foreground_0", 0.68)
          font.pixelSize: Ui.fontS
          font.family: Ui.fontFamily
        }

        Rectangle {
          width: parent.width
          height: 36
          radius: RoundingPolicy.radius
          color: Ui.solid("background_2")
          border.width: 1
          border.color: nameField.activeFocus
            ? Ui.tint("accent", 0.7) : Ui.tint("foreground_0", 0.16)

          TextInput {
            id: nameField

            anchors.left: parent.left
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            anchors.leftMargin: 10
            anchors.rightMargin: 10
            text: root.holder.saveName
            color: Ui.solid("foreground_0")
            selectionColor: Ui.solid("accent")
            selectedTextColor: Ui.solid("background_0")
            font.pixelSize: Ui.fontM
            font.family: Ui.fontFamily
            selectByMouse: true
            clip: true
            onTextEdited: root.holder.saveName = text
            onAccepted: root.holder._submitSaveDialog()
          }
        }
      }

      Text {
        width: parent.width
        visible: root.holder.saveError !== ""
        text: root.holder.saveError
        color: Ui.solid("red")
        font.pixelSize: Ui.fontS
        font.family: Ui.fontFamily
        wrapMode: Text.WordWrap
      }

      Item {
        width: parent.width
        height: 34

        Row {
          anchors.right: parent.right
          spacing: 8

          MediaPlayerDialogButton {
            animOn: root.holder.animOn
            visible: root.holder.dialogKind === "close"
            label: "Discard"
            danger: true
            onClicked: root.holder._promptDiscard()
          }
          MediaPlayerDialogButton {
            animOn: root.holder.animOn
            visible: root.holder.dialogKind === "close"
            label: "Cancel"
            onClicked: root.holder._cancelDialog()
          }
          MediaPlayerDialogButton {
            animOn: root.holder.animOn
            visible: root.holder.dialogKind === "close"
            label: "Save"
            primary: true
            onClicked: root.holder._promptSaveAndClose()
          }

          MediaPlayerDialogButton {
            animOn: root.holder.animOn
            visible: root.holder.dialogKind === "overwrite"
            label: "Cancel"
            onClicked: root.holder._cancelDialog()
          }
          MediaPlayerDialogButton {
            animOn: root.holder.animOn
            visible: root.holder.dialogKind === "overwrite"
            label: "Overwrite"
            danger: true
            onClicked: root.holder._confirmOverwrite()
          }

          MediaPlayerDialogButton {
            animOn: root.holder.animOn
            visible: root.holder.dialogKind === "save"
            label: "Cancel"
            onClicked: root.holder._cancelDialog()
          }
          MediaPlayerDialogButton {
            animOn: root.holder.animOn
            visible: root.holder.dialogKind === "save"
            label: root.holder._saveCheckBusy ? "Checking..." : "Save"
            primary: true
            enabled: !root.holder._saveCheckBusy
            onClicked: root.holder._submitSaveDialog()
          }
        }
      }
    }
  }
}
}
