// AdoptionProbe: the QS-side adoption smoke ( sections
// 4.2-4.4/5/6/7.3, 05 section 3, 10-testing-strategy L1s lane).
//
// Constructs the real HyprlandSettings, MiscSettings, SystemFont,
// HiddenWallpapers and Wallpaper singletons offscreen against daemon
// publications seeded by run-adoption.sh in a scratch runtime dir, and
// asserts, through ##KV## records:
//
// phase 0 every singleton adopts its manifest-verified publication:
// hypr desired values, misc cursor pairs + effective pair,
// fonts list, hidden list, wallpaper current;
// phase 1 a torn publication (manifest revision ahead of every pub
// file) is rejected by all four adopting singletons;
// phase 2 hypr binds `observed` when observedRevision == revision;
// phase 3 hypr binds `desired` when the observation is stale.
//
// Expected values arrive through ADOPT_* env vars (the runner seeds the
// publications and reports what it seeded). The torn/observed phases
// rewrite the pub files from inside the probe through a FileView
// writer, so one qs run exercises adopt -> reject -> adopt without a
// second process coordinating mid-flight.
//
// Wallpaper's Variants delegate (WallpaperView -> LayerSurface ->
// PanelWindow) cannot load under QT_QPA_PLATFORM=offscreen - the same
// tree-wide fact the construction suite records - so the runner's
// mirror stubs WallpaperView.qml with a bare Item. The singleton under
// test, and every line of its publication client, is the real file.
//
// Records: ##KV## <key>=<value> lines, then one ##DONE##.
import QtQml
import QtQuick
import Quickshell
import Quickshell.Io
import qs.common
import qs.features.wallpaper

Item {
  id: root
  width: 1
  height: 1

  // --- expectations (runner-seeded) ---
  readonly property string expHyprKey: Quickshell.env("ADOPT_HYPR_KEY") || "hypr.general.gaps_out"
  readonly property int expHyprVal: parseInt(Quickshell.env("ADOPT_HYPR_VAL") || "12", 10)
  readonly property string expCursorTheme: Quickshell.env("ADOPT_CURSOR_THEME") || ""
  readonly property int expCursorSize: parseInt(Quickshell.env("ADOPT_CURSOR_SIZE") || "0", 10)
  readonly property string expHiddenTheme: Quickshell.env("ADOPT_HIDDEN_THEME") || ""
  readonly property string expHiddenBase: Quickshell.env("ADOPT_HIDDEN_BASE") || ""
  readonly property string expWallpaperCurrent: Quickshell.env("ADOPT_WALLPAPER_CURRENT") || ""
  readonly property int expFontsLen: parseInt(Quickshell.env("ADOPT_FONTS_LEN") || "-1", 10)
  readonly property string pubDir: Quickshell.env("ADOPT_PUBDIR") || ""

  property int phase: 0
  property int phaseTick: 0
  property bool wroteTorn: false
  property bool wroteObserved: false
  property bool wroteStale: false
  property bool done: false

  // Phase-0 adopted values, captured for the torn comparisons.
  property var adopted: ({})

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value))
  }

  function finish() {
    if (root.done) return
    root.done = true
    poll.stop()
    console.log("##DONE##")
  }

  // Touch every singleton now: Quickshell constructs them lazily, and a
  // first read at assertion time would measure construction, not
  // adoption.
  Component.onCompleted: {
    try {
      void HyprlandSettings.ready
      void MiscSettings.ready
      void SystemFont.family
      void HiddenWallpapers.rev
      void Wallpaper.current
      root.kv("touch.ok", "true")
    } catch (e) {
      root.kv("touch.ok", "false")
      root.kv("touch.error", String(e))
    }
  }

  function allAdopted() {
    return HyprlandSettings._pubMode === true
      && MiscSettings._pubMode === true
      && HiddenWallpapers._pubMode === true
      && Wallpaper._pubMode === true
      && SystemFont._pubSeen === true
  }

  function emitPhase0() {
    const hyprVal = Number(HyprlandSettings.value(root.expHyprKey))
    const cursorTheme = String(MiscSettings.value("misc.cursorTheme") || "")
    const cursorSize = Number(MiscSettings.value("misc.cursorSize"))
    root.adopted = {
      hyprVal: hyprVal,
      hyprRev: HyprlandSettings._pubRevision,
      cursorTheme: cursorTheme,
      cursorSize: cursorSize,
      wallpaperCurrent: String(Wallpaper.current || ""),
      hidden: HiddenWallpapers.isHidden(root.expHiddenTheme, root.expHiddenBase) === true
    }
    root.kv("hypr.pubMode", HyprlandSettings._pubMode === true)
    root.kv("hypr.revision", HyprlandSettings._pubRevision)
    root.kv("hypr.value", hyprVal)
    root.kv("hypr.desiredAdopted", HyprlandSettings._pubMode === true && hyprVal === root.expHyprVal)
    root.kv("misc.pubMode", MiscSettings._pubMode === true)
    root.kv("misc.cursorTheme", cursorTheme)
    root.kv("misc.cursorSize", cursorSize)
    root.kv("misc.cursorAdopted", MiscSettings._pubMode === true
      && (root.expCursorTheme === "" || cursorTheme === root.expCursorTheme)
      && (root.expCursorSize === 0 || cursorSize === root.expCursorSize))
    root.kv("misc.pairs", MiscSettings.cursorPairs ? MiscSettings.cursorPairs.length : 0)
    root.kv("misc.fontsLen", MiscSettings.fonts ? MiscSettings.fonts.length : 0)
    root.kv("misc.fontsAdopted", MiscSettings._pubMode === true
      && (root.expFontsLen < 0 || (MiscSettings.fonts && MiscSettings.fonts.length === root.expFontsLen)))
    root.kv("font.pubSeen", SystemFont._pubSeen === true)
    root.kv("font.family", String(SystemFont.family || ""))
    root.kv("hidden.pubMode", HiddenWallpapers._pubMode === true)
    root.kv("hidden.adopted", root.adopted.hidden)
    root.kv("wallpaper.pubMode", Wallpaper._pubMode === true)
    root.kv("wallpaper.current", root.adopted.wallpaperCurrent)
    root.kv("wallpaper.currentMatches", Wallpaper._pubMode === true
      && (root.expWallpaperCurrent === "" || root.adopted.wallpaperCurrent === root.expWallpaperCurrent))
  }

  // SHA-256 over the UTF-8 bytes of `str` (the daemon client's
  // verified loader checks manifest hashes; the phase-2 writes below
  // must carry the real digest of the body they publish).
  function sha256Hex(str) {
    const msg = unescape(encodeURIComponent(String(str)))
    const K = [0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2]
    const rr = (v, a) => (v >>> a) | (v << (32 - a))
    const bytes = []
    for (let i = 0; i < msg.length; i++) bytes.push(msg.charCodeAt(i) & 0xff)
    const bitLen = bytes.length * 8
    bytes.push(0x80)
    while (bytes.length % 64 !== 56) bytes.push(0)
    for (let i = 7; i >= 0; i--) bytes.push(Math.floor(bitLen / Math.pow(2, i * 8)) & 0xff)
    let h = [0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19]
    const w = new Array(64)
    for (let chunk = 0; chunk < bytes.length; chunk += 64) {
      for (let i = 0; i < 16; i++)
        w[i] = (bytes[chunk + i * 4] << 24) | (bytes[chunk + i * 4 + 1] << 16) | (bytes[chunk + i * 4 + 2] << 8) | bytes[chunk + i * 4 + 3]
      for (let i = 16; i < 64; i++) {
        const s0 = rr(w[i - 15], 7) ^ rr(w[i - 15], 18) ^ (w[i - 15] >>> 3)
        const s1 = rr(w[i - 2], 17) ^ rr(w[i - 2], 19) ^ (w[i - 2] >>> 10)
        w[i] = (w[i - 16] + s0 + w[i - 7] + s1) | 0
      }
      let [a, b, c, d, e, f, g, hh] = h
      for (let i = 0; i < 64; i++) {
        const s1 = rr(e, 6) ^ rr(e, 11) ^ rr(e, 25)
        const ch = (e & f) ^ (~e & g)
        const t1 = (hh + s1 + ch + K[i] + w[i]) | 0
        const s0 = rr(a, 2) ^ rr(a, 13) ^ rr(a, 22)
        const maj = (a & b) ^ (a & c) ^ (b & c)
        const t2 = (s0 + maj) | 0
        hh = g; g = f; f = e; e = (d + t1) | 0; d = c; c = b; b = a; a = (t1 + t2) | 0
      }
      h = [(h[0] + a) | 0, (h[1] + b) | 0, (h[2] + c) | 0, (h[3] + d) | 0,
           (h[4] + e) | 0, (h[5] + f) | 0, (h[6] + g) | 0, (h[7] + hh) | 0]
    }
    return h.map(x => ("00000000" + (x >>> 0).toString(16)).slice(-8)).join("")
  }

  // One synchronous publication write, the HyprlandSettings pattern:
  // point the parked writer at the file, hand it the body, wait.
  function putPub(name, body) {
    pubWriter.path = ""
    pubWriter.path = root.pubDir + "/" + name
    pubWriter.setText(body)
    return pubWriter.waitForJob() === true
  }

  function writeTorn() {
    const rev = root.adopted.hyprRev
    const epoch = String(HyprlandSettings._pubEpoch || "")
    // Pub files first (all stale), manifest last: the adoption edge
    // must reject every one of them on the revision gate alone.
    const desired = {}
    desired[root.expHyprKey] = 99
    root.putPub("hypr.pub.json", JSON.stringify({
      revision: rev, epoch: epoch,
      desired: desired,
      observed: {}, observedRevision: 0
    }))
    root.putPub("misc.pub.json", JSON.stringify({
      revision: rev, epoch: epoch,
      cursor: { theme: "AdoptPoison", size: 48 },
      cursorPairs: [], fonts: []
    }))
    root.putPub("wallpaper.pub.json", JSON.stringify({
      revision: rev, epoch: epoch,
      theme: root.expHiddenTheme, current: "/adopt-poison.png",
      hidden: [], inventory: []
    }))
    root.putPub("manifest.json", JSON.stringify({
      revision: rev + 5, epoch: epoch, files: { "hypr.pub.json": "torn" }
    }))
  }

  function emitTorn() {
    const revKept = HyprlandSettings._pubRevision === root.adopted.hyprRev
    const hyprKept = Number(HyprlandSettings.value(root.expHyprKey)) === root.adopted.hyprVal
    const miscKept = String(MiscSettings.value("misc.cursorTheme") || "") === root.adopted.cursorTheme
      && Number(MiscSettings.value("misc.cursorSize")) === root.adopted.cursorSize
    const wallpaperKept = String(Wallpaper.current || "") === root.adopted.wallpaperCurrent
    const hiddenKept = HiddenWallpapers.isHidden(root.expHiddenTheme, root.expHiddenBase) === true
    root.kv("torn.hyprRejected", revKept && hyprKept)
    root.kv("torn.miscRejected", miscKept)
    root.kv("torn.wallpaperRejected", wallpaperKept)
    root.kv("torn.hiddenRejected", hiddenKept)
  }

  function writeObserved() {
    const rev = root.adopted.hyprRev + 5
    const epoch = String(HyprlandSettings._pubEpoch || "")
    const desired = {}
    desired[root.expHyprKey] = 21
    const observed = {}
    observed[root.expHyprKey] = 22
    const body = JSON.stringify({
      revision: rev, epoch: epoch,
      desired: desired, observed: observed, observedRevision: rev
    })
    root.putPub("hypr.pub.json", body)
    root.putPub("manifest.json", JSON.stringify({
      revision: rev, epoch: epoch, files: { "hypr.pub.json": root.sha256Hex(body) }
    }))
  }

  function writeStaleObserved() {
    const rev = root.adopted.hyprRev + 6
    const epoch = String(HyprlandSettings._pubEpoch || "")
    const desired = {}
    desired[root.expHyprKey] = 21
    const observed = {}
    observed[root.expHyprKey] = 22
    const body = JSON.stringify({
      revision: rev, epoch: epoch,
      desired: desired, observed: observed, observedRevision: rev - 1,
      // The daemon names the keys whose readback predates the write.
      pendingObservation: [root.expHyprKey]
    })
    root.putPub("hypr.pub.json", body)
    root.putPub("manifest.json", JSON.stringify({
      revision: rev, epoch: epoch, files: { "hypr.pub.json": root.sha256Hex(body) }
    }))
  }

  Timer {
    id: poll
    interval: 250
    repeat: true
    running: true
    onTriggered: {
      if (root.done) return
      root.phaseTick++
      if (root.phase === 0) {
        if (root.allAdopted() || root.phaseTick > 60) {
          root.emitPhase0()
          root.writeTorn()
          root.wroteTorn = true
          root.phase = 1
          root.phaseTick = 0
        }
      } else if (root.phase === 1) {
        // Let every watcher's manifest edge land before judging.
        if (root.phaseTick >= 8) {
          root.emitTorn()
          root.writeObserved()
          root.wroteObserved = true
          root.phase = 2
          root.phaseTick = 0
        }
      } else if (root.phase === 2) {
        const v = Number(HyprlandSettings.value(root.expHyprKey))
        if (v === 22 || root.phaseTick > 40) {
          root.kv("observed.value", v)
          root.kv("observed.bound", v === 22)
          root.writeStaleObserved()
          root.wroteStale = true
          root.phase = 3
          root.phaseTick = 0
        }
      } else if (root.phase === 3) {
        const v = Number(HyprlandSettings.value(root.expHyprKey))
        if ((v === 21 && HyprlandSettings._pubRevision === root.adopted.hyprRev + 6) || root.phaseTick > 40) {
          root.kv("observedStale.value", v)
          root.kv("observedStale.desiredWins", v === 21)
          root.finish()
        }
      }
    }
  }

  FileView {
    id: pubWriter
    atomicWrites: true
    printErrors: false
  }
}
