pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// Text-entry modal dialogs (document properties, text box and sticky
// note). The window holder owns dialogData and draft text; each card
// binds to the holder and commits through its named actions.
Item {
  id: root

  required property var win

  Loader {
    anchors.fill: parent
    z: 1
    active: root.win !== null && root.win.activeDialog === "properties"
    sourceComponent: Component {
      // Full-size host Item: Loader resizes its direct item to its own
      // size, so the fixed-size Card must sit inside this item.
      Item {
        anchors.fill: parent

  Card {
    id: propertiesCard

    objectName: "documentViewerPropertiesCard"
    visible: root.win !== null && root.win.activeDialog === "properties"
    anchors.centerIn: parent
    width: 480
    height: propsCol.implicitHeight + 2 * Ui.outerPad
    z: 1

    Column {
      id: propsCol

      anchors.fill: parent.contentArea
      spacing: 10

      Text {
        text: "Document properties"
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontCardTitle
        font.bold: true
      }
      Text {
        width: parent.width
        text: {
          if (root.win === null) return ""
          const pages = root.win.pageCount + (root.win.pageCount === 1 ? " page" : " pages")
          return pages + (root.win.currentPath !== "" ? " · " + root.win.currentPath : "")
        }
        color: Ui.tint("foreground_1", 0.62)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontXs
        elide: Text.ElideMiddle
      }

      Flickable {
        id: propsFlick

        objectName: "documentViewerPropertiesFlick"
        width: parent.width
        height: Math.min(400, propsFields.implicitHeight)
        contentWidth: width
        contentHeight: propsFields.implicitHeight
        clip: true
        boundsBehavior: Flickable.StopAtBounds

        Column {
          id: propsFields

          width: propsFlick.width
          spacing: 7

          Repeater {
            model: [
              { key: "title", label: "Title" },
              { key: "author", label: "Author" },
              { key: "subject", label: "Subject" },
              { key: "keywords", label: "Keywords" },
              { key: "creator", label: "Creator" },
              { key: "producer", label: "Producer" }
            ]
            delegate: Column {
              required property var modelData

              width: propsFields.width
              spacing: 3

              Text {
                text: modelData.label
                color: Ui.tint("foreground_1", 0.72)
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontXs
              }
              InputField {
                width: parent.width
                height: 30
                placeholder: modelData.label
                emacsKeys: false
                clearable: false
                idleAtStart: true
                value: root.win !== null
                  ? String(root.win.metaDraft[modelData.key] ?? "") : ""
                onEdited: text => { if (root.win) root.win.setMetaDraft(modelData.key, text) }
              }
            }
          }

          Column {
            width: propsFields.width
            spacing: 4
            visible: root.win !== null && root.win.signatureList.length > 0

            Text {
              text: "Digital signatures"
              color: Ui.tint("foreground_1", 0.72)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontXs
            }
            Repeater {
              model: root.win !== null ? root.win.signatureList : []
              delegate: Column {
                required property var modelData
                width: propsFields.width
                spacing: 2
                Text {
                  width: parent.width
                  elide: Text.ElideRight
                  text: {
                    const item = modelData
                    const who = String(item.name ?? "") !== "" ? String(item.name)
                      : (String(item.field ?? "") !== "" ? String(item.field) : "Signature field")
                    return who + " · " + String(item.status ?? "")
                  }
                  color: modelData.valid === true ? Ui.solid("green") : Ui.tint("foreground_0", 0.85)
                  font.family: Ui.fontFamily
                  font.pixelSize: Ui.fontS
                }
                Text {
                  width: parent.width
                  visible: String(modelData.reason ?? "") !== ""
                    || String(modelData.location ?? "") !== ""
                    || String(modelData.date ?? "") !== ""
                  text: {
                    const parts = []
                    if (String(modelData.reason ?? "") !== "") parts.push(String(modelData.reason))
                    if (String(modelData.location ?? "") !== "") parts.push(String(modelData.location))
                    if (String(modelData.date ?? "") !== "") parts.push(String(modelData.date))
                    return parts.join(" · ")
                  }
                  color: Ui.tint("foreground_1", 0.62)
                  font.family: Ui.fontFamily
                  font.pixelSize: Ui.fontXs
                  elide: Text.ElideRight
                }
              }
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
          spacing: 8
          Button {
            label: "Cancel"
            tabStop: false
            onClicked: if (root.win) root.win.cancelDialog()
          }
          Button {
            label: "Save"
            variant: "primary"
            tabStop: false
            onClicked: if (root.win) root.win.commitProperties()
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
    active: root.win !== null && root.win.activeDialog === "text"
    sourceComponent: Component {
      // Full-size host Item: Loader resizes its direct item to its own
      // size, so the fixed-size Card must sit inside this item.
      Item {
        anchors.fill: parent

      Card {
      id: textCard

      objectName: "documentViewerTextCard"
      visible: root.win !== null && root.win.activeDialog === "text"
      anchors.centerIn: parent
      property real boxW: 402
      property real boxH: 38
      property real _gripX: 0
      property real _gripY: 0
      property real _startW: 0
      property real _startH: 0
      width: boxW + 2 * Ui.outerPad
      height: textCol.implicitHeight + 2 * Ui.outerPad
      z: 1

      Component.onCompleted: {
        textCard.boxW = 402
        textCard.boxH = 38
        textEdit.text = root.win !== null ? String(root.win.dlgText ?? "") : ""
        Qt.callLater(() => textEdit.forceActiveFocus())
      }

    Column {
      id: textCol

      anchors.fill: parent.contentArea
      spacing: 9

      Text {
        text: "Add text"
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontCardTitle
        font.bold: true
      }
      Item {
        id: textBoxWrap
        width: parent.width
        height: Math.max(textCard.boxH, textEdit.contentHeight + 16)

        Rectangle {
          anchors.fill: parent
          radius: RoundingPolicy.radius
          color: Ui.solid("background_1")
          border.width: 1
          border.color: textEdit.activeFocus ? Ui.tint("accent", 0.6)
            : Ui.tint("foreground_1", 0.25)
        }

        Text {
          anchors.left: parent.left
          anchors.leftMargin: 8
          anchors.top: parent.top
          anchors.topMargin: 8
          visible: textEdit.text.length === 0
          text: "Text to place on the page"
          color: Ui.tint("foreground_1", 0.4)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontM
        }

        TextEdit {
          id: textEdit
          objectName: "documentViewerTextInput"
          x: 8
          y: 8
          width: parent.width - 16
          height: Math.max(22, contentHeight)
          textFormat: TextEdit.PlainText
          wrapMode: TextEdit.Wrap
          selectByMouse: true
          activeFocusOnPress: true
          color: Ui.solid("foreground_0")
          selectionColor: Ui.tint("accent", 0.35)
          selectedTextColor: Ui.solid("background_0")
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontM
          onTextChanged: {
            if (root.win !== null && textEdit.text !== String(root.win.dlgText ?? ""))
              root.win.dlgText = textEdit.text
          }
          Keys.onPressed: event => {
            if (event.key === Qt.Key_Escape) {
              if (root.win) root.win.cancelDialog()
              event.accepted = true
            }
          }
        }

        Item {
          id: textResizeGrip
          objectName: "documentViewerTextResizeGrip"
          anchors.right: parent.right
          anchors.bottom: parent.bottom
          width: 14
          height: 14

          Canvas {
            anchors.fill: parent
            onPaint: {
              const ctx = getContext("2d")
              ctx.clearRect(0, 0, width, height)
              ctx.strokeStyle = Ui.tint("foreground_1", 0.55)
              ctx.lineWidth = 1.4
              ctx.beginPath()
              ctx.moveTo(width - 2, height - 10)
              ctx.lineTo(width - 10, height - 2)
              ctx.moveTo(width - 2, height - 5)
              ctx.lineTo(width - 5, height - 2)
              ctx.stroke()
            }
          }

          MouseArea {
            anchors.fill: parent
            cursorShape: Qt.SizeFDiagCursor
            preventStealing: true
            onPressed: mouse => {
              const gp = mapToItem(null, mouse.x, mouse.y)
              textCard._gripX = gp.x
              textCard._gripY = gp.y
              textCard._startW = textCard.boxW
              textCard._startH = Math.max(textCard.boxH, textEdit.contentHeight + 16)
            }
            onPositionChanged: mouse => {
              if (!pressed) return
              const gp = mapToItem(null, mouse.x, mouse.y)
              const maxW = Math.max(180,
                root.width - 48 - 2 * Ui.outerPad)
              textCard.boxW = Math.max(180, Math.min(maxW,
                textCard._startW + (gp.x - textCard._gripX)))
              textCard.boxH = Math.max(38,
                textCard._startH + (gp.y - textCard._gripY))
            }
          }
        }
      }
      Text {
        text: "Font size"
        color: Ui.tint("foreground_1", 0.72)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontXs
      }
      Row {
        spacing: 6
        Repeater {
          model: [12, 16, 24, 32]
          delegate: Button {
            required property int modelData
            label: String(modelData)
            variant: "ghost"
            tabStop: false
            takesFocus: false
            selected: root.win !== null && Math.abs(root.win.dlgFontSize - modelData) < 0.5
            onClicked: if (root.win) root.win.dlgFontSize = modelData
          }
        }
      }
      DocumentViewerColorRow {
        width: parent.width
        color: root.win !== null ? root.win.dlgColor : "#1d1d1d"
        colors: root.win !== null ? root.win.colorPalette : []
        onPicked: color => { if (root.win) root.win.dlgColor = color }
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
            label: "Add"
            variant: "primary"
            tabStop: false
            onClicked: if (root.win) root.win.commitTextDialog()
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
    active: root.win !== null && (root.win.activeDialog === "note" || root.win.activeDialog === "noteEdit")
    sourceComponent: Component {
      // Full-size host Item: Loader resizes its direct item to its own
      // size, so the fixed-size Card must sit inside this item.
      Item {
        anchors.fill: parent

  Card {
    id: noteCard

    objectName: "documentViewerNoteCard"
    visible: root.win !== null
      && (root.win.activeDialog === "note" || root.win.activeDialog === "noteEdit")
    anchors.centerIn: parent
    width: noteCol.width + 2 * Ui.outerPad
    height: noteCol.implicitHeight + 2 * Ui.outerPad
    z: 1
    property real boxW: 390
    property real boxH: 96
    property real _gripX: 0
    property real _gripY: 0
    property real _startW: 0
    property real _startH: 0

    Component.onCompleted: {
      noteCard.boxW = 390
      noteCard.boxH = 96
      noteEdit.text = root.win !== null ? String(root.win.dlgText ?? "") : ""
      Qt.callLater(() => noteEdit.forceActiveFocus())
    }

    Column {
      id: noteCol

      width: noteCard.boxW
      anchors.left: parent.left
      anchors.leftMargin: Ui.outerPad
      anchors.top: parent.top
      anchors.topMargin: Ui.outerPad
      spacing: 9

      Text {
        text: root.win !== null && root.win.activeDialog === "noteEdit"
          ? "Edit sticky note" : "Add sticky note"
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontCardTitle
        font.bold: true
      }
      Rectangle {
        id: noteBox
        objectName: "documentViewerNoteInputFrame"
        width: parent.width
        height: noteCard.boxH
        radius: RoundingPolicy.radius
        color: Ui.solid("background_1")
        border.width: 1
        border.color: noteEdit.activeFocus ? Ui.tint("accent", 0.6)
          : Ui.tint("foreground_1", 0.25)
        clip: true

        Text {
          anchors.left: parent.left
          anchors.leftMargin: 8
          anchors.top: parent.top
          anchors.topMargin: 8
          visible: noteEdit.text.length === 0
          text: "Note text"
          color: Ui.tint("foreground_1", 0.4)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontM
        }

        Flickable {
          id: noteFlick
          anchors.fill: parent
          anchors.margins: 8
          contentWidth: width
          contentHeight: Math.max(height, noteEdit.contentHeight)
          clip: true
          boundsBehavior: Flickable.StopAtBounds
          interactive: contentHeight > height

          TextEdit {
            id: noteEdit
            objectName: "documentViewerNoteInput"
            width: noteFlick.width
            textFormat: TextEdit.PlainText
            wrapMode: TextEdit.Wrap
            selectByMouse: true
            activeFocusOnPress: true
            color: Ui.solid("foreground_0")
            selectionColor: Ui.tint("accent", 0.35)
            selectedTextColor: Ui.solid("background_0")
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontM
            onTextChanged: {
              if (root.win !== null && noteEdit.text !== String(root.win.dlgText ?? ""))
                root.win.dlgText = noteEdit.text
            }
            Keys.onPressed: event => {
              if (event.key === Qt.Key_Escape) {
                if (root.win) root.win.cancelDialog()
                event.accepted = true
              } else if (event.key === Qt.Key_Return && (event.modifiers & Qt.ControlModifier) !== 0) {
                if (root.win) root.win.commitNoteDialog()
                event.accepted = true
              }
            }
          }
        }

        Item {
          id: noteResizeGrip
          objectName: "documentViewerNoteResizeGrip"
          anchors.right: parent.right
          anchors.bottom: parent.bottom
          width: 14
          height: 14
          z: 2

          Canvas {
            anchors.fill: parent
            onPaint: {
              const ctx = getContext("2d")
              ctx.clearRect(0, 0, width, height)
              ctx.strokeStyle = Ui.tint("foreground_1", 0.55)
              ctx.lineWidth = 1.4
              ctx.beginPath()
              ctx.moveTo(width - 2, height - 10)
              ctx.lineTo(width - 10, height - 2)
              ctx.moveTo(width - 2, height - 5)
              ctx.lineTo(width - 5, height - 2)
              ctx.stroke()
            }
          }

          MouseArea {
            anchors.fill: parent
            cursorShape: Qt.SizeFDiagCursor
            preventStealing: true
            onPressed: mouse => {
              const gp = mapToItem(null, mouse.x, mouse.y)
              noteCard._gripX = gp.x
              noteCard._gripY = gp.y
              noteCard._startW = noteCard.boxW
              noteCard._startH = noteCard.boxH
            }
            onPositionChanged: mouse => {
              if (!pressed) return
              const gp = mapToItem(null, mouse.x, mouse.y)
              const maxW = Math.max(220, root.width - 48 - 2 * Ui.outerPad)
              noteCard.boxW = Math.max(220, Math.min(maxW,
                noteCard._startW + (gp.x - noteCard._gripX)))
              noteCard.boxH = Math.max(72,
                noteCard._startH + (gp.y - noteCard._gripY))
            }
          }
        }
      }
      Text {
        text: "Author (optional)"
        color: Ui.tint("foreground_1", 0.72)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontXs
      }
      InputField {
        objectName: "documentViewerNoteAuthorField"
        width: parent.width
        height: 32
        placeholder: "Author (optional)"
        emacsKeys: false
        clearable: false
        value: root.win !== null ? root.win.dlgAuthor : ""
        onEdited: text => { if (root.win) root.win.dlgAuthor = text }
        onAccepted: text => { if (root.win) root.win.commitNoteDialog() }
      }
      DocumentViewerColorRow {
        width: parent.width
        color: root.win !== null ? root.win.dlgColor : "#f1ac4b"
        colors: root.win !== null ? root.win.colorPalette : []
        onPicked: color => { if (root.win) root.win.dlgColor = color }
      }
      Item {
        width: parent.width
        height: 28
        Button {
          visible: root.win !== null && root.win.activeDialog === "noteEdit"
          anchors.left: parent.left
          anchors.verticalCenter: parent.verticalCenter
          label: "Delete"
          danger: true
          tabStop: false
          onClicked: if (root.win) root.win.deleteNoteEditor()
        }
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
            objectName: "documentViewerNoteCommit"
            label: root.win !== null && root.win.activeDialog === "noteEdit"
              ? "Save" : "Add note"
            variant: "primary"
            tabStop: false
            enabled: root.win !== null && String(root.win.dlgText ?? "").trim() !== ""
            onClicked: if (root.win) root.win.commitNoteDialog()
          }
        }
      }
    }
  }
      }
    }
  }

}
