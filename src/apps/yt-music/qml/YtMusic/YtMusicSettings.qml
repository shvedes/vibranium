pragma ComponentBehavior: Bound

import QtQml

// Settings, diagnostics and cache maintenance for YtMusicController.
//
// Ownership: this object is the single writer of the settings map, the
// per-key busy/error maps, settingsErrorText, the diagnostics reply and
// projections, and cacheClearBusy. The controller aliases these
// properties so SettingsPage, the rail and the window banner bind to the
// same facts through one owner; `settingsChanged`, `settingsGet`,
// `diagnostics` and `cacheClear` are the only inputs.
//
// Confirmed-state writes only: local settings change from a successful
// settingsSet reply, so a refusal leaves every surface on the previous
// value. Cache clear resets the browse and artwork caches through the
// owning siblings via controller._resetBrowseCache and
// controller._resetArtworkCache, then refreshes diagnostics.
QtObject {
  id: settings

  required property var controller

  // --- settings, diagnostics, backend lifecycle -------------------------------

  property var settings: ({})
  readonly property string settingsText: JSON.stringify(settings.settings ?? ({}), null, 2)
  // Wave-2 download/lyrics settings, projected once here so every
  // surface reads the same normalized value. Absent keys keep the
  // backend defaults: folder empty, quality best,
  // sidecar lyrics on, concurrency 2, automatic lyrics on.
  readonly property string downloadDirSetting: String(settings.settings.downloadDir ?? "")
  readonly property string downloadQualitySetting: String(
    settings.settings.downloadQuality ?? "") === "bandwidth-conscious"
    ? "bandwidth-conscious" : "best"
  readonly property bool downloadLyricsSetting: settings.settings.downloadLyrics !== false
  readonly property bool lyricsAutoSetting: settings.settings.lyricsAuto !== false
  // The rail lock (mpd-player semantics): locked shut means the
  // sidebar never hover-expands. Default false (absent = unlocked).
  readonly property bool sidebarLockedSetting: settings.settings.sidebarLocked === true
  readonly property int downloadConcurrencySetting: {
    const level = Math.round(controller._num(settings.settings.downloadConcurrency, 2))
    return Math.max(1, Math.min(4, level > 0 ? level : 2))
  }
  // The remaining backend settings, projected once here with the
  // backend's own defaults for absent keys (settingsGet): quality
  // default, songs off, sidecar off, track cache 1024 MiB, tray on,
  // discord off. providerMode prefers the confirmed settings write
  // and falls back to the snapshot's provider fact.
  readonly property string qualityPolicySetting: String(
    settings.settings.qualityPolicy ?? "") === "bandwidth-conscious"
    ? "bandwidth-conscious" : "default"
  readonly property bool songsOnlySetting: settings.settings.songsOnly === true
  readonly property bool lyricsSidecarSetting: settings.settings.lyricsSidecar === true
  readonly property int trackCacheMiBSetting: {
    const level = Math.round(controller._num(settings.settings.trackCacheMiB, 1024))
    return Math.max(0, Math.min(16384, level))
  }
  readonly property bool trayEnabledSetting: settings.settings.trayEnabled !== false
  readonly property bool trayHintShownSetting: settings.settings.trayHintShown === true
  readonly property bool discordPresenceSetting: settings.settings.discordPresence === true
  readonly property string providerModeSetting: {
    const confirmed = String(settings.settings.providerMode ?? "")
    const mode = confirmed !== "" ? confirmed : controller.providerMode
    return mode === "fixture" ? "fixture" : "innertube"
  }
  // Per-key write state for the settings card: busy while that
  // key's settingsSet is in flight, and the backend's refusal
  // message under the row afterwards. Both maps are replaced
  // wholesale so bindings re-evaluate; a successful write or a
  // fresh settingsGet clears the key's error.
  property var _settingBusy: ({})
  property var _settingErrors: ({})

  function settingBusy(key) {
    return settings._settingBusy[String(key ?? "")] === true
  }

  function settingError(key) {
    return String(settings._settingErrors[String(key ?? "")] ?? "")
  }

  property string diagnosticsText: ""
  property bool diagnosticsLoading: false
  // The structured diagnostics reply, replaced wholesale per load:
  // artworkDiskBytes and trackCache.bytes feed the settings card's
  // usage labels, the rest feeds the diagnostics sub-view.
  property var diagnosticsData: ({})
  readonly property real artworkDiskBytes: {
    const value = Number(settings.diagnosticsData.artworkDiskBytes ?? -1)
    return Number.isFinite(value) && value >= 0 ? value : -1
  }
  readonly property real trackCacheBytes: {
    const value = Number(settings.diagnosticsData.trackCache?.bytes ?? -1)
    return Number.isFinite(value) && value >= 0 ? value : -1
  }
  property bool cacheClearBusy: false
  // The backend's own lifecycle word for the settings footer,
  // with its version when the reply carries one.
  readonly property string backendStateText: controller.backendFailed ? "failed"
    : controller.backendReady
      ? String(controller.snapshot.lifecycle
          ?? settings.diagnosticsData.lifecycle ?? "ready")
      : "not running"
  readonly property string backendVersionText: String(
    settings.diagnosticsData.version ?? controller.snapshot.version ?? "")

  // The last settings write the backend refused, as one line. The
  // window banner is its only surface (visible from every page,
  // including the rail the lock toggle lives on); a successful
  // write or a fresh settingsGet clears it. Kept separate from
  // notifyText so a refusal never notifies twice.
  property string settingsErrorText: ""
  function loadSettings() {
    controller._call("settingsGet", {}, function(result) {
      const value = result && result.settings && typeof result.settings === "object"
        ? result.settings : result
      settings.settings = value && typeof value === "object" ? value : ({})
      settings.settingsErrorText = ""
      settings._settingErrors = ({})
    }, function() { })
  }

  // One settingsSet per call, confirmed-state only: local settings
  // are written solely from the successful reply, so a refusal
  // leaves every surface bound to the previous value (lock icon
  // included) exactly as it was. Callers that pass onDone own the
  // refusal inline (the settings card reads settingError(key) and
  // resets its fields from the callback); callers without one keep
  // the window banner line via settingsErrorText.
  function setSetting(key, value, onDone) {
    const name = String(key ?? "")
    const settle = function(result, error) {
      if (typeof onDone === "function") onDone(result, error)
    }
    if (name === "" || settings._settingBusy[name] === true) {
      settle(null, { code: "invalid-argument",
                     message: "That setting is already being saved." })
      return
    }
    const busy = Object.assign({}, settings._settingBusy)
    busy[name] = true
    settings._settingBusy = busy
    const clearBusy = function() {
      const next = Object.assign({}, settings._settingBusy)
      delete next[name]
      settings._settingBusy = next
    }
    controller._call("settingsSet", { key: name, value: value },
      function(result) {
        clearBusy()
        const errors = Object.assign({}, settings._settingErrors)
        delete errors[name]
        settings._settingErrors = errors
        const next = Object.assign({}, settings.settings)
        next[name] = value
        if (result && typeof result === "object" && result.settings
            && typeof result.settings === "object")
          settings.settings = Object.assign(next, result.settings)
        else
          settings.settings = next
        settings.settingsErrorText = ""
        settle(result ?? ({}), null)
      }, function(error) {
        clearBusy()
        const message = error !== null && error !== undefined
          && error.message ? String(error.message) : ""
        const errors = Object.assign({}, settings._settingErrors)
        errors[name] = message !== "" ? message : "Couldn't save setting"
        settings._settingErrors = errors
        if (typeof onDone !== "function") {
          settings.settingsErrorText = message !== ""
            ? "Couldn't save setting: " + message : "Couldn't save setting"
        }
        settle(null, error)
      })
  }

  // Crossfade seconds (0 = off; the backend keeps 0.1s precision
  // and rejects anything outside 0..12, which lands in
  // settingError("crossfadeSec") for the row's inline line).
  function setCrossfade(sec) {
    const raw = Number(sec)
    const value = Math.round(Math.max(0, Math.min(12, raw)) * 10) / 10
    settings.setSetting("crossfadeSec", value, function() { })
  }

  function loadDiagnostics() {
    settings.diagnosticsLoading = true
    controller._call("diagnostics", {},
      function(result) {
        settings.diagnosticsLoading = false
        const data = result && typeof result === "object"
          && result.diagnostics && typeof result.diagnostics === "object"
          ? result.diagnostics : result
        settings.diagnosticsData = data && typeof data === "object" ? data : ({})
        if (result && typeof result.text === "string" && result.text !== "")
          settings.diagnosticsText = result.text
        else
          settings.diagnosticsText = JSON.stringify(
            settings.diagnosticsData ?? ({}), null, 2)
      },
      function(error) {
        settings.diagnosticsLoading = false
        controller._fail(error)
      })
  }

  function clearCache(onDone) {
    if (settings.cacheClearBusy) {
      if (typeof onDone === "function")
        onDone(null, { code: "invalid-argument",
                       message: "The cache is already being cleared." })
      return
    }
    settings.cacheClearBusy = true
    controller._call("cacheClear", {}, function(result) {
      settings.cacheClearBusy = false
      controller._resetArtworkCache()
      controller._resetBrowseCache()
      controller.notify("Cache cleared")
      // The usage labels read diagnostics; refresh them so the
      // cleared size lands instead of the pre-clear figure.
      settings.loadDiagnostics()
      if (typeof onDone === "function") onDone(result ?? ({}), null)
    }, function(error) {
      settings.cacheClearBusy = false
      if (typeof onDone === "function") onDone(null, error)
      else controller._fail(error)
    })
  }
}
