pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Io 1.0
import Vibranium.Common.Context 1.0

// Settings, as a popup over whatever page is current — the
// file manager's shape: the window hosts this item above its
// page, the shared SettingsCard dims everything beneath it, and
// closing (Close, Escape, scrim click) reveals back out to the
// untouched page below. `opened` is the controller's one open
// request; this item stays mounted (warm) while closed.
//
// Every control writes exactly one settingsSet through the
// controller immediately — there is no Save button. Values are
// the controller's confirmed settingsGet projections; a control
// is inert while its write is in flight, and a backend refusal
// shows inline under its row while the confirmed value stands.
Item {
  id: root

  property YtMusicController controller: null
  // The owner's open request (controller.settingsOpen). Opening
  // starts the card's reveal from its constructed 0; closing by
  // any path outside this item's own close sequence simply
  // drops _cardOpen and the reveal follows.
  property bool opened: false
  property bool diagOpen: false
  property bool _cardOpen: false
  property bool _closing: false
  property bool _signInBusy: false
  // Demand-loaded by the window's popup Loader while open: the
  // initial opened=true arrives during construction, so the
  // reveal starts from onCompleted (after construction) rather
  // than snapping to its final value inside it.
  property bool _ready: false

  signal settingsClosed()

  function _beginOpen() {
    root.diagOpen = false
    root._closing = false
    root._cardOpen = true
    if (root.controller !== null) {
      root.controller.loadSettings()
      root.controller.loadDiagnostics()
    }
  }

  onOpenedChanged: {
    if (!root._ready) return
    if (root.opened) root._beginOpen()
    else root._cardOpen = false
  }

  Component.onCompleted: {
    root._ready = true
    if (root.opened) root._beginOpen()
  }

  Component.onDestruction: root._abortDownloadPicker()

  // The last sign-in refusal's message (the backend's own line for
  // an invalid cookie), shown under the cookie field. Cleared on
  // submit and when the snapshot verifies the session.
  property string signInError: ""

  readonly property string accountStatusText: root._accountStatusText()
  readonly property string accountPersistenceText: {
    if (root.controller === null) return ""
    if (root.controller.accountPersistence === "session")
      return "Session only: this sign-in lasts only for this session."
    if (root.controller.accountAuthenticated
        && root.controller.accountPersistence === "secret-service")
      return "Saved in your keyring"
    return ""
  }
  // Probe-facing handles: the cookie field's current text (empty
  // after any submit), the field itself, and whether the
  // session-only persistence note is up.
  readonly property string cookieFieldText: cookieField.text
  readonly property var cookieFieldItem: cookieField
  readonly property bool sessionNoteVisible: root.controller !== null
    && root.controller.accountPersistence === "session"

  readonly property bool backendLive: root.controller !== null
    && root.controller.backendReady
  readonly property string backendTip: root.backendLive
    ? "" : "Backend is not running"
  readonly property string trackCacheSubtext: {
    let text = "Cache size in MiB; 0 means off"
    if (root.controller !== null && root.controller.trackCacheBytes >= 0)
      text += " · Currently using " + root._formatBytes(root.controller.trackCacheBytes)
    return text
  }
  readonly property string footerBackendText: {
    if (root.controller === null) return "Backend not running"
    let text = "Backend " + root.controller.backendStateText
    const version = root.controller.backendVersionText
    if (version !== "") text += " · " + version
    return text
  }
  readonly property string diagnosticsSummaryText: {
    const data = root.controller !== null ? root.controller.diagnosticsData : ({})
    const lines = []
    const push = function(label, value) {
      if (value !== null && value !== undefined && String(value) !== "")
        lines.push(label + ": " + String(value))
    }
    if (data === null || typeof data !== "object"
        || Object.keys(data).length === 0)
      return root.controller !== null && root.controller.diagnosticsLoading
        ? "Loading diagnostics…" : ""
    push("Lifecycle", data.lifecycle)
    push("Playback", data.state ?? (root.controller !== null
      ? root.controller.playbackState : ""))
    push("Audio", data.audioBackend)
    if (Number(data.artworkDiskBytes ?? -1) >= 0)
      push("Artwork cache", root._formatBytes(Number(data.artworkDiskBytes)))
    if (data.trackCache && typeof data.trackCache === "object")
      push("Track cache", root._formatBytes(Number(data.trackCache.bytes ?? 0))
        + " (" + String(data.trackCache.tracks ?? 0) + " tracks)")
    const categories = data.categories
    if (categories && typeof categories === "object") {
      const parts = []
      for (const name of Object.keys(categories).sort())
        parts.push(name + " " + String(categories[name] ?? ""))
      if (parts.length > 0) lines.push(parts.join(" · "))
    }
    return lines.join("\n")
  }

  function _formatBytes(bytes) {
    return FilePickerModel.formatSize(bytes)
  }

  readonly property bool accountRich: root.controller !== null
    && root.controller.accountState === "signedIn"
    && root.controller.accountName !== ""

  function _accountStatusText() {
    if (root.controller === null) return "Signed out"
    const state = root.controller.accountState
    if (state === "verifying") return "Verifying…"
    if (state === "signedIn") {
      const name = String(root.controller.accountName ?? "")
      if (name === "") return "Signed in"
      const escaped = name.replace(/&/g, "&amp;")
        .replace(/</g, "&lt;").replace(/>/g, "&gt;")
      return "Signed in as <font color=\"" + Ui.solid("accent")
        + "\"><b>" + escaped + "</b></font>"
    }
    if (state === "invalid") {
      const reason = String(root.controller.accountReason ?? "")
      return reason === "verification-failed" || reason === "verification-timeout"
        ? "Couldn't verify sign-in — sign in again" : "Session expired — sign in again"
    }
    return "Signed out"
  }

  function _busy(key) {
    return root.controller !== null && root.controller.settingBusy(key)
  }

  function _err(key) {
    return root.controller !== null ? root.controller.settingError(key) : ""
  }

  // One immediate settingsSet for a toggle/choice control. The
  // confirmed value only moves on the backend's ok reply, so the
  // control itself needs no rollback beyond staying bound.
  function _write(key, value) {
    if (root.controller === null) return
    root.controller.setSetting(key, value, function(result, error) {
      void result
      void error
    })
  }

  // A field write additionally restores the editing text on a
  // refusal: the confirmed value did not change, so no binding
  // edge would push the rejected text back by itself.
  function _writeField(key, value, row) {
    if (root.controller === null) return
    root.controller.setSetting(key, value, function(result, error) {
      void result
      if (error !== null && error !== undefined && row !== null
          && row !== undefined && typeof row.resetToConfirmed === "function")
        row.resetToConfirmed()
    })
  }

  function _submitSignIn() {
    if (root.controller === null) return
    if (root.controller.accountState === "verifying") return
    const cookie = cookieField.text
    // Clear immediately: the field (and this page) never retain the
    // submitted header after the call is sent.
    cookieField.text = ""
    root.signInError = ""
    root._signInBusy = true
    root.controller.signIn(cookie, function(result, error) {
      void result
      root._signInBusy = false
      if (error !== null && error !== undefined) {
        root.signInError = error.message ? String(error.message)
          : "Sign-in failed"
      }
    })
  }

  property Connections accountWatch: Connections {
    target: root.controller

    function onAccountStateChanged() {
      if (root.controller === null) return
      if (root.controller.accountState === "signedIn") {
        root.signInError = ""
        root._signInBusy = false
      } else if (root.controller.accountState !== "verifying") {
        root._signInBusy = false
      }
    }

    function onBackendReadyChanged() {
      if (root.controller !== null && root.controller.backendReady) {
        root.controller.loadSettings()
        root.controller.loadDiagnostics()
      }
    }
  }

  // Download-folder picker (the shared refinished picker, folder
  // mode, like the file manager's startup-folder pick).
  property int _downloadPickerId: 0

  // The portal chooser adapter for the download-folder pick.
  property Chooser downloadPicker: Chooser {
    parentWindow: root.Window.window
  }

  property Connections downloadPickerWatch: Connections {
    target: root.downloadPicker

    function onFinished(id, result) {
      if (id !== root._downloadPickerId) return
      root._downloadPickerId = 0
      if (result?.response !== 0) return
      const folder = result.paths !== null && result.paths !== undefined && result.paths.length > 0
        ? String(result.paths[0]) : ""
      if (folder !== "") root._writeField("downloadDir", folder, downloadDirRow)
    }
  }

  function _pickDownloadFolder() {
    if (root._downloadPickerId !== 0) {
      root._abortDownloadPicker()
      return
    }
    const start = root.controller !== null
      && root.controller.downloadDirSetting !== ""
      ? root.controller.downloadDirSetting : Paths.home
    const id = root.downloadPicker.open({
      mode: "folder",
      title: "Choose download folder",
      currentFolder: start
    })
    if (id !== 0) root._downloadPickerId = id
  }

  function _abortDownloadPicker() {
    if (root._downloadPickerId !== 0)
      root.downloadPicker.cancel(root._downloadPickerId)
    root._downloadPickerId = 0
  }

  function _openDiagnostics() {
    root.diagOpen = true
    if (root.controller !== null) root.controller.loadDiagnostics()
  }

  // The one close path (card Escape, scrim click, footer Close,
  // window Escape routing): the diagnostics sub-view closes
  // first; otherwise the card reveals out and only on its
  // completion edge does the owner clear the open request —
  // the page underneath never changed.
  function handleEscape() {
    if (!root.opened && !root._cardOpen) return false
    if (root.diagOpen) {
      root.diagOpen = false
      return true
    }
    if (root._closing) return true
    root._closing = true
    root._cardOpen = false
    return true
  }

  function _finishClose() {
    if (!root._closing) return
    root._closing = false
    root._abortDownloadPicker()
    root.settingsClosed()
  }

  // Warm while closed, but out of the way entirely: no paint, no
  // input, until the reveal is running again.
  visible: root._cardOpen || settingsCard.reveal > 0.001

  SettingsCard {
    id: settingsCard

    objectName: "ytMusicSettings"
    anchors.fill: parent
    // Wider than the file manager's card: segmented choices and
    // the folder field need the room instead of squeezed rows.
    maxCardWidth: 720
    bodySpacing: 3
    opened: root._cardOpen
    titleText: root.diagOpen ? "Diagnostics" : "Settings"
    scrimObjectName: "ytMusicSettingsScrim"
    cardObjectName: "ytMusicSettingsCard"
    scrollObjectName: "ytMusicSettingsScroll"
    onCloseRequested: root.handleEscape()
    onRevealChanged: {
      if (root._closing && settingsCard.reveal <= 0.001) root._finishClose()
    }
    footerComponent: Component {
      Item {
        anchors.fill: parent

        Text {
          objectName: "ytMusicBackendState"
          anchors.left: parent.left
          anchors.verticalCenter: parent.verticalCenter
          width: Math.max(80, parent.width - 120)
          text: root.footerBackendText
          color: Ui.tint("foreground_1", 0.55)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontXs
          elide: Text.ElideRight
          textFormat: Text.PlainText
        }
        Button {
          objectName: "ytMusicSettingsClose"
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          height: 28
          variant: "primary"
          label: "Close"
          animationsEnabled: MotionPolicy.enabled && settingsCard.reveal >= 0.999
          onClicked: root.handleEscape()
        }
      }
    }

    // ------------------------------------------------------------ main view
    Column {
      width: parent.width
      spacing: 1
      visible: !root.diagOpen

      SettingsSection { text: "ACCOUNT" }

      Item {
        width: parent.width
        height: root.accountPersistenceText !== "" ? 34 : 24

        Column {
          anchors.left: parent.left
          anchors.leftMargin: Ui.s
          anchors.right: parent.right
          anchors.rightMargin: Ui.s
          anchors.verticalCenter: parent.verticalCenter
          spacing: 0

          Text {
            objectName: "ytMusicAccountStatus"
            width: parent.width
            text: root.accountStatusText
            color: Ui.solid("foreground_0")
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontM
            elide: Text.ElideRight
            textFormat: root.accountRich ? Text.RichText : Text.PlainText
          }
          Text {
            objectName: "ytMusicAccountPersistence"
            width: parent.width
            visible: text !== ""
            text: root.accountPersistenceText
            color: Ui.tint("foreground_1", 0.55)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontXs
            elide: Text.ElideRight
            textFormat: Text.PlainText
          }
        }
      }

      // Inset by Ui.s on both sides, like every settings row's
      // text column — the field and buttons align with the
      // status text above and the sections below.
      Item {
        width: parent.width
        height: cookieColumn.implicitHeight
        visible: root.controller !== null && root.controller.signInAvailable

        Column {
          id: cookieColumn

          anchors.left: parent.left
          anchors.leftMargin: Ui.s
          anchors.right: parent.right
          anchors.rightMargin: Ui.s
          spacing: 6

        InputField {
          id: cookieField

          objectName: "ytMusicCookieField"
          width: parent.width
          placeholder: "Paste the Cookie header from your own music.youtube.com session"
          sensitive: true
          revealable: true
          enabled: root.backendLive && !root._signInBusy
            && root.controller.accountState !== "verifying"
          onAccepted: root._submitSignIn()
          onEscaped: cookieField.releaseFocus()
        }
        Text {
          objectName: "ytMusicSignInError"
          width: parent.width
          visible: root.signInError !== ""
          text: root.signInError
          color: Ui.solid("red")
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontXs
          wrapMode: Text.WordWrap
          textFormat: Text.PlainText
        }
        Row {
          spacing: Ui.m

          Button {
            objectName: "ytMusicSignInButton"
            focusRing: false
            width: implicitWidth
            variant: "primary"
            label: "Sign in"
            enabled: root.backendLive && !root._signInBusy
              && root.controller.accountState !== "verifying"
              && root.cookieFieldText.trim() !== ""
            onClicked: root._submitSignIn()
          }
          Button {
            objectName: "ytMusicSignOutButton"
            focusRing: false
            width: implicitWidth
            variant: "outline"
            danger: true
            label: "Sign out"
            // Visible in every account state; signed out it stays
            // inert with the sign-in reason as its tip, exactly
            // like the other login-gated controls.
            actionable: root.backendLive
              && root.controller.accountState !== "signedOut"
            disabledTip: root.controller !== null
              && root.controller.accountState === "signedOut"
              ? root.controller.signInRequiredReason : ""
            onClicked: if (root.controller !== null) root.controller.signOut()
          }
        }
        }
      }

      // Separate this opt-in row from the sign-in controls above it:
      // the 1 px column rhythm alone reads as part of the button row.
      Item { width: 1; height: Ui.m }

      SettingsToggleRow {
        title: "Signed playback for age-restricted tracks"
        subtext: "Play these tracks with your session automatically; your account may be flagged"
        subtextWarning: "your account may be flagged"
        toggleObjectName: "ytMusicSettingsToggle_signedPlayback"
        errorObjectName: "ytMusicSignedPlaybackError"
        checkedValue: root.controller !== null && root.controller.settings.signedPlayback === true
        busy: root._busy("signedPlayback")
        actionable: root.backendLive
        disabledTip: root.backendTip
        errorText: root._err("signedPlayback")
        onToggled: checked => root._write("signedPlayback", checked)
      }

      SettingsSection { text: "PLAYBACK" }

      SettingsToggleRow {
        title: "Endless playback"
        subtext: "Play YouTube Music recommendations when the queue ends"
        toggleObjectName: "ytMusicSettingsToggle_endlessPlayback"
        errorObjectName: "ytMusicEndlessPlaybackError"
        checkedValue: root.controller !== null && root.controller.settings.endlessPlayback === true
        busy: root._busy("endlessPlayback")
        actionable: root.backendLive
        disabledTip: root.backendTip
        errorText: root._err("endlessPlayback")
        onToggled: checked => root._write("endlessPlayback", checked)
      }

      SettingsChoiceRow {
        title: "Connection type"
        subtext: "Automatic tries both IPv4 and IPv6 when available"
        options: [
          { value: "automatic", label: "Automatic" },
          { value: "ipv4", label: "IPv4" },
          { value: "ipv6", label: "IPv6" }
        ]
        value: root.controller !== null ? String(root.controller.settings.ipFamily ?? "automatic") : "automatic"
        optionObjectNamePrefix: "ytMusicIpFamily_"
        errorObjectName: "ytMusicIpFamilyError"
        busy: root._busy("ipFamily")
        actionable: root.backendLive
        disabledTip: root.backendTip
        errorText: root._err("ipFamily")
        onChosen: value => root._write("ipFamily", value)
      }

      SettingsChoiceRow {
        title: "Streaming quality"
        subtext: "Bandwidth conscious favors smaller streams"
        options: [
          { value: "default", label: "Default" },
          { value: "bandwidth-conscious", label: "Bandwidth conscious" }
        ]
        value: root.controller !== null ? root.controller.qualityPolicySetting : ""
        optionObjectNamePrefix: "ytMusicQualityPolicy_"
        errorObjectName: "ytMusicQualityPolicyError"
        busy: root._busy("qualityPolicy")
        actionable: root.backendLive
        disabledTip: root.backendTip
        errorText: root._err("qualityPolicy")
        onChosen: value => root._write("qualityPolicy", value)
      }

      SettingsToggleRow {
        title: "Songs only"
        subtext: "Hide videos in browse results and play matching song versions"
        toggleObjectName: "ytMusicSettingsToggle_songsOnly"
        errorObjectName: "ytMusicSongsOnlyError"
        checkedValue: root.controller !== null && root.controller.songsOnlySetting
        busy: root._busy("songsOnly")
        actionable: root.backendLive
        disabledTip: root.backendTip
        errorText: root._err("songsOnly")
        onToggled: checked => root._write("songsOnly", checked)
      }

      // Crossfade (seconds, 0 = off): commit-on-release slider —
      // the write lands once, on release, and the confirmed value
      // (settings.crossfadeSec) only moves on the backend's ok, so
      // a refusal leaves the slider at the confirmed value with
      // the backend's message inline under the row.
      Rectangle {
        id: crossfadeRow

        width: parent.width
        height: 48 + (crossfadeErrorLabel.visible
          ? crossfadeErrorLabel.implicitHeight + 2 : 0)
        radius: RoundingPolicy.radius
        color: "transparent"

        readonly property bool live: root.backendLive
          && !root._busy("crossfadeSec")

        Column {
          anchors.left: parent.left
          anchors.leftMargin: Ui.s
          anchors.right: crossfadeSlider.left
          anchors.rightMargin: Ui.s
          anchors.verticalCenter: parent.verticalCenter
          spacing: 0

          Text {
            width: parent.width
            text: "Crossfade"
            color: Ui.solid("foreground_0")
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontM
            elide: Text.ElideRight
            textFormat: Text.PlainText
          }
          Text {
            width: parent.width
            text: "Overlap the end of a song with the start of the next"
            color: Ui.tint("foreground_1", 0.55)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontXs
            elide: Text.ElideRight
            textFormat: Text.PlainText
          }
          Text {
            id: crossfadeErrorLabel

            objectName: "ytMusicCrossfadeError"
            width: parent.width
            visible: text !== ""
            text: root._err("crossfadeSec")
            color: Ui.solid("red")
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontXs
            elide: Text.ElideRight
            textFormat: Text.PlainText
          }
        }

        SliderRow {
          id: crossfadeSlider
          objectName: "ytMusicCrossfadeSlider"

          anchors.right: parent.right
          anchors.rightMargin: Ui.s
          anchors.verticalCenter: parent.verticalCenter
          width: 260
          label: ""
          showFocusRing: false
          commitOnRelease: true
          from: 0
          to: 12
          step: 0.5
          resetValue: 0
          interactive: crossfadeRow.live
          value: root.controller !== null
            ? Number(root.controller.settings.crossfadeSec ?? 0) : 0
          valueText: crossfadeSlider.shownValue <= 0 ? "Off"
            : crossfadeSlider.shownValue.toFixed(1) + " s"
          onMoved: function(value) {
            if (root.controller !== null)
              root.controller.setCrossfade(value)
          }
        }

        HoverHandler {
          id: crossfadeHover

          enabled: root.backendTip !== ""
            && !VbContext.contextMenu.hoverBlocked
          cursorShape: crossfadeRow.live ? Qt.ArrowCursor : Qt.ForbiddenCursor
        }
        Loader {
          active: root.backendTip !== ""

          sourceComponent: Component {
            ToolTip {
              anchorItem: crossfadeRow
              text: root.backendTip
              side: "bottom"
              open: crossfadeHover.hovered && !crossfadeRow.live
            }
          }
        }
      }

      SettingsFieldRow {
        id: trackCacheRow

        title: "Track cache"
        subtext: root.trackCacheSubtext
        value: root.controller !== null
          ? String(root.controller.trackCacheMiBSetting) : ""
        fieldObjectName: "ytMusicTrackCacheField"
        errorObjectName: "ytMusicTrackCacheError"
        unit: "MiB"
        clearable: false
        placeholder: "0"
        // Fit the largest value and the MiB suffix together.
        longestValue: "99999"
        busy: root._busy("trackCacheMiB")
        actionable: root.backendLive
        disabledTip: root.backendTip
        errorText: root._err("trackCacheMiB")
        input.horizontalAlignment: TextInput.AlignRight
        input.validator: IntValidator { bottom: 0; top: 99999 }
        onCommitted: text => {
          if (String(text).trim() === "") trackCacheRow.resetToConfirmed()
          else root._writeField("trackCacheMiB", Number(text), trackCacheRow)
        }
      }

      SettingsSection { text: "DOWNLOADS" }

      SettingsFieldRow {
        id: downloadDirRow

        title: "Folder"
        subtext: "Where downloads are saved"
        value: root.controller !== null ? root.controller.downloadDirSetting : ""
        fieldObjectName: "ytMusicDownloadDirField"
        errorObjectName: "ytMusicDownloadDirError"
        placeholder: "Download directory"
        // Half the body (bounded), so a long path stays readable
        // in a wide window without crowding the title column.
        fieldWidth: Math.max(220, Math.min(420, parent.width * 0.5))
        fieldHeight: 30
        picker: true
        pickerObjectName: "ytMusicDownloadFolderPick"
        busy: root._busy("downloadDir")
        actionable: root.backendLive
        disabledTip: root.backendTip
        errorText: root._err("downloadDir")
        onCommitted: text => root._writeField("downloadDir", String(text), downloadDirRow)
        onPickRequested: root._pickDownloadFolder()
      }

      SettingsChoiceRow {
        title: "Quality"
        subtext: "Applied to new downloads"
        options: [
          { value: "best", label: "Best" },
          { value: "bandwidth-conscious", label: "Bandwidth conscious" }
        ]
        value: root.controller !== null ? root.controller.downloadQualitySetting : ""
        optionObjectNamePrefix: "ytMusicDownloadQuality_"
        errorObjectName: "ytMusicDownloadQualityError"
        busy: root._busy("downloadQuality")
        actionable: root.backendLive
        disabledTip: root.backendTip
        errorText: root._err("downloadQuality")
        onChosen: value => root._write("downloadQuality", value)
      }

      SettingsChoiceRow {
        title: "Parallel downloads"
        subtext: "Downloads running at once"
        options: [
          { value: "1", label: "1" }, { value: "2", label: "2" },
          { value: "3", label: "3" }, { value: "4", label: "4" }
        ]
        value: root.controller !== null
          ? String(root.controller.downloadConcurrencySetting) : ""
        optionObjectNamePrefix: "ytMusicDownloadConcurrency_"
        errorObjectName: "ytMusicDownloadConcurrencyError"
        busy: root._busy("downloadConcurrency")
        actionable: root.backendLive
        disabledTip: root.backendTip
        errorText: root._err("downloadConcurrency")
        onChosen: value => root._write("downloadConcurrency", Number(value))
      }

      SettingsToggleRow {
        title: "Lyrics with downloads"
        subtext: "Embed lyrics in each downloaded file"
        toggleObjectName: "ytMusicSettingsToggle_downloadLyrics"
        errorObjectName: "ytMusicDownloadLyricsError"
        checkedValue: root.controller !== null
          && root.controller.downloadLyricsSetting
        busy: root._busy("downloadLyrics")
        actionable: root.backendLive
        disabledTip: root.backendTip
        errorText: root._err("downloadLyrics")
        onToggled: checked => root._write("downloadLyrics", checked)
      }

      SettingsToggleRow {
        title: "Separate .lrc files"
        subtext: "Also write a .lrc file beside each download"
        toggleObjectName: "ytMusicSettingsToggle_lyricsSidecar"
        errorObjectName: "ytMusicLyricsSidecarError"
        checkedValue: root.controller !== null
          && root.controller.lyricsSidecarSetting
        busy: root._busy("lyricsSidecar")
        // The sidecar only exists beside embedded download
        // lyrics: inert (but visible) while those are off.
        actionable: root.backendLive && root.controller !== null
          && root.controller.downloadLyricsSetting
        disabledTip: root.controller !== null
            && !root.controller.downloadLyricsSetting
          ? "Turn on Lyrics with downloads first" : root.backendTip
        errorText: root._err("lyricsSidecar")
        onToggled: checked => root._write("lyricsSidecar", checked)
      }

      SettingsSection { text: "LYRICS" }

      SettingsToggleRow {
        title: "Automatic lyrics"
        subtext: "Fetch lyrics automatically for the current track"
        toggleObjectName: "ytMusicSettingsToggle_lyricsAuto"
        errorObjectName: "ytMusicLyricsAutoError"
        checkedValue: root.controller !== null && root.controller.lyricsAutoSetting
        busy: root._busy("lyricsAuto")
        actionable: root.backendLive
        disabledTip: root.backendTip
        errorText: root._err("lyricsAuto")
        onToggled: checked => root._write("lyricsAuto", checked)
      }

      SettingsSection { text: "INTEGRATIONS" }

      SettingsToggleRow {
        title: "Discord Rich Presence"
        subtext: "Share what you are listening to on Discord"
        toggleObjectName: "ytMusicSettingsToggle_discordPresence"
        errorObjectName: "ytMusicDiscordPresenceError"
        checkedValue: root.controller !== null
          && root.controller.discordPresenceSetting
        busy: root._busy("discordPresence")
        actionable: root.backendLive
        disabledTip: root.backendTip
        errorText: root._err("discordPresence")
        onToggled: checked => root._write("discordPresence", checked)
      }

      SettingsToggleRow {
        title: "Tray icon"
        subtext: "Show the backend tray icon"
        toggleObjectName: "ytMusicSettingsToggle_trayEnabled"
        errorObjectName: "ytMusicTrayEnabledError"
        checkedValue: root.controller !== null && root.controller.trayEnabledSetting
        busy: root._busy("trayEnabled")
        actionable: root.backendLive
        disabledTip: root.backendTip
        errorText: root._err("trayEnabled")
        onToggled: checked => root._write("trayEnabled", checked)
      }

      SettingsSection { text: "STORAGE" }

      SettingsActionRow {
        title: "Clear cache"
        valueText: root.controller !== null && root.controller.artworkDiskBytes >= 0
          ? "(" + root._formatBytes(root.controller.artworkDiskBytes) + ")" : ""
        valueObjectName: "ytMusicArtworkCacheSize"
        buttonLabel: root.controller !== null && root.controller.cacheClearBusy
          ? "Clearing…" : "Clear"
        buttonObjectName: "ytMusicClearCacheButton"
        danger: true
        busy: root.controller !== null && root.controller.cacheClearBusy
        actionable: root.backendLive
        disabledTip: root.backendTip
        onActivated: if (root.controller !== null) root.controller.clearCache()
      }

      SettingsNavRow {
        objectName: "ytMusicSettingsDiagnosticsRow"
        title: "Diagnostics"
        onActivated: root._openDiagnostics()
      }
    }

    // ------------------------------------------------- diagnostics sub-view
    // Demand-loaded: the developer-only controls below do not
    // exist at all while the main view is up.
    Loader {
      width: parent.width
      active: root.diagOpen
      visible: root.diagOpen
      sourceComponent: diagnosticsComponent
    }
  }

  Component {
    id: diagnosticsComponent

    Column {
      width: parent.width
      spacing: 1

      SettingsNavRow {
        objectName: "ytMusicDiagnosticsBack"
        title: "Back"
        chevronName: "chevron-left"
        onActivated: root.diagOpen = false
      }

      SettingsSection { text: "BACKEND" }

      SettingsFact {
        label: "Backend"
        value: root.controller === null ? "—"
          : root.controller.backendReady ? "ready"
          : root.controller.backendFailed ? "failed" : "not running"
      }
      SettingsFact {
        label: "Provider"
        value: root.controller !== null ? root.controller.providerMode : "—"
      }
      SettingsFact {
        label: "Authenticated"
        value: root.controller !== null && root.controller.authenticated ? "yes" : "no"
      }
      SettingsFact {
        label: "Can play"
        value: root.controller === null ? "—"
          : root.controller.canPlay ? "available"
          : "unavailable (" + String(root.controller.capabilities.playbackReason ?? "unsupported") + ")"
      }
      SettingsFact {
        label: "Playback"
        value: root.controller !== null ? root.controller.playbackState : "—"
      }
      Text {
        objectName: "ytMusicDiagnosticsSummary"
        visible: root.diagnosticsSummaryText !== ""
        width: parent.width
        text: root.diagnosticsSummaryText
        color: Ui.tint("foreground_1", 0.7)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
        wrapMode: Text.WrapAnywhere
        textFormat: Text.PlainText
      }
      Text {
        visible: root.controller !== null && root.controller.backendFailed
          && root.controller.backendFailure !== ""
        width: parent.width
        text: root.controller !== null ? root.controller.backendFailure : ""
        color: Ui.solid("red")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
        wrapMode: Text.WordWrap
        textFormat: Text.PlainText
      }

      SettingsActionRow {
        objectName: "ytMusicStartBackendRow"
        visible: root.controller !== null && !root.controller.backendReady
        title: "Backend"
        buttonLabel: "Start backend"
        buttonObjectName: "ytMusicStartBackendButton"
        buttonVariant: "primary"
        onActivated: if (root.controller !== null) root.controller.startBackend()
      }
      SettingsActionRow {
        objectName: "ytMusicQuitBackendRow"
        visible: root.controller !== null && root.controller.backendReady
        title: "Backend"
        buttonLabel: "Quit backend"
        buttonObjectName: "ytMusicQuitBackendButton"
        danger: true
        onActivated: if (root.controller !== null) root.controller.quitBackend()
      }
      SettingsActionRow {
        title: "Diagnostics"
        buttonLabel: root.controller !== null && root.controller.diagnosticsLoading
          ? "Loading…" : "Reload"
        buttonObjectName: "ytMusicReloadDiagnosticsButton"
        busy: root.controller !== null && root.controller.diagnosticsLoading
        onActivated: if (root.controller !== null) root.controller.loadDiagnostics()
      }

      SettingsSection { text: "DEVELOPER" }

      SettingsChoiceRow {
        title: "Provider"
        subtext: "Offline fixtures need no network or sign-in"
        options: [
          { value: "innertube", label: "YouTube Music" },
          { value: "fixture", label: "Offline fixtures" }
        ]
        value: root.controller !== null ? root.controller.providerModeSetting : ""
        optionObjectNamePrefix: "ytMusicProviderMode_"
        errorObjectName: "ytMusicProviderModeError"
        busy: root._busy("providerMode")
        actionable: root.backendLive
        disabledTip: root.backendTip
        errorText: root._err("providerMode")
        onChosen: value => root._write("providerMode", value)
      }

      // Fixture playback block: its own column rhythm — the
      // diagnostics column's 1px spacing (fact-row density)
      // crushes input fields and buttons into each other.
      Item { width: 1; height: Ui.m }

      Column {
        width: parent.width
        spacing: Ui.s

        Text {
          anchors.left: parent.left
          anchors.leftMargin: Ui.s
          width: parent.width
          text: "Fixture playback (playUrl)"
          color: Ui.solid("foreground_0")
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontM
          font.bold: true
          textFormat: Text.PlainText
        }
        InputField {
          id: urlField

          objectName: "ytMusicFixtureUrl"
          width: parent.width
          placeholder: "URL (local fixture media)"
        }
        Row {
          spacing: Ui.m
          width: parent.width

          InputField {
            id: titleField

            objectName: "ytMusicFixtureTitle"
            width: (parent.width - Ui.m) / 2
            placeholder: "Title"
          }
          InputField {
            id: artistField

            objectName: "ytMusicFixtureArtist"
            width: (parent.width - Ui.m) / 2
            placeholder: "Artist"
          }
        }
        Button {
          objectName: "ytMusicFixturePlayButton"
          focusRing: false
          width: implicitWidth
          variant: "primary"
          label: "Play URL"
          onClicked: if (root.controller !== null)
            root.controller.playUrl(urlField.text, titleField.text, artistField.text)
        }
      }
    }
  }

  component SettingsFact: Row {
    id: fact

    required property string label
    required property string value

    spacing: Ui.m
    width: parent ? parent.width : 0

    Text {
      width: 140
      text: fact.label
      color: Ui.tint("foreground_1", 0.55)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontS
      textFormat: Text.PlainText
    }
    Text {
      width: parent.width - 152
      text: fact.value
      color: Ui.solid("foreground_0")
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontS
      elide: Text.ElideRight
      maximumLineCount: 1
      textFormat: Text.PlainText
    }
  }
}
