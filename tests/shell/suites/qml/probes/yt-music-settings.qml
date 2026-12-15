pragma ComponentBehavior: Bound

import QtQuick
import QtTest
import qs.common
import qs.features.apps.ytMusic
import qs.features.pickers.filePicker

// Settings-card probe: every backend key round-trips through its
// real control (toggle / segmented choice / field / picker) into
// settingsGet, invalid field values show the backend message
// inline and revert, lyricsSidecar is inert while downloadLyrics
// is off, developer controls exist only in the diagnostics
// sub-view, and the card reveals, closes on Escape/scrim/Close.
// Drives the real facade window against the fake backend.
Item {
  id: root

  function kv(key, value) { console.log("##KV## " + key + "=" + value) }
  property int ticks: 0
  property var timer: null
  property var steps: []
  property int stepIndex: 0
  property bool revealMidSeen: false
  property bool _revealHooked: false
  property bool revealCompleted: false
  property int playUrlBefore: -1
  property int playUrlAfter: -1

  TestCase {
    id: pointer

    when: false
  }

  Component.onCompleted: {
    MotionPolicy.debugForceOn = true
    YtMusicApp.show()
    root.timer = Qt.createQmlObject(
      'import QtQuick; Timer { interval: 30; repeat: true; running: true }',
      root)
    root.timer.triggered.connect(root.tick)
    root.steps = root._steps()
  }

  function done(error) {
    kv("probe.error", error)
    timer.stop()
    console.log("##DONE##")
    Qt.quit()
  }

  function c() { return YtMusicApp.controller }
  function win() { return YtMusicApp.contentView }
  // The settings popup item (warm over the page), not the page
  // loader's current page — the page underneath must not move.
  function page() {
    const w = root.win()
    if (w === null || w === undefined) return null
    const popup = w.settingsPopupItem
    return popup !== null && popup !== undefined ? popup : null
  }
  function underlyingPageItem() {
    const w = root.win()
    if (w === null || w === undefined) return null
    const loader = w.pageLoaderItem
    return loader !== null && loader !== undefined ? loader.item : null
  }
  function cardRoot() {
    const p = root.page()
    return p !== null && p !== undefined ? root.named(p, "ytMusicSettings") : null
  }
  function card() {
    const p = root.page()
    return p !== null && p !== undefined ? root.named(p, "ytMusicSettingsCard") : null
  }
  function cardReveal() {
    const p = root.page()
    const holder = p !== null && p !== undefined ? root.named(p, "ytMusicSettings") : null
    return holder !== null ? holder.reveal : -1
  }
  function named(item, name) {
    if (item === null || item === undefined) return null
    if (item.objectName === name) return item
    for (const child of item.children) {
      const hit = root.named(child, name)
      if (hit !== null) return hit
    }
    return null
  }
  function findAll(item, name, out) {
    if (item === null || item === undefined) return
    if (item.objectName === name) out.push(item)
    for (const child of item.children) root.findAll(child, name, out)
  }
  function collectTexts(item, out) {
    if (item === null || item === undefined) return
    if (item.text !== undefined && item.font !== null
        && item.font !== undefined) out.push(item)
    for (const child of item.children) root.collectTexts(child, out)
  }
  function texts() {
    const out = []
    const p = root.page()
    if (p !== null && p !== undefined) root.collectTexts(p, out)
    return out.map(function(t) { return String(t.text ?? "") })
  }
  function toggle(name) {
    const t = root.named(root.cardRoot(), name)
    if (t === null || t.enabled_ === false) return null
    t.toggle()
    return t
  }
  function chip(name) {
    const ch = root.named(root.cardRoot(), name)
    if (ch === null || ch.enabled === false) return null
    ch.clicked()
    return ch
  }
  function field(name) {
    return root.named(root.cardRoot(), name)
  }
  function setField(name, text) {
    const f = root.field(name)
    if (f === null || f.enabled === false) return null
    f.input.text = text
    f.edited(text)
    f.accepted(text)
    return f
  }
  function busyNow(key) {
    const ctrl = root.c()
    if (ctrl === null || ctrl === undefined) return false
    return ctrl.settingBusy(key) === true
  }
  function settingsValue(key) {
    const ctrl = root.c()
    return ctrl !== null && ctrl !== undefined ? ctrl.settings[key] : undefined
  }

  function _steps() {
    const S = []
    const step = function(name, act, doneFn) {
      S.push({ name: name, act: act, doneFn: doneFn, started: false, frames: 0 })
    }

    step("open", function() {
      root.win().activateNav("settings")
    }, function() {
      const card = root.card()
      return card !== null && card.visible === true && root.cardReveal() > 0.999
    })

    step("mainView", null, function() {
      const card = root.card()
      if (card === null) return false
      const sections = []
      root.findAll(card, "settingsSectionTitle", sections)
      kv("settings.sections", sections.map(function(s) { return s.text }).join(","))
      const footer = root.named(card, "ytMusicBackendState")
      kv("settings.footerBackend", footer !== null ? String(footer.text) : "")
      kv("settings.revealMidSeen", root.revealMidSeen)
      kv("settings.revealCompleted", root.revealCompleted)
      kv("settings.underlyingPageWhileOpen", root.c().page)
      kv("settings.underlyingItemKept",
        root.underlyingPageItem() !== null && root.underlyingPageItem() !== root.page())
      kv("settings.cardWidth", card !== null ? Math.round(card.width) : "")
      const holder = root.cardRoot()
      kv("settings.cardActiveFocus", holder !== null ? holder.activeFocus : "")
      kv("settings.devAbsentMain",
        root.named(card, "ytMusicProviderMode_fixture") === null
        && root.named(card, "ytMusicFixtureUrl") === null)
      const quality = root.named(card, "ytMusicQualityPolicy_default")
      kv("settings.qualityInitial", quality !== null && quality.selected === true)
      const songs = root.named(card, "ytMusicSettingsToggle_songsOnly")
      kv("settings.songsInitial", songs !== null && songs.checked === false)
      const cache = root.field("ytMusicTrackCacheField")
      kv("settings.trackCacheInitial", cache !== null ? String(cache.text) : "")
      kv("settings.trackCacheUsage",
        root.texts().some(function(t) { return t.includes("Currently using 5.0 MiB") }))
      const dir = root.field("ytMusicDownloadDirField")
      kv("settings.downloadDirInitial", dir !== null ? String(dir.text) : "")
      const dlq = root.named(card, "ytMusicDownloadQuality_best")
      kv("settings.downloadQualityInitial", dlq !== null && dlq.selected === true)
      const conc = root.named(card, "ytMusicDownloadConcurrency_2")
      kv("settings.concurrencyInitial", conc !== null && conc.selected === true)
      const dl = root.named(card, "ytMusicSettingsToggle_downloadLyrics")
      const side = root.named(card, "ytMusicSettingsToggle_lyricsSidecar")
      kv("settings.downloadLyricsInitial", dl !== null && dl.checked === true)
      kv("settings.sidecarInitial", side !== null && side.checked === false)
      const auto = root.named(card, "ytMusicSettingsToggle_lyricsAuto")
      kv("settings.lyricsAutoInitial", auto !== null && auto.checked === true)
      const disc = root.named(card, "ytMusicSettingsToggle_discordPresence")
      kv("settings.discordInitial", disc !== null && disc.checked === false)
      const tray = root.named(card, "ytMusicSettingsToggle_trayEnabled")
      kv("settings.trayInitial", tray !== null && tray.checked === true)
      const keep = root.named(card,
        "ytMusicSettingsToggle_keepPlayingOnShellRestart")
      kv("settings.keepPlayingInitial", keep !== null && keep.checked === true)
      const size = root.named(card, "ytMusicArtworkCacheSize")
      kv("settings.clearCacheSize", size !== null ? String(size.text) : "")
      const status = root.named(card, "ytMusicAccountStatus")
      kv("settings.accountInitial", status !== null ? String(status.text) : "")
      const signOut = root.named(card, "ytMusicSignOutButton")
      kv("settings.signOutVisibleSignedOut",
        signOut !== null && signOut.visible === true)
      kv("settings.signOutLiveSignedOut", signOut !== null ? signOut.live : "")
      kv("settings.signOutTipSignedOut",
        signOut !== null ? String(signOut.disabledTip ?? "") : "")
      return true
    })

    step("qualityPolicy", function() {
      if (root.chip("ytMusicQualityPolicy_bandwidth-conscious") === null) return false
      kv("settings.qualityPolicyBusy", root.busyNow("qualityPolicy"))
    }, function() {
      return root.settingsValue("qualityPolicy") === "bandwidth-conscious"
        && !root.busyNow("qualityPolicy")
    })

    step("songsOnly", function() {
      if (root.toggle("ytMusicSettingsToggle_songsOnly") === null) return false
      kv("settings.songsOnlyBusy", root.busyNow("songsOnly"))
    }, function() {
      return root.settingsValue("songsOnly") === true && !root.busyNow("songsOnly")
    })

    step("trackCacheMiB", function() {
      if (root.setField("ytMusicTrackCacheField", "2048") === null) return false
      kv("settings.trackCacheBusy", root.busyNow("trackCacheMiB"))
    }, function() {
      return root.settingsValue("trackCacheMiB") === 2048
        && !root.busyNow("trackCacheMiB")
    })

    step("downloadDir", function() {
      if (root.setField("ytMusicDownloadDirField", "/fake/downloads2") === null) return false
      kv("settings.downloadDirBusy", root.busyNow("downloadDir"))
    }, function() {
      return root.settingsValue("downloadDir") === "/fake/downloads2"
        && !root.busyNow("downloadDir")
    })

    step("downloadQuality", function() {
      if (root.chip("ytMusicDownloadQuality_bandwidth-conscious") === null) return false
      kv("settings.downloadQualityBusy", root.busyNow("downloadQuality"))
    }, function() {
      return root.settingsValue("downloadQuality") === "bandwidth-conscious"
        && !root.busyNow("downloadQuality")
    })

    step("downloadConcurrency", function() {
      if (root.chip("ytMusicDownloadConcurrency_3") === null) return false
      kv("settings.concurrencyBusy", root.busyNow("downloadConcurrency"))
    }, function() {
      return root.settingsValue("downloadConcurrency") === 3
        && !root.busyNow("downloadConcurrency")
    })

    step("lyricsSidecarOn", function() {
      if (root.toggle("ytMusicSettingsToggle_lyricsSidecar") === null) return false
      kv("settings.sidecarBusy", root.busyNow("lyricsSidecar"))
    }, function() {
      return root.settingsValue("lyricsSidecar") === true
        && !root.busyNow("lyricsSidecar")
    })

    step("downloadLyricsOff", function() {
      if (root.toggle("ytMusicSettingsToggle_downloadLyrics") === null) return false
    }, function() {
      const side = root.named(root.cardRoot(), "ytMusicSettingsToggle_lyricsSidecar")
      return root.settingsValue("downloadLyrics") === false
        && side !== null && side.enabled_ === false
    })

    step("sidecarInertWhileOff", function() {
      const t = root.named(root.cardRoot(), "ytMusicSettingsToggle_lyricsSidecar")
      if (t !== null) t.toggle()
      kv("settings.sidecarToggleWhileOffNoWrite",
        root.settingsValue("lyricsSidecar") === true && t !== null)
    }, function() { return !root.busyNow("lyricsSidecar") })

    step("downloadLyricsOn", function() {
      if (root.toggle("ytMusicSettingsToggle_downloadLyrics") === null) return false
    }, function() {
      const side = root.named(root.cardRoot(), "ytMusicSettingsToggle_lyricsSidecar")
      return root.settingsValue("downloadLyrics") === true
        && side !== null && side.enabled_ === true
    })

    step("lyricsSidecarOff", function() {
      if (root.toggle("ytMusicSettingsToggle_lyricsSidecar") === null) return false
    }, function() {
      return root.settingsValue("lyricsSidecar") === false
    })

    step("lyricsAuto", function() {
      if (root.toggle("ytMusicSettingsToggle_lyricsAuto") === null) return false
    }, function() {
      return root.settingsValue("lyricsAuto") === false
    })

    step("discordPresence", function() {
      if (root.toggle("ytMusicSettingsToggle_discordPresence") === null) return false
    }, function() {
      return root.settingsValue("discordPresence") === true
    })

    step("trayEnabled", function() {
      if (root.toggle("ytMusicSettingsToggle_trayEnabled") === null) return false
    }, function() {
      return root.settingsValue("trayEnabled") === false
    })

    step("keepPlayingOnShellRestart", function() {
      if (root.toggle("ytMusicSettingsToggle_keepPlayingOnShellRestart") === null)
        return false
      kv("settings.keepPlayingBusy",
        root.busyNow("keepPlayingOnShellRestart"))
    }, function() {
      return root.settingsValue("keepPlayingOnShellRestart") === false
        && !root.busyNow("keepPlayingOnShellRestart")
    })

    step("trackCacheInvalid", function() {
      if (root.setField("ytMusicTrackCacheField", "99999") === null) return false
    }, function() {
      const err = root.named(root.cardRoot(), "ytMusicTrackCacheError")
      const f = root.field("ytMusicTrackCacheField")
      return err !== null && String(err.text).includes("trackCacheMiB must be")
        && f !== null && String(f.text) === "2048"
        && root.settingsValue("trackCacheMiB") === 2048
    })

    step("downloadDirInvalid", function() {
      if (root.setField("ytMusicDownloadDirField", "relative/path") === null) return false
    }, function() {
      const err = root.named(root.cardRoot(), "ytMusicDownloadDirError")
      const f = root.field("ytMusicDownloadDirField")
      return err !== null
        && String(err.text).includes("downloadDir must be an absolute path")
        && f !== null && String(f.text) === "/fake/downloads2"
        && root.settingsValue("downloadDir") === "/fake/downloads2"
    })

    step("downloadDirPicker", function() {
      const pick = root.named(root.cardRoot(), "ytMusicDownloadFolderPick")
      if (pick !== null) pick.clicked()
      kv("settings.pickerMode",
        FilePicker.current !== null && FilePicker.current.mode === "folder")
      FilePicker.finish(["/fake/picked"])
    }, function() {
      return root.settingsValue("downloadDir") === "/fake/picked"
    })

    step("settingsReread", function() {
      root.c()._call("settingsSet", { key: "songsOnly", value: false },
        function() {
          kv("settings.staleBeforeReread", root.settingsValue("songsOnly") === true)
          root.c().loadSettings()
        }, function() { })
    }, function() {
      return root.settingsValue("songsOnly") === false
    })

    step("signInVerifying", function() {
      const f = root.field("ytMusicCookieField")
      if (f !== null) f.type("SAPISID=fake-cookie")
      const btn = root.named(root.cardRoot(), "ytMusicSignInButton")
      if (btn !== null) btn.clicked()
    }, function() {
      return root.c().accountState === "verifying"
    })

    step("signInDone", function() {
      root.c()._call("fakeVerifySignIn", {}, function() { }, null)
    }, function() {
      const status = root.named(root.cardRoot(), "ytMusicAccountStatus")
      const persistence = root.named(root.cardRoot(), "ytMusicAccountPersistence")
      kv("settings.accountSignedIn", status !== null ? String(status.text) : "")
      kv("settings.persistenceKeyring",
        persistence !== null ? String(persistence.text) : "")
      return root.c().accountAuthenticated === true
        && status !== null && String(status.text).includes("Signed in")
    })

    step("signOut", function() {
      const btn = root.named(root.cardRoot(), "ytMusicSignOutButton")
      if (btn !== null) btn.clicked()
    }, function() {
      const status = root.named(root.cardRoot(), "ytMusicAccountStatus")
      return root.c().accountState === "signedOut"
        && status !== null && String(status.text) === "Signed out"
    })

    step("openDiagnostics", function() {
      const row = root.named(root.cardRoot(), "ytMusicSettingsDiagnosticsRow")
      if (row !== null) row.activated()
      root.c().loadDiagnostics()
    }, function() {
      const card = root.card()
      const provider = root.named(card, "ytMusicProviderMode_fixture")
      const url = root.named(card, "ytMusicFixtureUrl")
      kv("settings.diagTitle",
        root.texts().some(function(t) { return t === "Diagnostics" }))
      kv("settings.diagSummary",
        root.texts().some(function(t) { return t.includes("Lifecycle: ready") }))
      const quit = root.named(card, "ytMusicQuitBackendRow")
      const start = root.named(card, "ytMusicStartBackendRow")
      kv("settings.quitRowVisible", quit !== null && quit.visible === true)
      kv("settings.startRowHidden", start !== null && start.visible === false)
      return provider !== null && url !== null
    })

    step("providerMode", function() {
      if (root.chip("ytMusicProviderMode_innertube") === null) return false
      kv("settings.providerModeBusy", root.busyNow("providerMode"))
    }, function() {
      const ch = root.named(root.cardRoot(), "ytMusicProviderMode_innertube")
      return root.settingsValue("providerMode") === "innertube"
        && ch !== null && ch.selected === true
    })

    step("fixturePlayUrl", function() {
      root.c()._call("fakeCounts", {}, function(counts) {
        root.playUrlBefore = Number(counts.playUrl ?? 0)
        const url = root.named(root.cardRoot(), "ytMusicFixtureUrl")
        if (url !== null) url.text = "file:///fake/song.mp3"
        const title = root.named(root.cardRoot(), "ytMusicFixtureTitle")
        if (title !== null) title.text = "Fixture Song"
        const btn = root.named(root.cardRoot(), "ytMusicFixturePlayButton")
        if (url !== null && title !== null && btn !== null)
          kv("diag.fixtureFieldSpacing",
            url.mapToItem(root.cardRoot(), 0, 0).y + url.height
              <= title.mapToItem(root.cardRoot(), 0, 0).y + 1
            && title.mapToItem(root.cardRoot(), 0, 0).y + title.height
              <= btn.mapToItem(root.cardRoot(), 0, 0).y + 1)
        if (btn !== null) btn.clicked()
        root.c()._call("fakeCounts", {}, function(after) {
          root.playUrlAfter = Number(after.playUrl ?? 0)
        }, function() { })
      }, function() { })
    }, function() {
      return root.playUrlAfter > root.playUrlBefore && root.playUrlBefore >= 0
    })

    step("hoverBlockedBehindPopup", function() {
      const rail = root.win().navRail
      if (rail === null || rail === undefined) return false
      pointer.mouseMove(rail, 20, 200)
      kv("settings.railCollapsedWhilePopupOpen", rail.railExpandedLatch !== true)
    }, function() { return true })

    step("escapeClosesDiagnosticsFirst", function() {
      const p = root.page()
      if (p !== null) p.handleEscape()
    }, function() {
      const card = root.card()
      return root.c().settingsOpen === true && root.c().page === "home" && card !== null
        && root.named(card, "ytMusicProviderMode_fixture") === null
        && root.cardReveal() > 0.999
    })

    step("backToMainClearCache", function() {
      const btn = root.named(root.cardRoot(), "ytMusicClearCacheButton")
      if (btn !== null) btn.clicked()
    }, function() {
      const size = root.named(root.cardRoot(), "ytMusicArtworkCacheSize")
      return root.c().cacheClearBusy === false
        && root.c().artworkDiskBytes === 0
        && size !== null && String(size.text) === "(0 B)"
    })

    step("escapeClosesCard", function() {
      const p = root.page()
      if (p !== null) p.handleEscape()
    }, function() {
      return root.c().settingsOpen === false && root.c().page === "home"
    })

    step("reopenForScrim", function() {
      root.win().activateNav("settings")
    }, function() {
      const card = root.card()
      return card !== null && root.cardReveal() > 0.999 && root.c().settingsOpen === true && root.c().page === "home"
    })

    step("scrimCloses", function() {
      const scrim = root.named(root.page(), "ytMusicSettingsScrim")
      kv("settings.scrimFound", scrim !== null)
      if (scrim === null) return false
      // A real synthetic click on the scrim corner (outside the
      // card): emitting the MouseArea's clicked signal directly
      // needs a mouse event argument, so drive the pointer.
      pointer.mouseClick(scrim, 5, 5)
    }, function() {
      return root.c().settingsOpen === false && root.c().page === "home"
    })

    step("reopenForFooter", function() {
      root.win().activateNav("settings")
    }, function() {
      const card = root.card()
      return card !== null && root.cardReveal() > 0.999 && root.c().settingsOpen === true && root.c().page === "home"
    })

    step("footerClose", function() {
      const btn = root.named(root.cardRoot(), "ytMusicSettingsClose")
      if (btn !== null) btn.clicked()
    }, function() {
      return root.c().settingsOpen === false && root.c().page === "home"
    })

    step("finish", null, function() {
      done("")
      return true
    })
    return S
  }

  function tick() {
    const ctrl = root.c()
    if (ctrl === null || ctrl === undefined) return
    if (!ctrl.backendReady) return
    const w = root.win()
    if (w === null || w === undefined) return
    if (++root.ticks > 3000) {
      done("timeout at tick limit, step " + root.stepIndex)
      return
    }
    const reveal = root.cardReveal()
    if (reveal >= 0) {
      if (reveal > 0.001 && reveal < 0.999)
        root.revealMidSeen = true
      if (reveal >= 0.999)
        root.revealCompleted = true
    }
    // Frame-exact reveal sampling: the animation's own change
    // signal fires every frame, so the completion edge cannot be
    // missed between probe ticks the way timer sampling can.
    // (Intermediate values are not asserted: an idle offscreen
    // animation clock may step 0 -> 1 in one frame.)
    const holder = root.cardRoot()
    if (holder !== null && !root._revealHooked) {
      root._revealHooked = true
      holder.revealChanged.connect(function() {
        const r = holder.reveal
        if (r > 0.001 && r < 0.999) root.revealMidSeen = true
        if (r >= 0.999) root.revealCompleted = true
      })
    }
    const step = root.steps[root.stepIndex]
    if (step === undefined) return
    if (!step.started) {
      step.frames = 0
      // An act returning false has not landed yet (its control
      // was not live this tick); retry it on the next tick
      // instead of recording assertions against a missed click.
      // A throwing act is a probe failure, not a retry: record
      // it and move on rather than spinning on it every tick.
      let actResult = undefined
      if (step.act !== null) {
        try {
          actResult = step.act()
        } catch (e) {
          kv("probe.error", "act " + step.name + ": "
            + (e && e.message ? e.message : e))
          actResult = undefined
        }
      }
      if (actResult === false) return
      step.started = true
    }
    let ready = false
    try {
      ready = step.doneFn !== null ? step.doneFn() === true : true
    } catch (e) {
      kv("probe.error", "step " + step.name + ": " + (e && e.message ? e.message : e))
      step.doneFn = null
      ready = true
    }
    if (ready) {
      root.stepIndex++
      return
    }
    if (++step.frames > 300) {
      kv("settings.timeout." + step.name, true)
      root.stepIndex++
    }
  }
}
