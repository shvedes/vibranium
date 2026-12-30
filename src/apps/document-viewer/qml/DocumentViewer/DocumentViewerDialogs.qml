pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// Modal dialog layer. The window holder owns activeDialog/dialogData and
// draft properties; each card only binds to them and calls the holder's
// commit/cancel functions.
Item {
  id: layer

  property var win: null
  property bool _settingsWasOpen: false

  anchors.fill: parent

  // Settings keeps its close animation alive after settingsOpen flips false:
  // the Loader stays active for a short grace period while reveal animates.
  Timer {
    id: settingsCloseTimer

    interval: 250
    repeat: false
  }

  Connections {
    target: layer.win
    ignoreUnknownSignals: true
    function onSettingsOpenChanged() {
      if (layer.win === null) return
      if (layer.win.settingsOpen) {
        layer._settingsWasOpen = true
        settingsCloseTimer.stop()
      } else if (layer._settingsWasOpen) {
        layer._settingsWasOpen = false
        settingsCloseTimer.restart()
      }
    }
  }

  Rectangle {
    anchors.fill: parent
    z: 0.5
    visible: layer.win !== null && layer.win.activeDialog !== ""
    color: Ui.tint("background_0", 0.62)

    MouseArea {
      anchors.fill: parent
      acceptedButtons: Qt.AllButtons
      onWheel: wheel => wheel.accepted = true
    }
  }

  // ---------------------------------------------------------------- settings
  Loader {
    id: settingsLoader
    anchors.fill: parent
    z: 0
    active: layer.win !== null && (layer.win.settingsOpen || settingsCloseTimer.running)
    sourceComponent: Component {
  SettingsCard {
    id: settingsCard

    anchors.fill: parent
    z: 0
    opened: layer.win !== null && layer.win.settingsOpen
    titleText: "Settings"
    scrimObjectName: "documentViewerSettingsScrim"
    cardObjectName: "documentViewerSettingsCard"
    scrollObjectName: "documentViewerSettingsScroll"
    bodySpacing: 8
    onCloseRequested: if (layer.win) layer.win.closeSettings()

    footerComponent: Component {
      Item {
        width: parent ? parent.width : 0
        height: parent ? parent.height : 0

        Button {
          objectName: "documentViewerSettingsDone"
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          label: "Done"
          variant: "primary"
          onClicked: if (layer.win) layer.win.closeSettings()
        }
      }
    }

    SettingsSection {
      objectName: "documentViewerSettingsBehaviorSection"
      text: "BEHAVIOR"
    }

    SettingsToggleRow {
      objectName: "documentViewerSettingsCopyOnSelectRow"
      title: "Copy on select"
      subtext: "Copy selected text to the clipboard"
      toggleObjectName: "documentViewerSettingsToggle_copyOnSelect"
      checkedValue: layer.win !== null && layer.win.copyOnSelect === true
      onToggled: checked => { if (layer.win) layer.win.setCopyOnSelect(checked) }
    }

    SettingsChoiceRow {
      objectName: "documentViewerSettingsDefaultFitRow"
      title: "Default fit"
      subtext: "Initial zoom when a document opens"
      options: [
        { value: "width", label: "Fit width" },
        { value: "page", label: "Fit page" }
      ]
      value: layer.win !== null ? String(layer.win.defaultFit ?? "width") : "width"
      optionObjectNamePrefix: "documentViewerSettingsDefaultFit_"
      onChosen: value => { if (layer.win) layer.win.setDefaultFit(value) }
    }

    SettingsToggleRow {
      objectName: "documentViewerSettingsTwoPageRow"
      title: "Two-page view"
      subtext: "Show two pages side by side"
      toggleObjectName: "documentViewerSettingsToggle_twoPageView"
      checkedValue: layer.win !== null && layer.win.twoPageView === true
      onToggled: checked => { if (layer.win) layer.win.setTwoPageView(checked) }
    }

    SettingsToggleRow {
      objectName: "documentViewerSettingsHideTabsRow"
      title: "Hide tabs when scrolling"
      subtext: "Hide the tab bar while you scroll down and show it when you scroll up"
      toggleObjectName: "documentViewerSettingsToggle_hideTabsOnScroll"
      checkedValue: layer.win !== null && layer.win.hideTabsOnScroll === true
      onToggled: checked => { if (layer.win) layer.win.setHideTabsOnScroll(checked) }
    }

    SettingsToggleRow {
      objectName: "documentViewerSettingsShowSidebarRow"
      title: "Show sidebar"
      subtext: "Show the sidebar and its tools"
      toggleObjectName: "documentViewerSettingsToggle_showSidebar"
      checkedValue: layer.win !== null && layer.win.sidebarVisible === true
      onToggled: checked => { if (layer.win) layer.win.setSidebarVisible(checked) }
    }

    SettingsToggleRow {
      objectName: "documentViewerSettingsRestoreLastDocumentRow"
      title: "Restore last document"
      subtext: "Open the last document when the app starts"
      toggleObjectName: "documentViewerSettingsToggle_restoreLastDocument"
      checkedValue: layer.win !== null && layer.win.restoreLastDocument === true
      onToggled: checked => { if (layer.win) layer.win.setRestoreLastDocument(checked) }
    }

    SettingsToggleRow {
      objectName: "documentViewerSettingsRememberLastPageRow"
      title: "Remember last page"
      subtext: "Open a document at the last page you viewed"
      toggleObjectName: "documentViewerSettingsToggle_rememberLastPage"
      checkedValue: layer.win !== null && layer.win.rememberLastPage === true
      onToggled: checked => { if (layer.win) layer.win.setRememberLastPage(checked) }
    }

    SettingsSection {
      objectName: "documentViewerSettingsOcrSection"
      text: "OCR"
    }

    Item {
      objectName: "documentViewerSettingsOcrLanguageRow"
      width: parent.width
      height: 34

      Column {
        anchors.left: parent.left
        anchors.leftMargin: Ui.s
        anchors.right: ocrLanguageField.left
        anchors.rightMargin: Ui.s
        anchors.verticalCenter: parent.verticalCenter
        spacing: 0

        Text {
          width: parent.width
          text: "Recognition language"
          color: Ui.solid("foreground_0")
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontM
          elide: Text.ElideRight
          textFormat: Text.PlainText
        }
        Text {
          width: parent.width
          text: "Language used by Recognize text (OCR)"
          color: Ui.tint("foreground_1", 0.55)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontXs
          elide: Text.ElideRight
          textFormat: Text.PlainText
        }
      }

      DropdownField {
        id: ocrLanguageField
        objectName: "documentViewerSettingsOcrLanguageField"
        anchors.right: parent.right
        anchors.rightMargin: Ui.s
        anchors.verticalCenter: parent.verticalCenter
        width: 190
        compact: true
        value: layer.win !== null ? layer.win._ocrLanguageLabel() : "Not available"
        dropdown: ocrLanguageDropdown
        available: layer.win !== null && layer.win._ocrLanguages().length > 0
      }
    }

    SettingsNavRow {
      objectName: "documentViewerSettingsOcrDiagnosticsRow"
      title: "OCR diagnostics"
      subtext: layer.win !== null ? layer.win._ocrStatusSummary() : ""
      onActivated: if (layer.win) layer.win.openOcrDiagnostics()
    }

    SettingsSection {
      objectName: "documentViewerSettingsAnnotationsSection"
      text: "ANNOTATIONS"
    }

    SettingsFieldRow {
      objectName: "documentViewerSettingsNoteAuthorRow"
      title: "Default note author"
      subtext: "Author names used in sticky notes"
      value: layer.win !== null ? String(layer.win.defaultNoteAuthor ?? "") : ""
      placeholder: "Your name (optional)"
      fieldObjectName: "documentViewerSettingsNoteAuthorField"
      fieldWidth: 180
      clearable: true
      onEdited: text => { if (layer.win) layer.win.setDefaultNoteAuthor(text) }
      onCommitted: text => { if (layer.win) layer.win.setDefaultNoteAuthor(text) }
    }

    SettingsSection {
      objectName: "documentViewerSettingsSignatureSection"
      text: "SIGNATURES"
    }

    Button {
      objectName: "documentViewerSettingsAddSignature"
      width: parent.width
      label: "Add signature"
      icon: "plus"
      onClicked: if (layer.win) layer.win.openSignatureFromSettings(-1)
    }

    Text {
      width: parent.width
      visible: layer.win === null || layer.win._list(layer.win.signatureLibrary).length === 0
      topPadding: 6
      bottomPadding: 6
      text: "No saved signatures yet. Choose Add signature to create one."
      color: Ui.tint("foreground_1", 0.6)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontS
      wrapMode: Text.WordWrap
    }

    Repeater {
      objectName: "documentViewerSavedSignatureRepeater"
      model: layer.win !== null ? layer.win._list(layer.win.signatureLibrary) : []

      delegate: Rectangle {
        id: savedRow

        required property var modelData
        required property int index
        readonly property bool current: layer.win !== null
          && layer.win.signatureMatchesCurrent(savedRow.modelData)
        readonly property string kind: String(modelData.kind ?? "typed") === "drawn"
          ? "drawn" : "typed"

        width: parent ? parent.width : 0
        height: 54
        radius: RoundingPolicy.radius
        color: Ui.tint("foreground_1", 0.05)
        border.width: 1
        border.color: savedRow.current
          ? Ui.tint("accent", 0.55) : Ui.tint("foreground_1", 0.15)

        MouseArea {
          anchors.fill: parent
          enabled: layer.win !== null && !savedRow.current
          cursorShape: enabled ? Qt.PointingHandCursor : Qt.ArrowCursor
          onClicked: if (layer.win) layer.win.useSavedSignature(savedRow.index)
        }

        Rectangle {
          id: savedPreview
          objectName: "documentViewerSavedSignaturePreview"
          anchors.left: parent.left
          anchors.leftMargin: 8
          anchors.verticalCenter: parent.verticalCenter
          width: 150
          height: 40
          radius: 0
          color: "#f7f7f2"
          clip: true

          Canvas {
            anchors.fill: parent
            anchors.margins: 3
            visible: savedRow.kind === "drawn"
            property var item: savedRow.modelData
            onItemChanged: requestPaint()
            onWidthChanged: requestPaint()
            onHeightChanged: requestPaint()
            onPaint: {
              const ctx = getContext("2d")
              ctx.clearRect(0, 0, width, height)
              if (item === null || item === undefined || layer.win === null) return
              const strokes = layer.win._deepList(item.strokes)
              ctx.strokeStyle = String(item.color ?? "#1d1d1d")
              ctx.lineWidth = 1.6
              ctx.lineCap = "round"
              ctx.lineJoin = "round"
              for (let i = 0; i < strokes.length; i++) {
                const pts = layer.win._list(strokes[i])
                if (pts.length < 2) continue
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
            anchors.fill: parent
            anchors.margins: 4
            visible: savedRow.kind !== "drawn"
            text: String(savedRow.modelData.text ?? "")
            color: String(savedRow.modelData.color ?? "#1d1d1d")
            // Matches renderTypedSignatureImage() in src/documentviewerdoc.cpp.
            font.family: String(savedRow.modelData.style) === "script"
              ? "DejaVu Serif" : "DejaVu Sans"
            font.italic: String(savedRow.modelData.style) === "script"
            font.bold: String(savedRow.modelData.style) === "bold"
            font.pixelSize: 14
            elide: Text.ElideRight
            horizontalAlignment: Text.AlignHCenter
            verticalAlignment: Text.AlignVCenter
          }
        }

        Column {
          anchors.left: savedPreview.right
          anchors.leftMargin: 10
          anchors.right: savedActions.left
          anchors.rightMargin: 8
          anchors.verticalCenter: parent.verticalCenter
          spacing: 2

          Text {
            width: parent.width
            text: savedRow.kind === "drawn"
              ? "Handwritten signature" : String(savedRow.modelData.text ?? "")
            color: Ui.solid("foreground_0")
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
            font.bold: true
            elide: Text.ElideRight
          }
          Text {
            width: parent.width
            text: savedRow.current
              ? "Current signature"
              : (savedRow.kind === "drawn" ? "Drawn" : "Typed")
                + " · " + (String(savedRow.modelData.style) === "bold" ? "Bold"
                  : String(savedRow.modelData.style) === "script" ? "Script" : "Plain")
            color: savedRow.current
              ? Ui.solid("accent") : Ui.tint("foreground_1", 0.62)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontXs
            elide: Text.ElideRight
          }
        }

        Row {
          id: savedActions
          anchors.right: parent.right
          anchors.rightMargin: 6
          anchors.verticalCenter: parent.verticalCenter
          spacing: 2

          IconButton {
            objectName: "documentViewerSavedSignatureEdit"
            name: "pencil"
            tipText: "Edit signature"
            tipSide: "top"
            slotSize: 26
            iconSize: 12
            flat: true
            takesFocus: false
            onClicked: if (layer.win) layer.win.openSignatureFromSettings(savedRow.index)
          }
          IconButton {
            objectName: "documentViewerSavedSignatureDelete"
            name: "trash"
            colorKey: "red"
            hoverColorKey: "red"
            tipText: "Delete signature"
            tipSide: "top"
            slotSize: 26
            iconSize: 12
            flat: true
            takesFocus: false
            onClicked: if (layer.win) layer.win.removeSavedSignature(savedRow.index)
          }
        }
      }
    }
  }
    }
  }

  // ------------------------------------------------------- OCR diagnostics
  Loader {
    id: ocrDiagLoader
    anchors.fill: parent
    z: 2
    active: layer.win !== null && layer.win.ocrDiagOpen
    sourceComponent: Component {
      // Full-size host Item: Loader resizes its direct item to its own size.
      Item {
        anchors.fill: parent

  SettingsCard {
    id: ocrDiagCard
    anchors.fill: parent
    opened: layer.win !== null && layer.win.ocrDiagOpen
    titleText: "OCR diagnostics"
    scrimObjectName: "documentViewerOcrDiagnosticsScrim"
    cardObjectName: "documentViewerOcrDiagnosticsCard"
    scrollObjectName: "documentViewerOcrDiagnosticsScroll"
    bodySpacing: 6
    onCloseRequested: if (layer.win) layer.win.closeOcrDiagnostics()

    footerComponent: Component {
      Item {
        width: parent ? parent.width : 0
        height: parent ? parent.height : 0

        Button {
          objectName: "documentViewerOcrDiagnosticsCopyReport"
          anchors.left: parent.left
          anchors.verticalCenter: parent.verticalCenter
          label: "Copy report"
          variant: "outline"
          enabled: layer.win !== null
            && layer.win._list(layer.win.ocrDiagnostics?.groups).length > 0
          onClicked: if (layer.win) layer.win._copyOcrDiagReport()
        }
        Row {
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          spacing: 8
          Button {
            objectName: "documentViewerOcrDiagnosticsRecheck"
            label: "Recheck"
            variant: "outline"
            onClicked: if (layer.win) layer.win._refreshOcrDiagnostics()
          }
          Button {
            objectName: "documentViewerOcrDiagnosticsDone"
            label: "Done"
            variant: "primary"
            onClicked: if (layer.win) layer.win.closeOcrDiagnostics()
          }
        }
      }
    }

    Item {
      width: parent.width
      height: 20

      Row {
        anchors.left: parent.left
        anchors.verticalCenter: parent.verticalCenter
        spacing: Ui.s

        Rectangle {
          objectName: "documentViewerOcrDiagnosticsSummaryDot"
          width: 8
          height: 8
          radius: Math.min(width / 2, RoundingPolicy.radius)
          anchors.verticalCenter: parent.verticalCenter
          color: layer.win !== null
            ? layer.win._ocrDiagSummaryColor(String(layer.win.ocrDiagnostics?.summary?.state ?? ""))
            : Ui.tint("foreground_1", 0.5)
        }
        Text {
          objectName: "documentViewerOcrDiagnosticsSummaryState"
          anchors.verticalCenter: parent.verticalCenter
          text: layer.win !== null
            ? layer.win._ocrDiagSummaryLabel(String(layer.win.ocrDiagnostics?.summary?.state ?? ""))
            : "Unknown"
          color: Ui.solid("foreground_0")
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontM
          font.bold: true
          textFormat: Text.PlainText
        }
      }

      Text {
        objectName: "documentViewerOcrDiagnosticsCheckCount"
        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
        text: (layer.win !== null ? Number(layer.win.ocrDiagnostics?.summary?.total ?? 0) : 0)
          + " checks"
        color: Ui.tint("foreground_1", 0.55)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
        textFormat: Text.PlainText
      }
    }

    Row {
      objectName: "documentViewerOcrDiagnosticsCounts"
      spacing: Ui.l
      Repeater {
        model: layer.win !== null ? layer.win._ocrDiagCountRows() : []
        delegate: Text {
          required property var modelData
          text: modelData.count + " " + modelData.state
          color: layer.win !== null
            ? layer.win._ocrDiagColor(String(modelData.state)) : Ui.solid("foreground_1")
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontS
          textFormat: Text.PlainText
        }
      }
    }

    Rectangle {
      objectName: "documentViewerOcrDiagnosticsHealthBar"
      width: parent.width
      height: 6
      radius: Math.min(height / 2, RoundingPolicy.radius)
      color: Ui.tint("foreground_1", 0.12)
      clip: true

      readonly property real total: layer.win !== null
        ? Number(layer.win.ocrDiagnostics?.summary?.total ?? 0) : 0

      Row {
        anchors.fill: parent
        spacing: 0
        Repeater {
          id: ocrHealthSegments
          model: layer.win !== null ? layer.win._ocrDiagCountRows() : []
          delegate: Rectangle {
            required property var modelData
            required property int index
            objectName: "documentViewerOcrDiagnosticsHealthSegment"
            readonly property real corner: Math.min(height / 2, RoundingPolicy.radius)
            width: parent.parent.total > 0
              ? parent.parent.width * Number(modelData.count) / parent.parent.total : 0
            height: parent.height
            radius: 0
            topLeftRadius: index === 0 ? corner : 0
            bottomLeftRadius: index === 0 ? corner : 0
            topRightRadius: index === ocrHealthSegments.count - 1 ? corner : 0
            bottomRightRadius: index === ocrHealthSegments.count - 1 ? corner : 0
            color: layer.win !== null
              ? layer.win._ocrDiagColor(String(modelData.state)) : "transparent"
          }
        }
      }
    }

    Text {
      objectName: "documentViewerOcrDiagnosticsEmpty"
      width: parent.width
      visible: layer.win === null
        || layer.win._list(layer.win.ocrDiagnostics?.groups).length === 0
      text: "No OCR diagnostics were reported."
      color: Ui.tint("foreground_1", 0.55)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontXs
      textFormat: Text.PlainText
    }

    Repeater {
      model: layer.win !== null ? layer.win._list(layer.win.ocrDiagnostics?.groups) : []
      delegate: Column {
        id: ocrDiagGroup
        required property var modelData
        readonly property var checks: layer.win !== null
          ? layer.win._list(modelData.checks) : []
        width: parent ? parent.width : 0
        spacing: 0

        SettingsSection {
          text: String(ocrDiagGroup.modelData.title ?? "")
          air: Ui.l
        }

        Repeater {
          model: ocrDiagGroup.checks
          delegate: Column {
            id: ocrDiagCheck
            required property var modelData
            readonly property string checkId: String(modelData.id ?? "")
            readonly property string checkState: String(modelData.state ?? "")
            readonly property string checkDescription: String(modelData.description ?? "")
            readonly property string checkMessage: String(modelData.message ?? "")
            readonly property string checkDetails: {
              const rows = layer.win !== null ? layer.win._list(modelData.details) : []
              const lines = []
              for (let i = 0; i < rows.length; i++) lines.push(String(rows[i]))
              return lines.join("\n")
            }
            readonly property string checkImpact: String(modelData.impact ?? "")
            readonly property string checkResolution: String(modelData.resolution ?? "")
            width: parent ? parent.width : 0
            spacing: 3
            bottomPadding: Ui.s

            Item {
              width: parent.width
              height: Math.max(checkNameText.implicitHeight, statusLabel.implicitHeight)

              Text {
                id: checkNameText
                anchors.left: parent.left
                anchors.verticalCenter: parent.verticalCenter
                text: ocrDiagCheck.checkId
                color: Ui.solid("foreground_0")
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontS
                font.bold: true
                textFormat: Text.PlainText
              }

              Text {
                anchors.left: checkNameText.right
                anchors.leftMargin: Ui.s
                anchors.right: statusLabel.left
                anchors.rightMargin: Ui.m
                anchors.verticalCenter: parent.verticalCenter
                visible: ocrDiagCheck.checkDescription !== ""
                text: ocrDiagCheck.checkDescription
                color: Ui.tint("foreground_1", 0.5)
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontXs
                elide: Text.ElideRight
                textFormat: Text.PlainText
              }

              Text {
                id: statusLabel
                objectName: "documentViewerOcrDiagnosticsStatus"
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                text: ocrDiagCheck.checkState
                color: layer.win !== null
                  ? layer.win._ocrDiagColor(ocrDiagCheck.checkState) : Ui.solid("foreground_1")
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontS
                font.bold: true
                textFormat: Text.PlainText
              }
            }

            Item {
              objectName: "documentViewerOcrDiagnosticsMessage"
              x: Ui.m
              width: parent.width - Ui.m
              height: messageColumn.implicitHeight

              Rectangle {
                objectName: "documentViewerOcrDiagnosticsAccent"
                width: 2
                height: parent.height
                radius: 1
                color: layer.win !== null
                  ? layer.win._ocrDiagColor(ocrDiagCheck.checkState) : Ui.solid("foreground_1")
              }

              Column {
                id: messageColumn
                anchors.left: parent.left
                anchors.leftMargin: Ui.s + 2
                anchors.right: parent.right
                spacing: 1

                Text {
                  width: parent.width
                  visible: ocrDiagCheck.checkMessage !== ""
                  text: ocrDiagCheck.checkMessage
                  color: Ui.tint("foreground_0", 0.88)
                  font.family: Ui.fontFamily
                  font.pixelSize: Ui.fontS
                  wrapMode: Text.WordWrap
                  textFormat: Text.PlainText
                }
                Text {
                  width: parent.width
                  visible: ocrDiagCheck.checkDetails !== ""
                  text: ocrDiagCheck.checkDetails
                  color: Ui.tint("foreground_1", 0.55)
                  font.family: Ui.fontFamily
                  font.pixelSize: Ui.fontS
                  wrapMode: Text.WordWrap
                  textFormat: Text.PlainText
                }
                Text {
                  width: parent.width
                  visible: ocrDiagCheck.checkImpact !== ""
                  text: "Impact: " + ocrDiagCheck.checkImpact
                  color: Ui.tint("foreground_1", 0.8)
                  font.family: Ui.fontFamily
                  font.pixelSize: Ui.fontS
                  wrapMode: Text.WordWrap
                  textFormat: Text.PlainText
                }
                Text {
                  width: parent.width
                  visible: ocrDiagCheck.checkResolution !== ""
                  text: "Resolution: " + ocrDiagCheck.checkResolution
                  color: Ui.tint("foreground_1", 0.5)
                  font.family: Ui.fontFamily
                  font.pixelSize: Ui.fontXs
                  wrapMode: Text.WordWrap
                  textFormat: Text.PlainText
                }
              }
            }
          }
        }
      }
    }
  }
      }
    }
  }

  // Shared list for the OCR language choice in Settings. It sits above the
  // settings and diagnostics cards and anchors to the field that opened it.
  Dropdown {
    id: ocrLanguageDropdown
    objectName: "documentViewerSettingsOcrLanguageMenu"
    anchors.fill: parent
    z: 3
    minWidth: 190
    maxWidth: 360
    maxHeight: 320
    title: "OCR language"
    entries: layer.win !== null ? layer.win._ocrLanguageEntries() : []
    currentId: layer.win !== null ? layer.win._ocrLanguageValue() : ""
    onActivated: entry => {
      if (layer.win) layer.win.setOcrLanguage(String(entry?.id ?? ""))
    }
  }

  // ---------------------------------------------------------------- password
  Loader {
    anchors.fill: parent
    z: 1
    active: layer.win !== null && layer.win.activeDialog === "password"
    sourceComponent: Component {
      // Full-size host Item: Loader resizes its direct item to its own
      // size, so the fixed-size Card must sit inside this item.
      Item {
        anchors.fill: parent

  Card {
    id: passwordCard

    objectName: "documentViewerPasswordCard"
    visible: layer.win !== null && layer.win.activeDialog === "password"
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
        text: layer.win !== null ? layer.win._fileName(layer.win.dialogData.path) : ""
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
        value: layer.win !== null ? layer.win.passwordDraft : ""
        onEdited: text => { if (layer.win) layer.win.passwordDraft = text }
        onAccepted: text => { if (layer.win) layer.win.submitPassword() }
      }
      Text {
        width: parent.width
        visible: layer.win !== null && String(layer.win.dialogData.error ?? "") !== ""
        text: layer.win !== null ? String(layer.win.dialogData.error ?? "") : ""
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
            onClicked: if (layer.win) layer.win.cancelDialog()
          }
          Button {
            label: "Unlock"
            variant: "primary"
            tabStop: false
            onClicked: if (layer.win) layer.win.submitPassword()
          }
        }
      }
    }
  }
      }
    }
  }

  // ---------------------------------------------------------------- unsaved
  Loader {
    anchors.fill: parent
    z: 1
    active: layer.win !== null && layer.win.activeDialog === "unsaved"
    sourceComponent: Component {
      // Full-size host Item: Loader resizes its direct item to its own
      // size, so the fixed-size Card must sit inside this item.
      Item {
        anchors.fill: parent

  Card {
    id: unsavedCard

    objectName: "documentViewerUnsavedCard"
    visible: layer.win !== null && layer.win.activeDialog === "unsaved"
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
          if (layer.win === null) return ""
          const suffix = " has unsaved changes. Your changes will be lost if you don't save them."
          if (layer.win.currentPath === "") return "This document" + suffix
          const safe = String(layer.win._fileName(layer.win.currentPath))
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
            onClicked: if (layer.win) layer.win.cancelDialog()
          }
          Button {
            label: "Discard"
            danger: true
            tabStop: false
            takesFocus: false
            onClicked: if (layer.win) layer.win.discardPending()
          }
          Button {
            label: "Save"
            variant: "primary"
            tabStop: false
            takesFocus: false
            onClicked: if (layer.win) layer.win.confirmSaveFromPrompt()
          }
        }
      }
    }
  }
      }
    }
  }

  // ---------------------------------------------------------------- confirm
  Loader {
    anchors.fill: parent
    z: 1
    active: layer.win !== null && layer.win.activeDialog === "confirm"
    sourceComponent: Component {
      // Full-size host Item: Loader resizes its direct item to its own
      // size, so the fixed-size Card must sit inside this item.
      Item {
        anchors.fill: parent

  Card {
    id: confirmCard

    objectName: "documentViewerConfirmCard"
    visible: layer.win !== null && layer.win.activeDialog === "confirm"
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
        text: layer.win !== null ? String(layer.win.dialogData.title ?? "Confirm") : ""
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontCardTitle
        font.bold: true
        wrapMode: Text.WordWrap
      }
      Text {
        width: parent.width
        text: layer.win !== null ? String(layer.win.dialogData.message ?? "") : ""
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
            onClicked: if (layer.win) layer.win.cancelDialog()
          }
          Button {
            objectName: "documentViewerConfirmAccept"
            label: layer.win !== null
              ? String(layer.win.dialogData.confirmLabel ?? "Confirm") : "Confirm"
            danger: true
            tabStop: false
            onClicked: if (layer.win) layer.win.confirmAccepted()
          }
        }
      }
    }
  }
      }
    }
  }

  // ---------------------------------------------------------------- error
  Loader {
    anchors.fill: parent
    z: 1
    active: layer.win !== null && layer.win.activeDialog === "error"
    sourceComponent: Component {
      // Full-size host Item: Loader resizes its direct item to its own
      // size, so the fixed-size Card must sit inside this item.
      Item {
        anchors.fill: parent

  Card {
    id: errorCard

    objectName: "documentViewerErrorCard"
    visible: layer.win !== null && layer.win.activeDialog === "error"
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
        text: layer.win !== null ? String(layer.win.dialogData.title ?? "Something went wrong") : ""
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontCardTitle
        font.bold: true
        wrapMode: Text.WordWrap
      }
      Text {
        width: parent.width
        text: layer.win !== null ? String(layer.win.dialogData.message ?? "") : ""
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
            onClicked: if (layer.win) layer.win.cancelDialog()
          }
        }
      }
    }
  }
      }
    }
  }

  // ---------------------------------------------------------------- properties
  Loader {
    anchors.fill: parent
    z: 1
    active: layer.win !== null && layer.win.activeDialog === "properties"
    sourceComponent: Component {
      // Full-size host Item: Loader resizes its direct item to its own
      // size, so the fixed-size Card must sit inside this item.
      Item {
        anchors.fill: parent

  Card {
    id: propertiesCard

    objectName: "documentViewerPropertiesCard"
    visible: layer.win !== null && layer.win.activeDialog === "properties"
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
          if (layer.win === null) return ""
          const pages = layer.win.pageCount + (layer.win.pageCount === 1 ? " page" : " pages")
          return pages + (layer.win.currentPath !== "" ? " · " + layer.win.currentPath : "")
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
                value: layer.win !== null
                  ? String(layer.win.metaDraft[modelData.key] ?? "") : ""
                onEdited: text => { if (layer.win) layer.win.setMetaDraft(modelData.key, text) }
              }
            }
          }

          Column {
            width: propsFields.width
            spacing: 4
            visible: layer.win !== null && layer.win.signatureList.length > 0

            Text {
              text: "Digital signatures"
              color: Ui.tint("foreground_1", 0.72)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontXs
            }
            Repeater {
              model: layer.win !== null ? layer.win.signatureList : []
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
            onClicked: if (layer.win) layer.win.cancelDialog()
          }
          Button {
            label: "Save"
            variant: "primary"
            tabStop: false
            onClicked: if (layer.win) layer.win.commitProperties()
          }
        }
      }
    }
  }
      }
    }
  }

  // ---------------------------------------------------------------- text box
  Loader {
    anchors.fill: parent
    z: 1
    active: layer.win !== null && layer.win.activeDialog === "text"
    sourceComponent: Component {
      // Full-size host Item: Loader resizes its direct item to its own
      // size, so the fixed-size Card must sit inside this item.
      Item {
        anchors.fill: parent

      Card {
      id: textCard

      objectName: "documentViewerTextCard"
      visible: layer.win !== null && layer.win.activeDialog === "text"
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
        textEdit.text = layer.win !== null ? String(layer.win.dlgText ?? "") : ""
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
            if (layer.win !== null && textEdit.text !== String(layer.win.dlgText ?? ""))
              layer.win.dlgText = textEdit.text
          }
          Keys.onPressed: event => {
            if (event.key === Qt.Key_Escape) {
              if (layer.win) layer.win.cancelDialog()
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
                layer.width - 48 - 2 * Ui.outerPad)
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
            selected: layer.win !== null && Math.abs(layer.win.dlgFontSize - modelData) < 0.5
            onClicked: if (layer.win) layer.win.dlgFontSize = modelData
          }
        }
      }
      DocumentViewerColorRow {
        width: parent.width
        color: layer.win !== null ? layer.win.dlgColor : "#1d1d1d"
        colors: layer.win !== null ? layer.win.colorPalette : []
        onPicked: color => { if (layer.win) layer.win.dlgColor = color }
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
            onClicked: if (layer.win) layer.win.cancelDialog()
          }
          Button {
            label: "Add"
            variant: "primary"
            tabStop: false
            onClicked: if (layer.win) layer.win.commitTextDialog()
          }
        }
      }
    }
  }
      }
    }
  }

  // ---------------------------------------------------------------- sticky note
  Loader {
    anchors.fill: parent
    z: 1
    active: layer.win !== null && (layer.win.activeDialog === "note" || layer.win.activeDialog === "noteEdit")
    sourceComponent: Component {
      // Full-size host Item: Loader resizes its direct item to its own
      // size, so the fixed-size Card must sit inside this item.
      Item {
        anchors.fill: parent

  Card {
    id: noteCard

    objectName: "documentViewerNoteCard"
    visible: layer.win !== null
      && (layer.win.activeDialog === "note" || layer.win.activeDialog === "noteEdit")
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
      noteEdit.text = layer.win !== null ? String(layer.win.dlgText ?? "") : ""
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
        text: layer.win !== null && layer.win.activeDialog === "noteEdit"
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
              if (layer.win !== null && noteEdit.text !== String(layer.win.dlgText ?? ""))
                layer.win.dlgText = noteEdit.text
            }
            Keys.onPressed: event => {
              if (event.key === Qt.Key_Escape) {
                if (layer.win) layer.win.cancelDialog()
                event.accepted = true
              } else if (event.key === Qt.Key_Return && (event.modifiers & Qt.ControlModifier) !== 0) {
                if (layer.win) layer.win.commitNoteDialog()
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
              const maxW = Math.max(220, layer.width - 48 - 2 * Ui.outerPad)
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
        value: layer.win !== null ? layer.win.dlgAuthor : ""
        onEdited: text => { if (layer.win) layer.win.dlgAuthor = text }
        onAccepted: text => { if (layer.win) layer.win.commitNoteDialog() }
      }
      DocumentViewerColorRow {
        width: parent.width
        color: layer.win !== null ? layer.win.dlgColor : "#f1ac4b"
        colors: layer.win !== null ? layer.win.colorPalette : []
        onPicked: color => { if (layer.win) layer.win.dlgColor = color }
      }
      Item {
        width: parent.width
        height: 28
        Button {
          visible: layer.win !== null && layer.win.activeDialog === "noteEdit"
          anchors.left: parent.left
          anchors.verticalCenter: parent.verticalCenter
          label: "Delete"
          danger: true
          tabStop: false
          onClicked: if (layer.win) layer.win.deleteNoteEditor()
        }
        Row {
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          spacing: 8
          Button {
            label: "Cancel"
            tabStop: false
            onClicked: if (layer.win) layer.win.cancelDialog()
          }
          Button {
            objectName: "documentViewerNoteCommit"
            label: layer.win !== null && layer.win.activeDialog === "noteEdit"
              ? "Save" : "Add note"
            variant: "primary"
            tabStop: false
            enabled: layer.win !== null && String(layer.win.dlgText ?? "").trim() !== ""
            onClicked: if (layer.win) layer.win.commitNoteDialog()
          }
        }
      }
    }
  }
      }
    }
  }

  // ---------------------------------------------------------------- edit annotation
  Loader {
    anchors.fill: parent
    z: 1
    active: layer.win !== null && layer.win.activeDialog === "editAnnot"
    sourceComponent: Component {
      // Full-size host Item: Loader resizes its direct item to its own
      // size, so the fixed-size Card must sit inside this item.
      Item {
        anchors.fill: parent

  Card {
    id: editAnnotCard

    objectName: "documentViewerEditAnnotCard"
    visible: layer.win !== null && layer.win.activeDialog === "editAnnot"
    anchors.centerIn: parent
    width: 430
    height: editAnnotCol.implicitHeight + 2 * Ui.outerPad
    z: 1

    Component.onCompleted: {
      if (layer.win !== null && layer.win.editAnnotHasText)
        Qt.callLater(() => editField.forceActiveFocus())
    }

    Column {
      id: editAnnotCol

      anchors.fill: parent.contentArea
      spacing: 9

      Text {
        width: parent.width
        text: layer.win !== null
          ? "Edit " + layer.win._annotTypeLabel(layer.win.dialogData.type, layer.win.dialogData.annot ? layer.win.dialogData.annot.shape : "") : ""
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontCardTitle
        font.bold: true
      }
      Text {
        width: parent.width
        visible: !(layer.win !== null && layer.win.editAnnotHasText)
        wrapMode: Text.WordWrap
        text: "Adjust the color of this annotation, or delete it."
        color: Ui.tint("foreground_1", 0.72)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
      }
      InputField {
        id: editField
        width: parent.width
        height: 32
        placeholder: "Annotation text"
        emacsKeys: false
        clearable: false
        visible: layer.win !== null && layer.win.editAnnotHasText
        value: layer.win !== null ? layer.win.dlgText : ""
        onEdited: text => { if (layer.win) layer.win.dlgText = text }
        onAccepted: text => { if (layer.win) layer.win.commitEditAnnot() }
      }
      DocumentViewerColorRow {
        width: parent.width
        color: layer.win !== null ? layer.win.dlgColor : "#f1ac4b"
        colors: layer.win !== null ? layer.win.colorPalette : []
        onPicked: color => { if (layer.win) layer.win.dlgColor = color }
      }
      Item {
        width: parent.width
        height: 28
        Button {
          anchors.left: parent.left
          anchors.verticalCenter: parent.verticalCenter
          label: "Delete"
          danger: true
          tabStop: false
          onClicked: if (layer.win) layer.win.deleteEditAnnot()
        }
        Row {
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          spacing: 8
          Button {
            label: "Cancel"
            tabStop: false
            onClicked: if (layer.win) layer.win.cancelDialog()
          }
          Button {
            label: "Save"
            variant: "primary"
            tabStop: false
            onClicked: if (layer.win) layer.win.commitEditAnnot()
          }
        }
      }
    }
  }
      }
    }
  }

  // ---------------------------------------------------------------- signature
  Loader {
    anchors.fill: parent
    z: 1
    active: layer.win !== null && layer.win.activeDialog === "signature"
    sourceComponent: Component {
      // Full-size host Item: Loader resizes its direct item to its own
      // size, so the fixed-size Card must sit inside this item.
      Item {
        anchors.fill: parent

  Card {
    id: signatureCard

    objectName: "documentViewerSignatureCard"
    visible: layer.win !== null && layer.win.activeDialog === "signature"
    anchors.centerIn: parent
    width: 460
    height: signatureCol.implicitHeight + 2 * Ui.outerPad
    z: 1

    Shortcut {
      sequence: "Ctrl+Z"
      enabled: layer.win !== null && layer.win.activeDialog === "signature"
        && layer.win.dlgSigKind === "drawn"
      onActivated: if (layer.win) layer.win.sigUndoStroke()
    }

    Component.onCompleted: {
      keyPasswordField.revealed = false
      if (layer.win !== null && layer.win.dlgSigKind !== "drawn")
        Qt.callLater(() => signatureField.forceActiveFocus())
    }

    Column {
      id: signatureCol

      anchors.fill: parent.contentArea
      spacing: 9

      Text {
        text: layer.win !== null && Number(layer.win.dlgSavedIndex) >= 0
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
          variant: layer.win !== null && layer.win.dlgSigKind !== "drawn"
            && layer.win.dlgSigKind !== "key" ? "primary" : "outline"
          tabStop: false
          takesFocus: false
          onClicked: if (layer.win) layer.win.sigPickKind("typed")
        }
        Button {
          objectName: "documentViewerSigDrawButton"
          width: (parent.width - parent.spacing) / 2
          height: 26
          label: "Draw"
          variant: layer.win !== null && layer.win.dlgSigKind === "drawn"
            ? "primary" : "outline"
          tabStop: false
          takesFocus: false
          onClicked: if (layer.win) layer.win.sigPickKind("drawn")
        }
      }

      Button {
        objectName: "documentViewerSigKeyButton"
        width: parent.width
        height: 26
        label: "Digital key (X.509 certificate)"
        variant: layer.win !== null && layer.win.dlgSigKind === "key"
          ? "primary" : "outline"
        tabStop: false
        takesFocus: false
        onClicked: if (layer.win) layer.win.sigPickKind("key")
      }

      Column {
        width: parent.width
        spacing: 8
        visible: layer.win !== null && layer.win.dlgSigKind !== "drawn"
          && layer.win.dlgSigKind !== "key"

        InputField {
          id: signatureField
          width: parent.width
          height: 32
          placeholder: "Your name"
          emacsKeys: false
          clearable: false
          value: layer.win !== null ? layer.win.dlgText : ""
          onEdited: text => { if (layer.win) layer.win.dlgText = text }
          onAccepted: text => { if (layer.win) layer.win.commitSignatureDialog() }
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
              selected: layer.win !== null && layer.win.dlgStyle === modelData.id
              onClicked: if (layer.win) layer.win.dlgStyle = modelData.id
            }
          }
        }
      }

      Column {
        width: parent.width
        spacing: 6
        visible: layer.win !== null && layer.win.dlgSigKind === "drawn"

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
            property int rev: layer.win !== null ? layer.win.sigRev : 0
            onRevChanged: requestPaint()
            onWidthChanged: requestPaint()
            onHeightChanged: requestPaint()
            onPaint: {
              const ctx = getContext("2d")
              ctx.clearRect(0, 0, width, height)
              if (layer.win === null) return
              const strokes = layer.win._deepList(layer.win.dlgStrokes)
              ctx.strokeStyle = String(layer.win.dlgColor || "#111827")
              ctx.lineWidth = 2.4
              ctx.lineCap = "round"
              ctx.lineJoin = "round"
              for (let i = 0; i < strokes.length; i++) {
                const pts = layer.win._list(strokes[i])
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
            visible: layer.win === null || layer.win._deepList(layer.win.dlgStrokes).length === 0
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
              if (layer.win === null) return
              sigPadMouse.drawing = true
              layer.win.sigStrokeStart(mouse.x / width, mouse.y / height)
            }
            onPositionChanged: mouse => {
              if (sigPadMouse.drawing && layer.win !== null)
                layer.win.sigStrokeMove(mouse.x / width, mouse.y / height)
            }
            onReleased: mouse => {
              if (sigPadMouse.drawing && layer.win !== null)
                layer.win.sigStrokeMove(mouse.x / width, mouse.y / height)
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
            enabled: layer.win !== null && layer.win._deepList(layer.win.dlgStrokes).length > 0
            onClicked: if (layer.win) layer.win.clearSignatureDraft()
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
        visible: layer.win !== null && layer.win.dlgSigKind === "key"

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
            value: layer.win !== null ? layer.win.dlgKeyCert : ""
            onEdited: text => {
              if (layer.win) { layer.win.dlgKeyCert = text; layer.win.dlgKeyError = "" }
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
            onClicked: if (layer.win) layer.win.pickSigningCert()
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
            value: layer.win !== null ? layer.win.dlgKeyKey : ""
            onEdited: text => {
              if (layer.win) { layer.win.dlgKeyKey = text; layer.win.dlgKeyError = "" }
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
            onClicked: if (layer.win) layer.win.pickSigningKey()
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
          value: layer.win !== null ? layer.win.dlgKeyPassword : ""
          onEdited: text => {
            if (layer.win) { layer.win.dlgKeyPassword = text; layer.win.dlgKeyError = "" }
          }
          onAccepted: text => { if (layer.win) layer.win.commitSignatureDialog() }
          onEscaped: if (layer.win) layer.win.cancelDialog()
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
              value: layer.win !== null ? layer.win.dlgKeyReason : ""
              onEdited: text => { if (layer.win) layer.win.dlgKeyReason = text }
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
              value: layer.win !== null ? layer.win.dlgKeyLocation : ""
              onEdited: text => { if (layer.win) layer.win.dlgKeyLocation = text }
            }
          }
        }
        Text {
          width: parent.width
          wrapMode: Text.WordWrap
          visible: layer.win !== null && layer.win.signingSupported
          text: {
            if (layer.win === null) return ""
            if (String(layer.win.dlgKeyError ?? "") !== "") return layer.win.dlgKeyError
            if (String(layer.win.dlgKeySubject ?? "") !== "")
              return "Key ready: " + layer.win.dlgKeySubject
            return "Uses a standard PDF certificate signature (PKCS#7/CMS)."
          }
          color: layer.win !== null && String(layer.win.dlgKeyError ?? "") !== ""
            ? Ui.solid("red") : Ui.tint("foreground_1", 0.72)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontXs
        }
        Text {
          width: parent.width
          wrapMode: Text.WordWrap
          visible: layer.win !== null && !layer.win.signingSupported
          text: "Key signing needs OpenSSL support in this build. Type and draw signatures still work."
          color: Ui.solid("red")
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontXs
        }
      }

      DocumentViewerColorRow {
        width: parent.width
        visible: layer.win !== null && layer.win.dlgSigKind !== "key"
        color: layer.win !== null ? layer.win.dlgColor : "#111827"
        colors: layer.win !== null ? layer.win.colorPalette : []
        onPicked: color => { if (layer.win) layer.win.dlgColor = color }
      }

      Rectangle {
        width: parent.width
        height: 64
        visible: layer.win !== null && layer.win.dlgSigKind !== "drawn"
          && layer.win.dlgSigKind !== "key"
        radius: 0
        color: "#f7f7f2"
        border.width: 1
        border.color: Ui.tint("foreground_1", 0.25)

        Text {
          anchors.centerIn: parent
          width: parent.width - 24
          horizontalAlignment: Text.AlignHCenter
          elide: Text.ElideRight
          text: layer.win !== null && String(layer.win.dlgText).trim() !== ""
            ? layer.win.dlgText : "Signature"
          color: layer.win !== null ? layer.win.dlgColor : "#111827"
          opacity: layer.win !== null && String(layer.win.dlgText).trim() !== "" ? 1 : 0.4
          // Typed signature preview fonts match renderTypedSignatureImage()
          // in src/documentviewerdoc.cpp (DejaVu Serif / DejaVu Sans).
          font.family: layer.win !== null && layer.win.dlgStyle === "script"
            ? "DejaVu Serif" : "DejaVu Sans"
          font.italic: layer.win !== null && layer.win.dlgStyle === "script"
          font.bold: layer.win !== null && layer.win.dlgStyle === "bold"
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
            onClicked: if (layer.win) layer.win.cancelDialog()
          }
          Button {
            label: layer.win !== null && layer.win.dlgSigKind === "key"
              ? "Unlock key"
              : (layer.win !== null && layer.win.pendingSignatureWidget !== null
                ? "Fill field"
                : (layer.win !== null && Number(layer.win.dlgSavedIndex) >= 0
                  ? "Update signature" : "Save signature"))
            variant: "primary"
            tabStop: false
            enabled: layer.win !== null && layer.win.signatureDraftReady
            onClicked: if (layer.win) layer.win.commitSignatureDialog()
          }
        }
      }
    }
  }
      }
    }
  }

  // ---------------------------------------------------------------- form field
  Loader {
    anchors.fill: parent
    z: 1
    active: layer.win !== null && layer.win.activeDialog === "form"
    sourceComponent: Component {
      // Full-size host Item: Loader resizes its direct item to its own
      // size, so the fixed-size Card must sit inside this item.
      Item {
        anchors.fill: parent

  Card {
    id: formCard

    objectName: "documentViewerFormCard"
    visible: layer.win !== null && layer.win.activeDialog === "form"
    anchors.centerIn: parent
    width: 420
    height: formCol.implicitHeight + 2 * Ui.outerPad
    z: 1

    Component.onCompleted: {
      if (layer.win !== null && layer.win.formWidgetIsText())
        Qt.callLater(() => formField.forceActiveFocus())
    }

    Column {
      id: formCol

      anchors.fill: parent.contentArea
      spacing: 9

      Text {
        text: "Form field"
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontCardTitle
        font.bold: true
      }
      Text {
        width: parent.width
        text: {
          if (layer.win === null) return ""
          const w = layer.win.dialogData.widget || {}
          const name = String(w.name ?? "")
          const type = layer.win._widgetTypeLabel(w.type)
          return (name !== "" ? name : "Unnamed field") + " · " + type
        }
        color: Ui.tint("foreground_1", 0.72)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
        elide: Text.ElideRight
      }

      // Text entry
      InputField {
        id: formField
        width: parent.width
        height: 32
        visible: layer.win !== null && layer.win.formWidgetIsText()
        placeholder: layer.win !== null && layer.win.formWidgetType === "password"
          ? "Password field" : "Field value"
        emacsKeys: false
        clearable: false
        value: layer.win !== null ? layer.win.dlgText : ""
        onEdited: text => { if (layer.win) layer.win.dlgText = text }
        onAccepted: text => { if (layer.win) layer.win.commitFormDialog() }
      }

      // Combo / list options
      Flickable {
        width: parent.width
        height: Math.min(230, optionsCol.implicitHeight)
        visible: layer.win !== null && layer.win.formWidgetIsChoice()
        contentWidth: width
        contentHeight: optionsCol.implicitHeight
        clip: true
        boundsBehavior: Flickable.StopAtBounds

        Column {
          id: optionsCol

          width: parent.width
          spacing: 4

          Repeater {
            model: layer.win !== null ? layer.win.formWidgetOptions : []
            delegate: Button {
              required property var modelData
              width: optionsCol.width
              label: String(modelData)
              variant: layer.win !== null && layer.win.dlgText === String(modelData)
                ? "primary" : "outline"
              tabStop: false
              onClicked: if (layer.win) layer.win.setWidgetValueAndClose(String(modelData))
            }
          }
        }
      }

      // Checkbox / radio
      Row {
        spacing: 8
        visible: layer.win !== null && layer.win.formWidgetIsToggle()
        Button {
          label: layer.win !== null && layer.win.formWidgetType === "radio"
            ? "Select" : "Checked"
          variant: "primary"
          tabStop: false
          onClicked: if (layer.win) layer.win.setWidgetValueAndClose(
            layer.win.formWidgetOnValue())
        }
        Button {
          label: "Unchecked"
          tabStop: false
          onClicked: if (layer.win) layer.win.setWidgetValueAndClose("Off")
        }
      }

      Text {
        width: parent.width
        visible: layer.win !== null && layer.win.formWidgetUnsupported()
        wrapMode: Text.WordWrap
        text: "This field type cannot be edited here."
        color: Ui.tint("foreground_1", 0.72)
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
            label: layer.win !== null && layer.win.formWidgetIsText() ? "Cancel" : "Close"
            tabStop: false
            onClicked: if (layer.win) layer.win.cancelDialog()
          }
          Button {
            visible: layer.win !== null && layer.win.formWidgetIsText()
            label: "Save"
            variant: "primary"
            tabStop: false
            onClicked: if (layer.win) layer.win.commitFormDialog()
          }
        }
      }
    }
  }
      }
    }
  }

  // ---------------------------------------------------------------- shortcuts
  Loader {
    anchors.fill: parent
    z: 1
    active: layer.win !== null && layer.win.activeDialog === "shortcuts"
    sourceComponent: Component {
      // Full-size host Item: Loader resizes its direct item to its own
      // size, so the fixed-size Card must sit inside this item.
      Item {
        anchors.fill: parent

  Card {
    id: shortcutsCard

    objectName: "documentViewerShortcutsCard"
    visible: layer.win !== null && layer.win.activeDialog === "shortcuts"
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
            onClicked: if (layer.win) layer.win.cancelDialog()
          }
        }
      }
    }
  }
      }
    }
  }
}
