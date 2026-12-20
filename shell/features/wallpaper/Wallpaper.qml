pragma Singleton
pragma ComponentBehavior: Bound

// qmllint disable signal-handler-parameters
import QtQml
import Quickshell
import Quickshell.Io
import qs.common
import qs.common as QSCommon
import "../../common/text/UnitIpc.js" as UnitIpc
import Vibranium.Common.Core 1.0
import Vibranium.Common.Ui 1.0

// Pure-wallpaper renderer. The decision stack (cycle, per-theme memory,
// current pointer) lives in the daemon: vibranium owns wallpaper.json
// and publishes the resolved current in wallpaper.pub.json. This unit
// paints that current and drives step/set through the daemon CLI.
//
// External work is a RequestGate generation plus registry-owned ProcessJobs.
// Each logical operation (a set, a drop chain, the realpath probe of a
// relative argument) is one immutable record carrying the generation, the
// theme, the basename, the source and the argv of every step it will run.
// A callback captures that record and asks RequestGate.current before
// touching state, so a result that outlives its operation is a no-op
// instead of a race; an operation that is replaced, a theme that changes,
// or teardown retires the generation *before* the child is stopped,
// because cancelling a child reports its terminal transition
// synchronously.
//
// Daemon client: pointer
// persistence (step, set) goes through the daemon CLI and current reads
// from wallpaper.pub.json; painting, transitions, the drop UI and the
// HTTP fetch stay here unchanged - a downloaded file still lands in the
// cache dir by curl, then the daemon imports and sets it. The
// `wallpaper.*` IPC verbs forward to the same functions. There is no
// local listing, copy chain or wallpaper.json write in this file.
//
// Every command travels as direct argv (CommandSpec.argv), so a path, a
// basename or a URL is data and never source: there is no `bash -c` here.
// PathPolicy decides the two things a lexical pass can prove - a recorded
// pointer stays below $VIBRANIUM_STATE, and a copy or download destination
// stays one inert segment below its directory - and reports the rest
// (symlink escape, TOCTOU, atomic creation) as unverified instead of
// claiming containment it cannot prove.
Singleton {
  id: root

  // Toggled from the wallpaper's right-click menu; persisted in settings.json.
  // Gated on Settings.ready so a cold start shows the theme fill first.
  readonly property bool enabled: Settings.ready && Settings.wallpaperEnabled
  // Resolved absolute path of the active wallpaper ("" => plain tint). Bound
  // by views, so updates crossfade automatically via onSourceUrlChanged.
  property string current: ""
  readonly property int fadeMs: MotionPolicy.enabled ? 200 : 0

  readonly property string tag: "wallpaper"

  Connections {
    target: DesktopActions

    // The bar forwards the single uri DropPayload resolved, as one string. An
    // array payload from an older bar is still accepted, so a mixed-version
    // pair degrades to the same handling instead of an invalid payload toast.
    function onWallpaperDrop(uri, screen, error) {
      if (error !== undefined && error !== null && String(error) !== "") {
        root._notify(String(error), true)
        return
      }
      let single = uri
      if (Array.isArray(single)) single = single.length === 1 ? single[0] : ""
      if (typeof single !== "string" || single.trim() === "") {
        root._notify("Drop failed: invalid drop payload", true)
        return
      }
      root.handleDroppedUri(String(single))
    }
  }

  // The active theme name. Adopted from the wallpaper publication (and
  // the theme.name watch below, which is only an adoption edge now);
  // the per-theme pointer memory itself is daemon-owned in
  // wallpaper.json - this unit keeps no local copy of it.
  property string activeTheme: ""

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

  // True once a manifest-verified wallpaper publication has been adopted:
  // from then on this unit paints the published current in the steady
  // state (before the first adoption, daemon step/set replies publish
  // the committed pointer the same way).
  property bool _pubMode: false
  property int _pubRevision: -1
  property string _pubEpoch: ""
  property bool _pubPending: false
  property bool _pubForceAdopt: false
  property bool _pubLoadFailed: false
  property string _pubCurrent: ""
  property string _pubTheme: ""

  // Migration quiesce: when true, set/next/prev/drop and
  // every internal pointer write refuse on their existing surfaces
  // ("error:..." strings, drop-failure toasts, warn logs), while reads
  // and publication adoption keep painting. Wallpaper's quiesce verb also
  // quiesces HiddenWallpapers, which has no IPC target of its own. Set
  // only by quiesce below, cleared only by unquiesce.
  property bool _quiesced: false
  // Static extensions Qt decodes natively on this install - shared table
  // (ImageExts), same set the picker gates on.
  readonly property var _imageExts: ImageExts.EXTS

  // ---- request identity ----
  // One key per kind of work, not per child: a set shares the set key, a
  // drop and its whole stat/mkdir/curl/mime chain share the drop key.
  // Identity is therefore the operation, and two operations on different
  // keys never retire each other.
  readonly property string _gateScope: "wallpaper"
  readonly property string _setKey: "set"
  readonly property string _dropKey: "drop"
  readonly property string _resolveKey: "resolve"

  // Live run per key, holding the mutable bookkeeping only: the child the key
  // currently owns (the chains are strictly sequential, so one reference is
  // the whole list) and the download scratch file the operation still has to
  // remove. The record callbacks capture is frozen and never appears here.
  property var _runs: ({})

  // In-flight swap count, reported by the per-screen views (decode plus
  // transition). Rapid next/prev IPC (key spam) is refused while any screen
  // is still switching instead of queueing behind the animation and
  // interrupting it mid-flight. Internal callers (the picker's
  // delete-advance) bypass the gate: that call is correctness, not spam.
  property int _swapActive: 0
  readonly property bool switching: root._swapActive > 0
  function _swapBegin() {
    root._swapActive += 1
  }
  function _swapEnd() {
    if (root._swapActive > 0) root._swapActive -= 1
  }

  // A local filesystem primitive answers in milliseconds, so a window this
  // wide only bounds a wedged mount. The copy window covers a large image on
  // a slow disk, and the download window stays above curl's own
  // connect-timeout + max-time so curl's message wins over the deadline.
  readonly property int _probeTimeoutMs: 5000
  readonly property int _copyTimeoutMs: 60000
  readonly property int _curlTimeoutMs: 45000

  // The handle current/invalidate compare: the captured generation
  // together with the pair that owns it.
  function _handle(generation, key) {
    return { id: generation, scope: root._gateScope, key: key }
  }

  // Opens the operation of one key. The previous generation of that key dies
  // with its child and scratch file first, so a callback racing the
  // replacement already sees a stale handle. A refused generation is not a
  // live request, so the caller is refused too instead of running ungated.
  function _open(key, fields) {
    const carried = fields === undefined ? {} : fields
    root._retire(key, "superseded")
    const generation = RequestGate.begin(root._gateScope, key)
    if (generation === 0) return null
    root._runs = EntryMap.withEntry(root._runs, key, {
      job: null,
      temp: typeof carried.temp === "string" ? carried.temp : ""
    })
    return Object.freeze(Object.assign({
      handle: Object.freeze(root._handle(generation, key)),
      key: key
    }, carried))
  }

  // Terminal path of an operation, whatever ended it: the generation dies
  // first, then the child the key still owns is terminated, then the run
  // leaves the table and a download scratch file is removed. The handle has
  // to be gone before the child is stopped, because cancelling a child
  // reports its terminal transition synchronously.
  //
  // Every retirement names its reason, because "the request finished" and
  // "the request was replaced" are the same silence from outside and only
  // one of them is a user action that went nowhere. The reason is handed to
  // the child's cancel, so a retired chain reports which of the two ended it.
  function _retire(key, reason) {
    RequestGate.invalidateScope(root._gateScope, key)
    const run = root._runs[key]
    if (run === undefined) return false
    const job = run.job
    const temp = run.temp
    root._runs = EntryMap.withoutEntry(root._runs, key)
    JobResult.stopJob(job, reason)
    if (temp !== "") root._cleanupPath(temp)
    return true
  }

  function _live(record) {
    return record !== null && record !== undefined && RequestGate.current(record.handle)
  }

  // Every child is a registry-owned job: exactly one terminal transition, the
  // output in the result, and a deadline that terminates the child instead of
  // leaving it parented. A command the contract refuses, or one the registry
  // cannot build, never spawns and reports through the same callback as a
  // nonzero exit, so a refusal is a failure rather than a silent no-op.
  function _spawn(record, spec, timeoutMs, onResult) {
    if (spec === null || spec === undefined || spec.ok !== true) {
      onResult(null)
      return false
    }
    let job = null
    try {
      job = ProcessRegistry.start(spec, root._gateScope + ":" + record.key, {
        timeoutMs: timeoutMs,
        onFinished: onResult,
        onFailed: () => onResult(null)
      })
    } catch (ignored) {
      job = null
    }
    if (job === null) {
      onResult(null)
      return false
    }
    // The refusal callback above can settle the operation synchronously, so
    // currency is re-read before the job is recorded as owned.
    if (!root._live(record)) {
      JobResult.stopJob(job, "stale")
      return false
    }
    const run = root._runs[record.key]
    if (run === undefined) {
      JobResult.stopJob(job, "stale")
      return false
    }
    run.job = job
    return true
  }

  // One child of a chain: the previous child is released first, so a key owns
  // at most one live process and _retire has exactly one thing to terminate.
  function _runChild(record, spec, timeoutMs, onResult) {
    if (!root._live(record)) return
    const run = root._runs[record.key]
    if (run === undefined) return
    run.job = null
    root._spawn(record, spec, timeoutMs, onResult)
  }

  // A recorded pointer is either state-relative or absolute. Only the
  // relative form is a path this shell can judge: it must resolve below
  // $VIBRANIUM_STATE with no parent escape. An absolute pointer is used
  // verbatim by the file format, and no lexical pass can prove containment
  // for it or for a symlink inside the state tree, so the check covers
  // exactly the case it can prove and reports the rest as unverified.
  function resolvePath(p) {
    if (!p) return ""
    if (p.length && p[0] === "/") return p
    const verdict = QSCommon.PathPolicy.check(Paths.vibraniumState, p, { allowLeaf: true, mode: "read" })
    return verdict.ok === true ? String(verdict.path) : ""
  }

  // Destination leaf of a copy or a download. The candidate is one segment,
  // so the policy can prove that it stays a plain name below its directory
  // and cannot climb out with `..`; "." and ".." are refused outright. The
  // resolved path is returned instead of a joined string so a caller can
  // compare it with what it intended. Containment across a symlinked
  // directory, and the race between the check and the open, stay unverified:
  // QML has no no-follow filesystem primitive and the trusted path helper is
  // not part of the shell module.
  function _destOf(dir, leaf) {
    const verdict = QSCommon.PathPolicy.check(dir, leaf, {
      leafRelative: true,
      allowExisting: true,
      mode: "create"
    })
    return verdict.ok === true ? String(verdict.path) : ""
  }

  // Re-read $VIBRANIUM_STATE/theme.name; on change re-resolve the current.
  // Watch governor delivers the file text (or null if absent).
  function _onThemeNameChanged(text) {
    const t = (text !== undefined && text !== null ? String(text).trim() : "")
    // Fallback to direct read if Watch didn't provide text (e.g., initial call)
    let cur = t
    if (cur === "" && text === undefined) {
      // No text provided - try to read via Watch's last value or skip
      return
    }
    if (cur !== root.activeTheme) {
      root.activeTheme = cur
      // The publication adoption publishes the new theme's current when
      // its manifest lands. Reconciling here would repaint the previous
      // theme's published file for one turn, so only a publication
      // already naming this theme reconciles.
      if (root._pubMode && root._pubTheme !== cur) return
      root._reconcile()
    }
  }

  // Resolve Wallpaper.current for the active theme by painting the
  // published current. The daemon's pointer is already resolved and
  // present by construction (auto-pick included, daemon-side); painting
  // it is the whole job. An empty current paints the blank tint.
  function _reconcile() {
    if (root._pubCurrent !== "") root._publish(root._pubCurrent, StringUtils.basename(root._pubCurrent))
    else root._publish("", "")
  }

  // The one place `current` is assigned. Its callers are the publication
  // adoption, daemon step/set replies, and this reconcile: all of them
  // land on the daemon's committed pointer directly, because the pointer
  // is already correct and publishing it is the only job left here.
  //
  // `label` is the basename, not the path it was reached by.
  //
  // An empty `label` is a cleared wallpaper rather than an unresolvable one,
  // and the two pull opposite ways: nothing to publish leaves `current` alone,
  // while an active theme with no wallpaper takes it away. Only the second is
  // an event, and it is guarded on there being something to clear.
  function _publish(resolved, label) {
    if (label === "") {
      if (root.current === "") return
      root.current = ""
      return
    }
    // Recorded but not applied. The surface keeps whatever it had, so from
    // outside this is indistinguishable from the request never arriving -
    // and the two are the difference between "this theme names no wallpaper"
    // and "this theme names one the policy will not load".
    if (resolved === "") return
    // The request arrived, it resolved to the file already on screen, and
    // nothing moved. That is also the answer to "I replaced the image on
    // disk and the wallpaper did not change": nothing watches the image, so
    // `current` does not move. The refresh verb over IPC is the documented
    // way out, and it reaches exactly here.
    if (resolved === root.current) return
    root.current = resolved
  }

  function next() {
    if (root._quiesced) { Log.warn("wallpaper: writer is quiesced"); return }
    root._queueDaemonStep(1)
  }
  function prev() {
    if (root._quiesced) { Log.warn("wallpaper: writer is quiesced"); return }
    root._queueDaemonStep(-1)
  }

  // --- daemon step queue (vibranium wallpaper step) ---
  //
  // One step child at a time, queued explicitly: N presses advance N
  // images, in order, each against the
  // daemon's committed pointer. A 5s watchdog settles a child that never
  // reports (a missing binary), the same shape as Settings.qml's
  // transact watchdog. A step that fails changes nothing locally: the
  // next queued step still asks the daemon, whose pointer is the truth.
  property var _stepQueue: []
  property var _stepProc: null

  function _queueDaemonStep(delta) {
    if (root._quiesced) return
    if (root._closing) return
    root._stepQueue.push(delta)
    root._drainDaemonStep()
  }

  function _drainDaemonStep() {
    if (root._closing || root._stepProc !== null || root._stepQueue.length === 0) return
    const delta = root._stepQueue.shift()
    let proc = null
    try {
      proc = daemonStepComponent.createObject(root, {
        command: ["vibranium", "--json", "wallpaper", "step", delta > 0 ? "+1" : "-1"]
      })
    } catch (ignored) {
      proc = null
    }
    if (proc === null) {
      Log.warn("wallpaper: vibranium wallpaper step could not start")
      root._drainDaemonStep()
      return
    }
    root._stepProc = proc
    proc.exited.connect((code) => {
      if (root._stepProc !== proc) return
      const out = String(proc.stdout.text || "")
      root._stepProc = null
      daemonStepWatch.stop()
      try { proc.destroy() } catch (ignored) { }
      if (code !== 0) {
        Log.warn("wallpaper: vibranium wallpaper step failed (exit " + code + ")")
      } else {
        root._publishFromDaemonReply(out)
      }
      root._drainDaemonStep()
    })
    proc.running = true
    daemonStepWatch.restart()
  }

  function _daemonStepExpire() {
    const proc = root._stepProc
    if (proc === null) return
    root._stepProc = null
    try {
      proc.running = false
      proc.destroy()
    } catch (ignored) { }
    Log.warn("wallpaper: vibranium wallpaper step did not answer")
    root._drainDaemonStep()
  }

  // A daemon reply's result.current is the committed pointer; publishing
  // it paints now, and the manifest adoption that follows confirms the
  // same value idempotently.
  function _publishFromDaemonReply(text) {
    let reply = null
    const body = String(text || "").trim()
    if (body !== "") {
      try { reply = JSON.parse(body) } catch (ignored) { reply = null }
    }
    if (reply === null || typeof reply !== "object") return
    const result = reply.result !== null && typeof reply.result === "object" ? reply.result : reply
    const cur = typeof result.current === "string" ? result.current : ""
    if (cur !== "") {
      root._pubCurrent = cur
      root._publish(cur, StringUtils.basename(cur))
    }
  }

  // --- daemon publication adoption ---
  //
  // One manifest FileView (watchChanges) is the only publication edge:
  // on a revision change it reads wallpaper.pub.json through the
  // blockLoading loader and accepts it only when its revision equals the
  // manifest revision. A mismatch is a torn read in flight and is
  // dropped; the next manifest change retries. An absent manifest
  // stays silent (no publication to adopt yet).

  function _onManifestLoaded() {
    root._adoptFromManifest(pubManifest.text())
  }

  function _onManifestFailed(error) {
    root._pubPending = false
    root._pubForceAdopt = false
  }

  function _adoptFromManifest(manifestText) {
    let manifest = null
    try {
      manifest = JSON.parse(manifestText)
    } catch (ignored) {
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
    pubLoader.path = ""
    pubLoader.path = root._pubWallpaperPath
    if (root._pubLoadFailed) return
    let pub = null
    try {
      pub = JSON.parse(pubLoader.text())
    } catch (ignored) {
      return
    }
    if (pub === null || typeof pub !== "object") return
    // The torn-read gate: same revision = same values.
    if (pub.revision !== mrev) return
    root._applyWallpaperPublication(pub, mepoch)
  }

  function _applyWallpaperPublication(pub, epoch) {
    root._pubMode = true
    root._pubRevision = pub.revision
    root._pubEpoch = epoch !== "" ? epoch
      : (typeof pub.epoch === "string" ? pub.epoch : root._pubEpoch)
    const theme = typeof pub.theme === "string" ? pub.theme : ""
    root._pubTheme = theme
    root._pubCurrent = typeof pub.current === "string" ? pub.current : ""
    if (theme !== "" && theme !== root.activeTheme) {
      root.activeTheme = theme
    }
    if (root._pubCurrent !== "") {
      root._publish(root._pubCurrent, StringUtils.basename(root._pubCurrent))
    } else if (theme !== "") {
      root._publish("", "")
    }
    // HiddenWallpapers adopts the same publication's `hidden` through its
    // own manifest watcher; nothing to do here.
  }

  // --- migration quiesce ---
  //
  // quiesce retires in-flight set/drop operations and stops queued
  // daemon steps (a set half-run would otherwise commit or clean up
  // after the hash names the file), then refuses every new write.
  // Painting and publication adoption are reads and keep working.
  // HiddenWallpapers is quiesced alongside; its result rides the reply.
  // Idempotent.
  function quiesce() {
    if (!root._quiesced) {
      root._retire(root._setKey, "quiesced")
      root._retire(root._dropKey, "quiesced")
      root._stepQueue = []
      if (root._stepProc !== null) {
        try {
          root._stepProc.running = false
          root._stepProc.destroy()
        } catch (ignored) { }
        root._stepProc = null
      }
      root._quiesced = true
    }
    let hidden = null
    try { hidden = HiddenWallpapers.quiesce() } catch (e) { hidden = null }
    const d = root._quiesceData()
    d.hidden = hidden
    return d
  }

  function unquiesce() {
    root._quiesced = false
    try { HiddenWallpapers.unquiesce() } catch (e) { }
    return root._quiesceData()
  }

  function _quiesceData() {
    let sha = null
    try {
      root._quiesceLoadFailed = false
      quiesceReader.path = ""
      quiesceReader.path = Paths.wallpaperStateJson
      quiesceReader.waitForJob()
      if (!root._quiesceLoadFailed) sha = root._sha256(quiesceReader.text())
    } catch (e) { sha = null }
    return {
      quiesced: root._quiesced,
      file: "wallpaper.json",
      path: Paths.wallpaperStateJson,
      sha256: sha,
      pubMode: root._pubMode,
      revision: root._pubRevision,
      current: root.current
    }
  }

  // Parked reader for the quiesce hash, same shape as pubLoader; a
  // missing file reads as absent (sha256 null), tracked out of band.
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

  // wallpaper.refresh in daemon mode: re-read the publication.
  function _reloadPublication() {
    root._pubForceAdopt = true
    pubManifest.reload()
    try {
      root._adoptFromManifest(pubManifest.text())
    } catch (ignored) { }
  }

  // Set an arbitrary image (Thunar / vb-shell / picker). External images are
  // copied into the user-themes dir and the state dir; files already living
  // there are recorded in place (no self-copies).
  function set(path) {
    if (root._quiesced) return "error: writer quiesced"
    const raw = (path || "").trim()
    if (!raw) return "error: no path"
    if (!raw.startsWith("/")) return root._resolveArg(raw)
    return root._setAbs(raw)
  }

  // A relative argument is resolved by one realpath child and fed back
  // through the absolute path. The probe records the argument it was issued
  // for, so its output can only ever be applied to that argument, and a
  // replaced probe contributes nothing at all.
  function _resolveArg(raw) {
    const record = root._open(root._resolveKey, { src: raw })
    if (record === null) return "error: busy"
    root._runChild(record, CommandSpec.argv(["realpath", "--", raw]),
      root._probeTimeoutMs, (result) => root._onResolveDone(record, result))
    return "ok"
  }

  function _onResolveDone(record, result) {
    if (!root._live(record)) return
    const abs = JobResult.succeeded(result) ? String(result.stdout || "").trim() : ""
    root._retire(record.key, "resolved")
    // A relative argument that will not resolve: a path that is not there,
    // or one the shell may not read. Nothing is published and the caller
    // is told nothing, so the refusal is silent by design.
    if (abs === "" || abs[0] !== "/") return
    root._setAbs(abs)
  }

  function _setAbs(src, temp, origin, destBase) {
    // A remote download names its destination deterministically (see
    // _handleHttpUrl): the scratch file carries a timestamped leaf, but the
    // recorded basename is the stable one, so dropping one URL twice
    // overwrites one file instead of cluttering backgrounds/ with copies.
    const base = (typeof destBase === "string" && destBase !== "") ? destBase : StringUtils.basename(src)
    const ext = base.slice(base.lastIndexOf(".") + 1).toLowerCase()
    if (!root._imageExts[ext]) return "error: unsupported format: ." + ext
    const theme = root.activeTheme
    if (theme === "") return "error: no active theme"
    return root._beginSet(theme, base, src,
      temp === undefined ? "" : temp, origin === undefined ? "set" : origin)
  }

  // One set operation: an immutable record of the theme, the basename
  // it will record, the source the daemon imports from, and the scratch
  // file it owns. A second set retires this one instead of overwriting
  // a shared slot, so a running set can never commit another image's
  // arguments.
  function _beginSet(theme, base, src, temp, origin) {
    if (root._quiesced) return "error: writer quiesced"
    return root._beginDaemonSet(theme, base, src, temp, origin)
  }

  // The daemon set: one set record and generation, one child.
  // `vibranium wallpaper set` imports an outside image into the user
  // backgrounds and commits the pointer; the record's scratch file (a
  // download) is cleaned up by the retire either way, after the daemon
  // has read it. A second set supersedes this one.
  function _beginDaemonSet(theme, base, src, temp, origin) {
    const record = root._open(root._setKey, {
      theme: theme,
      base: base,
      src: src,
      temp: temp,
      origin: origin
    })
    if (record === null) return "error: busy"
    root._runChild(record, CommandSpec.argv(["vibranium", "--json", "wallpaper", "set", src]),
      root._copyTimeoutMs, (result) => root._onDaemonSetDone(record, result))
    return "ok"
  }

  function _onDaemonSetDone(record, result) {
    if (!root._live(record)) return
    const ok = JobResult.succeeded(result)
    const out = ok ? String(result.stdout || "") : ""
    root._retire(record.key, ok ? "committed" : "daemon_failed")
    if (!ok) {
      root._notify(record.origin === "drop" ? "Drop failed: wallpaper set failed" : "Wallpaper set failed: vibranium refused the image", true)
      return
    }
    root._publishFromDaemonReply(out)
  }

  // ---- drag-and-drop handling ----
  // Hover acceptance is pre-filtered by _dropIsSupported (shared by
  // both DropAreas); the checks below stay authoritative at drop time.
  readonly property int maxDropBytes: 52428800

  // A drop owns a scratch file, a download, a mime probe and a copy, so a
  // second one is refused explicitly instead of racing the first. The busy
  // test reads the live operations themselves, which cannot disagree with
  // the operations the way a separate "in progress" flag can.
  function _busy() {
    return root._runs[root._dropKey] !== undefined || root._runs[root._setKey] !== undefined
  }

  function _notify(msg, isError) {
    // A stateless one-shot: Exec owns the child and destroys it on exit, and
    // no callback reads state back, so there is nothing here to gate.
    Exec.notify("Desktop Background", msg, {
      replaceId: 1,
      urgency: isError ? "critical" : undefined
    })
  }

  // One toast per refused or failed drop, from one call site. `message` is the
  // wording the user reads and is passed through verbatim.
  //
  // A drop that was refused and a drop that was accepted and then failed read
  // the same to the user: both did nothing. The toast is transient, so it may
  // name more of the dropped input than anything that persists.
  function _dropFail(message) {
    root._notify("Drop failed: " + message, true)
  }

  // Hover-time acceptance test shared by every drop target (the two
  // DropAreas here, the picker's preview, and both halves of the bar).
  // The rule is "exactly one image", not "exactly one entry", and it lives
  // in DropPayload so all five surfaces agree: a payload the hover accepts
  // is a payload handleDroppedUri can act on, so a drag never lights up and
  // is then refused as a multi-file drag. A browser drag of an image inside a
  // link offers the image and the page holding it, and that is one image.
  function _dropIsSupported(drag) {
    return DropPayload.supported(drag)
  }

  // The single uri a payload carries, or "" when it does not resolve. The
  // drop targets read this instead of parsing the payload themselves, which
  // is what let the bar and the desktop drift apart.
  function _droppedUri(drop) {
    const verdict = DropPayload.resolve(drop)
    return verdict.ok === true ? String(verdict.uri) : ""
  }

  // Short deterministic hash of a remote URL, so a repeated drop of one URL
  // lands on one destination file instead of a timestamped new one. FNV-1a
  // over the URL string, 8 hex digits: enough to keep two hosts serving one
  // basename apart while the same URL always hashes the same.
  function _hash8(s) {
    let h = 0x811c9dc5
    const t = String(s || "")
    for (let i = 0; i < t.length; i++) {
      h ^= t.charCodeAt(i)
      h = (h * 0x01000193) >>> 0
    }
    return ("0000000" + h.toString(16)).slice(-8)
  }

  // The one entry point for a drag, whatever delivered it: the desktop's own
  // DropArea, the bar's forward through DesktopActions, and the `drop` IPC
  // verb. Every refusal below is a toast, because a refused drag leaves
  // nothing behind - no pointer, no file, no state change - and a toast that
  // has already faded is the only record the user had of it.
  function handleDroppedUri(rawUri) {
    // A drop that arrives while the wallpaper is off is a no-op and stays one:
    // the desktop's DropArea is gated on the same flag, so this is reachable
    // only over IPC or from the bar, and a toast here would be a new
    // user-visible behavior for something that did nothing.
    if (!root.enabled) return
    if (root._quiesced) {
      root._dropFail("writer quiesced")
      return
    }
    if (root._busy()) {
      root._dropFail("another drop in progress")
      return
    }
    const uri = String(rawUri || "").trim()
    if (uri === "") {
      root._dropFail("empty uri")
      return
    }
    if (uri.indexOf("\n") >= 0 || uri.indexOf("\r") >= 0) {
      const parts = uri.split(/[\r\n]+/).filter(function(l) { return l.trim() !== "" && l.trim()[0] !== "#" })
      if (parts.length !== 1) {
        root._dropFail("drop only one image at a time")
        return
      }
      root.handleDroppedUri(parts[0])
      return
    }
    if (uri.startsWith("file://") || uri.startsWith("/")) {
      let path = uri
      if (uri.startsWith("file://")) path = DropPayload.decodeFileUri(uri)
      if (!path.startsWith("/")) {
        root._dropFail("only absolute paths supported")
        return
      }
      if (!ImageExts.ok(path)) {
        root._dropFail("unsupported format")
        return
      }
      if (root.activeTheme === "") {
        root._dropFail("no active theme")
        return
      }
      root._beginLocalDrop(path)
      return
    }
    if (uri.startsWith("http://")) {
      root._dropFail("https:// URLs only")
      return
    }
    if (DropPayload.isHttpsUrl(uri)) {
      root._handleHttpUrl(uri)
      return
    }
    // The toast keeps the fragment the user dropped, because it is the only
    // thing that tells them which drag was wrong. A URI is unbounded user
    // input and can hold a signed token, so it is truncated here and not
    // carried anywhere else.
    root._dropFail("unsupported uri: " + uri.slice(0, 80))
  }

  // A local payload is stat-ed before anything is copied: a directory, a
  // dangling symlink, an oversized file and an empty file are all refused
  // before a child writes to either destination.
  function _beginLocalDrop(path) {
    const record = root._open(root._dropKey, { origin: "local", src: path, temp: "" })
    if (record === null) return
    root._runStat(record, path)
  }

  function _runStat(record, path) {
    root._runChild(record, CommandSpec.argv(["stat", "-c", "%F:%s", "--", path]),
      root._probeTimeoutMs, (result) => root._onDropStat(record, result))
  }

  function _onDropStat(record, result) {
    if (!root._live(record)) return
    const isTemp = record.temp !== ""
    if (!JobResult.succeeded(result)) {
      // The dropped file is not there, or could not be read.
      root._retire(record.key, "stat_failed")
      root._dropFail("file not found")
      return
    }
    const raw = String(result.stdout || "").trim()
    const sep = raw.lastIndexOf(":")
    const kind = sep >= 0 ? raw.slice(0, sep) : ""
    const sizeStr = sep >= 0 ? raw.slice(sep + 1) : "0"
    const size = parseInt(sizeStr, 10)
    // Every refusal below retires first, so the scratch file of a download is
    // removed here instead of at the next unrelated drop.
    if (kind.indexOf("regular") !== 0) {
      root._retire(record.key, "not_regular")
      root._dropFail("not a regular file")
      return
    }
    if (isNaN(size) || size > root.maxDropBytes) {
      root._retire(record.key, "too_large")
      root._dropFail("file too large (" + sizeStr + " bytes)")
      return
    }
    if (size === 0) {
      root._retire(record.key, "empty")
      root._dropFail("empty file")
      return
    }
    if (!isTemp) {
      root._retire(record.key, "local_accepted")
      // The kind of the drop and nothing about the path. A dropped local path
      // is the user's own filesystem, and the URL arm below is stricter still.
      Log.info("dropped wallpaper (file)")
      // The size the stat answered with, and the one measurement this arm took.
      // The three refusals above print it in a toast and nothing here kept it,
      // so a wallpaper that decodes oddly or shows as a flat color - usually
      // a few kilobytes - has no other record of how big the file was. The
      // parsed number rather than the stat line, which is the child's own
      // formatting and would want summarising to stay bounded.
      Log.debug("dropped wallpaper (file): " + size + " bytes")
      // The origin is forwarded so a local drop is distinguishable from a
      // picker pick. Nothing else reads it on this path: the copy-failure
      // notify tests for "drop" specifically, and "local" is not it, so their
      // wording is unchanged.
      const res = root._setAbs(record.src, "", record.origin)
      if (typeof res === "string" && res.startsWith("error:")) {
        // The adoption the line above announced was refused a moment later,
        // and the reason reached a toast and nowhere else. Without this the
        // pair reads as a wallpaper that changed and did not, which is the
        // one way this file can overstate what it did. The verdict prefix is
        // dropped because `refused as` already says it, and because leaving a
        // level word inside the text of a record is the one thing that reads
        // as a level word; the test above it is what makes the cut exact.
        // Bounded because what is left carries the dropped file's extension.
        const d = Log.at()
        if (d.allows("debug")) {
          d.debug("dropped wallpaper (file): refused as "
            + Log.summarize(res.slice("error: ".length)))
        }
        root._notify("Drop failed: " + res, true)
      }
      return
    }
    root._runMime(record, record.temp)
  }

  function _runMime(record, path) {
    root._runChild(record, CommandSpec.argv(["file", "--mime-type", "-b", "--", path]),
      root._probeTimeoutMs, (result) => root._onDropMime(record, result))
  }

  // A remote payload is downloaded into the cache dir, never in place: the
  // scratch file is a destination built from remote data, so its leaf has to
  // be one inert segment under that directory before curl is told to write
  // it, and the resolved path has to be exactly the one intended. The scheme
  // and the authority are settled before any of that: the destination is
  // lexical only, and containment across a symlinked cache directory and the
  // race between the check and the write stay unverified.
  function _handleHttpUrl(url) {
    if (url.length > 2048 || url.indexOf(" ") >= 0) {
      root._dropFail("invalid URL")
      return
    }
    if (DropPayload.hasCredentials(url)) {
      // The userinfo separator is the whole reason; the authority itself is
      // not named, because a host is the only part of it that would help
      // and the credentials are the part that must not be shown.
      root._dropFail("URL carries credentials")
      return
    }
    if (root.activeTheme === "") {
      root._dropFail("no active theme")
      return
    }
    let base = StringUtils.basename(url.split("?")[0].split("#")[0])
    try { base = decodeURIComponent(base) } catch (e) {}
    if (base !== "") base = StringUtils.sanitizeSegment(base)
    let ext = StringUtils.extname(base)
    const named = root._imageExts[ext] === true
    // The recorded basename is stable per URL: the same drop twice lands on
    // the same file and overwrites it instead of minting a new timestamped
    // copy on every drop. The hash keeps two different URLs sharing one
    // basename apart.
    let finalBase = ""
    if (!named) {
      ext = "jpg"
      finalBase = "dropped-" + root._hash8(url) + "." + ext
      base = "dropped-" + Date.now() + "." + ext
    } else {
      if (base.length > 120) base = base.slice(0, 120)
      const stem = StringUtils.stem(base)
      const stemCut = stem.length > 80 ? stem.slice(0, 80) : stem
      finalBase = stemCut + "-" + root._hash8(url) + "." + ext
      if (finalBase.length > 120) finalBase = finalBase.slice(0, 120)
    }
    const tmpDir = Paths.vibraniumCache !== "" ? Paths.vibraniumCache : "/tmp"
    const tmp = tmpDir + "/wallpaper-drop-" + Date.now() + "-" + Math.floor(Math.random() * 10000) + "-" + base
    if (root._destOf(tmpDir, tmp.slice(tmpDir.length + 1)) !== tmp) {
      root._dropFail("unsafe cache path")
      return
    }
    const record = root._open(root._dropKey, { origin: "http", src: tmp, url: url, temp: tmp, finalBase: finalBase })
    if (record === null) return
    root._runChild(record, CommandSpec.argv(["mkdir", "-p", tmpDir]), root._probeTimeoutMs,
      (result) => root._onDropMkdir(record, result))
  }

  function _onDropMkdir(record, result) {
    if (!root._live(record)) return
    if (!JobResult.succeeded(result)) {
      root._retire(record.key, "mkdir_failed")
      root._dropFail("cannot create cache dir")
      return
    }
    // Redirects are capped, the response size is capped, and --fail turns an
    // HTTP error into a nonzero exit so an error page is never mistaken for
    // an image. The URL travels as an argument after `--`, never as source.
    //
    // A dropped URL is the one input here that can carry a secret - a signed
    // link is a bearer token - and it is refused when it carries userinfo
    // precisely because it can.
    root._runChild(record, CommandSpec.argv(["curl", "--location", "--max-redirs", "3",
      "--connect-timeout", "10", "--max-time", "30", "--max-filesize", String(root.maxDropBytes),
      "--fail", "--silent", "--show-error", "--output", record.temp, "--", record.url]),
      root._curlTimeoutMs, (result) => root._onDropCurl(record, result))
  }

  function _onDropCurl(record, result) {
    if (!root._live(record)) return
    if (!JobResult.succeeded(result)) {
      const err = result === null ? "download failed"
        : (String(result.stderr || "").trim() || "download failed")
      root._retire(record.key, "download_failed")
      // The toast carries curl's own words, truncated, because that is the only
      // copy of them the user gets: a 404, a refused TLS handshake and a
      // truncated response are three different faults and curl names each of
      // them.
      root._notify("Drop failed: " + err.slice(0, 120), true)
      return
    }
    root._runStat(record, record.temp)
  }

  // The extension is the only gate a download has left, so the content type
  // decides: a page of HTML named.png is refused before it is copied into
  // either background directory.
  function _onDropMime(record, result) {
    if (!root._live(record)) return
    const mime = JobResult.succeeded(result) ? String(result.stdout || "").trim() : ""
    if (mime === "") {
      root._retire(record.key, "mime_unknown")
      root._dropFail("cannot detect file type")
      return
    }
    if (!mime.startsWith("image/")) {
      root._retire(record.key, "not_an_image")
      // The content type is named in the toast because it is the whole
      // answer: `text/html` named `.png` is the case this branch exists for.
      root._dropFail("not an image (" + mime + ")")
      return
    }
    // A dropped URL is a bearer token the moment it is signed, so neither the
    // URL nor the host is named here - only that a URL became the wallpaper.
    Log.info("dropped wallpaper (url)")
    // The content type that cleared the last gate a download has. It is the
    // whole answer to "why did that link become the wallpaper" - the toast
    // above names every rejected content type and nothing named the accepted
    // one - and it is stdout from a child, so it is bounded rather than
    // printed at whatever length the file chose to answer with.
    const d = Log.at()
    if (d.allows("debug")) {
      d.debug("dropped wallpaper (url): accepted as " + Log.summarize(mime))
    }
    // The download becomes the source of a set operation, so ownership of
    // the scratch file moves with it: a failed copy removes it, a commit
    // keeps it until the copy is done. The drop itself is closed first, so
    // the two generations never overlap on the same work. The recorded
    // basename is the stable per-URL one, not the timestamped scratch leaf,
    // so a repeated drop overwrites its own file.
    const temp = record.temp
    const run = root._runs[record.key]
    if (run !== undefined) run.temp = ""
    root._retire(record.key, "drop_accepted")
    const res = root._setAbs(record.src, temp, "drop",
      typeof record.finalBase === "string" ? record.finalBase : "")
    if (typeof res === "string" && res.startsWith("error:")) {
      // The same refusal the local arm reports, and the same two reasons to
      // report it: the set is the last gate before the copy, so an adoption
      // the line above announced can still end with the wallpaper unchanged
      // and a scratch file removed, and the verdict prefix is dropped because
      // `refused as` already says it.
      const refused = Log.at()
      if (refused.allows("debug")) {
        refused.debug("dropped wallpaper (url): refused as "
          + Log.summarize(res.slice("error: ".length)))
      }
      root._notify("Drop failed: " + res, true)
      // No set operation took the file, so nothing else will remove it.
      root._cleanupPath(temp)
    } else {
      root._notify("Wallpaper set from download", false)
    }
  }

  function _cleanupPath(p) {
    if (!p) return
    // Only ever a scratch file this module built under the cache dir, and the
    // name reached rm as an argument, never as shell source. A teardown
    // callback can reach this after the singletons that own children start
    // going away, so nothing is spawned then: the file is in a disposable
    // cache dir and a later drop reuses a fresh name anyway.
    if (root._closing) return
    Exec.run(["rm", "-f", "--", p])
  }

  // Re-read palette and re-resolve the current pointer (on boot & IPC poke).
  function refreshBackground() {
    Theme.reloadPalette()
    // Ask the daemon to reconcile: its auto-pick commits
    // inventory[0] when the pointer is missing or stale, and the reply
    // plus the following publication paint the result.
    root._reloadPublication()
    root._daemonGet()
  }

  property var _getProc: null

  function _daemonGet() {
    if (root._closing || root._getProc !== null) return
    let proc = null
    try {
      proc = daemonStepComponent.createObject(root, {
        command: ["vibranium", "--json", "wallpaper", "get", "--reconcile"]
      })
    } catch (ignored) {
      proc = null
    }
    if (proc === null) return
    root._getProc = proc
    proc.exited.connect((code) => {
      if (root._getProc !== proc) return
      const out = String(proc.stdout.text || "")
      root._getProc = null
      daemonGetWatch.stop()
      try { proc.destroy() } catch (ignored) { }
      if (code === 0) root._publishFromDaemonReply(out)
    })
    proc.running = true
    daemonGetWatch.restart()
  }

  function _daemonGetExpire() {
    const proc = root._getProc
    if (proc === null) return
    root._getProc = null
    try {
      proc.running = false
      proc.destroy()
    } catch (ignored) { }
  }

  function refresh() {
    root.refreshBackground()
  }

  // Watch governor for themeNameFile (trio)
  property var _themeWatchUnsub: null

  // Set by the destruction handler, so a late callback cannot create a child
  // under a singleton that is already being torn down.
  property bool _closing: false

  // Teardown: every live operation loses its generation and every child it
  // still owns is terminated and its job object destroyed, so a callback
  // arriving during engine teardown finds a stale handle and returns instead
  // of writing to a half torn down service. A job is destroyed here rather
  // than left to the registry's deferred dispose, which may never run while
  // the engine takes the tree down.
  function _shutdown() {
    root._closing = true
    // The daemon step/get children are owned here too: stop them so no
    // callback creates work under a singleton being torn down.
    if (root._stepProc !== null) {
      try {
        root._stepProc.running = false
        root._stepProc.destroy()
      } catch (ignored) { }
      root._stepProc = null
    }
    if (root._getProc !== null) {
      try {
        root._getProc.running = false
        root._getProc.destroy()
      } catch (ignored) { }
      root._getProc = null
    }
    root._stepQueue = []
    const keys = Object.keys(root._runs)
    for (let i = 0; i < keys.length; i++) {
      RequestGate.invalidateScope(root._gateScope, keys[i])
      const run = root._runs[keys[i]]
      if (run === undefined || run.job === null || run.job === undefined) continue
      const job = run.job
      JobResult.stopJob(job, "destroyed")
      try {
        job.destroy()
      } catch (ignored) {
        continue
      }
    }
    root._runs = ({})
  }

  Component.onCompleted: {
    IpcRouter.register("wallpaper", root, {
      "wallpaper.refresh": function () { return ipc.refresh() },
      "wallpaper.next": function () { return ipc.next() },
      "wallpaper.prev": function () { return ipc.prev() },
      "wallpaper.set": function (a) { return ipc.set(a.path) },
      "wallpaper.get": function () { return ipc.get() },
      "wallpaper.drop": function (a) { return ipc.drop(a.uri) },
      "wallpaper.status": function () { return ipc.status() },
      "wallpaper.ping": function () { return ipc.ping() },
      "wallpaper.quiesce": function () { return ipc.quiesce() },
      "wallpaper.unquiesce": function () { return ipc.unquiesce() }
    })
    Registry.offer("wallpaper", {
      title: "Wallpaper",
      description: "Manage the desktop wallpaper",
      verbNames: [
        "drop",
        "get",
        "next",
        "prev",
        "refresh",
        "set",
        "status",
        "help",
        "ping",
        "quiesce",
        "unquiesce",
      ]
    })
    // The singleton's own start, before the first reconcile: the reconcile
    // that follows reads the theme pointer, and until the settings land
    // `enabled` is false by construction.
    root.refreshBackground()
    root._themeWatchUnsub = Watch.subscribe(Paths.themeNameFile, (text) => {
      root._onThemeNameChanged(text)
    })
  }
  Component.onDestruction: {
    IpcRouter.unregister("wallpaper", root)
    if (root._themeWatchUnsub) root._themeWatchUnsub()
    Registry.unregister("wallpaper")
    root._shutdown()
  }

  Variants {
    model: Ui.validScreens
    delegate: WallpaperView {
      required property ShellScreen modelData
      screen: modelData
    }
  }

  // The publication edge: one watched manifest gates
  // every adoption. A missing manifest stays silent (no publication to
  // adopt yet), and the watcher fires again when the file appears.
  FileView {
    id: pubManifest

    path: root._pubManifestPath
    watchChanges: true
    printErrors: false
    onFileChanged: pubManifest.reload()
    onLoaded: root._onManifestLoaded()
    onLoadFailed: (error) => root._onManifestFailed(error)
  }

  // Parked blockLoading reader for wallpaper.pub.json, loaded fresh on
  // each adoption pass - see _adoptFromManifest for the revision gate.
  FileView {
    id: pubLoader

    blockLoading: true
    printErrors: false
    onLoadFailed: (error) => { root._pubLoadFailed = true }
  }

  Component {
    id: daemonStepComponent
    Process {
      stdout: StdioCollector {}
      stderr: StdioCollector {}
    }
  }

  // The daemon step/get watchdogs mirror Settings.qml's transact
  // watchdog: a missing vibranium binary never reports an exit, so a
  // deadline is the only settlement.
  Timer {
    id: daemonStepWatch
    interval: 5000
    repeat: false
    onTriggered: root._daemonStepExpire()
  }

  Timer {
    id: daemonGetWatch
    interval: 5000
    repeat: false
    onTriggered: root._daemonGetExpire()
  }

  IpcHandler {
    id: ipc
    target: "wallpaper"
    function help(command: string): string {
      return UnitIpc.help("wallpaper", "Wallpaper", "Manage the desktop wallpaper", [
        { name: "drop", help: "(uri) set wallpaper from a drag URI" },
        { name: "get", help: "current wallpaper path" },
        { name: "next", help: "next wallpaper" },
        { name: "prev", help: "previous wallpaper" },
        { name: "refresh", help: "re-scan" },
        { name: "set", help: "(path) set the wallpaper" },
        { name: "quiesce", help: "flush, then refuse writes (migration)" },
        { name: "unquiesce", help: "accept writes again (migration rollback)" },
      ], command)
    }
    function status(): string {
      return JSON.stringify({
        unit: "wallpaper",
        healthy: true,
        enabled: Settings.wallpaperEnabled,
        ready: Settings.ready,
        switching: root.switching,
        quiesced: root._quiesced,
        path: root.current
      })
    }
    function ping(): string { return "pong" }

    function refresh(): string {
      root.refresh()
      return "ok"
    }

    function next(): string {
      if (root.switching) return "error: switching"
      root.next()
      return "ok"
    }
    function prev(): string {
      if (root.switching) return "error: switching"
      root.prev()
      return "ok"
    }
    function set(path: string): string { return root.set(path) }
    function get(): string { return root.current }
    function drop(uri: string): string { root.handleDroppedUri(uri); return "ok" }
    function quiesce(): string { return JSON.stringify(root.quiesce()) }
    function unquiesce(): string { return JSON.stringify(root.unquiesce()) }
  }
}
