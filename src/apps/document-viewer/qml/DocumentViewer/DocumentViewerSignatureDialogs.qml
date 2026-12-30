pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// Signature creation modal dialog. The window holder owns signature
// draft strokes, saved signatures and signing keys; this card binds
// those properties and dispatches signature dialog actions.
Item {
  id: root

  required property var win

  Loader {
    anchors.fill: parent
    z: 1
    active: root.win !== null && root.win.activeDialog === "signature"
    sourceComponent: Component {
      // Full-size host Item: Loader resizes its direct item to its own
      // size, so the fixed-size Card must sit inside this item.
      Item {
        anchors.fill: parent

  Card {
    id: signatureCard

    objectName: "documentViewerSignatureCard"
    visible: root.win !== null && root.win.activeDialog === "signature"
    anchors.centerIn: parent
    width: 460
    height: signatureCol.implicitHeight + 2 * Ui.outerPad
    z: 1

    Shortcut {
      sequence: "Ctrl+Z"
      enabled: root.win !== null && root.win.activeDialog === "signature"
        && root.win.dlgSigKind === "drawn"
      onActivated: if (root.win) root.win.sigUndoStroke()
    }

    Component.onCompleted: {
      keyPasswordField.revealed = false
      if (root.win !== null && root.win.dlgSigKind !== "drawn")
        Qt.callLater(() => signatureField.forceActiveFocus())
    }

    Column {
      id: signatureCol

      anchors.fill: parent.contentArea
      spacing: 9

      Text {
        text: root.win !== null && Number(root.win.dlgSavedIndex) >= 0
          ? "Edit signature" : "Signature"
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontCardTitle
        font.bold: true
      }

      Row {
        width: parent.width
        spacing: 6

        Button {
          objectName: "documentViewerSigTypeButton"
          width: (parent.width - parent.spacing) / 2
          height: 26
          label: "Type"
          variant: root.win !== null && root.win.dlgSigKind !== "drawn"
            && root.win.dlgSigKind !== "key" ? "primary" : "outline"
          tabStop: false
          takesFocus: false
          onClicked: if (root.win) root.win.sigPickKind("typed")
        }
        Button {
          objectName: "documentViewerSigDrawButton"
          width: (parent.width - parent.spacing) / 2
          height: 26
          label: "Draw"
          variant: root.win !== null && root.win.dlgSigKind === "drawn"
            ? "primary" : "outline"
          tabStop: false
          takesFocus: false
          onClicked: if (root.win) root.win.sigPickKind("drawn")
        }
      }

      Button {
        objectName: "documentViewerSigKeyButton"
        width: parent.width
        height: 26
        label: "Digital key (X.509 certificate)"
        variant: root.win !== null && root.win.dlgSigKind === "key"
          ? "primary" : "outline"
        tabStop: false
        takesFocus: false
        onClicked: if (root.win) root.win.sigPickKind("key")
      }

      Column {
        width: parent.width
        spacing: 8
        visible: root.win !== null && root.win.dlgSigKind !== "drawn"
          && root.win.dlgSigKind !== "key"

        InputField {
          id: signatureField
          width: parent.width
          height: 32
          placeholder: "Your name"
          emacsKeys: false
          clearable: false
          value: root.win !== null ? root.win.dlgText : ""
          onEdited: text => { if (root.win) root.win.dlgText = text }
          onAccepted: text => { if (root.win) root.win.commitSignatureDialog() }
        }
        Row {
          spacing: 6
          Repeater {
            model: [
              { id: "plain", label: "Plain" },
              { id: "bold", label: "Bold" },
              { id: "script", label: "Script" }
            ]
            delegate: Button {
              required property var modelData
              label: modelData.label
              variant: "ghost"
              tabStop: false
              takesFocus: false
              selected: root.win !== null && root.win.dlgStyle === modelData.id
              onClicked: if (root.win) root.win.dlgStyle = modelData.id
            }
          }
        }
      }

      Column {
        width: parent.width
        spacing: 6
        visible: root.win !== null && root.win.dlgSigKind === "drawn"

        Rectangle {
          id: sigPad
          objectName: "documentViewerSigPad"

          width: parent.width
          height: 170
          radius: 0
          color: "#f7f7f2"
          border.width: 1
          border.color: Ui.tint("foreground_1", 0.25)
          clip: true

          Canvas {
            id: padCanvas

            anchors.fill: parent
            property int rev: root.win !== null ? root.win.sigRev : 0
            onRevChanged: requestPaint()
            onWidthChanged: requestPaint()
            onHeightChanged: requestPaint()
            onPaint: {
              const ctx = getContext("2d")
              ctx.clearRect(0, 0, width, height)
              if (root.win === null) return
              const strokes = root.win._deepList(root.win.dlgStrokes)
              ctx.strokeStyle = String(root.win.dlgColor || "#111827")
              ctx.lineWidth = 2.4
              ctx.lineCap = "round"
              ctx.lineJoin = "round"
              for (let i = 0; i < strokes.length; i++) {
                const pts = root.win._list(strokes[i])
                if (pts.length === 0) continue
                ctx.beginPath()
                for (let j = 0; j < pts.length; j++) {
                  const x = Number(pts[j][0]) * width
                  const y = Number(pts[j][1]) * height
                  if (j === 0) ctx.moveTo(x, y)
                  else ctx.lineTo(x, y)
                }
                ctx.stroke()
              }
            }
          }

          Text {
            anchors.centerIn: parent
            visible: root.win === null || root.win._deepList(root.win.dlgStrokes).length === 0
            text: "Draw your signature here"
            color: Ui.tint("foreground_1", 0.42)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
          }

          MouseArea {
            id: sigPadMouse

            anchors.fill: parent
            acceptedButtons: Qt.LeftButton
            hoverEnabled: false
            cursorShape: Qt.CrossCursor
            preventStealing: true
            property bool drawing: false

            onPressed: mouse => {
              if (root.win === null) return
              sigPadMouse.drawing = true
              root.win.sigStrokeStart(mouse.x / width, mouse.y / height)
            }
            onPositionChanged: mouse => {
              if (sigPadMouse.drawing && root.win !== null)
                root.win.sigStrokeMove(mouse.x / width, mouse.y / height)
            }
            onReleased: mouse => {
              if (sigPadMouse.drawing && root.win !== null)
                root.win.sigStrokeMove(mouse.x / width, mouse.y / height)
              sigPadMouse.drawing = false
            }
            onCanceled: sigPadMouse.drawing = false
          }
        }

        Row {
          spacing: 8

          Button {
            label: "Clear"
            variant: "ghost"
            tabStop: false
            takesFocus: false
            enabled: root.win !== null && root.win._deepList(root.win.dlgStrokes).length > 0
            onClicked: if (root.win) root.win.clearSignatureDraft()
          }
          Text {
            anchors.verticalCenter: parent.verticalCenter
            text: "Draw with the pointer or a stylus."
            color: Ui.tint("foreground_1", 0.62)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
          }
        }
      }

      Column {
        width: parent.width
        spacing: 5
        visible: root.win !== null && root.win.dlgSigKind === "key"

        Text {
          text: "Certificate file (PKCS#12 or PEM)"
          color: Ui.tint("foreground_1", 0.72)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontXs
        }
        Row {
          width: parent.width
          spacing: 6
          InputField {
            objectName: "documentViewerKeyCertField"
            width: parent.width - certBrowse.width - parent.spacing
            height: 30
            placeholder: "/path/to/certificate.p12"
            emacsKeys: false
            clearable: false
            value: root.win !== null ? root.win.dlgKeyCert : ""
            onEdited: text => {
              if (root.win) { root.win.dlgKeyCert = text; root.win.dlgKeyError = "" }
            }
          }
          IconButton {
            id: certBrowse
            objectName: "documentViewerKeyCertBrowse"
            name: "file-folder"
            slotSize: 30
            iconSize: 15
            flat: true
            borderKey: "foreground_1"
            takesFocus: false
            tipText: "Choose certificate file"
            tipSide: "left"
            onClicked: if (root.win) root.win.pickSigningCert()
          }
        }
        Text {
          text: "Private key file (optional for PKCS#12)"
          color: Ui.tint("foreground_1", 0.72)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontXs
        }
        Row {
          width: parent.width
          spacing: 6
          InputField {
            objectName: "documentViewerKeyFileField"
            width: parent.width - keyBrowse.width - parent.spacing
            height: 30
            placeholder: "/path/to/private.key"
            emacsKeys: false
            clearable: false
            value: root.win !== null ? root.win.dlgKeyKey : ""
            onEdited: text => {
              if (root.win) { root.win.dlgKeyKey = text; root.win.dlgKeyError = "" }
            }
          }
          IconButton {
            id: keyBrowse
            objectName: "documentViewerKeyFileBrowse"
            name: "file-folder"
            slotSize: 30
            iconSize: 15
            flat: true
            borderKey: "foreground_1"
            takesFocus: false
            tipText: "Choose private key file"
            tipSide: "left"
            onClicked: if (root.win) root.win.pickSigningKey()
          }
        }
        Text {
          text: "Key password"
          color: Ui.tint("foreground_1", 0.72)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontXs
        }
        InputField {
          id: keyPasswordField
          objectName: "documentViewerKeyPasswordField"
          width: parent.width
          height: 34
          placeholder: "Password (not saved)"
          leadingIcon: "key"
          emacsKeys: false
          clearable: false
          sensitive: true
          echoMode: TextInput.Password
          revealable: true
          value: root.win !== null ? root.win.dlgKeyPassword : ""
          onEdited: text => {
            if (root.win) { root.win.dlgKeyPassword = text; root.win.dlgKeyError = "" }
          }
          onAccepted: text => { if (root.win) root.win.commitSignatureDialog() }
          onEscaped: if (root.win) root.win.cancelDialog()
        }
        Row {
          width: parent.width
          spacing: 6
          Column {
            width: (parent.width - parent.spacing) / 2
            spacing: 3
            Text {
              text: "Reason (optional)"
              color: Ui.tint("foreground_1", 0.72)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontXs
            }
            InputField {
              width: parent.width
              height: 30
              placeholder: "Approved"
              emacsKeys: false
              clearable: false
              value: root.win !== null ? root.win.dlgKeyReason : ""
              onEdited: text => { if (root.win) root.win.dlgKeyReason = text }
            }
          }
          Column {
            width: (parent.width - parent.spacing) / 2
            spacing: 3
            Text {
              text: "Location (optional)"
              color: Ui.tint("foreground_1", 0.72)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontXs
            }
            InputField {
              width: parent.width
              height: 30
              placeholder: "City"
              emacsKeys: false
              clearable: false
              value: root.win !== null ? root.win.dlgKeyLocation : ""
              onEdited: text => { if (root.win) root.win.dlgKeyLocation = text }
            }
          }
        }
        Text {
          width: parent.width
          wrapMode: Text.WordWrap
          visible: root.win !== null && root.win.signingSupported
          text: {
            if (root.win === null) return ""
            if (String(root.win.dlgKeyError ?? "") !== "") return root.win.dlgKeyError
            if (String(root.win.dlgKeySubject ?? "") !== "")
              return "Key ready: " + root.win.dlgKeySubject
            return "Uses a standard PDF certificate signature (PKCS#7/CMS)."
          }
          color: root.win !== null && String(root.win.dlgKeyError ?? "") !== ""
            ? Ui.solid("red") : Ui.tint("foreground_1", 0.72)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontXs
        }
        Text {
          width: parent.width
          wrapMode: Text.WordWrap
          visible: root.win !== null && !root.win.signingSupported
          text: "Key signing needs OpenSSL support in this build. Type and draw signatures still work."
          color: Ui.solid("red")
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontXs
        }
      }

      DocumentViewerColorRow {
        width: parent.width
        visible: root.win !== null && root.win.dlgSigKind !== "key"
        color: root.win !== null ? root.win.dlgColor : "#111827"
        colors: root.win !== null ? root.win.colorPalette : []
        onPicked: color => { if (root.win) root.win.dlgColor = color }
      }

      Rectangle {
        width: parent.width
        height: 64
        visible: root.win !== null && root.win.dlgSigKind !== "drawn"
          && root.win.dlgSigKind !== "key"
        radius: 0
        color: "#f7f7f2"
        border.width: 1
        border.color: Ui.tint("foreground_1", 0.25)

        Text {
          anchors.centerIn: parent
          width: parent.width - 24
          horizontalAlignment: Text.AlignHCenter
          elide: Text.ElideRight
          text: root.win !== null && String(root.win.dlgText).trim() !== ""
            ? root.win.dlgText : "Signature"
          color: root.win !== null ? root.win.dlgColor : "#111827"
          opacity: root.win !== null && String(root.win.dlgText).trim() !== "" ? 1 : 0.4
          // Typed signature preview fonts match renderTypedSignatureImage()
          // in src/documentviewerdoc.cpp (DejaVu Serif / DejaVu Sans).
          font.family: root.win !== null && root.win.dlgStyle === "script"
            ? "DejaVu Serif" : "DejaVu Sans"
          font.italic: root.win !== null && root.win.dlgStyle === "script"
          font.bold: root.win !== null && root.win.dlgStyle === "bold"
          font.pixelSize: 26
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
            label: root.win !== null && root.win.dlgSigKind === "key"
              ? "Unlock key"
              : (root.win !== null && root.win.pendingSignatureWidget !== null
                ? "Fill field"
                : (root.win !== null && Number(root.win.dlgSavedIndex) >= 0
                  ? "Update signature" : "Save signature"))
            variant: "primary"
            tabStop: false
            enabled: root.win !== null && root.win.signatureDraftReady
            onClicked: if (root.win) root.win.commitSignatureDialog()
          }
        }
      }
    }
  }
      }
    }
  }

}
