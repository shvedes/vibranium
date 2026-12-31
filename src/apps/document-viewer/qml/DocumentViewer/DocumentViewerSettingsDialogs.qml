pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// Settings and OCR diagnostics modal dialogs. The window holder owns
// settingsOpen/ocrDiagOpen and settings state; this component owns the
// dialog Loaders and the settings close-animation grace timer. The
// settings close timer is a visual grace period, not a readiness wait.
Item {
  id: root

  required property var win
  property bool _settingsWasOpen: false

  // Settings keeps its close animation alive after settingsOpen flips false:
  // the Loader stays active for a short grace period while reveal animates.
  Timer {
    id: settingsCloseTimer

    interval: 250
    repeat: false
  }

  Connections {
    target: root.win
    ignoreUnknownSignals: true
    function onSettingsOpenChanged() {
      if (root.win === null) return
      if (root.win.settingsOpen) {
        root._settingsWasOpen = true
        settingsCloseTimer.stop()
      } else if (root._settingsWasOpen) {
        root._settingsWasOpen = false
        settingsCloseTimer.restart()
      }
    }
  }


  Loader {
    anchors.fill: parent
    z: 0
    active: root.win !== null && (root.win.settingsOpen || settingsCloseTimer.running)
    sourceComponent: Component {
  SettingsCard {
    id: settingsCard

    anchors.fill: parent
    z: 0
    opened: root.win !== null && root.win.settingsOpen
    titleText: "Settings"
    scrimObjectName: "documentViewerSettingsScrim"
    cardObjectName: "documentViewerSettingsCard"
    scrollObjectName: "documentViewerSettingsScroll"
    bodySpacing: 8
    onCloseRequested: if (root.win) root.win.closeSettings()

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
          onClicked: if (root.win) root.win.closeSettings()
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
      checkedValue: root.win !== null && root.win.copyOnSelect === true
      onToggled: checked => { if (root.win) root.win.setCopyOnSelect(checked) }
    }

    SettingsChoiceRow {
      objectName: "documentViewerSettingsDefaultFitRow"
      title: "Default fit"
      subtext: "Initial zoom when a document opens"
      options: [
        { value: "width", label: "Fit width" },
        { value: "page", label: "Fit page" }
      ]
      value: root.win !== null ? String(root.win.defaultFit ?? "width") : "width"
      optionObjectNamePrefix: "documentViewerSettingsDefaultFit_"
      onChosen: value => { if (root.win) root.win.setDefaultFit(value) }
    }

    SettingsToggleRow {
      objectName: "documentViewerSettingsTwoPageRow"
      title: "Two-page view"
      subtext: "Show two pages side by side"
      toggleObjectName: "documentViewerSettingsToggle_twoPageView"
      checkedValue: root.win !== null && root.win.twoPageView === true
      onToggled: checked => { if (root.win) root.win.setTwoPageView(checked) }
    }

    SettingsToggleRow {
      objectName: "documentViewerSettingsHideTabsRow"
      title: "Hide tabs when scrolling"
      subtext: "Hide the tab bar while you scroll down and show it when you scroll up"
      toggleObjectName: "documentViewerSettingsToggle_hideTabsOnScroll"
      checkedValue: root.win !== null && root.win.hideTabsOnScroll === true
      onToggled: checked => { if (root.win) root.win.setHideTabsOnScroll(checked) }
    }

    SettingsToggleRow {
      objectName: "documentViewerSettingsShowSidebarRow"
      title: "Show sidebar"
      subtext: "Show the sidebar and its tools"
      toggleObjectName: "documentViewerSettingsToggle_showSidebar"
      checkedValue: root.win !== null && root.win.sidebarVisible === true
      onToggled: checked => { if (root.win) root.win.setSidebarVisible(checked) }
    }

    SettingsToggleRow {
      objectName: "documentViewerSettingsRestoreLastDocumentRow"
      title: "Restore last document"
      subtext: "Open the last document when the app starts"
      toggleObjectName: "documentViewerSettingsToggle_restoreLastDocument"
      checkedValue: root.win !== null && root.win.restoreLastDocument === true
      onToggled: checked => { if (root.win) root.win.setRestoreLastDocument(checked) }
    }

    SettingsToggleRow {
      objectName: "documentViewerSettingsRememberLastPageRow"
      title: "Remember last page"
      subtext: "Open a document at the last page you viewed"
      toggleObjectName: "documentViewerSettingsToggle_rememberLastPage"
      checkedValue: root.win !== null && root.win.rememberLastPage === true
      onToggled: checked => { if (root.win) root.win.setRememberLastPage(checked) }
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
        value: root.win !== null ? root.win._ocrLanguageLabel() : "Not available"
        dropdown: ocrLanguageDropdown
        available: root.win !== null && root.win._ocrLanguages().length > 0
      }
    }

    SettingsNavRow {
      objectName: "documentViewerSettingsOcrDiagnosticsRow"
      title: "OCR diagnostics"
      subtext: root.win !== null ? root.win._ocrStatusSummary() : ""
      onActivated: if (root.win) root.win.openOcrDiagnostics()
    }

    SettingsSection {
      objectName: "documentViewerSettingsAnnotationsSection"
      text: "ANNOTATIONS"
    }

    SettingsFieldRow {
      objectName: "documentViewerSettingsNoteAuthorRow"
      title: "Default note author"
      subtext: "Author names used in sticky notes"
      value: root.win !== null ? String(root.win.defaultNoteAuthor ?? "") : ""
      placeholder: "Your name (optional)"
      fieldObjectName: "documentViewerSettingsNoteAuthorField"
      fieldWidth: 180
      clearable: true
      onEdited: text => { if (root.win) root.win.setDefaultNoteAuthor(text) }
      onCommitted: text => { if (root.win) root.win.setDefaultNoteAuthor(text) }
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
      onClicked: if (root.win) root.win.openSignatureFromSettings(-1)
    }

    Text {
      width: parent.width
      visible: root.win === null || root.win._list(root.win.signatureLibrary).length === 0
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
      model: root.win !== null ? root.win._list(root.win.signatureLibrary) : []

      delegate: Rectangle {
        id: savedRow

        required property var modelData
        required property int index
        readonly property bool current: root.win !== null
          && root.win.signatureMatchesCurrent(savedRow.modelData)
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
          enabled: root.win !== null && !savedRow.current
          cursorShape: enabled ? Qt.PointingHandCursor : Qt.ArrowCursor
          onClicked: if (root.win) root.win.useSavedSignature(savedRow.index)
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
              if (item === null || item === undefined || root.win === null) return
              const strokes = root.win._deepList(item.strokes)
              ctx.strokeStyle = String(item.color ?? "#1d1d1d")
              ctx.lineWidth = 1.6
              ctx.lineCap = "round"
              ctx.lineJoin = "round"
              for (let i = 0; i < strokes.length; i++) {
                const pts = root.win._list(strokes[i])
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
            onClicked: if (root.win) root.win.openSignatureFromSettings(savedRow.index)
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
            onClicked: if (root.win) root.win.removeSavedSignature(savedRow.index)
          }
        }
      }
    }
  }
    }
  }

  Loader {
    anchors.fill: parent
    z: 2
    active: root.win !== null && root.win.ocrDiagOpen
    sourceComponent: Component {
      // Full-size host Item: Loader resizes its direct item to its own size.
      Item {
        anchors.fill: parent

  SettingsCard {
    id: ocrDiagCard
    anchors.fill: parent
    opened: root.win !== null && root.win.ocrDiagOpen
    titleText: "OCR diagnostics"
    scrimObjectName: "documentViewerOcrDiagnosticsScrim"
    cardObjectName: "documentViewerOcrDiagnosticsCard"
    scrollObjectName: "documentViewerOcrDiagnosticsScroll"
    bodySpacing: 6
    onCloseRequested: if (root.win) root.win.closeOcrDiagnostics()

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
          enabled: root.win !== null
            && root.win._list(root.win.ocrDiagnostics?.groups).length > 0
          onClicked: if (root.win) root.win._copyOcrDiagReport()
        }
        Row {
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          spacing: 8
          Button {
            objectName: "documentViewerOcrDiagnosticsRecheck"
            label: "Recheck"
            variant: "outline"
            onClicked: if (root.win) root.win._refreshOcrDiagnostics()
          }
          Button {
            objectName: "documentViewerOcrDiagnosticsDone"
            label: "Done"
            variant: "primary"
            onClicked: if (root.win) root.win.closeOcrDiagnostics()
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
          color: root.win !== null
            ? root.win._ocrDiagSummaryColor(String(root.win.ocrDiagnostics?.summary?.state ?? ""))
            : Ui.tint("foreground_1", 0.5)
        }
        Text {
          objectName: "documentViewerOcrDiagnosticsSummaryState"
          anchors.verticalCenter: parent.verticalCenter
          text: root.win !== null
            ? root.win._ocrDiagSummaryLabel(String(root.win.ocrDiagnostics?.summary?.state ?? ""))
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
        text: (root.win !== null ? Number(root.win.ocrDiagnostics?.summary?.total ?? 0) : 0)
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
        model: root.win !== null ? root.win._ocrDiagCountRows() : []
        delegate: Text {
          required property var modelData
          text: modelData.count + " " + modelData.state
          color: root.win !== null
            ? root.win._ocrDiagColor(String(modelData.state)) : Ui.solid("foreground_1")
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

      readonly property real total: root.win !== null
        ? Number(root.win.ocrDiagnostics?.summary?.total ?? 0) : 0

      Row {
        anchors.fill: parent
        spacing: 0
        Repeater {
          id: ocrHealthSegments
          model: root.win !== null ? root.win._ocrDiagCountRows() : []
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
            color: root.win !== null
              ? root.win._ocrDiagColor(String(modelData.state)) : "transparent"
          }
        }
      }
    }

    Text {
      objectName: "documentViewerOcrDiagnosticsEmpty"
      width: parent.width
      visible: root.win === null
        || root.win._list(root.win.ocrDiagnostics?.groups).length === 0
      text: "No OCR diagnostics were reported."
      color: Ui.tint("foreground_1", 0.55)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontXs
      textFormat: Text.PlainText
    }

    Repeater {
      model: root.win !== null ? root.win._list(root.win.ocrDiagnostics?.groups) : []
      delegate: Column {
        id: ocrDiagGroup
        required property var modelData
        readonly property var checks: root.win !== null
          ? root.win._list(modelData.checks) : []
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
              const rows = root.win !== null ? root.win._list(modelData.details) : []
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
                color: root.win !== null
                  ? root.win._ocrDiagColor(ocrDiagCheck.checkState) : Ui.solid("foreground_1")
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
                color: root.win !== null
                  ? root.win._ocrDiagColor(ocrDiagCheck.checkState) : Ui.solid("foreground_1")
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
    entries: root.win !== null ? root.win._ocrLanguageEntries() : []
    currentId: root.win !== null ? root.win._ocrLanguageValue() : ""
    onActivated: entry => {
      if (root.win) root.win.setOcrLanguage(String(entry?.id ?? ""))
    }
  }
}
