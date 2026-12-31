pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// Prompt overlay for the File Manager window. The window owns every prompt
// fact (_displayPrompt, promptValue, promptReveal, device health state) and
// the single writer for every action; this component renders the scrim, the
// shared prompt card and the disk properties page, and routes all intents
// back through `window`. Keeping both cards in one overlay preserves the
// z-order, sizing and MotionPolicy reveal contract while removing the
// presentation tree from FileManagerWindow.
Item {
  id: root

  required property var window
  required property var content

  anchors.fill: parent

  function focusField() { promptField.grabFocus() }
  function selectName(length) { promptField.input.select(0, length) }
  function selectAll() { promptField.input.selectAll() }
  function focusCard() { promptCard.forceActiveFocus() }

  Rectangle {
    visible: root.window.promptReveal > 0.001
    opacity: root.window.promptReveal
    anchors.fill: parent
    color: "#7A000000"
    z: root.window.closePrompt === null ? 80 : 98
    MouseArea {
      anchors.fill: parent
      enabled: root.window.displayPromptOpen
      onClicked: root.window._dismissPrompt()
    }
  }

  Rectangle {
    id: promptCard
    visible: root.window.promptReveal > 0.001
    opacity: root.window.promptReveal
    scale: 0.97 + 0.03 * root.window.promptReveal
    transformOrigin: Item.Center
    transform: Translate { y: 8 * (1 - root.window.promptReveal) }
    anchors.centerIn: parent
    // Properties sizes itself to its longest fact, up to the window's
    // usable width. A value wider than that wraps instead of being elided,
    // and the height follows the taller rows.
    readonly property real maxCardWidth: Math.max(320, root.content.width - 80)
    readonly property real devicePageWidth: Math.min(760, Math.max(200, root.content.width - 24))
    readonly property real deviceFixedHeight: Ui.l * 2 + devicePromptHeading.implicitHeight
      + Ui.m * 2 + devicePromptButtons.height
    readonly property real deviceCardMaxHeight: Math.max(deviceFixedHeight, root.content.height - 32)
    readonly property real devicePageMaxHeight: Math.max(0, deviceCardMaxHeight - deviceFixedHeight)
    readonly property real widestPropertyValue: {
      let widest = promptValueMetrics.advanceWidth(
        String(root.window.displayPrompt.message ?? ""))
      const rows = root.window.displayPrompt.lines ?? []
      for (let i = 0; i < rows.length; i++)
        widest = Math.max(widest,
          promptValueMetrics.advanceWidth(String(rows[i].value ?? "")))
      return widest
    }
    width: root.window.displayPrompt.kind === "deviceProperties"
      ? devicePageWidth
      : root.window.displayPrompt.kind === "networkProperties"
        ? Math.min(560, root.content.width - 80)
        : root.window.displayPrompt.kind === "properties"
          ? Math.min(maxCardWidth, Math.max(400,
              90 + Ui.s + widestPropertyValue + Ui.l * 2))
          : root.window.displayPrompt.kind === "fileConflict"
            ? Math.min(560, Math.max(440, root.content.width - 80))
            : 440
    height: root.window.displayPrompt.kind === "deviceProperties"
      ? deviceFixedHeight + Math.max(0, Math.min(devicePage.implicitHeight, devicePageMaxHeight))
      : promptColumn.implicitHeight + Ui.l * 2
    radius: RoundingPolicy.radius
    color: Ui.solid("background_1")
    border.width: 1
    border.color: Ui.tint("foreground_1", 0.18)
    z: root.window.closePrompt === null ? 81 : 99
    Behavior on height {
      enabled: MotionPolicy.enabled
      NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
    }
    MouseArea { anchors.fill: parent; enabled: root.window.displayPromptOpen }

    FontMetrics {
      id: promptValueMetrics
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontXs
    }

    Column {
      id: promptColumn
      visible: root.window.displayPrompt.kind !== "deviceProperties"
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      anchors.margins: Ui.l
      spacing: Ui.m
      Text {
        width: parent.width
        text: String(root.window.displayPrompt.title ?? "")
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontCardTitle
        font.bold: true
        textFormat: root.window.displayPrompt.titleFormat === "rich" ? Text.RichText : Text.PlainText
      }
      Text {
        width: parent.width
        visible: String(root.window.displayPrompt.message ?? "") !== ""
        text: String(root.window.displayPrompt.message ?? "")
        color: Ui.tint("foreground_1", 0.7)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
        wrapMode: Text.Wrap
        textFormat: root.window.displayPrompt.messageFormat === "rich" ? Text.RichText : Text.PlainText
      }
      Grid {
        id: promptLines
        objectName: "fileManagerPromptLines"
        width: parent.width
        columns: root.window.displayPrompt.kind === "deviceProperties"
          || root.window.displayPrompt.kind === "networkProperties" ? 2 : 1
        columnSpacing: Ui.m
        rowSpacing: root.window.displayPrompt.kind === "deviceProperties"
          || root.window.displayPrompt.kind === "networkProperties" ? Ui.s : 0
        Repeater {
          model: root.window.displayPrompt.lines ?? []
          delegate: Row {
                id: promptLineRow
            required property var modelData
            readonly property real labelWidth:
              root.window.displayPrompt.kind === "deviceProperties" ? 120
                : root.window.displayPrompt.kind === "networkProperties" ? 100 : 90
            width: root.window.displayPrompt.kind === "deviceProperties"
              || root.window.displayPrompt.kind === "networkProperties"
              ? (promptLines.width - promptLines.columnSpacing) / 2
              : promptLines.width
            spacing: Ui.s
            Text {
              width: parent.labelWidth
              text: promptLineRow.modelData.label
              color: Ui.tint("foreground_1", 0.55)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontXs
              textFormat: Text.PlainText
            }
            Row {
              width: parent.width - parent.labelWidth - parent.spacing
              spacing: 4
              Text {
                objectName: "fileManagerPromptLineValue"
                width: Math.max(0, parent.width - (promptLineSuffix.visible
                  ? promptLineSuffix.implicitWidth + parent.spacing : 0))
                text: String(promptLineRow.modelData.value ?? "")
                color: promptLineRow.modelData.error === true
                  ? Ui.solid("red") : Ui.solid("foreground_0")
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontXs
                wrapMode: Text.WrapAnywhere
                textFormat: Text.PlainText
              }
              Text {
                id: promptLineSuffix
                objectName: "fileManagerPromptLineSuffix"
                visible: String(promptLineRow.modelData.suffix ?? "") !== ""
                text: String(promptLineRow.modelData.suffix ?? "")
                color: promptLineRow.modelData.error === true
                  ? Ui.tint("red", 0.9) : Ui.tint("foreground_1", 0.7)
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontXs
                font.italic: true
                textFormat: Text.PlainText
              }
            }
          }
        }
      }
      // Below the read-only facts: the two properties that are actually
      // editable, each applied through the backend's existing mutation
      // lane and reflected from its reply.
      Divider {
        objectName: "fileManagerPropertiesSeparator"
        width: parent.width
        visible: root.window.displayPrompt.kind === "properties"
          && root.window.displayPrompt.editable === true
      }

      Column {
        objectName: "fileManagerPropertiesEditor"
        visible: root.window.displayPrompt.kind === "properties"
          && root.window.displayPrompt.editable === true
        width: parent.width
        spacing: Ui.s

        Row {
          width: parent.width
          height: 24
          spacing: Ui.s

          Text {
            width: 90
            height: parent.height
            verticalAlignment: Text.AlignVCenter
            text: "Executable"
            color: Ui.tint("foreground_1", 0.55)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
            textFormat: Text.PlainText
          }

          Item {
            id: executableBox
            width: 16
            height: parent.height
            // The reason lives in the tooltip, not in a line that appears
            // and disappears: a row that grows when a folder is opened
            // would move the buttons under the pointer.
            opacity: root.window.displayPrompt.supportsExecutable === true ? 1 : 0.45

            CheckBox {
              anchors.centerIn: parent
              objectName: "fileManagerPropertiesExecutable"
              size: 15
              checked: root.window.displayPrompt.executable === true
            }
            HoverHandler { id: executableHover }
            MouseArea {
              anchors.fill: parent
              enabled: root.window.displayPrompt.supportsExecutable === true
                && root.window.displayPrompt.busy !== true
              cursorShape: Qt.ArrowCursor
              onClicked: root.window._setPropertiesExecutable(
                root.window.displayPrompt.executable !== true)
            }
            ToolTip {
              anchorItem: executableBox
              text: String(root.window.displayPrompt.executableReason ?? "")
              open: executableHover.hovered
                && String(root.window.displayPrompt.executableReason ?? "") !== ""
              side: "bottom"
              maxWidth: 260
            }
          }

          // The checkbox is meaningless without its consequence spelled
          // out; the row keeps a fixed height so the hint never moves the
          // buttons under the pointer.
          Text {
            objectName: "fileManagerPropertiesExecutableHint"
            width: Math.max(0, parent.width - 90 - executableBox.width
              - parent.spacing * 2)
            height: parent.height
            verticalAlignment: Text.AlignVCenter
            text: "Allow this file to run as a program"
            color: Ui.tint("foreground_1", 0.55)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontXs
            elide: Text.ElideRight
            textFormat: Text.PlainText
          }
        }

      }

      InputField {
        id: promptField
        objectName: "fileManagerPromptField"
        visible: root.window.displayPrompt.input === true
        width: parent.width
        height: 34
        placeholder: String(root.window.displayPrompt.placeholder ?? "")
        leadingIcon: String(root.window.displayPrompt.icon ?? "")
        echoMode: root.window.displayPrompt.sensitive === true ? TextInput.Password : TextInput.Normal
        sensitive: root.window.displayPrompt.sensitive === true
        revealable: root.window.displayPrompt.sensitive === true
        capsActive: root.window.displayPrompt.sensitive === true && root.window.capsOn
        fieldColor: Ui.solid("background_0")
        value: root.window.promptValue
        onEdited: (text) => { root.window.promptValue = text }
        onAccepted: root.window._promptAccept()
        onEscaped: root.window._dismissPrompt()
        onCapsToggled: root.window.capsToggleRequested()
      }
      Row {
        id: promptButtons
        readonly property int visibleCount: {
          let count = 0
          for (let i = 0; i < children.length; i++) {
            if (children[i] && children[i].visible === true) count += 1
          }
          return count
        }
        readonly property real buttonWidth: Math.max(0,
          (width - spacing * Math.max(0, visibleCount - 1))
            / Math.max(1, visibleCount))
        width: parent.width
        spacing: Ui.s
        layoutDirection: Qt.RightToLeft
        Button {
          objectName: "fileManagerPromptAccept"
          width: promptButtons.buttonWidth
          height: 28
          variant: root.window.displayPrompt.danger === true ? "outline" : "primary"
          danger: root.window.displayPrompt.danger === true
          animationsEnabled: MotionPolicy.enabled && root.window.promptReveal >= 0.999
          label: String(root.window.displayPrompt.accept ?? "OK")
          visible: root.window.displayPrompt.kind !== "executable"
            || root.window.displayPrompt.binary === true
          enabled: root.window.displayPrompt.kind === "fileConflict" ? root.window._validConflictName(root.window.promptValue)
            : root.window.displayPrompt.input !== true || root.window.promptValue.trim() !== ""
          onClicked: root.window._promptAccept()
        }
        Button {
          objectName: "fileManagerExecutableOpenText"
          visible: root.window.displayPrompt.kind === "executable"
            && root.window.displayPrompt.binary !== true
          width: promptButtons.buttonWidth
          height: 28
          variant: "primary"
          animationsEnabled: MotionPolicy.enabled && root.window.promptReveal >= 0.999
          label: "Open as text"
          onClicked: root.window._openExecutableAsText()
        }
        Button {
          objectName: "fileManagerExecutableRun"
          visible: root.window.displayPrompt.kind === "executable"
          width: promptButtons.buttonWidth
          height: 28
          variant: "outline"
          danger: true
          animationsEnabled: MotionPolicy.enabled && root.window.promptReveal >= 0.999
          label: "Execute"
          onClicked: root.window._executeExecutable()
        }
        // Properties puts its path action immediately before Close, in
        // the same action row every other prompt uses.
        Button {
          objectName: "fileManagerPropertiesCopyPath"
          visible: root.window.displayPrompt.kind === "properties"
          width: promptButtons.buttonWidth
          height: 28
          label: "Copy path"
          variant: "outline"
          animationsEnabled: MotionPolicy.enabled && root.window.promptReveal >= 0.999
          onClicked: root.window._copyPropertiesPath()
        }
        Button {
          width: promptButtons.buttonWidth
          height: 28
          variant: "outline"
          danger: true
          animationsEnabled: MotionPolicy.enabled && root.window.promptReveal >= 0.999
          label: "Overwrite all"
          objectName: "fileManagerPromptOverwriteAll"
          visible: root.window.displayPrompt.kind === "fileConflict"
            && root.window.displayPrompt.allowOverwriteAll === true
          onClicked: root.window._resolveFileConflict(true, true)
        }
        Button {
          width: promptButtons.buttonWidth
          height: 28
          variant: "outline"
          animationsEnabled: MotionPolicy.enabled && root.window.promptReveal >= 0.999
          label: "Overwrite"
          objectName: "fileManagerPromptOverwrite"
          visible: root.window.displayPrompt.kind === "fileConflict" && root.window.displayPrompt.allowOverwrite === true
          onClicked: root.window._resolveFileConflict(true)
        }
        Button {
          width: promptButtons.buttonWidth
          height: 28
          variant: "outline"
          animationsEnabled: MotionPolicy.enabled && root.window.promptReveal >= 0.999
          label: "Skip"
          objectName: "fileManagerPromptSkip"
          visible: root.window.displayPrompt.kind === "fileConflict" && root.window.displayPrompt.allowSkip === true
          onClicked: root.window._skipFileConflict()
        }
        Button {
          width: promptButtons.buttonWidth
          height: 28
          variant: "outline"
          animationsEnabled: MotionPolicy.enabled && root.window.promptReveal >= 0.999
          label: root.window.displayPrompt.cancel ?? (root.window.displayPrompt.kind === "properties"
            || root.window.displayPrompt.kind === "deviceProperties"
            || root.window.displayPrompt.kind === "networkProperties" ? "Close" : "Cancel")
          visible: root.window.displayPrompt.kind !== "properties"
            && root.window.displayPrompt.kind !== "deviceProperties"
            && root.window.displayPrompt.kind !== "networkProperties"
            && !(root.window.displayPrompt.kind === "executable"
              && root.window.displayPrompt.binary === true)
          onClicked: root.window._dismissPrompt()
        }
      }
    }

    // Disk properties is a single scrollable page with two stacked
    // sections. The Close button lives in the footer below the Flickable,
    // outside the scroll area, so it stays reachable in a small window.
    Column {
      id: devicePromptColumn
      visible: root.window.displayPrompt.kind === "deviceProperties"
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.top: parent.top
      anchors.bottom: parent.bottom
      anchors.margins: Ui.l
      spacing: Ui.m

      Column {
        id: devicePromptHeading
        width: parent.width
        spacing: Ui.s

        Text {
          objectName: "fileManagerDevicePropertiesTitle"
          width: parent.width
          text: root.window._devicePropertiesTitleHtml()
          color: Ui.solid("foreground_0")
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontCardTitle
          font.bold: true
          elide: Text.ElideRight
          textFormat: Text.StyledText
        }
      }

      Item {
        id: devicePageArea
        width: parent.width
        height: Math.max(0, devicePromptColumn.height - devicePromptHeading.height
          - devicePromptButtons.height - devicePromptColumn.spacing * 2)

        Flickable {
          id: devicePageFlickable
          objectName: "fileManagerDevicePropertiesPage"
          anchors.fill: parent
          contentWidth: width
          contentHeight: devicePage.implicitHeight
          clip: true
          boundsBehavior: Flickable.StopAtBounds
          flickableDirection: Flickable.VerticalFlick

          Column {
            id: devicePage
            width: devicePageFlickable.width - 10
            spacing: 0

          SettingsSection {
            objectName: "fileManagerSettingsSectionHeader"
            labelObjectName: "fileManagerSettingsSectionTitle"
            ruleObjectName: "fileManagerSettingsSectionRule"
            text: "GENERAL"
            air: Ui.l
          }
          Item { width: 1; height: Ui.m }

          Grid {
            id: deviceFactsGrid
            objectName: "fileManagerDevicePropertiesLines"
            width: parent.width
            columns: width >= 500 ? 2 : 1
            columnSpacing: Ui.m
            rowSpacing: Ui.s

            Repeater {
              model: root.window.displayPrompt.lines ?? []
              delegate: Row {
                id: deviceFactRow
                required property var modelData
                readonly property real cellWidth: deviceFactsGrid.columns === 2
                  ? (deviceFactsGrid.width - deviceFactsGrid.columnSpacing) / 2
                  : deviceFactsGrid.width
                readonly property real labelWidth:
                  Math.min(120, Math.round(cellWidth * 0.36))
                width: cellWidth
                spacing: Ui.s

                Text {
                  width: deviceFactRow.labelWidth
                  text: String(deviceFactRow.modelData.label ?? "")
                  color: Ui.tint("foreground_1", 0.55)
                  font.family: Ui.fontFamily
                  font.pixelSize: Ui.fontXs
                  elide: Text.ElideRight
                  textFormat: Text.PlainText
                }
                Text {
                  objectName: "fileManagerDevicePropertyValue"
                  width: Math.max(0, deviceFactRow.width
                    - deviceFactRow.labelWidth - deviceFactRow.spacing)
                  text: String(deviceFactRow.modelData.value ?? "")
                  color: deviceFactRow.modelData.error === true
                    ? Ui.solid("red") : Ui.solid("foreground_0")
                  font.family: Ui.fontFamily
                  font.pixelSize: Ui.fontXs
                  wrapMode: Text.WrapAnywhere
                  textFormat: Text.PlainText
                }
              }
            }
          }

          Item { width: 1; height: Ui.l }

          SettingsSection {
            objectName: "fileManagerSettingsSectionHeader"
            labelObjectName: "fileManagerSettingsSectionTitle"
            ruleObjectName: "fileManagerSettingsSectionRule"
            text: "DRIVE HEALTH"
            air: Ui.l
            statusObjectName: "fileManagerDeviceHealthStatus"
            statusText: root.window._deviceHealthStatusLabel()
            statusColor: root.window._deviceHealthStatusColor()
            statusTooltip: root.window._deviceHealthStatusMessage()
            statusToolTipObjectName: "fileManagerDeviceHealthStatusTip"
          }
          Item { width: 1; height: Ui.m }

          Column {
            objectName: "fileManagerDeviceHealthSection"
            width: parent.width
            spacing: 0

            Grid {
              id: deviceHealthMetricsGrid
              objectName: "fileManagerDeviceHealthMetrics"
              visible: root.window._deviceHealthMetricsSource().length > 0
              width: parent.width
              columns: width >= 420 ? 2 : 1
              columnSpacing: Ui.m
              rowSpacing: Ui.s

              Repeater {
                model: root.window._deviceHealthMetricsSource()
                delegate: Row {
                  id: deviceHealthMetricRow
                  required property var modelData
                  readonly property real cellWidth: deviceHealthMetricsGrid.columns === 2
                    ? (deviceHealthMetricsGrid.width - deviceHealthMetricsGrid.columnSpacing) / 2
                    : deviceHealthMetricsGrid.width
                  readonly property real labelWidth:
                    Math.min(132, Math.round(cellWidth * 0.46))
                  width: cellWidth
                  spacing: Ui.s

                  Text {
                    width: deviceHealthMetricRow.labelWidth
                    text: String(deviceHealthMetricRow.modelData.label ?? "")
                    color: Ui.tint("foreground_1", 0.55)
                    font.family: Ui.fontFamily
                    font.pixelSize: Ui.fontXs
                    elide: Text.ElideRight
                    textFormat: Text.PlainText
                  }
                  Text {
                    objectName: "fileManagerDeviceHealthMetricValue_" + String(deviceHealthMetricRow.modelData.id ?? "")
                    width: Math.max(0, deviceHealthMetricRow.width
                      - deviceHealthMetricRow.labelWidth - deviceHealthMetricRow.spacing)
                    text: root.window._deviceHealthMetricText(deviceHealthMetricRow.modelData)
                    color: deviceHealthMetricRow.modelData.value === null || deviceHealthMetricRow.modelData.value === undefined
                      ? Ui.tint("foreground_1", 0.45) : Ui.solid("foreground_0")
                    font.family: Ui.fontFamily
                    font.pixelSize: Ui.fontXs
                    wrapMode: Text.WrapAnywhere
                    textFormat: Text.PlainText
                  }
                }
              }
            }

            Item {
              width: 1
              height: Ui.l
              visible: root.window._deviceHealthMetricsSource().length > 0
            }

            SettingsSection {
              id: deviceHealthAttributesHeading
              objectName: "fileManagerDeviceHealthAttributesHeader"
              labelObjectName: "fileManagerDeviceHealthAttributesTitle"
              ruleObjectName: "fileManagerDeviceHealthAttributesRule"
              text: "SMART ATTRIBUTES"
              air: Ui.l

              trailingComponent: Component {
                Button {
                  id: healthRefreshButton
                  objectName: "fileManagerDeviceHealthRefresh"
                  height: Math.max(16, Math.round(
                    deviceHealthAttributesHeading.titleHeight + 6))
                  implicitHeight: height
                  padH: Ui.s
                  variant: "outline"
                  animationsEnabled: MotionPolicy.enabled
                    && root.window.promptReveal >= 0.999
                  label: root.window._deviceHealthRefreshing ? "Refreshing…" : "Refresh"
                  enabled: root.window._deviceHealthCanRefresh()
                  onClicked: root.window._refreshDeviceHealth()
                }
              }
            }
            Item { width: 1; height: Ui.m }

            Column {
              objectName: "fileManagerDeviceHealthAttributes"
              visible: String(root.window._deviceHealth.state ?? "") === "ok"
              width: parent.width
              spacing: Ui.s

              Text {
                visible: root.window._deviceHealthDetailError !== ""
                width: parent.width
                text: root.window._deviceHealthDetailError
                color: Ui.solid("red")
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontXs
                wrapMode: Text.Wrap
                textFormat: Text.PlainText
              }
              Text {
                visible: root.window._deviceHealthDetailError === ""
                  && !root.window._deviceHealthDetailsLoaded
                width: parent.width
                text: "Reading SMART attributes…"
                color: Ui.tint("foreground_1", 0.55)
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontXs
                textFormat: Text.PlainText
              }
              Text {
                visible: root.window._deviceHealthDetailError === ""
                  && root.window._deviceHealthDetailsLoaded
                  && root.window._deviceHealthAttributes.length === 0
                width: parent.width
                text: "No SMART attributes reported."
                color: Ui.tint("foreground_1", 0.55)
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontXs
                textFormat: Text.PlainText
              }
              Grid {
                id: deviceHealthAttributesGrid
                objectName: "fileManagerDeviceHealthAttributesList"
                visible: root.window._deviceHealthDetailsLoaded
                  && root.window._deviceHealthAttributes.length > 0
                width: parent.width
                columns: width >= 420 ? 2 : 1
                columnSpacing: Ui.m
                rowSpacing: Ui.s

                Repeater {
                  model: root.window._deviceHealthAttributes
                  delegate: Rectangle {
                    id: attributeCell
                    required property var modelData
                    readonly property real cellWidth:
                      deviceHealthAttributesGrid.columns === 2
                        ? (deviceHealthAttributesGrid.width
                          - deviceHealthAttributesGrid.columnSpacing) / 2
                        : deviceHealthAttributesGrid.width
                    width: cellWidth
                    height: Math.max(attributeTitle.implicitHeight,
                      attributeValue.implicitHeight)
                    radius: RoundingPolicy.radius
                    color: attributeCell.modelData.failing === true
                      ? Ui.tint("red", 0.10) : "transparent"

                    Row {
                      id: attributeRow
                      anchors.left: parent.left
                      anchors.right: parent.right
                      anchors.verticalCenter: parent.verticalCenter
                      anchors.leftMargin: Ui.s
                      anchors.rightMargin: Ui.s
                      spacing: Ui.s

                      Text {
                        id: attributeTitle
                        width: Math.max(0, attributeCell.width - attributeValue.width
                          - attributeRow.spacing - Ui.s * 2)
                        text: root.window._deviceHealthAttributeTitle(attributeCell.modelData)
                        color: attributeCell.modelData.failing === true
                          ? Ui.solid("red") : Ui.tint("foreground_1", 0.55)
                        font.family: Ui.fontFamily
                        font.pixelSize: Ui.fontXs
                        elide: Text.ElideRight
                        textFormat: Text.PlainText
                      }
                      Text {
                        id: attributeValue
                        width: Math.min(160, Math.max(56,
                          attributeCell.width * 0.4))
                        horizontalAlignment: Text.AlignRight
                        text: root.window._deviceHealthAttributePrimary(attributeCell.modelData)
                        color: attributeCell.modelData.failing === true
                          ? Ui.solid("red") : Ui.solid("foreground_0")
                        font.family: Ui.fontFamily
                        font.pixelSize: Ui.fontXs
                        wrapMode: Text.WrapAnywhere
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
          objectName: "fileManagerDevicePropertiesScrollBar"
          flickable: devicePageFlickable
          anchors.right: parent.right
          anchors.rightMargin: 2
          anchors.top: parent.top
          anchors.topMargin: Ui.s
          anchors.bottom: parent.bottom
          anchors.bottomMargin: Ui.s
          thickness: 3
          margin: 2
        }
      }

      Row {
        id: devicePromptButtons
        width: parent.width
        height: 28
        layoutDirection: Qt.RightToLeft
        spacing: Ui.s

        Button {
          objectName: "fileManagerDevicePropertiesClose"
          width: parent.width
          height: 28
          variant: "primary"
          animationsEnabled: MotionPolicy.enabled && root.window.promptReveal >= 0.999
          label: "Close"
          onClicked: root.window._dismissPrompt()
        }
      }
    }
  }
}
