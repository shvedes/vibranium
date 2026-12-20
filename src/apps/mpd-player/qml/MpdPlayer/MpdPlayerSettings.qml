pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// The MPD Player settings page. Connection fields are a draft applied as
// one block (the backend reconnects only when they change); playback
// options bind straight to the server snapshot and write through on
// change, because those facts belong to the daemon, not to this window.
Item {
  id: root

  required property var controller

  readonly property var settings: root.controller ? root.controller.settings : ({})

  // The backend's resolved connection (auto when a field is blank); the
  // placeholders ghost these values instead of a generic example.
  readonly property var resolved: root.controller ? root.controller.connectionInfo : ({})
  readonly property string effHost: String(root.resolved.effectiveHost ?? "")
  readonly property bool socketMode: root.effHost.startsWith("/")

  // Connection draft, seeded from the persisted settings and re-seeded
  // whenever the page becomes visible with different persisted values.
  property string draftHost: ""
  property string draftPort: ""
  property string draftSocket: ""
  property string draftPassword: ""
  property string draftTimeout: ""
  property string draftMusicDir: ""
  property string draftFanartKey: ""
  property bool _seeded: false

  function seedDraft() {
    const s = root.settings
    // Blank stays blank: an unset field is auto, and its placeholder
    // shows the value the backend resolved for it.
    root.draftHost = String(s.host ?? "")
    root.draftPort = Number(s.port) > 0 ? String(s.port) : ""
    root.draftSocket = String(s.socketPath ?? "")
    root.draftPassword = String(s.password ?? "")
    root.draftTimeout = Number(s.timeoutMs) > 0 ? String(s.timeoutMs) : ""
    root.draftMusicDir = String(s.musicDirectory ?? "")
    root.draftFanartKey = String(s.fanartApiKey ?? "")
    root._seeded = true
  }

  // The fanart key commits on edit (debounced), on Enter, on Apply, and
  // when the page hides — never solely on Enter reaching the field.
  function commitFanartKey() {
    const c = root.controller
    if (!c) return
    const value = root.draftFanartKey.trim()
    if (value !== String(c.settings.fanartApiKey ?? ""))
      c.setSetting("fanartApiKey", value)
    // Always re-apply: the backend may not have the key yet even when the
    // persisted setting already does (edited stored it first).
    c.applySettings()
  }

  Timer {
    id: fanartKeyTimer

    interval: 600
    repeat: false
    onTriggered: root.commitFanartKey()
  }

  onVisibleChanged: {
    if (visible) {
      if (!root._seeded) root.seedDraft()
      else if (!fanartKeyField.activeFocus) {
        const persisted = String(root.controller?.settings.fanartApiKey ?? "")
        if (root.draftFanartKey !== persisted)
          root.draftFanartKey = persisted
      }
      if (root.controller) root.controller.loadServerLists()
    } else {
      fanartKeyTimer.stop()
      root.commitFanartKey()
    }
  }

  Component.onDestruction: root.commitFanartKey()

  function applyDraft() {
    const c = root.controller
    if (!c) return
    c.applySettingsPatch({
      host: root.draftHost.trim(),
      port: parseInt(root.draftPort, 10) > 0 ? parseInt(root.draftPort, 10) : 0,
      socketPath: root.draftSocket.trim(),
      password: root.draftPassword,
      timeoutMs: parseInt(root.draftTimeout, 10) > 0 ? parseInt(root.draftTimeout, 10) : 0,
      musicDirectory: root.draftMusicDir.trim(),
      fanartApiKey: root.draftFanartKey.trim()
    })
    c.notify("Connection settings applied")
  }

  WheelBoost { scrollTarget: settingsFlick }

  Flickable {
    id: settingsFlick
    interactive: false

    anchors.fill: parent
    anchors.rightMargin: settingsScrollBar.insetNeeded
    clip: true
    boundsBehavior: Flickable.StopAtBounds
    contentHeight: settingsColumn.implicitHeight + 48

    Column {
      id: settingsColumn

      x: 24
      y: 16
      width: parent.width - 48
      spacing: 24

      Text {
        text: "Settings"
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: 24
        font.bold: true
      }

      // ---- connection ----
      Column {
        width: parent.width
        spacing: Ui.m

        SectionTitle {
          text: "CONNECTION"
        }

        Row {
          width: parent.width
          spacing: Ui.m

          Column {
            width: parent.width * 0.55 - Ui.m
            spacing: 4

            Text {
              text: "Host"
              color: Ui.tint("foreground_1", 0.6)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontS
            }
            InputField {
              width: parent.width
              value: root.draftHost
              placeholder: root.effHost === ""
                ? "Auto (env / mpd.conf / localhost)"
                : (root.socketMode ? "Auto: " + root.effHost : root.effHost)
              onEdited: function(text) { root.draftHost = text }
            }
          }
          Column {
            width: parent.width * 0.20 - Ui.m
            spacing: 4

            Text {
              text: "Port"
              color: Ui.tint("foreground_1", 0.6)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontS
            }
            InputField {
              width: parent.width
              value: root.draftPort
              placeholder: root.resolved.effectivePort
                ? String(root.resolved.effectivePort) : "Auto (6600)"
              onEdited: function(text) { root.draftPort = text }
            }
          }
          Column {
            width: parent.width * 0.25 - Ui.m
            spacing: 4

            Text {
              text: "Timeout (ms)"
              color: Ui.tint("foreground_1", 0.6)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontS
            }
            InputField {
              width: parent.width
              value: root.draftTimeout
              placeholder: "Auto (10000)"
              onEdited: function(text) { root.draftTimeout = text }
            }
          }
        }

        Column {
          width: parent.width * 0.55
          spacing: 4

          Text {
            text: "Unix socket (overrides host and port)"
            color: Ui.tint("foreground_1", 0.6)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
          }
          InputField {
            width: parent.width
            value: root.draftSocket
            placeholder: root.socketMode ? root.effHost : "/run/user/1000/mpd/socket"
            onEdited: function(text) { root.draftSocket = text }
          }
        }

        Column {
          width: parent.width * 0.55
          spacing: 4

          Text {
            text: "Password"
            color: Ui.tint("foreground_1", 0.6)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
          }
          InputField {
            width: parent.width
            value: root.draftPassword
            placeholder: root.resolved.hasPassword
              ? "Set in mpd.conf / env" : "MPD password, if any"
            sensitive: true
            revealable: true
            onEdited: function(text) { root.draftPassword = text }
          }
        }

        Column {
          width: parent.width
          spacing: 4

          Text {
            text: "Music directory (local path for sidecar lyrics and folder artwork; empty reads mpd.conf)"
            color: Ui.tint("foreground_1", 0.6)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
          }
          InputField {
            width: parent.width
            value: root.draftMusicDir
            placeholder: root.resolved.musicDirectory
              ? String(root.resolved.musicDirectory) : "~/Music"
            onEdited: function(text) { root.draftMusicDir = text }
          }
        }

        Row {
          spacing: Ui.m

          Button {
            width: implicitWidth
            label: "Apply and reconnect"
            variant: "primary"
            onClicked: root.applyDraft()
          }
          Button {
            width: implicitWidth
            label: "Disconnect"
            variant: "outline"
            onClicked: {
              root.controller.disconnectServer()
              root.controller.notify("Disconnected")
            }
          }

          Text {
            anchors.verticalCenter: parent.verticalCenter
            text: root.controller && root.controller.connected
              ? "Connected - MPD " + root.controller.serverVersion
              : (root.controller && root.controller.connectionError !== ""
                  ? root.controller.connectionError : "Not connected")
            color: root.controller && root.controller.connected
              ? Ui.tint("accent", 0.9) : Ui.tint("red", 0.85)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
          }
        }

        Text {
          visible: root.controller && root.controller.connectionInfo.effectiveHost
          width: parent.width
          text: root.controller
            ? "Resolved: " + String(root.controller.connectionInfo.effectiveHost ?? "")
              + (root.controller.connectionInfo.effectivePort
                  ? ":" + String(root.controller.connectionInfo.effectivePort) : "")
              + (root.controller.connectionInfo.configPath
                  ? "  ·  " + String(root.controller.connectionInfo.configPath) : "")
            : ""
          color: Ui.tint("foreground_1", 0.45)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontXs
          elide: Text.ElideRight
        }

        Text {
          visible: root.controller && root.controller.serverInfoData.configPath
          text: root.controller ? "Config: " + String(root.controller.serverInfoData.configPath ?? "") : ""
          color: Ui.tint("foreground_1", 0.45)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontXs
        }
      }

      // ---- playback options (server state) ----
      Column {
        width: parent.width
        spacing: Ui.m

        SectionTitle {
          text: "PLAYBACK"
        }

        Column {
          width: parent.width
          spacing: 4

          Text {
            text: "Single (repeat one track; oneshot returns to off after one play)"
            color: Ui.tint("foreground_1", 0.6)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
          }
          Row {
            spacing: Ui.s

            Repeater {
              model: [
                { v: "off", label: "Off" },
                { v: "on", label: "On" },
                { v: "oneshot", label: "Oneshot" }
              ]

              delegate: Button {
                required property var modelData
                width: implicitWidth
                label: modelData.label
                variant: root.controller
                  && String(root.controller.status.singleMode ?? "off") === modelData.v
                  ? "primary" : "outline"
                selected: root.controller
                  && String(root.controller.status.singleMode ?? "off") === modelData.v
                onClicked: root.controller.setSingleMode(modelData.v)
              }
            }
          }
        }

        Column {
          width: parent.width
          spacing: 4

          Text {
            text: "Consume (remove played tracks from the queue)"
            color: Ui.tint("foreground_1", 0.6)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
          }
          Row {
            spacing: Ui.s

            Repeater {
              model: [
                { v: "off", label: "Off" },
                { v: "on", label: "On" },
                { v: "oneshot", label: "Oneshot" }
              ]

              delegate: Button {
                required property var modelData
                width: implicitWidth
                label: modelData.label
                variant: root.controller
                  && String(root.controller.status.consumeMode ?? "off") === modelData.v
                  ? "primary" : "outline"
                selected: root.controller
                  && String(root.controller.status.consumeMode ?? "off") === modelData.v
                onClicked: root.controller.setConsumeMode(modelData.v)
              }
            }
          }
        }

        Column {
          width: parent.width
          spacing: 4

          Text {
            text: "Crossfade"
            color: Ui.tint("foreground_1", 0.6)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
          }
          SliderRow {
            width: parent.width
            label: ""
            showFocusRing: false
            from: 0
            to: 60
            step: 1
            resetValue: 0
            value: root.controller ? Number(root.controller.status.crossfadeSec ?? 0) : 0
            displaySuffix: " s"
            onMoved: function(value) { root.controller.setCrossfade(value) }
          }
        }

        Grid {
          width: parent.width
          columns: 2
          spacing: 24

          Column {
            width: (parent.width - 24) / 2
            spacing: 4

            Text {
              text: "MixRamp threshold (dB)"
              color: Ui.tint("foreground_1", 0.6)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontS
            }
            SliderRow {
              width: parent.width
              label: ""
              showFocusRing: false
              bipolar: false
              from: -60
              to: 0
              step: 0.5
              resetValue: 0
              value: root.controller ? Number(root.controller.status.mixrampdb ?? 0) : 0
              displaySuffix: " dB"
              displayDecimals: 1
              onMoved: function(value) { root.controller.setMixRampDb(value) }
            }
          }
          Column {
            width: (parent.width - 24) / 2
            spacing: 4

            Text {
              text: "MixRamp delay (s)"
              color: Ui.tint("foreground_1", 0.6)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontS
            }
            SliderRow {
              width: parent.width
              label: ""
              showFocusRing: false
              from: 0
              to: 60
              step: 0.5
              resetValue: 0
              value: root.controller ? root.mixRampDelay() : 0
              displaySuffix: " s"
              displayDecimals: 1
              onMoved: function(value) { root.controller.setMixRampDelay(value) }
            }
          }
        }

        Column {
          width: parent.width
          spacing: 4

          Text {
            text: "Replay gain mode"
            color: Ui.tint("foreground_1", 0.6)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
          }
          Row {
            spacing: Ui.s

            Repeater {
              model: [
                { v: "off", label: "Off" },
                { v: "track", label: "Track" },
                { v: "album", label: "Album" }
              ]

              delegate: Button {
                required property var modelData
                width: implicitWidth
                label: modelData.label
                variant: root.controller && String(root.controller.status.replayGainMode ?? "off") === modelData.v ? "primary" : "outline"
                selected: root.controller
                  && String(root.controller.status.replayGainMode ?? "off") === modelData.v
                onClicked: root.controller.setReplayGainMode(modelData.v)
              }
            }
          }
        }

        Grid {
          width: parent.width
          columns: 2
          spacing: 24

          Column {
            width: (parent.width - 24) / 2
            spacing: 4

            Text {
              text: "Replay gain preamp (dB)"
              color: Ui.tint("foreground_1", 0.6)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontS
            }
            SliderRow {
              width: parent.width
              label: ""
              showFocusRing: false
              bipolar: true
              from: -15
              to: 15
              step: 0.5
              resetValue: 0
              value: root.replayPreamp()
              displaySuffix: " dB"
              displayDecimals: 1
              onMoved: function(value) { root.controller.setReplayGainPreamp(value) }
            }
          }
          Column {
            width: (parent.width - 24) / 2
            spacing: 4

            Text {
              text: "Replay gain missing preamp (dB)"
              color: Ui.tint("foreground_1", 0.6)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontS
            }
            SliderRow {
              width: parent.width
              label: ""
              showFocusRing: false
              bipolar: true
              from: -15
              to: 15
              step: 0.5
              resetValue: 0
              value: root.replayMissingPreamp()
              displaySuffix: " dB"
              displayDecimals: 1
              onMoved: function(value) { root.controller.setReplayGainMissingPreamp(value) }
            }
          }
        }

        Text {
          width: parent.width
          text: "Preamp values appear only when the server reports them; some servers have no preamp command."
          color: Ui.tint("foreground_1", 0.4)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontXs
          wrapMode: Text.WordWrap
        }
      }

      // ---- interface ----
      Column {
        width: parent.width
        spacing: Ui.m

        SectionTitle {
          text: "INTERFACE"
        }

        Grid {
          width: parent.width
          columns: 2
          spacing: 24

          ToggleRow {
            width: (parent.width - 24) / 2
            label: "Show now-playing panel"
            checked: root.controller && root.controller.settings.showRightPanel === true
            disabled: root.controller && root.controller.panelForcedHidden === true
            onToggled: function(on) { root.controller.setSetting("showRightPanel", on) }
          }

        }

        Column {
          width: parent.width
          spacing: 4

          Text {
            text: "Lyrics source"
            color: Ui.tint("foreground_1", 0.6)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
          }
          Row {
            spacing: Ui.s

            Repeater {
              model: [
                { v: "embedded-first", label: "Embedded first" },
                { v: "api-first", label: "Online first" },
                { v: "embedded", label: "Embedded only" },
                { v: "api", label: "Online only" },
                { v: "off", label: "Off" }
              ]

              delegate: Button {
                required property var modelData
                width: implicitWidth
                label: modelData.label
                variant: root.controller
                  && String(root.controller.settings.lyricsSource ?? "embedded-first") === modelData.v
                  ? "primary" : "outline"
                selected: root.controller
                  && String(root.controller.settings.lyricsSource ?? "embedded-first") === modelData.v
                onClicked: {
                  root.controller.setSetting("lyricsSource", modelData.v)
                  root.controller.applySettings()
                }
              }
            }
          }
          Text {
            text: "Embedded means MPD tags, a sidecar .lrc file, or tags read from the audio file. Online is LRCLIB."
            color: Ui.tint("foreground_1", 0.4)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontXs
          }
        }

        Column {
          width: parent.width
          spacing: 4

          Text {
            text: "Artwork source"
            color: Ui.tint("foreground_1", 0.6)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
          }
          Row {
            spacing: Ui.s

            Repeater {
              model: [
                { v: "mpd-first", label: "MPD first" },
                { v: "local-first", label: "Folder first" },
                { v: "off", label: "Off" }
              ]

              delegate: Button {
                required property var modelData
                width: implicitWidth
                label: modelData.label
                variant: root.controller
                  && String(root.controller.settings.artworkMode ?? "mpd-first") === modelData.v
                  ? "primary" : "outline"
                selected: root.controller
                  && String(root.controller.settings.artworkMode ?? "mpd-first") === modelData.v
                onClicked: {
                  root.controller.setSetting("artworkMode", modelData.v)
                  root.controller.applySettings()
                }
              }
            }
          }
        }
      }

      Column {
        width: parent.width
        spacing: 4

        Row {
          spacing: Ui.m

          Text {
            text: "Artist banners"
            color: Ui.tint("foreground_1", 0.6)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
          }

          Toggle {
            anchors.verticalCenter: parent.verticalCenter
            checked: root.controller
              && root.controller.settings.artistBanners === true
            onToggled: function(on) {
              root.controller.setSetting("artistBanners", on === true)
              root.controller.applySettings()
            }
          }
        }

        Text {
          width: parent.width
          wrapMode: Text.WordWrap
          text: "Download and display artist banner artwork from an online provider. Without a fanart.tv key, TheAudioDB free tier is used automatically. Cached banners are kept when disabled."
          color: Ui.tint("foreground_1", 0.4)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontXs
        }

        Column {
          width: parent.width * 0.55
          visible: root.controller && root.controller.settings.artistBanners === true
          spacing: 4

          Text {
            text: "fanart.tv API key"
            color: Ui.tint("foreground_1", 0.6)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
          }

          InputField {
            id: fanartKeyField

            width: parent.width
            value: root.draftFanartKey
            placeholder: "Optional fanart.tv key (fanart.tv/get-an-api-key)"
            sensitive: true
            revealable: true
            onEdited: function(text) {
              root.draftFanartKey = text
              root.controller.setSetting("fanartApiKey", text.trim())
              fanartKeyTimer.restart()
            }
            onAccepted: root.commitFanartKey()
          }
        }
      }

      // ---- library and outputs ----
      Column {
        width: parent.width
        spacing: Ui.m

        SectionTitle {
          text: "LIBRARY AND OUTPUTS"
        }

        Text {
          visible: root.controller && root.controller.connected
          text: root.controller ? root.statsLine() : ""
          color: Ui.tint("foreground_1", 0.6)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontS
        }

        Row {
          spacing: Ui.m

          Button {
            width: implicitWidth
            height: Ui.inputHeight
            label: "Update database"
            icon: "update"
            iconSpinning: root.controller && root.controller.databaseUpdating
              && !root.controller.databaseRescan
            variant: "primary"
            focusRing: false
            onClicked: root.controller.updateDatabase(false)
          }
          Button {
            width: implicitWidth
            height: Ui.inputHeight
            label: "Rescan"
            icon: "update"
            iconSpinning: root.controller && root.controller.databaseUpdating
              && root.controller.databaseRescan
            variant: "primary"
            focusRing: false
            onClicked: root.controller.updateDatabase(true)
          }
        }

        Column {
          width: parent.width
          spacing: Ui.s
          visible: root.controller && root.controller.outputs.length > 0

          Repeater {
            model: root.controller ? root.controller.outputs : []

            delegate: Row {
              id: outputRow

              required property var modelData
              required property int index

              width: parent.width
              spacing: Ui.m

              Toggle {
                anchors.verticalCenter: parent.verticalCenter
                checked: outputRow.modelData.enabled === true
                onToggled: function(on) { root.controller.setOutputEnabled(outputRow.modelData.id, on) }
              }
              Text {
                anchors.verticalCenter: parent.verticalCenter
                width: 220
                text: String(outputRow.modelData.name ?? ("Output " + Number(outputRow.modelData.id)))
                color: Ui.solid("foreground_0")
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontM
                elide: Text.ElideRight
              }
              Text {
                anchors.verticalCenter: parent.verticalCenter
                text: String(outputRow.modelData.plugin ?? "")
                color: Ui.tint("foreground_1", 0.45)
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontS
              }
              InputField {
                anchors.verticalCenter: parent.verticalCenter
                width: 180
                placeholder: "Rename output"
                onAccepted: function(text) { root.controller.renameOutput(outputRow.modelData.id, text) }
              }
            }
          }
        }
      }

      // ---- advanced ----
      Column {
        width: parent.width
        spacing: Ui.m

        SectionTitle {
          text: "ADVANCED"
        }

        Column {
          width: parent.width
          spacing: 4

          Text {
            text: "Partitions"
            color: Ui.tint("foreground_1", 0.6)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
          }
          Row {
            spacing: Ui.s

            Repeater {
              model: root.controller ? root.controller.partitions : []

              delegate: Button {
                required property var modelData
                width: implicitWidth
                label: String(modelData.name ?? "")
                variant: "outline"
                selected: root.controller && root.controller.status.partition === modelData.name
                onClicked: root.controller.switchPartition(String(modelData.name ?? ""))
              }
            }
          }
          Row {
            spacing: Ui.s

            InputField {
              id: newPartitionField
              width: 220
              placeholder: "New partition name"
              onAccepted: function(text) {
                root.controller.newPartition(text)
                newPartitionField.clear()
              }
            }
            Button {
              width: implicitWidth
              height: Ui.inputHeight
              label: "Create"
              variant: "outline"
              onClicked: {
                root.controller.newPartition(newPartitionField.text)
                newPartitionField.clear()
              }
            }
          }
        }

        Text {
          visible: root.controller && root.controller.neighbors.length > 0
          width: parent.width
          text: root.controller ? "Neighbors: " + root.neighborNames() : ""
          color: Ui.tint("foreground_1", 0.5)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontS
          wrapMode: Text.WordWrap
        }

        Text {
          visible: root.controller && root.controller.mounts.length > 0
          width: parent.width
          text: root.controller ? "Mounts: " + root.mountNames() : ""
          color: Ui.tint("foreground_1", 0.5)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontS
          wrapMode: Text.WordWrap
        }

        Row {
          spacing: Ui.s
          width: parent.width

          InputField {
            id: mountStorageField
            width: 200
            placeholder: "Mount point"
          }
          InputField {
            id: mountUrlField
            width: 260
            placeholder: "Storage URL or path"
          }
          Button {
            width: implicitWidth
            height: Ui.inputHeight
            label: "Mount"
            variant: "outline"
            onClicked: root.controller.mountStorage(mountStorageField.text, mountUrlField.text)
          }
        }

        Column {
          width: parent.width
          spacing: 4

          Text {
            text: "Raw MPD command"
            color: Ui.tint("foreground_1", 0.6)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
          }
          Row {
            spacing: Ui.s
            width: parent.width

            InputField {
              id: rawField

              width: parent.width - 140
              placeholder: "status, stats, channels, tagtypes, ..."
              onAccepted: function(text) { root.controller.runRawCommand(text) }
            }
            Button {
              width: implicitWidth
              height: Ui.inputHeight
              label: "Send"
              variant: "primary"
              onClicked: root.controller.runRawCommand(rawField.text)
            }
          }
          Rectangle {
            width: rawField.width
            visible: root.controller && (root.controller.rawError !== ""
              || root.controller.rawPairs.length > 0)
            height: Math.min(190, rawTextItem.implicitHeight + 2 * Ui.m)
            radius: RoundingPolicy.radius
            color: Ui.solid("background_2")
            clip: true

            Text {
              id: rawTextItem

              anchors.fill: parent
              anchors.margins: Ui.m
              text: root.controller && root.controller.rawError !== ""
                ? root.controller.rawError : root.rawText()
              color: root.controller && root.controller.rawError !== ""
                ? Ui.solid("red") : Ui.tint("foreground_1", 0.55)
              font.family: "monospace"
              font.pixelSize: Ui.fontS
              wrapMode: Text.WrapAnywhere
              maximumLineCount: 12
              elide: Text.ElideRight
              verticalAlignment: Text.AlignTop
            }
          }
        }
      }

      Item { width: 1; height: 24 }
    }

    ScrollBar {
      id: settingsScrollBar

      flickable: settingsFlick
      anchors.right: parent.right
      anchors.rightMargin: 1
      anchors.top: parent.top
      anchors.topMargin: 8
      anchors.bottom: parent.bottom
      anchors.bottomMargin: 8
      thickness: 3
    }

    // Direct thumb drag for this page: with the Flickable non-interactive
    // the native bar drag does not engage, so the strip maps pointer
    // position to contentY itself (same absolute mapping as the bar).
    MouseArea {
      anchors.right: parent.right
      anchors.top: parent.top
      anchors.bottom: parent.bottom
      anchors.topMargin: 8
      anchors.bottomMargin: 8
      width: 11
      enabled: settingsFlick.contentHeight > settingsFlick.height
      acceptedButtons: Qt.LeftButton
      preventStealing: true
      cursorShape: Qt.PointingHandCursor
      onPressed: mouse => root._settingsThumbScrolled(mouse.y, height)
      onPositionChanged: mouse => {
        if (pressed) root._settingsThumbScrolled(mouse.y, height)
      }
    }
  }

  function _settingsThumbScrolled(y, h) {
    const maxY = Math.max(0, settingsFlick.contentHeight - settingsFlick.height)
    const ratio = Math.max(0, Math.min(1, y / Math.max(1, h)))
    settingsFlick.contentY = ratio * maxY
  }

  function mixRampDelay() {
    const value = Number(root.controller.status.mixrampdelay ?? -1)
    return value >= 0 ? value : 0
  }

  function replayPreamp() {
    const value = root.controller.status.replayGainPreamp
    return value === null || value === undefined ? 0 : Number(value)
  }

  function replayMissingPreamp() {
    const value = root.controller.status.replayGainMissingPreamp
    return value === null || value === undefined ? 0 : Number(value)
  }

  function statsLine() {
    const s = root.controller.stats ?? ({})
    const parts = []
    if (s.songs !== undefined) parts.push(String(s.songs) + " songs")
    if (s.albums !== undefined) parts.push(String(s.albums) + " albums")
    if (s.artists !== undefined) parts.push(String(s.artists) + " artists")
    if (s.dbUpdate !== undefined) parts.push("database updated " + new Date(Number(s.dbUpdate) * 1000).toLocaleString())
    return parts.join(" - ")
  }

  function neighborNames() {
    const names = []
    const list = root.controller.neighbors ?? []
    for (let i = 0; i < list.length; i++) {
      const name = String(list[i].neighbor ?? list[i].name ?? "")
      if (name !== "") names.push(name)
    }
    return names.join(", ")
  }

  function mountNames() {
    const names = []
    const list = root.controller.mounts ?? []
    for (let i = 0; i < list.length; i++) {
      const name = String(list[i].mount ?? "")
      if (name !== "") names.push(name)
    }
    return names.join(", ")
  }

  function rawText() {
    const pairs = root.controller ? root.controller.rawPairs : []
    const lines = []
    for (let i = 0; i < pairs.length; i++)
      lines.push(String(pairs[i].k) + ": " + String(pairs[i].v))
    return lines.join("\n")
  }

  // FileManager settings section heading, mirrored locally (that type is
  // internal to its module): a quiet caps label, then a hairline to the
  // right edge.
  component SectionTitle: Item {
    id: sectionTitle

    property string text: ""

    width: parent ? parent.width : 0
    height: Math.max(1, sectionTitleLabel.implicitHeight) + Ui.m

    Text {
      id: sectionTitleLabel

      anchors.left: parent.left
      anchors.verticalCenter: parent.verticalCenter
      text: sectionTitle.text
      color: Ui.solid("foreground_1")
      opacity: 0.6
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontL
      font.bold: true
      font.letterSpacing: 1.2
      textFormat: Text.PlainText
    }

    Divider {
      anchors.left: sectionTitleLabel.right
      anchors.right: parent.right
      anchors.leftMargin: Ui.s
      anchors.verticalCenter: sectionTitleLabel.verticalCenter
      color: Ui.tint("foreground_0", 0.14)
    }
  }

  component ToggleRow: Row {
    id: toggleRow

    property string label: ""
    property bool checked: false
    property bool disabled: false
    signal toggled(bool on)

    spacing: Ui.m

    Toggle {
      anchors.verticalCenter: parent.verticalCenter
      checked: toggleRow.checked
      enabled_: !toggleRow.disabled
      onToggled: function(on) { toggleRow.toggled(on) }
    }
    Text {
      anchors.verticalCenter: parent.verticalCenter
      text: toggleRow.label
      color: toggleRow.disabled ? Ui.tint("foreground_1", 0.45)
        : Ui.solid("foreground_0")
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontM
    }

    HoverHandler { id: toggleHover }

    ToolTip {
      anchorItem: toggleRow
      text: "Panel hidden: window too narrow"
      open: toggleRow.disabled && toggleHover.hovered
      side: "bottom"
    }
  }

}
