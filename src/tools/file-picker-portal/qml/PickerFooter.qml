pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Io 1.0

// Status bar and action footer for the portal file picker.
//
// Extracted from FilePickerWindow.qml: folder/file totals, portal choice
// controls, the path/filter fields, and the Cancel / Accept buttons. The
// window still owns the path draft, choice selection, target probing and
// settlement; this component binds presentation and emits the same actions.
Item {
  id: root

  required property var picker

  anchors.fill: parent

  readonly property Item statusBarItem: statusBar
  readonly property real footerTop: footer.y
  readonly property Item footerItem: footer
  readonly property Item pathFieldItem: pathField
  readonly property Item filterFieldItem: filterField

Rectangle {
  id: statusBar

  anchors.left: parent.left
  anchors.right: parent.right
  anchors.bottom: parent.bottom
  height: 26
  color: Ui.solid("background_1")

  MouseArea {
    anchors.fill: parent
    onClicked: picker._focusView()
  }

  Divider {
    anchors.left: parent.left
    anchors.right: parent.right
    anchors.top: parent.top
  }

  Row {
    anchors.left: parent.left
    anchors.leftMargin: Ui.m
    // A hidden label must not reserve its text width. Anchoring to the
    // visible label only while it shows keeps the row at the right edge
    // without the width: implicitWidth binding loop the engine reports.
    anchors.right: selectedLabel.visible ? selectedLabel.left : parent.right
    anchors.rightMargin: Ui.m
    anchors.verticalCenter: parent.verticalCenter
    spacing: 6

    Icon { size: 12; name: "file-folder"; colorKey: "foreground_1" }
    Text {
      anchors.verticalCenter: parent.verticalCenter
      text: picker.stats.folders + (picker.stats.folders === 1 ? " folder" : " folders")
      color: Ui.tint("foreground_1", 0.58)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontXs
      textFormat: Text.PlainText
    }
    Text {
      text: "|"
      color: Ui.tint("foreground_1", 0.22)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontXs
      textFormat: Text.PlainText
    }
    Icon { size: 12; name: "file"; colorKey: "foreground_1" }
    Text {
      anchors.verticalCenter: parent.verticalCenter
      text: picker.stats.files + (picker.stats.files === 1 ? " file" : " files")
        + (picker.stats.files > 0 ? ": " + FilePickerModel.formatSize(picker.stats.bytes) : "")
      color: Ui.tint("foreground_1", 0.58)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontXs
      textFormat: Text.PlainText
    }
    Text {
      visible: picker.freeBytes >= 0
      text: "|"
      color: Ui.tint("foreground_1", 0.22)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontXs
      textFormat: Text.PlainText
    }
    Icon {
      visible: picker.freeBytes >= 0
      size: 12
      name: "hard-drive"
      colorKey: "foreground_1"
    }
    Text {
      visible: picker.freeBytes >= 0
      anchors.verticalCenter: parent.verticalCenter
      text: "Free space: " + FilePickerModel.formatSize(picker.freeBytes)
      color: Ui.tint("foreground_1", 0.58)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontXs
      textFormat: Text.PlainText
    }
  }

  Text {
    id: selectedLabel

    anchors.right: parent.right
    anchors.rightMargin: Ui.m
    anchors.verticalCenter: parent.verticalCenter
    visible: picker.selectedPaths.length > 0
    text: picker.selectedPaths.length + " selected"
    color: Ui.tint("accent", 0.85)
    font.family: Ui.fontFamily
    font.pixelSize: Ui.fontXs
    textFormat: Text.PlainText
  }
}

Rectangle {
  id: footer

  anchors.left: parent.left
  anchors.right: parent.right
  anchors.bottom: statusBar.top
  height: 54 + (picker.choicesVisible ? picker.choices.length * 32 + 10 : 0)
  color: Ui.solid("background_1")

  Divider {
    anchors.left: parent.left
    anchors.right: parent.right
    anchors.top: parent.top
  }

  Column {
    anchors.fill: parent
    spacing: 0

    Item {
      width: parent.width
      height: picker.choicesVisible ? picker.choices.length * 32 + 10 : 0
      visible: picker.choicesVisible

      Column {
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: parent.top
        anchors.topMargin: 5
        spacing: 2

        Repeater {
          model: picker.choices

          delegate: Item {
            id: choiceRow
            required property var modelData
            width: parent.width
            height: 30
            readonly property string choiceId: String(modelData.id ?? "")
            readonly property var options: Array.isArray(modelData.options)
              ? modelData.options : []
            readonly property string selectedId: String(
              picker._choiceSelections[choiceId] ?? "")
            readonly property string selectedLabel: {
              for (let i = 0; i < choiceRow.options.length; i++) {
                if (String(choiceRow.options[i].id ?? "") === choiceRow.selectedId)
                  return String(choiceRow.options[i].label ?? choiceRow.options[i].id ?? "")
              }
              return choiceRow.selectedId
            }

            Row {
              anchors.left: parent.left
              anchors.leftMargin: Ui.m
              anchors.verticalCenter: parent.verticalCenter
              spacing: Ui.s

              Text {
                width: 150
                anchors.verticalCenter: parent.verticalCenter
                text: String(choiceRow.modelData.label ?? "")
                color: Ui.solid("foreground_0")
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontS
                elide: Text.ElideRight
                textFormat: Text.PlainText
              }

              Rectangle {
                id: choiceField
                visible: choiceRow.options.length > 0
                width: 210
                height: 26
                anchors.verticalCenter: parent.verticalCenter
                radius: RoundingPolicy.radius
                color: choiceHover.containsMouse || picker._menusView.choiceMenuObj.open
                  ? Ui.tint("foreground_1", 0.1) : Ui.solid("background_0")
                border.width: 1
                border.color: choiceHover.containsMouse || picker._menusView.choiceMenuObj.open
                  ? Ui.tint("accent", 0.5) : Ui.tint("foreground_1", 0.18)

                Text {
                  anchors.left: parent.left
                  anchors.leftMargin: Ui.s
                  anchors.right: parent.right
                  anchors.rightMargin: 28
                  anchors.verticalCenter: parent.verticalCenter
                  text: choiceRow.selectedLabel
                  color: Ui.solid("foreground_0")
                  font.family: Ui.fontFamily
                  font.pixelSize: Ui.fontS
                  elide: Text.ElideRight
                  textFormat: Text.PlainText
                }
                Icon {
                  anchors.right: parent.right
                  anchors.rightMargin: Ui.s
                  anchors.verticalCenter: parent.verticalCenter
                  size: 12
                  name: "chevron-right"
                  colorKey: "foreground_1"
                  rotation: picker._menusView.choiceMenuObj.open
                    && picker._choiceMenuId === choiceRow.choiceId ? -90 : 90
                }
                MouseArea {
                  id: choiceHover
                  anchors.fill: parent
                  hoverEnabled: true
                  cursorShape: Qt.ArrowCursor
                  onClicked: picker._openChoiceMenu(choiceRow.choiceId, choiceField)
                }
              }

              Row {
                visible: choiceRow.options.length === 0
                anchors.verticalCenter: parent.verticalCenter
                spacing: Ui.s

                CheckBox {
                  anchors.verticalCenter: parent.verticalCenter
                  checked: choiceRow.selectedId === "true"
                }
                Text {
                  anchors.verticalCenter: parent.verticalCenter
                  text: choiceRow.selectedId === "true" ? "Yes" : "No"
                  color: Ui.solid("foreground_0")
                  font.family: Ui.fontFamily
                  font.pixelSize: Ui.fontS
                  textFormat: Text.PlainText
                }
                MouseArea {
                  anchors.fill: parent
                  hoverEnabled: true
                  cursorShape: Qt.ArrowCursor
                  onClicked: {
                    const next = Object.assign({}, picker._choiceSelections)
                    next[choiceRow.choiceId] = choiceRow.selectedId === "true"
                      ? "false" : "true"
                    picker._choiceSelections = next
                  }
                }
              }
            }
          }
        }
      }
    }

    Item {
      id: footerMain

      width: parent.width
      height: 54

      MouseArea {
        anchors.fill: parent
        onClicked: picker._focusView()
      }

      InputField {
        id: pathField

        objectName: "filePickerPathField"
        anchors.left: parent.left
        anchors.leftMargin: Ui.s
        anchors.right: filterField.left
        anchors.rightMargin: Ui.s
        anchors.verticalCenter: parent.verticalCenter
        height: 30
        placeholder: picker.saveMode ? "Save as" : picker.folderMode ? "Folder" : "Path"
        leadingIcon: picker.pathIsDir ? "file-folder" : "file"
        fieldColor: Ui.solid("background_0")
        clearable: false
        pathSegmentKeys: true
        trailingInset: picker.pathText !== "" ? 28 : 0
        fontSize: Ui.fontS
        value: picker.pathText
        onEdited: (text) => { picker.pathText = text }
        onAccepted: (text) => picker._pathAccepted(text)
        onEscaped: picker._escape()
      }

      Rectangle {
        id: pathClear

        width: 24
        height: 24
        anchors.right: pathField.right
        anchors.rightMargin: 3
        anchors.verticalCenter: parent.verticalCenter
        radius: RoundingPolicy.radius
        visible: picker.pathText !== ""
        color: clearHover.containsMouse ? Ui.tint("red", 0.12) : "transparent"

        Icon {
          anchors.centerIn: parent
          size: 13
          name: "xmark"
          colorKey: "foreground_1"
          opacity: clearHover.containsMouse ? 0 : 1
          Behavior on opacity {
            enabled: MotionPolicy.enabled
            NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
          }
        }
        Icon {
          anchors.centerIn: parent
          size: 13
          name: "xmark"
          colorKey: "red"
          opacity: clearHover.containsMouse ? 1 : 0
          Behavior on opacity {
            enabled: MotionPolicy.enabled
            NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
          }
        }
        MouseArea {
          id: clearHover
          anchors.fill: parent
          hoverEnabled: true
          cursorShape: Qt.ArrowCursor
          onClicked: {
            picker.pathText = ""
            pathField.grabFocus()
          }
        }
        ToolTip {
          anchorItem: clearHover
          text: "Clear path"
          open: clearHover.containsMouse
          side: "top"
          maxWidth: 120
        }
      }

      Rectangle {
        id: filterField

        objectName: "filePickerFilterField"
        visible: picker.filters.length > 1
        anchors.right: cancelButton.left
        // Hidden (single-filter request), the button collapses to
        // zero width and margin: the path field anchors to its
        // left edge, so it must sit flush at the Cancel button
        // instead of reserving space for an invisible control.
        anchors.rightMargin: visible ? Ui.s : 0
        anchors.verticalCenter: parent.verticalCenter
        // The button carries the full filter name; it yields only
        // when the footer geometry (path field floor plus the
        // action buttons) truly leaves no room for the whole name.
        width: visible ? Math.min(Math.max(190, filterFooterLabel.implicitWidth + 72),
          Math.max(190, footerMain.width - cancelButton.width
            - actionButton.width - 4 * Ui.s - 160)) : 0
        height: 28
        radius: RoundingPolicy.radius
        color: filterFooterHover.containsMouse || picker._menusView.filterMenuObj.open
          ? Ui.tint("foreground_1", 0.1) : Ui.solid("background_1")
        border.width: 1
        border.color: filterFooterHover.containsMouse || picker._menusView.filterMenuObj.open
          ? Ui.tint("accent", 0.5) : Ui.tint("foreground_1", 0.18)

        Row {
          anchors.centerIn: parent
          spacing: Ui.s
          Icon {
            width: 14
            height: 14
            size: 14
            name: "filter"
            colorKey: "foreground_1"
          }
          Text {
            id: filterFooterLabel
            objectName: "filePickerFilterLabel"
            text: picker.activeFilter.name ?? "All files"
            color: Ui.tint("foreground_1", 0.82)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontXs
            elide: Text.ElideRight
            textFormat: Text.PlainText
          }
          Icon {
            width: 12
            height: 12
            size: 12
            name: "chevron-right"
            colorKey: "foreground_1"
            rotation: picker._menusView.filterMenuObj.open ? -90 : 90
          }
        }

        MouseArea {
          id: filterFooterHover
          anchors.fill: parent
          hoverEnabled: true
          cursorShape: Qt.ArrowCursor
          onClicked: {
            if (picker._menusView.filterMenuObj.open) {
              picker._menusView.closeFilterMenu()
              return
            }
            const entries = []
            for (let i = 0; i < picker.filters.length; i++) {
              entries.push({
                label: picker.filters[i].name,
                indicator: "radio",
                checked: i === picker.filterIndex,
                payload: i
              })
            }
            picker._menusView.openFilterMenuFor(
              filterField.mapToItem(picker.contentItem, 0, 0, filterField.width, filterField.height),
              entries, filterField.width)
          }
        }
        ToolTip {
          objectName: "filePickerFilterTip"
          anchorItem: filterFooterHover
          text: "File type filter"
          open: filterFooterHover.containsMouse
          suppressed: picker._menusView.filterMenuObj.open
          side: "top"
          maxWidth: 180
        }
      }

      Button {
        id: cancelButton

        objectName: "filePickerCancelButton"
        anchors.right: actionButton.left
        anchors.rightMargin: 6
        anchors.verticalCenter: parent.verticalCenter
        height: 28
        variant: "outline"
        label: "Cancel"
        onClicked: picker._svc.dismiss()
      }

      Button {
        id: actionButton

        anchors.right: parent.right
        anchors.rightMargin: Ui.s
        anchors.verticalCenter: parent.verticalCenter
        height: 28
        variant: "primary"
        enabled: !picker._validating && (picker.folderMode ? picker.dir !== ""
          : picker.saveMode ? picker.pathText.trim() !== ""
            && picker._kindProbed && picker._targetProbed
          : picker._selectedFiles().length > 0)
        label: {
          if (picker.saveMode)
            return picker.targetExists && !picker.replaceConfirmed ? "Replace"
              : (FilePickerModel.stripMnemonic(picker.request?.acceptLabel ?? "") || "Save")
          if (picker.folderMode)
            return FilePickerModel.stripMnemonic(picker.request?.acceptLabel ?? "") || "Select Folder"
          if (picker.multiple && picker.selectedPaths.length > 1)
            return FilePickerModel.stripMnemonic(picker.request?.acceptLabel ?? "")
              || ("Open " + picker.selectedPaths.length)
          return FilePickerModel.stripMnemonic(picker.request?.acceptLabel ?? "") || "Open"
        }
        onClicked: picker._acceptSelection()
      }

      Text {
        anchors.left: pathField.left
        anchors.right: pathField.right
        anchors.bottom: pathField.top
        anchors.bottomMargin: 1
        visible: picker.notice !== ""
        text: picker.notice
        color: Ui.solid("red")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontXs
        elide: Text.ElideRight
        textFormat: Text.PlainText
      }
    }
  }
}
}
