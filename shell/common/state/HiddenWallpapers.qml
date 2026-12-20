pragma Singleton
pragma ComponentBehavior: Bound
import QtQml
import Quickshell
import Quickshell.Io
import qs.common

// Disabled builtin wallpapers.
//
// A shipped theme's images live in the read-only install tree, so removing
// one is a record rather than a file deletion. This store keeps one
// "<theme>/<basename>" key per disabled image, and every wallpaper surface
// treats a listed key as absent.
//
// Daemon client: this
// store reads `hidden` from wallpaper.pub.json and writes through
// `vibranium wallpaper hide|restore`. A hand edit of
// hidden-wallpapers.json is adopted daemon-side and arrives through the
// next publication; no local watcher is needed beyond the pub. The
// public API (key, isHidden, hide, show, rev) is unchanged.
//
// Document shape (daemon-owned):
// { "hidden": ["<theme>/<basename>",...] }
Singleton {
  id: root

  readonly property string tag: "hiddenWallpapers"

  // Sorted, unique keys. _adopt publishes both local edits and disk loads.
  property var _hidden: []

  // Bumped once by _adopt when the normalized keys really change.
  property int rev: 0

  // --- vibranium publication client ---
  //
  // Same runtime resolution as Settings.qml: the daemon resolves
  // VIBRANIUM_RUNTIME first, and the publication dir hangs off it.
  readonly property string _runtimeBase: {
    const rt = Paths.vibraniumRuntime
    if (rt !== "" && rt !== null && rt !== undefined) return rt
    const xdg = Quickshell.env("XDG_RUNTIME_DIR")
    return (xdg !== null && xdg !== "" ? xdg : "") + "/vibranium"
  }
  readonly property string _pubDir: root._runtimeBase + "/pub"
  readonly property string _pubManifestPath: root._pubDir + "/manifest.json"
  readonly property string _pubWallpaperPath: root._pubDir + "/wallpaper.pub.json"

  // True once a manifest-verified wallpaper publication has been adopted.
  property bool _pubMode: false
  property int _pubRevision: -1
  property string _pubEpoch: ""
  property bool _pubForceAdopt: false
  property bool _pubLoadFailed: false

  // Migration quiesce: when true, hide/show refuse (their
  // existing false surface) while reads keep working. Reached through
  // Wallpaper's quiesce verb - this singleton has no IPC target of its
  // own - and directly by in-process callers. Cleared only by unquiesce.
  property bool _quiesced: false

  // The publication edge: one watched manifest gates
  // every adoption. A missing manifest stays silent (no publication to
  // adopt yet), and the watcher fires again when the file appears. The
  // first listing must not race the adoption: with no keys loaded yet
  // every builtin looks enabled, and the manifest watcher loads before
  // first paint in the normal boot order.
  FileView {
    id: hiddenPubManifest

    path: root._pubManifestPath
    watchChanges: true
    printErrors: false
    onFileChanged: hiddenPubManifest.reload()
    onLoaded: root._onManifestLoaded()
    onLoadFailed: (error) => root._onManifestFailed(error)
  }

  // Parked blockLoading reader for wallpaper.pub.json, loaded fresh on
  // each adoption pass - see _adoptFromManifest for the revision gate.
  FileView {
    id: hiddenPubLoader

    blockLoading: true
    printErrors: false
    onLoadFailed: (error) => { root._pubLoadFailed = true }
  }

  function _onManifestLoaded() {
    root._adoptFromManifest(hiddenPubManifest.text())
  }

  function _onManifestFailed(error) {
    root._pubForceAdopt = false
  }

  function _adoptFromManifest(manifestText) {
    let manifest = null
    try {
      manifest = JSON.parse(manifestText)
    } catch (e) {
      return
    }
    if (manifest === null || typeof manifest !== "object") return
    if (typeof manifest.revision !== "number") return
    const mrev = manifest.revision
    const mepoch = typeof manifest.epoch === "string" ? manifest.epoch : ""
    const epochChanged = mepoch !== "" && root._pubEpoch !== "" && mepoch !== root._pubEpoch
    const force = root._pubForceAdopt || epochChanged
    root._pubForceAdopt = false
    if (!force && root._pubMode && mrev === root._pubRevision && mepoch === root._pubEpoch) return

    root._pubLoadFailed = false
    hiddenPubLoader.path = ""
    hiddenPubLoader.path = root._pubWallpaperPath
    if (root._pubLoadFailed) return
    let pub = null
    try {
      pub = JSON.parse(hiddenPubLoader.text())
    } catch (e) {
      return
    }
    if (pub === null || typeof pub !== "object") return
    // The torn-read gate: same revision = same values.
    if (pub.revision !== mrev) return
    root._pubMode = true
    root._pubRevision = pub.revision
    root._pubEpoch = mepoch !== "" ? mepoch
      : (typeof pub.epoch === "string" ? pub.epoch : root._pubEpoch)
    root._adopt(pub.hidden)
  }

  function key(theme, file): string {
    const t = String(theme ?? "").trim()
    const f = String(file ?? "").trim()
    // A key is exactly two segments: the theme, then one basename. A file
    // that could add a segment is not a wallpaper this store can describe.
    if (t === "" || f === "" || t.indexOf("/") >= 0 || f.indexOf("/") >= 0) return ""
    return t + "/" + f
  }

  function isHidden(theme, file): bool {
    const k = root.key(theme, file)
    return k !== "" && root._hidden.indexOf(k) >= 0
  }

  // Records one disabled wallpaper. False means the key was already there or
  // could not be built. Publish in the same turn so the picker and a
  // subsequent edit both see the change before the file watcher runs.
  function hide(theme, file): bool {
    if (root._quiesced) return false
    const k = root.key(theme, file)
    if (k === "" || root._hidden.indexOf(k) >= 0) return false
    const prev = root._hidden.slice()
    const next = root._hidden.concat([k]).sort()
    // Optimistic publish; the daemon transaction decides, and a failed
    // reply restores the set this call started from.
    root._adopt(next)
    root._queueDaemonOp({ verb: "hide", key: k, prev: prev })
    return true
  }

  // Removes one key, restoring a disabled shipped wallpaper. False means it
  // was not disabled or the key could not be built, so a caller never
  // announces a restore that did not happen.
  function show(theme, file): bool {
    if (root._quiesced) return false
    const k = root.key(theme, file)
    if (k === "") return false
    const at = root._hidden.indexOf(k)
    if (at < 0) return false
    const prev = root._hidden.slice()
    const next = root._hidden.slice()
    next.splice(at, 1)
    root._adopt(next)
    root._queueDaemonOp({ verb: "restore", key: k, prev: prev })
    return true
  }

  // --- migration quiesce ---
  //
  // The legacy durable file is hidden-wallpapers.json. Ops already queued
  // to the daemon still drain (they were accepted before the flag); no
  // new hide/show starts. Reads and publication adoption are untouched.
  function quiesce() {
    root._quiesced = true
    return root._quiesceData()
  }

  function unquiesce() {
    root._quiesced = false
    return root._quiesceData()
  }

  function _quiesceData() {
    let sha = null
    try {
      root._quiesceLoadFailed = false
      quiesceReader.path = ""
      quiesceReader.path = Paths.hiddenWallpapersJson
      quiesceReader.waitForJob()
      if (!root._quiesceLoadFailed) sha = root._sha256(quiesceReader.text())
    } catch (e) { sha = null }
    return {
      quiesced: root._quiesced,
      file: "hidden-wallpapers.json",
      path: Paths.hiddenWallpapersJson,
      sha256: sha,
      pubMode: root._pubMode,
      revision: root._pubRevision
    }
  }

  // Parked reader for the quiesce hash, same shape as hiddenPubLoader;
  // a missing file reads as absent (sha256 null), tracked out of band.
  property bool _quiesceLoadFailed: false

  FileView {
    id: quiesceReader

    blockLoading: true
    printErrors: false
    onLoadFailed: (error) => { root._quiesceLoadFailed = true }
  }

  // SHA-256 over UTF-8 bytes, pure JS (see Settings.qml): identical copy
  // in each quiescing singleton, verified against sha256sum in rehearsal.
  function _sha256(text) {
    const bytes = []
    const s = String(text || "")
    for (let i = 0; i < s.length; i++) {
      let c = s.codePointAt(i)
      if (c > 0xffff) i++
      if (c < 0x80) bytes.push(c)
      else if (c < 0x800) bytes.push(0xc0 | (c >> 6), 0x80 | (c & 0x3f))
      else if (c < 0x10000) bytes.push(0xe0 | (c >> 12), 0x80 | ((c >> 6) & 0x3f), 0x80 | (c & 0x3f))
      else bytes.push(0xf0 | (c >> 18), 0x80 | ((c >> 12) & 0x3f), 0x80 | ((c >> 6) & 0x3f), 0x80 | (c & 0x3f))
    }
    const bitLenLo = (bytes.length << 3) >>> 0
    const bitLenHi = Math.floor(bytes.length / 0x20000000) >>> 0
    bytes.push(0x80)
    while (bytes.length % 64 !== 56) bytes.push(0)
    bytes.push((bitLenHi >>> 24) & 0xff, (bitLenHi >>> 16) & 0xff, (bitLenHi >>> 8) & 0xff, bitLenHi & 0xff)
    bytes.push((bitLenLo >>> 24) & 0xff, (bitLenLo >>> 16) & 0xff, (bitLenLo >>> 8) & 0xff, bitLenLo & 0xff)
    const K = [
      0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
      0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
      0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
      0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
      0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
      0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
      0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
      0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
    ]
    let H = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
    const rr = (x, n) => ((x >>> n) | (x << (32 - n))) >>> 0
    const w = new Array(64)
    for (let off = 0; off < bytes.length; off += 64) {
      for (let t = 0; t < 16; t++) {
        const i = off + t * 4
        w[t] = ((bytes[i] << 24) | (bytes[i + 1] << 16) | (bytes[i + 2] << 8) | bytes[i + 3]) >>> 0
      }
      for (let t = 16; t < 64; t++) {
        const s0 = (rr(w[t - 15], 7) ^ rr(w[t - 15], 18) ^ (w[t - 15] >>> 3)) >>> 0
        const s1 = (rr(w[t - 2], 17) ^ rr(w[t - 2], 19) ^ (w[t - 2] >>> 10)) >>> 0
        w[t] = (w[t - 16] + s0 + w[t - 7] + s1) >>> 0
      }
      let a = H[0], b = H[1], c = H[2], d = H[3], e = H[4], f = H[5], g = H[6], h = H[7]
      for (let t = 0; t < 64; t++) {
        const S1 = (rr(e, 6) ^ rr(e, 11) ^ rr(e, 25)) >>> 0
        const ch = ((e & f) ^ (~e & g)) >>> 0
        const t1 = (h + S1 + ch + K[t] + w[t]) >>> 0
        const S0 = (rr(a, 2) ^ rr(a, 13) ^ rr(a, 22)) >>> 0
        const maj = ((a & b) ^ (a & c) ^ (b & c)) >>> 0
        const t2 = (S0 + maj) >>> 0
        h = g; g = f; f = e; e = (d + t1) >>> 0; d = c; c = b; b = a; a = (t1 + t2) >>> 0
      }
      H = [(H[0] + a) >>> 0, (H[1] + b) >>> 0, (H[2] + c) >>> 0, (H[3] + d) >>> 0,
           (H[4] + e) >>> 0, (H[5] + f) >>> 0, (H[6] + g) >>> 0, (H[7] + h) >>> 0]
    }
    return H.map(x => ("0000000" + x.toString(16)).slice(-8)).join("")
  }

  // --- daemon write queue (vibranium wallpaper hide|restore) ---
  //
  // One in-flight Process at a time, with a 5s watchdog (a missing binary
  // never reports an exit). A failed reply restores the op's pre-write set
  // unless a newer queued op for the same key has superseded it, in which
  // case that op's own transaction decides.
  property var _daemonQueue: []
  property var _daemonProc: null
  property var _daemonInflight: null

  function _queueDaemonOp(op) {
    root._daemonQueue.push(op)
    root._drainDaemonQueue()
  }

  function _drainDaemonQueue() {
    if (root._daemonProc !== null || root._daemonQueue.length === 0) return
    const op = root._daemonQueue.shift()
    root._daemonInflight = op
    let proc = null
    try {
      proc = hiddenDaemonComponent.createObject(root, {
        command: ["vibranium", "wallpaper", op.verb, op.key]
      })
    } catch (e) {
      proc = null
    }
    if (proc === null) {
      root._settleDaemonOp(127)
      return
    }
    root._daemonProc = proc
    proc.exited.connect((code) => {
      if (root._daemonProc !== proc) return
      root._daemonProc = null
      hiddenDaemonWatch.stop()
      try { proc.destroy() } catch (e) { }
      root._settleDaemonOp(code)
    })
    proc.running = true
    hiddenDaemonWatch.restart()
  }

  function _settleDaemonOp(code) {
    const op = root._daemonInflight
    root._daemonInflight = null
    if (op !== null && code !== 0) {
      let superseded = false
      for (let i = 0; i < root._daemonQueue.length; i++) {
        if (root._daemonQueue[i].key === op.key) { superseded = true; break }
      }
      if (!superseded) root._adopt(op.prev)
      Log.warn("hiddenWallpapers: vibranium wallpaper " + op.verb + " failed (exit " + code + ")")
    }
    root._drainDaemonQueue()
  }

  function _daemonExpire() {
    const proc = root._daemonProc
    if (proc === null) return
    root._daemonProc = null
    try {
      proc.running = false
      proc.destroy()
    } catch (e) { }
    root._settleDaemonOp(124)
  }

  Component {
    id: hiddenDaemonComponent
    Process {
      stdout: StdioCollector {}
      stderr: StdioCollector {}
    }
  }

  Timer {
    id: hiddenDaemonWatch
    interval: 5000
    repeat: false
    onTriggered: root._daemonExpire()
  }

  // One publisher for the mirror. A watch echo carries the same keys that are
  // already published (and a hand edit of unrelated fields does the same), so
  // publishing on every load would bump rev without a change behind it.
  function _adopt(keys) {
    const next = root._normalize(keys)
    const cur = root._hidden
    let same = next.length === cur.length
    if (same) {
      for (let i = 0; i < next.length; i++) {
        if (next[i] !== cur[i]) { same = false; break }
      }
    }
    if (same) return
    root._hidden = next
    root.rev++
  }

  // A JSON array can arrive as a C++ sequence rather than a JS array, for
  // which `Array.isArray` is false; treating only real arrays as lists would
  // empty the set. Length and indexing accept both shapes.
  function _asList(raw): var {
    if (raw === null || raw === undefined) return []
    if (Array.isArray(raw)) return raw
    if (typeof raw !== "object") return []
    const n = raw.length
    if (typeof n !== "number" || n < 0) return []
    const out = []
    for (let i = 0; i < n; i++) out.push(raw[i])
    return out
  }

  // Only strings that already name a theme and a basename survive: the file is
  // user-editable, and a malformed entry must not act as a prefix that hides
  // something else.
  function _normalize(raw): var {
    const out = []
    const seen = Object.create(null)
    const list = root._asList(raw)
    for (let i = 0; i < list.length; i++) {
      const k = String(list[i] ?? "").trim()
      if (k === "") continue
      const slash = k.indexOf("/")
      if (slash <= 0 || slash === k.length - 1) continue
      if (k.indexOf("/", slash + 1) >= 0) continue
      if (seen[k] === true) continue
      seen[k] = true
      out.push(k)
    }
    return out.sort()
  }
}
