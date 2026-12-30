pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Io 1.0
import Vibranium.Common.Ui 1.0

// The Settings dialog. The window owns the preferences, diagnostics and
// thumbnail cache state; the dialog renders settings and reports intents.
SettingsCard {
  id: settingsCard
  required property var prefs
  required property bool focusShowHidden
  required property real thumbnailCacheBytes
  required property bool thumbnailCacheBusy
  required property string settingsStartupPath
  required property string emptyDoubleClickLabel
  required property var emptyDoubleClickDropdown
  required property var setPref
  required property var persistSession

  signal openDiagnosticsRequested()
  signal clearThumbnailCacheRequested()
  signal hiddenShownRequested(bool checked)
  signal sidebarOpenRequested(bool checked)
  signal startupModeRequested(string mode)
  signal startupPathEdited(string text)
  signal pickStartupFolderRequested()
  signal localMaxEdited()
  signal localMaxCommitted()
  signal localMaxStepped(int direction)
  signal localMaxEscaped()
  signal remoteMaxEdited()
  signal remoteMaxCommitted()
  signal remoteMaxStepped(int direction)
  signal remoteMaxEscaped()

  function focusStartupPath() {
    startupPathField.grabFocus()
  }

  // A smaller heading inside a section: the view switches under
  // THUMBNAILS and the startup choices sit under a quieter label without
  // a rule of their own.
  component SettingsSubtitle: Item {
    id: subtitle
    property string text: ""
    width: parent ? parent.width : 0
    height: Math.max(1, subtitleLabel.implicitHeight) + Ui.s / 2

    Text {
      id: subtitleLabel
      objectName: "fileManagerSettingsSubtitle"
      anchors.left: parent.left
      anchors.bottom: parent.bottom
      color: Ui.tint("foreground_1", 0.5)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontXs
      font.bold: true
      font.letterSpacing: 0.8
      text: subtitle.text
      textFormat: Text.PlainText
    }
  }

  // A radio row, not the shared CheckBox: an exclusive choice with a
  // square checkmark reads as multi-select.
  component SettingsChoice: Rectangle {
    id: choice

    property string mode: ""
    property string choiceLabel: ""
    property string detail: ""
    readonly property bool selected:
      String(settingsCard.prefs.startupMode ?? "last") === choice.mode

    function activate() {
      settingsCard.startupModeRequested(choice.mode)
    }

    objectName: "fileManagerStartupChoice_" + choice.mode
    width: parent ? parent.width : 0
    height: choice.detail !== "" ? 38 : 30
    radius: RoundingPolicy.radius
    color: "transparent"

    Row {
      anchors.left: parent.left
      anchors.leftMargin: Ui.s
      anchors.right: parent.right
      anchors.rightMargin: Ui.s
      anchors.verticalCenter: parent.verticalCenter
      spacing: Ui.s

      Item {
        width: 16
        height: 16
        anchors.verticalCenter: parent.verticalCenter
        Rectangle {
          objectName: "fileManagerStartupChoiceRing_" + choice.mode
          anchors.centerIn: parent
          width: 14
          height: 14
          radius: 7
          color: "transparent"
          border.width: 1
          border.color: choice.selected
            ? Ui.solid("accent") : Ui.tint("foreground_1", 0.45)
          // An even dot inside an even ring keeps both centres on the
          // same pixel column and row instead of relying on a half-pixel
          // antialiased edge to look centred.
          Rectangle {
            objectName: "fileManagerStartupChoiceDot_" + choice.mode
            anchors.centerIn: parent
            width: 6
            height: 6
            radius: 3
            opacity: choice.selected ? 1 : 0
            color: Ui.solid("accent")
            Behavior on opacity {
              enabled: MotionPolicy.enabled
              NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
            }
          }
        }
      }

      Column {
        width: parent.width - 16 - parent.spacing
        spacing: 1
        Text {
          width: parent.width
          text: choice.choiceLabel
          color: Ui.solid("foreground_0")
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontM
          elide: Text.ElideRight
          textFormat: Text.PlainText
        }
        Text {
          width: parent.width
          visible: choice.detail !== ""
          text: choice.detail
          color: Ui.tint("foreground_1", 0.5)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontXs
          elide: Text.ElideRight
          textFormat: Text.PlainText
        }
      }
    }

    MouseArea {
      anchors.fill: parent
      cursorShape: Qt.ArrowCursor
      onClicked: choice.activate()
    }
  }

  component SettingsThumbnailToggle: Rectangle {
    id: setting
    required property string preference
    required property string label
    property string lead: "Show thumbnails for"
    property string tail: ""
    property string subtext: ""
    width: parent.width
    // The label and its subtext stay inside one row slot, so the toggle
    // lines up with the two-line copy the way a MenuLib row does. The
    // slot is two lines plus one small inset, not a card-sized band.
    height: setting.subtext !== "" ? 34 : 24
    radius: RoundingPolicy.radius
    color: "transparent"

    Column {
      anchors.left: parent.left
      anchors.leftMargin: Ui.s
      anchors.right: thumbnailToggle.left
      anchors.rightMargin: Ui.s
      anchors.verticalCenter: parent.verticalCenter
      spacing: 1

      Row {
        objectName: "fileManagerSettingsThumbnailLabel_" + setting.preference
        width: parent.width
        spacing: 4
        clip: true

        Text {
          objectName: "fileManagerSettingsThumbnailPrefix"
          anchors.verticalCenter: parent.verticalCenter
          text: setting.lead
          color: Ui.solid("foreground_0")
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontM
          textFormat: Text.PlainText
        }
        Text {
          objectName: "fileManagerSettingsThumbnailType"
          anchors.verticalCenter: parent.verticalCenter
          text: setting.label
          color: Ui.solid("accent")
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontM
          textFormat: Text.PlainText
        }
        Text {
          objectName: "fileManagerSettingsThumbnailTail"
          anchors.verticalCenter: parent.verticalCenter
          text: setting.tail
          color: Ui.solid("foreground_0")
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontM
          textFormat: Text.PlainText
        }
      }

      Text {
        objectName: "fileManagerSettingsThumbnailSubtext_" + setting.preference
        width: parent.width
        text: setting.subtext
        color: Ui.tint("foreground_1", 0.55)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontXs
        elide: Text.ElideRight
        textFormat: Text.PlainText
      }
    }

    Toggle {
      id: thumbnailToggle
      objectName: "fileManagerSettingsToggle_" + setting.preference
      anchors.right: parent.right
      anchors.rightMargin: Ui.s
      anchors.verticalCenter: parent.verticalCenter
      checked: settingsCard.prefs[setting.preference] === true
      animationsEnabled: MotionPolicy.enabled && settingsCard.reveal >= 0.999
      onToggled: checked => settingsCard.setPref(setting.preference, checked)
    }

  }
  anchors.fill: parent
  z: 86
  titleText: "Settings"
  scrimObjectName: "fileManagerSettingsScrim"
  cardObjectName: "fileManagerSettings"
  scrollObjectName: "fileManagerSettingsScroll"
  footerComponent: Component {
    Button {
      objectName: "fileManagerSettingsDone"
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      height: 28
      variant: "primary"
      animationsEnabled: MotionPolicy.enabled && settingsCard.reveal >= 0.999
      label: "Done"
      onClicked: settingsCard.closeRequested()
    }
  }


  SettingsSection { objectName: "fileManagerSettingsSectionHeader"; labelObjectName: "fileManagerSettingsSectionTitle"; ruleObjectName: "fileManagerSettingsSectionRule"; text: "GENERAL" }

  SettingsNavRow {
    objectName: "fileManagerSettingsDiagnosticsRow"
    title: "Diagnostics"
    onActivated: settingsCard.openDiagnosticsRequested()
  }

  // The two general actions are separate rows; this small gap keeps
  // them from reading as one control without making the page loose.
  Item {
    objectName: "fileManagerSettingsGeneralGap"
    width: parent.width
    height: Ui.s
  }

  SettingsActionRow {
    objectName: "fileManagerSettingsClearThumbnailCache"
    title: "Clear thumbnail cache"
    valueText: settingsCard.thumbnailCacheBytes >= 0
      ? "(" + FilePickerModel.formatSize(settingsCard.thumbnailCacheBytes) + ")" : ""
    valueObjectName: "fileManagerThumbnailCacheSize"
    buttonLabel: settingsCard.thumbnailCacheBusy ? "Clearing…" : "Clear"
    buttonObjectName: "fileManagerClearThumbnailCacheButton"
    danger: true
    busy: settingsCard.thumbnailCacheBusy
    animationsEnabled: MotionPolicy.enabled && settingsCard.reveal >= 0.999
    onActivated: settingsCard.clearThumbnailCacheRequested()
  }

  SettingsSection { objectName: "fileManagerSettingsSectionHeader"; labelObjectName: "fileManagerSettingsSectionTitle"; ruleObjectName: "fileManagerSettingsSectionRule"; text: "VIEW" }

  SettingsToggleRow {
    objectName: "fileManagerSettingsHiddenFilesRow"
    checkedValue: settingsCard.focusShowHidden
    title: "Show hidden files"
    subtext: "Show dotfiles and hidden entries"
    subtextObjectName: "fileManagerSettingsHiddenFilesSubtext"
    toggleObjectName: "fileManagerSettingsHiddenFilesToggle"
    animationsEnabled: MotionPolicy.enabled && settingsCard.reveal >= 0.999
    onToggled: checked => settingsCard.hiddenShownRequested(checked)
  }

  SettingsToggleRow {
    objectName: "fileManagerSettingsSidebarRow"
    checkedValue: settingsCard.prefs.sidebarOpen === true
    title: "Show bookmarks panel"
    subtext: "Show the bookmarks panel beside the file view"
    subtextObjectName: "fileManagerSettingsSidebarSubtext"
    toggleObjectName: "fileManagerSettingsSidebarToggle"
    animationsEnabled: MotionPolicy.enabled && settingsCard.reveal >= 0.999
    onToggled: checked => settingsCard.sidebarOpenRequested(checked)
  }

  SettingsToggleRow {
    objectName: "fileManagerSettingsPreviewRow"
    checkedValue: settingsCard.prefs.preview === true
    title: "Show preview panel"
    subtext: "Show the preview panel on the right"
    subtextObjectName: "fileManagerSettingsPreviewSubtext"
    toggleObjectName: "fileManagerSettingsPreviewToggle"
    animationsEnabled: MotionPolicy.enabled && settingsCard.reveal >= 0.999
    onToggled: checked => settingsCard.setPref("preview", checked)
  }

  SettingsToggleRow {
    objectName: "fileManagerSettingsTreeViewRow"
    checkedValue: settingsCard.prefs.tree === true
    title: "Tree view"
    subtext: "Show folders as an expandable tree in Details"
    subtextObjectName: "fileManagerSettingsTreeViewSubtext"
    toggleObjectName: "fileManagerSettingsTreeViewToggle"
    animationsEnabled: MotionPolicy.enabled && settingsCard.reveal >= 0.999
    onToggled: checked => settingsCard.setPref("tree", checked)
  }

  SettingsToggleRow {
    objectName: "fileManagerSettingsGitSignsRow"
    checkedValue: settingsCard.prefs.gitSigns === true
    title: "Show Git signs"
    subtext: "Show Git status signs"
    subtextObjectName: "fileManagerSettingsGitSignsSubtext"
    toggleObjectName: "fileManagerSettingsGitSignsToggle"
    animationsEnabled: MotionPolicy.enabled && settingsCard.reveal >= 0.999
    onToggled: checked => settingsCard.setPref("gitSigns", checked)
  }

  // The dropdown field and its shared list are the same primitives the
  // print and bulk-rename dialogs use; the list overlays the card.
  Rectangle {
    objectName: "fileManagerSettingsEmptyDoubleClickRow"
    width: parent.width
    height: 44
    radius: RoundingPolicy.radius
    color: "transparent"

    Column {
      anchors.left: parent.left
      anchors.leftMargin: Ui.s
      anchors.right: emptyDoubleClickField.left
      anchors.rightMargin: Ui.s
      anchors.verticalCenter: parent.verticalCenter
      spacing: 0

      Text {
        objectName: "fileManagerSettingsEmptyDoubleClickTitle"
        width: parent.width
        text: "Double-click on empty space"
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontM
        elide: Text.ElideRight
        textFormat: Text.PlainText
      }
      Text {
        objectName: "fileManagerSettingsEmptyDoubleClickSubtext"
        width: parent.width
        text: "Action for a double-click in the file view"
        color: Ui.tint("foreground_1", 0.55)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontXs
        elide: Text.ElideRight
        textFormat: Text.PlainText
      }
    }

    DropdownField {
      id: emptyDoubleClickField
      objectName: "fileManagerSettingsEmptyDoubleClick"
      anchors.right: parent.right
      anchors.rightMargin: Ui.s
      anchors.verticalCenter: parent.verticalCenter
      width: 200
      compact: true
      value: settingsCard.emptyDoubleClickLabel
      dropdown: settingsCard.emptyDoubleClickDropdown
    }
  }

  SettingsSection { objectName: "fileManagerSettingsSectionHeader"; labelObjectName: "fileManagerSettingsSectionTitle"; ruleObjectName: "fileManagerSettingsSectionRule"; text: "BEHAVIOR" }

  SettingsToggleRow {
    objectName: "fileManagerSettingsExecutableWarningRow"
    checkedValue: settingsCard.prefs.executableWarning !== false
    title: "Warn before running executables"
    subtext: "Show the warning popup when an executable file is opened"
    subtextObjectName: "fileManagerSettingsExecutableWarningSubtext"
    toggleObjectName: "fileManagerSettingsExecutableWarningToggle"
    animationsEnabled: MotionPolicy.enabled && settingsCard.reveal >= 0.999
    onToggled: checked => settingsCard.setPref("executableWarning", checked)
  }

  SettingsToggleRow {
    objectName: "fileManagerSettingsRememberIconViewRow"
    checkedValue: settingsCard.prefs.rememberIconViewPerFolder === true
    title: "Remember icon view per folder"
    subtext: "Keep each folder's last Icons, List or Details view"
    subtextObjectName: "fileManagerSettingsRememberIconViewSubtext"
    toggleObjectName: "fileManagerSettingsRememberIconViewToggle"
    animationsEnabled: MotionPolicy.enabled && settingsCard.reveal >= 0.999
    onToggled: checked => settingsCard.setPref("rememberIconViewPerFolder", checked)
  }

  SettingsSection { objectName: "fileManagerSettingsSectionHeader"; labelObjectName: "fileManagerSettingsSectionTitle"; ruleObjectName: "fileManagerSettingsSectionRule"; text: "THUMBNAILS" }

  SettingsThumbnailToggle {
    preference: "thumbnailImages"
    label: "Images"
    subtext: "Load image previews and cover art"
  }
  SettingsThumbnailToggle {
    preference: "thumbnailVideos"
    label: "Videos"
    subtext: "Load a still frame for each video"
  }
  SettingsThumbnailToggle {
    preference: "thumbnailAudio"
    label: "Audio"
    subtext: "Show embedded album art or a folder image"
  }

  // Local thumbnails share the kind switches above but not the
  // network budget: this limits decoder work, not a download.
  SettingsFieldRow {
    id: localMaxField
    objectName: "fileManagerLocalThumbnailSizeRow"
    title: "Maximum local file size"
    subtext: "0 means unlimited; the maximum finite size is 250 MiB."
    subtextObjectName: "fileManagerLocalThumbnailSizeSubtext"
    value: String(Math.round(Number(settingsCard.prefs.thumbnailLocalMaxBytes)
      / (1024 * 1024)))
    fieldObjectName: "fileManagerLocalThumbnailMax"
    // Fit the largest number and the MiB suffix together.
    longestValue: "250"
    fieldHeight: 26
    fontSize: Ui.fontS
    unit: "MiB"
    clearable: false
    fieldColor: Ui.solid("background_0")
    placeholder: "0"
    revertOnEscape: false
    wheelAdjustable: true
    input.horizontalAlignment: TextInput.AlignRight
    input.validator: IntValidator { bottom: 0; top: 999 }
    onEdited: (text) => { settingsCard.localMaxEdited() }
    onCommitted: settingsCard.localMaxCommitted()
    onStepped: (direction) => settingsCard.localMaxStepped(direction)
    onEscaped: {
      settingsCard.localMaxEscaped()
    }
  }

  // The warning tone is the shared Notice's yellow caution fill.
  Item {
    objectName: "fileManagerLocalThumbnailNotice"
    width: parent.width
    height: localNotice.height + Ui.m * 2

    Notice {
      id: localNotice
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      anchors.leftMargin: Ui.s
      anchors.rightMargin: Ui.s
      tone: "warning"
      surfaceKey: "background_1"
      message: "Large local files take longer to decode and can use significant memory while a thumbnail is generated. Higher limits increase that cost."
    }
  }

  SettingsSubtitle { text: "BY VIEW" }

  SettingsThumbnailToggle {
    preference: "thumbnailIcons"
    lead: "Show thumbnails in"
    label: "View"
    tail: "view"
    subtext: "Thumbnails in the icon grid"
  }
  SettingsThumbnailToggle {
    preference: "thumbnailList"
    lead: "Show thumbnails in"
    label: "List"
    tail: "view"
    subtext: "Thumbnails in compact list rows"
  }
  SettingsThumbnailToggle {
    preference: "thumbnailDetails"
    lead: "Show thumbnails in"
    label: "Details"
    tail: "view"
    subtext: "Thumbnails in the detail rows"
  }

  SettingsSubtitle { text: "REMOTE" }

  SettingsThumbnailToggle {
    preference: "thumbnailRemote"
    lead: "Generate thumbnails on"
    label: "Remote devices"
    subtext: "Download previews from network locations"
  }

  SettingsFieldRow {
    id: remoteMaxField
    objectName: "fileManagerRemoteThumbnailSizeRow"
    title: "Maximum remote file size"
    subtext: "0 means unlimited; the maximum finite size is 100 MiB."
    subtextObjectName: "fileManagerRemoteThumbnailSizeSubtext"
    value: String(Math.round(Number(settingsCard.prefs.thumbnailRemoteMaxBytes)
      / (1024 * 1024)))
    fieldObjectName: "fileManagerRemoteThumbnailMax"
    // Fit the largest number and the MiB suffix together.
    longestValue: "100"
    fieldHeight: 26
    fontSize: Ui.fontS
    unit: "MiB"
    clearable: false
    fieldColor: Ui.solid("background_0")
    placeholder: "0"
    revertOnEscape: false
    wheelAdjustable: true
    opacity: settingsCard.prefs.thumbnailRemote === true ? 1 : 0.42
    actionable: settingsCard.prefs.thumbnailRemote === true
    input.horizontalAlignment: TextInput.AlignRight
    input.validator: IntValidator { bottom: 0; top: 999 }
    onEdited: (text) => { settingsCard.remoteMaxEdited() }
    onCommitted: settingsCard.remoteMaxCommitted()
    onStepped: (direction) => settingsCard.remoteMaxStepped(direction)
    onEscaped: {
      settingsCard.remoteMaxEscaped()
    }
  }

  // The shared MenuLib notice paints the warning chrome (tint,
  // border and shadow); the host owns only its outer spacing.
  Item {
    objectName: "fileManagerRemoteThumbnailNotice"
    width: parent.width
    height: remoteNotice.height + Ui.m * 2

    Notice {
      id: remoteNotice
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      anchors.leftMargin: Ui.s
      anchors.rightMargin: Ui.s
      surfaceKey: "background_1"
      message: "Remote thumbnails are downloaded over the network. Enabling them increases bandwidth usage; the size limit bounds each download."
    }
  }


  SettingsSection { objectName: "fileManagerSettingsSectionHeader"; labelObjectName: "fileManagerSettingsSectionTitle"; ruleObjectName: "fileManagerSettingsSectionRule"; text: "SIDEBAR" }

  SettingsThumbnailToggle {
    preference: "sidebarPlaces"
    lead: "Show"
    label: "Places"
    subtext: "Home, folders and Trash in the sidebar"
  }
  SettingsThumbnailToggle {
    preference: "sidebarBookmarks"
    lead: "Show"
    label: "Bookmarks"
    subtext: "Your pinned bookmark rows"
  }
  SettingsThumbnailToggle {
    preference: "sidebarNetworks"
    lead: "Show"
    label: "Networks"
    subtext: "Saved network locations"
  }
  SettingsThumbnailToggle {
    preference: "sidebarDisks"
    lead: "Show"
    label: "Disks"
    subtext: "Mounted and removable drives"
  }

  SettingsSection { objectName: "fileManagerSettingsSectionHeader"; labelObjectName: "fileManagerSettingsSectionTitle"; ruleObjectName: "fileManagerSettingsSectionRule"; text: "WINDOWS" }

  SettingsToggleRow {
    objectName: "fileManagerSettingsTabsInsteadRow"
    checkedValue: settingsCard.prefs.openNewTabInstead === true
    title: "Open new tabs instead of windows"
    subtext: "For files opened from other apps"
    subtextObjectName: "fileManagerSettingsTabsInsteadSubtext"
    toggleObjectName: "fileManagerSettingsTabsInsteadToggle"
    animationsEnabled: MotionPolicy.enabled && settingsCard.reveal >= 0.999
    onToggled: checked => settingsCard.setPref("openNewTabInstead", checked)
  }

  SettingsSection { objectName: "fileManagerSettingsSectionHeader"; labelObjectName: "fileManagerSettingsSectionTitle"; ruleObjectName: "fileManagerSettingsSectionRule"; text: "STARTUP FOLDER" }
  Text {
    objectName: "fileManagerStartupDescription"
    width: parent.width
    text: "Choose where the app starts"
    color: Ui.tint("foreground_1", 0.55)
    font.family: Ui.fontFamily
    font.pixelSize: Ui.fontXs
    wrapMode: Text.Wrap
    textFormat: Text.PlainText
  }

  Column {
    width: parent.width
    spacing: 0

    SettingsChoice {
      mode: "last"
      choiceLabel: "Last used folder"
      detail: "Return to the last folder opened in this session"
    }

    // The subordinate choice of the last-folder mode: without it a
    // session reopens at one folder, with it the whole strip comes
    // back. It stays in place so the option remains discoverable,
    // and goes inert while another startup mode is selected.
    Rectangle {
      objectName: "fileManagerRestoreTabsRow"
      x: Ui.s * 2 + 16
      width: Math.max(0, parent.width - x)
      height: 46
      radius: RoundingPolicy.radius
      color: "transparent"
      opacity: settingsCard.prefs.startupMode === "last" ? 1 : 0.42

      Column {
        anchors.left: parent.left
        anchors.right: restoreTabsToggle.left
        anchors.rightMargin: Ui.s
        anchors.verticalCenter: parent.verticalCenter
        spacing: 1

        Text {
          width: parent.width
          text: "Restore tabs"
          color: Ui.solid("foreground_0")
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontM
          elide: Text.ElideRight
          textFormat: Text.PlainText
        }
        Text {
          objectName: "fileManagerRestoreTabsSubtext"
          width: parent.width
          text: "Reopen every tab and the split view from the previous session"
          color: Ui.tint("foreground_1", 0.55)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontXs
          elide: Text.ElideRight
          textFormat: Text.PlainText
        }
      }

      Toggle {
        id: restoreTabsToggle
        objectName: "fileManagerRestoreTabsToggle"
        anchors.right: parent.right
        anchors.rightMargin: Ui.s
        anchors.verticalCenter: parent.verticalCenter
        enabled: settingsCard.prefs.startupMode === "last"
        checked: settingsCard.prefs.restoreTabs === true
        animationsEnabled: MotionPolicy.enabled && settingsCard.reveal >= 0.999
        onToggled: (checked) => {
          settingsCard.setPref("restoreTabs", checked)
          if (checked) Qt.callLater(settingsCard.persistSession)
        }
      }
    }

    SettingsChoice {
      mode: "home"
      choiceLabel: "Home folder"
      detail: String(Paths.home)
    }
    SettingsChoice {
      mode: "path"
      choiceLabel: "Predefined path"
      detail: "Always open the folder entered below"
    }

    Item {
      // Indented to the choice labels above: the field is the
      // Predefined path row's own control, not a peer of the three
      // modes. The extra height stays vertical breathing room around
      // the shared input token.
      height: 34
      width: parent.width

      InputField {
        id: startupPathField
        objectName: "fileManagerStartupPath"
        x: Ui.s * 2 + 16
        width: parent.width - x - startupFolderPick.width - Ui.s - Ui.s / 2
        height: parent.height
        enabled: settingsCard.prefs.startupMode === "path"
        opacity: enabled ? 1 : 0.42
        placeholder: "~/Documents or /home/you/Documents"
        leadingIcon: "file-folder"
        fontSize: Ui.fontS
        clearable: true
        value: settingsCard.settingsStartupPath
        onEdited: (text) => {
          settingsCard.startupPathEdited(text)
        }
        onAccepted: settingsCard.closeRequested()
        onEscaped: settingsCard.closeRequested()
      }

      IconButton {
        id: startupFolderPick
        objectName: "fileManagerStartupPathPick"
        x: startupPathField.x + startupPathField.width + Ui.s / 2
        anchors.verticalCenter: parent.verticalCenter
        enabled: settingsCard.prefs.startupMode === "path"
        name: "file-folder"
        // One square matching the field's height, not the bar slot.
        slotSize: parent.height
        iconSize: 16
        flat: true
        // Its own edge so it reads as a distinct control beside the
        // path field instead of a glyph floating on the row.
        borderKey: "foreground_1"
        tipText: "Choose folder"
        onClicked: settingsCard.pickStartupFolderRequested()
      }

    }
  }
}
