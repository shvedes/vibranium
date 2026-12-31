pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import "FileManagerDiagnostics.js" as Diagnostics

// Diagnostics overlay. The window owns the loaded report state and the
// backend request; the dialog renders the report and reports close, recheck
// and copy intents as signals.
Item {
  id: dialog

  required property real reveal
  required property bool loading
  required property var summary
  required property var groups
  required property int daemonCount

  signal closeRequested()
  signal recheckRequested()
  signal copyRequested()

  anchors.fill: parent
  z: 90

  function _statusColor(state) {
    if (state === "healthy") return Ui.solid("green")
    if (state === "degraded") return Ui.solid("yellow")
    return Ui.solid("red")
  }

  function _summaryColor(state) {
    if (state === "healthy") return Ui.solid("green")
    if (state === "partial") return Ui.solid("yellow")
    if (state === "degraded") return Ui.solid("red")
    return Ui.tint("foreground_1", 0.5)
  }

  Rectangle {
    id: diagnosticsScrim
    objectName: "fileManagerDiagnosticsScrim"
    visible: dialog.reveal > 0.001
    opacity: dialog.reveal
    anchors.fill: parent
    color: "#7A000000"
    z: 90
    MouseArea {
      anchors.fill: parent
      onClicked: dialog.closeRequested()
      onWheel: (wheel) => wheel.accepted = true
    }
  }

  Rectangle {
    id: diagnosticsCard
    objectName: "fileManagerDiagnostics"
    visible: dialog.reveal > 0.001
    opacity: dialog.reveal
    scale: 0.97 + 0.03 * dialog.reveal
    transformOrigin: Item.Center
    transform: Translate { y: 8 * (1 - dialog.reveal) }
    anchors.centerIn: parent
    width: Math.max(340, Math.min(760, dialog.width - 80))
    height: Math.min(Math.max(320, diagnosticsWantedHeight),
      Math.max(240, dialog.height - Ui.l * 2))
    radius: RoundingPolicy.radius
    color: Ui.solid("background_1")
    border.width: 1
    border.color: Ui.tint("foreground_1", 0.18)
    z: 91

    readonly property real diagnosticsWantedHeight:
      diagnosticsHeader.height + diagnosticsSummary.implicitHeight
      + diagnosticsGroups.implicitHeight + diagnosticsFooter.height
      + Ui.l * 2 + Ui.m * 2

    MouseArea { anchors.fill: parent }

    Item {
      id: diagnosticsHeader
      anchors.top: parent.top
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.margins: Ui.l
      height: 28

      Title {
        anchors.left: parent.left
        anchors.verticalCenter: parent.verticalCenter
        level: 1
        text: "Diagnostics"
        objectName: "fileManagerDiagnosticsTitle"
      }
    }

    Column {
      id: diagnosticsSummary
      objectName: "fileManagerDiagnosticsSummary"
      anchors.top: diagnosticsHeader.bottom
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.leftMargin: Ui.l
      anchors.rightMargin: Ui.l
      anchors.topMargin: Ui.m
      spacing: Ui.s

      Item {
        width: parent.width
        height: 20

        Row {
          anchors.left: parent.left
          anchors.verticalCenter: parent.verticalCenter
          spacing: Ui.s

          Rectangle {
            objectName: "fileManagerDiagnosticsSummaryDot"
            width: 8
            height: 8
            // The summary dot follows the compositor's rounding token; at
            // zero rounding it is a square, not a circle.
            radius: Math.min(width / 2, RoundingPolicy.radius)
            anchors.verticalCenter: parent.verticalCenter
            color: dialog._summaryColor(String(dialog.summary.state ?? ""))
          }
          Text {
            objectName: "fileManagerDiagnosticsSummaryState"
            anchors.verticalCenter: parent.verticalCenter
            text: Diagnostics.summaryLabel(String(dialog.summary.state ?? ""))
            color: Ui.solid("foreground_0")
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontM
            font.bold: true
            textFormat: Text.PlainText
          }
        }

        Text {
          objectName: "fileManagerDiagnosticsCheckCount"
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          visible: !dialog.loading
          text: Number(dialog.summary.total ?? dialog.daemonCount)
            + " checks"
          color: Ui.tint("foreground_1", 0.55)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontS
          textFormat: Text.PlainText
        }

        Text {
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          visible: dialog.loading
          text: "Checking…"
          color: Ui.tint("foreground_1", 0.55)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontXs
          textFormat: Text.PlainText
        }
      }

      Row {
        objectName: "fileManagerDiagnosticsCounts"
        spacing: Ui.l
        Repeater {
          model: Diagnostics.countRows(dialog.summary)
          delegate: Text {
            required property var modelData
            text: modelData.count + " " + modelData.state
            color: dialog._statusColor(String(modelData.state))
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
            textFormat: Text.PlainText
          }
        }
      }

      Rectangle {
        objectName: "fileManagerDiagnosticsHealthBar"
        width: parent.width
        height: 6
        // The health bar follows the compositor's rounding token too; at
        // zero rounding it is a square-ended strip, at 3+ a pill.
        radius: Math.min(height / 2, RoundingPolicy.radius)
        color: Ui.tint("foreground_1", 0.12)
        clip: true

        readonly property real total: Number(dialog.summary.total ?? 0)

        Row {
          anchors.fill: parent
          spacing: 0
          Repeater {
            id: healthSegments
            model: Diagnostics.segments(dialog.summary)
            delegate: Rectangle {
              required property var modelData
              required property int index
              objectName: "fileManagerDiagnosticsHealthSegment"
              readonly property real corner:
                Math.min(height / 2, RoundingPolicy.radius)
              width: parent.parent.total > 0
                ? parent.parent.width * modelData.count / parent.parent.total : 0
              height: parent.height
              // Each segment owns its outer corners: the strip's rounded
              // ends survive the child fill, and the seam stays square.
              radius: 0
              topLeftRadius: index === 0 ? corner : 0
              bottomLeftRadius: index === 0 ? corner : 0
              topRightRadius: index === healthSegments.count - 1 ? corner : 0
              bottomRightRadius: index === healthSegments.count - 1 ? corner : 0
              color: dialog._statusColor(String(modelData.state))
            }
          }
        }
      }
    }

    Item {
      id: diagnosticsFooter
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.bottom: parent.bottom
      anchors.margins: Ui.l
      height: 40

      Button {
        objectName: "fileManagerDiagnosticsCopyReport"
        anchors.left: parent.left
        anchors.bottom: parent.bottom
        height: 28
        variant: "outline"
        animationsEnabled: MotionPolicy.enabled && dialog.reveal >= 0.999
        label: "Copy report"
        enabled: dialog.groups.length > 0 && !dialog.loading
        onClicked: dialog.copyRequested()
      }

      Row {
        anchors.right: parent.right
        anchors.bottom: parent.bottom
        spacing: Ui.s

        Button {
          objectName: "fileManagerDiagnosticsRecheck"
          height: 28
          variant: "outline"
          animationsEnabled: MotionPolicy.enabled && dialog.reveal >= 0.999
          label: "Recheck"
          enabled: !dialog.loading
          onClicked: dialog.recheckRequested()
        }

        Button {
          objectName: "fileManagerDiagnosticsDone"
          height: 28
          variant: "primary"
          animationsEnabled: MotionPolicy.enabled && dialog.reveal >= 0.999
          label: "Done"
          onClicked: dialog.closeRequested()
        }
      }
    }

    Item {
      id: diagnosticsViewport
      objectName: "fileManagerDiagnosticsViewport"
      anchors.top: diagnosticsSummary.bottom
      anchors.bottom: diagnosticsFooter.top
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.leftMargin: Ui.l
      anchors.rightMargin: Ui.l
      anchors.topMargin: Ui.m
      anchors.bottomMargin: Ui.m
      // Dedicated bar gutter. The list stops before the strip, so the
      // shared scrollbar never paints over a check, its message or its
      // background. Always reserved, so rows do not shift when it appears.
      readonly property int barGutter: 12

      Flickable {
        id: diagnosticsScroll
        objectName: "fileManagerDiagnosticsScroll"
        anchors.left: parent.left
        anchors.top: parent.top
        anchors.bottom: parent.bottom
        width: parent.width - diagnosticsViewport.barGutter
        contentWidth: width
        contentHeight: diagnosticsGroups.implicitHeight
        boundsBehavior: Flickable.StopAtBounds
        flickableDirection: Flickable.VerticalFlick
        interactive: contentHeight > height
        clip: true

        Column {
          id: diagnosticsGroups
          width: diagnosticsScroll.width
          spacing: 0

        Text {
          visible: dialog.loading && dialog.groups.length === 0
          width: parent.width
          text: "Reading dependency status…"
          color: Ui.tint("foreground_1", 0.55)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontXs
          textFormat: Text.PlainText
        }

        Text {
          visible: !dialog.loading && dialog.groups.length === 0
          width: parent.width
          text: "No diagnostics were reported."
          color: Ui.tint("foreground_1", 0.55)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontXs
          textFormat: Text.PlainText
        }

        Repeater {
          model: dialog.groups
          delegate: Column {
            id: diagnosticGroup
            required property var modelData
            width: diagnosticsGroups.width
            spacing: 0

            SettingsSection {
              objectName: "fileManagerSettingsSectionHeader"
              labelObjectName: "fileManagerSettingsSectionTitle"
              ruleObjectName: "fileManagerSettingsSectionRule"
              text: String(diagnosticGroup.modelData.title ?? "")
              air: Ui.l
            }

            Repeater {
              // Nested JSON arrays reach QML as sequences, so this is a
              // plain model assignment rather than an Array.isArray test.
              model: diagnosticGroup.modelData.checks ?? []
              delegate: Column {
                id: diagnosticCheck
                required property var modelData
                readonly property string checkId:
                  String(modelData.id ?? modelData.name ?? "")
                readonly property string checkState: String(modelData.state ?? "")
                readonly property string checkVersion: String(modelData.version ?? "")
                readonly property string checkDescription: String(modelData.description ?? "")
                readonly property string checkMessage: String(modelData.message ?? "")
                readonly property string checkDetails: {
                  const rows = modelData.details
                  if (!rows || rows.length === undefined) return ""
                  const lines = []
                  for (let i = 0; i < rows.length; i++) lines.push(String(rows[i]))
                  return lines.join("\n")
                }
                readonly property string checkImpact: String(modelData.impact ?? "")
                readonly property string checkResolution: String(modelData.resolution ?? "")

                objectName: "fileManagerDiagnosticsCheck"
                width: diagnosticsGroups.width
                spacing: 3
                bottomPadding: Ui.s

                Item {
                  width: parent.width
                  height: Math.max(checkNameText.implicitHeight, statusLabel.implicitHeight)

                  Text {
                    id: checkNameText
                    anchors.left: parent.left
                    anchors.verticalCenter: parent.verticalCenter
                    text: diagnosticCheck.checkId
                    color: Ui.solid("foreground_0")
                    font.family: Ui.fontFamily
                    font.pixelSize: Ui.fontS
                    font.bold: true
                    textFormat: Text.PlainText
                  }

                  Text {
                    id: checkVersionText
                    anchors.left: checkNameText.right
                    anchors.leftMargin: Ui.s
                    anchors.verticalCenter: parent.verticalCenter
                    visible: diagnosticCheck.checkVersion !== ""
                    text: diagnosticCheck.checkVersion
                    color: Ui.tint("foreground_1", 0.5)
                    font.family: Ui.fontFamily
                    font.pixelSize: Ui.fontXs
                    textFormat: Text.PlainText
                  }

                  Text {
                    anchors.left: checkVersionText.right
                    anchors.leftMargin: Ui.s
                    anchors.right: statusLabel.left
                    anchors.rightMargin: Ui.m
                    anchors.verticalCenter: parent.verticalCenter
                    visible: diagnosticCheck.checkDescription !== ""
                    text: diagnosticCheck.checkDescription
                    color: Ui.tint("foreground_1", 0.5)
                    font.family: Ui.fontFamily
                    font.pixelSize: Ui.fontXs
                    elide: Text.ElideRight
                    textFormat: Text.PlainText
                  }

                  Text {
                    id: statusLabel
                    objectName: "fileManagerDiagnosticsStatus"
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    text: diagnosticCheck.checkState
                    color: dialog._statusColor(diagnosticCheck.checkState)
                    font.family: Ui.fontFamily
                    font.pixelSize: Ui.fontS
                    font.bold: true
                    textFormat: Text.PlainText
                  }
                }

                Item {
                  objectName: "fileManagerDiagnosticsMessage"
                  x: Ui.m
                  width: parent.width - Ui.m
                  height: messageColumn.implicitHeight

                  Rectangle {
                    objectName: "fileManagerDiagnosticsAccent"
                    width: 2
                    height: parent.height
                    radius: 1
                    color: dialog._statusColor(diagnosticCheck.checkState)
                  }

                  Column {
                    id: messageColumn
                    anchors.left: parent.left
                    anchors.leftMargin: Ui.s + 2
                    anchors.right: parent.right
                    spacing: 1

                    Text {
                      width: parent.width
                      visible: diagnosticCheck.checkMessage !== ""
                      text: diagnosticCheck.checkMessage
                      color: Ui.tint("foreground_0", 0.88)
                      font.family: Ui.fontFamily
                      font.pixelSize: Ui.fontS
                      wrapMode: Text.WordWrap
                      textFormat: Text.PlainText
                    }
                    Text {
                      width: parent.width
                      visible: diagnosticCheck.checkDetails !== ""
                      text: diagnosticCheck.checkDetails
                      color: Ui.tint("foreground_1", 0.55)
                      font.family: Ui.fontFamily
                      font.pixelSize: Ui.fontS
                      wrapMode: Text.WordWrap
                      textFormat: Text.PlainText
                    }
                    Text {
                      width: parent.width
                      visible: diagnosticCheck.checkImpact !== ""
                      text: "Impact: " + diagnosticCheck.checkImpact
                      color: Ui.tint("foreground_1", 0.8)
                      font.family: Ui.fontFamily
                      font.pixelSize: Ui.fontS
                      wrapMode: Text.WordWrap
                      textFormat: Text.PlainText
                    }
                    Text {
                      width: parent.width
                      visible: diagnosticCheck.checkResolution !== ""
                      text: "Resolution: " + diagnosticCheck.checkResolution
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

      ScrollBar {
        objectName: "fileManagerDiagnosticsScrollBar"
        flickable: diagnosticsScroll
        restingOpacity: 0.35
        anchors.top: parent.top
        anchors.bottom: parent.bottom
        anchors.right: parent.right
        anchors.rightMargin: 2
        thickness: 3
      }
    }
  }
}
