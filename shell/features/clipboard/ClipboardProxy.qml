pragma Singleton
pragma ComponentBehavior: Bound

// qmllint disable signal-handler-parameters duplicated-name
import QtQml
import QtQuick
import Quickshell
import Quickshell.Io
import qs.common
import "ClipboardLib.js" as CL
import "../../common/text/IpcCatalog.js" as Catalog
import "../../common/process/PanelList.js" as PanelList
import Vibranium.Common.Core 1.0

// Clipboard proxy: the `clipboard` unit and panel-state owner. History
// and every probe of the files it names live in the vb-core-clipboard
// service; this object mirrors the service's row stream, forwards
// mutations and preview requests over the service socket, and owns the
// panel window state the QS overlay binds to. It runs no process.
Singleton {
  id: root

  property var boot: null
  readonly property string tag: "clipboard"
  property bool _ipcRegistered: false
  property bool _quiesced: false

  // Mirror of the service history (stored rows imported through
  // ClipboardLib.entryFromStored, pinned bucket first).
  property var history: []
  property int nextId: 1
  property int maxHistory: 20

  // --- panel state ---
  property string query: ""
  property string mode: "normal" // "normal" | "pinned" (@)
  // The list the panel opened with. Escape out of pinned view steps
  // back to it; a panel that opened in the pinned list closes instead.
  property string initialList: "normal"
  readonly property bool showPinned: root.mode === "pinned"
  property var filtered: []
  property int matchedCount: 0

  property bool visible: false
  readonly property bool open: root.visible
  property var _panels: []
  // Token for the exclusive-surface claim this open holds, released by
  // hidePanel() and by Component.onDestruction.
  property var _claimToken: null

  function _attachPanel(p) {
    root._panels = PanelList.attach(root._panels, p)
  }
  function _detachPanel(p) {
    root._panels = PanelList.detach(root._panels, p)
  }

  readonly property int totalCount: root.history.length
  readonly property int pinnedCount: {
    let c = 0
    for (let i = 0; i < root.history.length; i++)
      if (root.history[i].pinned) c++
    return c
  }
  readonly property int normalCount: root.history.length - root.pinnedCount

  // Unit hooks (generated FeaturesHandlers call these on this object).
  function resolve() { }
  function ready() { return root._ipcRegistered === true }

  function _recompute() {
    const list = CL.selectEntries(root.history, root.mode, root.query)
    root.filtered = list
    root.matchedCount = list.length
  }
  // React to the shell's 12/24-hour switch without a reboot: re-derive
  // every entry's timeStr so the displayed times follow the new format.
  Connections {
    target: TimeFormat
    function onUse12hChanged() { root._rebuildFromMirror(true) }
  }
  // --- open / close ---
  // IPC verbs are named open/close/toggle, but a readonly bool property
  // `open` exists on this singleton too (view bindings read it), and
  // the property shadows same-name methods at call sites. Everything
  // routes through uniquely-named internals.
  function showPanel() {
    if (root.visible) return
    root.query = ""
    root.mode = "normal"
    root.initialList = "normal"
    root.visible = true
    // Claimed once the panel is up, not before: the stored closer is
    // hidePanel, which refuses to run while `visible` is false.
    root._claimToken = SurfaceClaim.claim("clipboard", root.hidePanel, root)
    root._recompute()
  }
  function hidePanel() {
    if (!root.visible) return
    root.visible = false
    SurfaceClaim.release(root._claimToken)
    root._claimToken = null
  }
  // One guard for every path that can empty the list: an open panel
  // with nothing left to show closes itself.
  function _hideIfEmpty() {
    if (root.visible && root.filtered.length === 0) root.hidePanel()
  }
  function openPanel() { root.showPanel(); return true }
  function close() { root.hidePanel(); return true }
  function toggle() { root.visible ? root.hidePanel() : root.showPanel() }
  function showPinnedPanel() {
    root.showPanel()
    root.initialList = "pinned"
    if (!root.showPinned) root.enterPinned("")
  }

  // --- search / mode ---
  function submit(text) {
    const t = String(text || "")
    if (t.length > 0 && t.charAt(0) === "@") {
      root.mode = "pinned"
      root.query = t.substring(1).trimStart()
    } else if (root.mode === "pinned") {
      root.query = t
    } else {
      root.mode = "normal"
      root.query = t
    }
    root._recompute()
  }
  function enterPinned(payload) {
    root.mode = "pinned"
    root.query = String(payload || "").trim()
    root._recompute()
  }
  function exitPinned() {
    root.mode = "normal"
    root.query = ""
    root._recompute()
  }
  // Escape out of pinned view: step back to the list the panel opened
  // with, or close when that list was already pinned.
  function escapePinned() {
    if (root.initialList === "pinned") root.close()
    else root.exitPinned()
  }
  // Returns true when the escape was consumed by a state rollback;
  // the panel closes only on false.
  function clearQuery() {
    if (root.query !== "") {
      root.query = ""
      root._recompute()
      return true
    }
    if (root.mode === "pinned") {
      root.exitPinned()
      return true
    }
    return false
  }
  function stepBack() {
    if (root.query !== "") {
      root.query = ""
      root._recompute()
      return
    }
    if (root.mode === "pinned") root.exitPinned()
  }

  // --- stream mirror --------------------------------------------------
  // The service owns history AND every fact about the files a row names
  // (stat, folder walk, image size, git card, file previews): the proxy
  // only mirrors what the stream sends and runs no process. One
  // persistent socket to <runtimeDir>/clipboard.sock carries:
  //   -> sub <epoch> <rev> | activate/pin/delete/clear | probe | copy
  //   <- {"t":"ack"} per command, in order
  //   <- {"t":"sync"} row deltas: the full id order plus only the rows
  //      whose content changed since the revision this mirror holds
  //   <- {"t":"preview"} file preview for a probed row
  // Rows the frame does not carry are reused as already imported, so a
  // capture re-derives one entry, not the whole history.
  readonly property string _runtimeBase: {
    const override = Quickshell.env("VB_CLIPBOARD_RUNTIME_DIR")
    if (override !== "" && override !== null && override !== undefined) return override
    const rt = Paths.vibraniumRuntime
    if (rt !== "" && rt !== null && rt !== undefined) return rt
    const xdg = Quickshell.env("XDG_RUNTIME_DIR")
    return (xdg !== null && xdg !== "" ? xdg : "/tmp") + "/vibranium"
  }
  readonly property string _sockPath: root._runtimeBase + "/clipboard.sock"

  // Stream position: the service's per-process epoch and the last
  // revision applied. A different epoch (service restart) answers with
  // a full frame.
  property string _epoch: ""
  property int _rev: 0
  // id -> imported entry, and the service order, for delta application.
  property var _rowsById: ({})
  property var _order: []

  function _importEntry(o) {
    return CL.entryFromStored(o, root.nextId, "", TimeFormat.use12h,
      CL.decryptSecret, Date.now()).entry
  }

  function _applySync(f) {
    if (!f || !Array.isArray(f.order) || !Array.isArray(f.rows)) return
    const full = f.full === true
    const incoming = Object.create(null)
    for (let i = 0; i < f.rows.length; i++) {
      const o = f.rows[i]
      if (o && typeof o === "object" && typeof o.id === "number") incoming[o.id] = o
    }
    const next = Object.create(null)
    const hist = []
    let gap = false
    for (let i = 0; i < f.order.length; i++) {
      const id = f.order[i]
      let e = null
      if (incoming[id] !== undefined) e = root._importEntry(incoming[id])
      else if (!full) e = root._rowsById[id] || null
      if (e === null) { gap = true; continue }
      next[id] = e
      hist.push(e)
      if (id >= root.nextId) root.nextId = id + 1
    }
    root._rowsById = next
    root._order = f.order.slice()
    root._epoch = String(f.epoch || "")
    root._rev = typeof f.rev === "number" ? f.rev : 0
    root._prunePreviewData(next)
    root.history = hist
    root._recompute()
    // A delta naming a row this mirror never imported: ask for it all.
    if (gap) root._subscribe(true)
  }

  // History rebuilt from the mirror alone: drops optimistic edits the
  // service refused, and re-derives display text (time format change).
  function _rebuildFromMirror(rederive) {
    const next = Object.create(null)
    const hist = []
    for (let i = 0; i < root._order.length; i++) {
      let e = root._rowsById[root._order[i]]
      if (!e) continue
      if (rederive === true) e = CL.deriveEntry(Object.assign({}, e), TimeFormat.use12h)
      next[e.id] = e
      hist.push(e)
    }
    root._rowsById = next
    root.history = hist
    root._recompute()
  }

  function _prunePreviewData(live) {
    if (Object.keys(root.previewData).length === 0) return
    const pd = Object.assign({}, root.previewData)
    let dropped = false
    for (const key in pd) {
      if (live[Number(key)] === undefined) { delete pd[key]; dropped = true }
    }
    if (dropped) root.previewData = pd
  }

  // --- service socket ---------------------------------------------------
  // While the socket is down, mutation lines queue (bounded) and flush on
  // (re)connect after the subscription; the local mirror already applied
  // the change optimistically and the next sync settles it.

  property var _svcQueue: []
  property int _svcInFlight: 0
  readonly property bool _svcPending: root._svcInFlight > 0 || root._svcQueue.length > 0
  readonly property bool streaming: svcSocket.connected && root._epoch !== ""

  // --- service link verdict --------------------------------------------
  // Derived from real edges only: the socket's error code, its connect,
  // and the first sync frame after a subscription.
  //   connecting   - no verdict yet (or a reconnect in flight)
  //   ok           - a sync frame arrived on this connection
  //   down         - no socket node, or a stale one nobody listens on
  //   unreachable  - any other socket error (permissions, resources, ...)
  //   unresponsive - connected, but no sync within the watchdog window
  //   incompatible - the peer answers without stream frames (old service)
  property string serviceState: "connecting"
  property int serviceErrorCode: -1
  readonly property bool serviceAvailable: root.serviceState === "ok" || root.serviceState === "connecting"
  readonly property var serviceNotice: CL.serviceNotice(root.serviceState, root.serviceErrorCode)

  function _onSocketError(code) {
    const n = typeof code === "number" ? code : -1
    root.serviceErrorCode = n
    syncWatchdog.stop()
    // QLocalSocket: 0 ConnectionRefused (stale node, no listener),
    // 2 ServerNotFound (no node). 1 PeerClosed is a departure, not a
    // verdict: the reconnect that follows finds out which it was.
    if (n === 0 || n === 2) root.serviceState = "down"
    else if (n === 1) { if (root.serviceState === "ok") root.serviceState = "connecting" }
    else root.serviceState = "unreachable"
    reconnect.arm()
  }

  // Fallback for a peer that accepts the connection and never answers:
  // there is no edge for "nothing arrived", so a bounded wait stands in.
  Timer {
    id: syncWatchdog
    interval: 3000
    repeat: false
    onTriggered: if (svcSocket.connected && root.serviceState !== "ok") root.serviceState = "unresponsive"
  }

  Socket {
    id: svcSocket

    path: root._sockPath
    parser: SplitParser {
      onRead: (line) => root._onSvcFrame(line)
    }
    onConnectedChanged: {
      if (svcSocket.connected) {
        reconnect.interval = reconnect.minMs
        root._svcInFlight = 0
        if (root.serviceState !== "ok") root.serviceState = "connecting"
        syncWatchdog.restart()
        root._subscribe(false)
        root._flushSvcQueue()
      } else {
        root._svcInFlight = 0
        syncWatchdog.stop()
        if (root.serviceState === "ok") root.serviceState = "connecting"
        reconnect.arm()
      }
    }
    onError: (error) => root._onSocketError(error)
  }

  // Reconnect fallback: the service has no edge the shell can observe
  // when it (re)starts, so a dropped or refused socket retries with
  // exponential backoff. Any mutation also retries at once.
  Timer {
    id: reconnect
    readonly property int minMs: 250
    readonly property int maxMs: 10000
    interval: minMs
    repeat: false
    function arm() {
      if (!svcSocket.connected && !reconnect.running) reconnect.start()
    }
    onTriggered: {
      if (svcSocket.connected) return
      reconnect.interval = Math.min(reconnect.interval * 2, reconnect.maxMs)
      svcSocket.connected = true
    }
  }

  function _subscribe(full) {
    if (!svcSocket.connected) return
    const epoch = full === true || root._epoch === "" ? "-" : root._epoch
    const rev = full === true ? 0 : root._rev
    root._svcInFlight++
    svcSocket.write("sub " + epoch + " " + rev + "\n")
    svcSocket.flush()
  }

  function _onSvcFrame(line) {
    let f = null
    try { f = JSON.parse(String(line)) } catch (e) { f = null }
    if (f === null || typeof f !== "object") return
    if (f.t === "sync") {
      syncWatchdog.stop()
      root.serviceState = "ok"
      root.serviceErrorCode = -1
      root._applySync(f)
    }
    else if (f.t === "preview") root._onPreview(f)
    else {
      // Acks (and replies from a pre-stream service, which carry no t).
      if (root._svcInFlight > 0) root._svcInFlight--
      if (f.t !== "ack" && root.serviceState !== "ok") {
        syncWatchdog.stop()
        root.serviceState = "incompatible"
      }
      if (f.ok === false) root._rebuildFromMirror(false)
    }
  }

  function _svcSendLine(line) {
    if (svcSocket.connected) {
      root._svcInFlight++
      svcSocket.write(line + "\n")
      svcSocket.flush()
      return
    }
    if (root._svcQueue.length < 64)
      root._svcQueue = root._svcQueue.concat([line])
    svcSocket.connected = true
  }

  function _flushSvcQueue() {
    const queued = root._svcQueue
    root._svcQueue = []
    for (let i = 0; i < queued.length; i++)
      root._svcSendLine(queued[i])
  }

  // Mutation call sites (method, args) mapped to socket verbs.
  function _svcEnqueueCall(method, args) {
    if (method === "Activate") root._svcSendLine("activate " + String(args[0]))
    else if (method === "Pin") root._svcSendLine("pin " + String(args[0]) + " " + (String(args[1]) === "true" ? "1" : "0"))
    else if (method === "Delete") root._svcSendLine("delete " + String(args[0]))
    else if (method === "Clear") root._svcSendLine("clear " + String(args[0]))
  }

  // --- mutations (mirror first, service call durable) ----------------------

  property OptimisticSet optimistic: OptimisticSet {}

  function _indexOf(id, list) {
    return CL.indexOfId(list, id)
  }
  function findById(id) {
    return CL.entryById(root.history, id)
  }

  function togglePinAt(index) {
    const list = root.filtered
    if (index === null || index === undefined || index < 0 || index >= list.length) return false
    root.togglePin(list[index].id)
    return true
  }

  function togglePin(id, ipc) {
    if (root._quiesced) return
    const flipped = CL.togglePinned(root.history, id)
    if (flipped === null) return
    const wasPinned = flipped.wasPinned
    const slot = flipped.slot
    const h = flipped.history
    root.history = h
    root._recompute()
    // Counts and the slot only: an IPC caller must not turn a log line
    // into a MIME side channel, so the mime rides only the non-IPC line.
    if (slot >= 0) {
      if (wasPinned) {
        Log.info("unpinned entry " + slot + ", total pinned " + root.pinnedCount)
      } else if (ipc === true) {
        Log.info("pinned entry " + slot + ", total pinned " + root.pinnedCount)
      } else {
        Log.info("pinned entry " + slot + " (" + String(h[slot].mime) + "), total pinned " + root.pinnedCount)
      }
      const d = Log.at()
      if (ipc !== true && d.allows("debug")) {
        d.debug("entry " + slot + ": type " + String(h[slot].type)
          + ", " + Log.summarize(String(h[slot].mime))
          + ", " + root.totalCount + " of " + root.maxHistory + " rows")
      }
    }
    root._svcEnqueueCall("Pin", [String(id), !wasPinned ? "true" : "false"])
  }

  // Ids whose deletion came from IPC: their commit emits counts only.
  property var _ipcDeletes: null

  function requestDelete(id, ipc) {
    if (root._quiesced) return false
    if (root.optimistic.isPending(id)) return false
    const entry = root.findById(id)
    if (!entry) return false
    if (ipc === true) {
      if (!root._ipcDeletes) root._ipcDeletes = Object.create(null)
      root._ipcDeletes[id] = true
    }
    root.optimistic.mark(id)
    root.commitDelete(id)
    return true
  }

  function commitDelete(id) {
    if (!root.optimistic.isPending(id)) return
    const live = root.findById(id)
    if (live === null) { root.finishDelete(id); return }
    const sh = root.history.slice()
    const sidx = root._indexOf(id, sh)
    if (sidx < 0) { root.finishDelete(id); return }
    const gone = sh[sidx]
    root._svcEnqueueCall("Delete", [String(id)])
    sh.splice(sidx, 1)
    root.history = sh
    root._recompute()
    if (gone.pinned === true) {
      Log.info("cleared pinned entry " + sidx + ", total pinned " + root.pinnedCount)
    } else {
      Log.info("cleared entry " + sidx + ", total " + root.totalCount)
    }
    const d = Log.at()
    if (!(root._ipcDeletes && root._ipcDeletes[id]) && d.allows("debug")) {
      d.debug("cleared entry " + sidx + ": type " + String(gone.type)
        + ", " + (root.totalCount + 1) + " -> " + root.totalCount
        + " of " + root.maxHistory)
    }
    root.finishDelete(id)
    root._hideIfEmpty()
  }

  function finishDelete(id) {
    root.optimistic.confirm(id)
    if (root._ipcDeletes) {
      const next = Object.assign({}, root._ipcDeletes)
      delete next[id]
      root._ipcDeletes = next
    }
    // Selection repair belongs to the owning panel, after commit: it
    // releases the highlight pin taken before the write, gives the
    // tail-settle space back and clears the panel's delete-in-flight
    // state. Without this edge none of that runs and the claimed
    // trail space stays in the content height for good.
    for (let i = 0; i < root._panels.length; i++) {
      const p = root._panels[i]
      if (p && typeof p.onDeleteCommitted === "function") p.onDeleteCommitted(id)
    }
  }

  function clearAll() { root.clearBucket(false) }
  function clearBucket(pinned, quiet) {
    if (root._quiesced) return
    const parts = CL.bucketEntries(root.history, pinned)
    const removed = parts.removed
    const kept = parts.kept
    if (removed.length === 0) return
    root._svcEnqueueCall("Clear", [pinned ? "pinned" : "normal"])
    root.history = kept
    root._recompute()
    Log.info("cleared clipboard")
    const d = Log.at()
    if (quiet !== true && d.allows("debug")) {
      const tally = CL.clearTally(removed)
      d.debug("cleared clipboard: " + tally.count + " of "
        + (tally.count + kept.length) + " rows dropped (" + tally.shape + "), "
        + kept.length + " pinned kept, credential slots dropped " + tally.slots)
    }
    root._hideIfEmpty()
  }

  function activateAt(index) {
    const list = root.filtered
    if (index < 0 || index >= list.length) return
    const entry = list[index]
    // Enter copies the selected content back through the service instead of
    // opening a file/folder in its default app.
    root.copyEntry(entry)
    root.hidePanel()
  }

  function copyEntry(entry) {
    if (!entry) return false
    if (root._quiesced) return false
    const live = root.findById(entry.id)
    if (live === null) return false
    if (root.entryHasMissingFile(live)) return false
    root._svcEnqueueCall("Activate", [String(live.id)])
    return true
  }

  // A locally file-backed row with no remaining path has nothing to copy.
  function entryHasMissingFile(entry) {
    if (!entry || entry.unavailable === true) return true
    if (String(entry.type) === "image" && !entry.imageDataFile && !entry.imageFile) return true
    return false
  }

  // --- preview data hub ---------------------------------------------------
  // id -> {kind, ..., done, tag}. The service builds every payload; this
  // hub only routes the request and keeps the answer. `tag` is the
  // service's validator for the file it described: re-selecting a row
  // sends it back and an unchanged file answers `same` without a reread.
  property var previewData: ({})

  function _pdPut(id, payload) {
    const pd = Object.assign({}, root.previewData)
    pd[id] = payload
    root.previewData = pd
  }

  // Rows whose files the service looks at. Everything else previews from
  // the entry alone.
  function _onDisk(entry) {
    const t = String(entry.type || "")
    if (t === "image") return !entry.imageDataFile && entry.filePaths && entry.filePaths.length > 0
    return t === "file" || t === "folder" || t === "archive" || t === "files" || t === "folders"
  }

  function requestPreviewData(id, entry) {
    if (!entry || id === undefined || id < 0) return
    const have = root.previewData[id]
    if (!root._onDisk(entry)) {
      if (have === undefined) root._pdPut(id, { kind: "inline", done: true })
      return
    }
    // Only a single file waits on the service for its card; folders,
    // archives, selections and path images render from row fields the
    // probe refreshes through the stream.
    if (entry.type !== "file" && have === undefined) root._pdPut(id, { kind: "inline", done: true })
    const tag = have !== undefined && have.tag ? " " + have.tag : ""
    root._svcSendLine("probe " + id + tag)
  }

  function _pathForId(id) {
    const e = root._rowsById[id]
    return e && e.filePaths && e.filePaths.length === 1 ? String(e.filePaths[0]) : ""
  }

  function _onPreview(f) {
    const id = f.id
    if (typeof id !== "number" || root._rowsById[id] === undefined) return
    const have = root.previewData[id]
    if (f.same === true && have !== undefined) return
    const d = (f.data && typeof f.data === "object") ? f.data : { kind: "inline" }
    let payload = null
    if (d.kind === "textfile") payload = { kind: "textfile", content: String(d.content || ""), done: true }
    else if (d.kind === "binary") payload = { kind: "binary", done: true }
    else if (d.kind === "mediainfo") payload = d.mi && typeof d.mi === "object"
      ? { kind: "mediainfo", mi: d.mi, done: true }
      : { kind: "mediainfo", mi: null, done: true, summary: CL.buildMediaSummary(root._pathForId(id)) }
    else payload = { kind: "inline", done: true }
    // A probe that built no preview never downgrades a real one.
    if (payload.kind === "inline" && have !== undefined) return
    if (typeof f.tag === "string" && f.tag !== "") payload.tag = f.tag
    root._pdPut(id, payload)
  }

  // --- public text write (EmojiPicker bridge) -------------------------------
  // The glyph goes to the service, which stores it as a history row and
  // takes the selection with it: no wl-copy, no compositor round trip.
  // Percent-encoding keeps any text on one protocol line.
  function writePublicText(text) {
    const glyph = String(text === undefined || text === null ? "" : text)
    if (root._quiesced) return { v: 1, ok: false,
      error: { code: "busy", message: "clipboard is quiesced" } }
    let encoded = ""
    try { encoded = encodeURIComponent(glyph) } catch (e) { encoded = "" }
    if (encoded === "") return { v: 1, ok: false,
      error: { code: "invalid", message: "text is not copyable" } }
    root._svcSendLine("copy " + encoded)
    return { v: 1, ok: true, data: { glyph: glyph, state: "accepted" } }
  }

  // --- quiesce latch ---------------------------------------------------------
  // The proxy owns no history file: quiesce refuses new shell-side
  // mutations until unquiesced. The committed-state hash is null.

  function quiesce() {
    root._quiesced = true
    return root._quiesceData()
  }

  function unquiesce() {
    root._quiesced = false
    return root._quiesceData()
  }

  function ipcQuiesce(q) {
    const data = q ? root.quiesce() : root.unquiesce()
    return { v: 1, ok: true, data: data, format: { kind: "record" } }
  }

  function _quiesceData() {
    return {
      quiesced: root._quiesced,
      channel: "clipboard.sock",
      path: root._sockPath,
      sha256: null,
      clipboard: "service",
      pending: root._svcPending
    }
  }

  // --- public gateway implementation ---------------------------------------
  // Every projection goes through ClipboardLib's pure helpers, so the
  // same `{index,content}` shape is used in text and JSON, and no path,
  // MIME, id, secret handle or raw payload can reach a reply or a log line.

  function ipcWindow(verb) {
    if (verb === "open") root.showPanel()
    else if (verb === "close") root.hidePanel()
    else if (verb === "toggle") root.visible ? root.hidePanel() : root.showPanel()
    else if (verb === "pinned") root.showPinnedPanel()
    else if (verb === "togglePinned") root.visible ? root.hidePanel() : root.showPinnedPanel()
    return { v: 1, ok: true }
  }

  function ipcBucketList(pinned) {
    const bucket = CL.selectEntries(root.history, pinned ? "pinned" : "normal", "")
    return { v: 1, ok: true, data: CL.ipcProject(bucket) }
  }

  function ipcCurrentList() {
    if (!root.open) return { v: 1, ok: false,
      error: { code: "unavailable", message: "panel is closed" } }
    return { v: 1, ok: true, data: CL.ipcProject(root.filtered) }
  }

  // Resolve a strict snapshot position to a safe internal entry. A
  // protected row and a bad/out-of-range index are the SAME miss.
  function _ipcResolve(bucket, token) {
    const at = CL.ipcIndex(token)
    if (at === null) return null
    const list = CL.selectEntries(root.history, bucket ? "pinned" : "normal", "")
    if (at >= list.length) return null
    const entry = list[at]
    if (CL.isIpcProtected(entry)) return null
    return { index: at, entry: entry }
  }

  function _ipcMiss() {
    return { v: 1, ok: false, error: { code: "invalid-index", message: "invalid index" } }
  }

  function _ipcEmpty(pinned) {
    return { v: 1, ok: false, error: { code: "empty",
      message: pinned ? "Pinned list is empty. Ignoring." : "Clipboard list is empty. Ignoring." } }
  }

  function _ipcBucketSize(pinned) {
    return CL.selectEntries(root.history, pinned ? "pinned" : "normal", "").length
  }

  function ipcPin(token, pinned) {
    if (root._ipcBucketSize(pinned) === 0) return root._ipcEmpty(pinned)
    const row = root._ipcResolve(pinned, token)
    if (!row) return root._ipcMiss()
    root.togglePin(row.entry.id, true)
    return { v: 1, ok: true }
  }

  function ipcPurge(token, pinned) {
    if (root._ipcBucketSize(pinned) === 0) return root._ipcEmpty(pinned)
    const row = root._ipcResolve(pinned, token)
    if (!row) return root._ipcMiss()
    if (root.optimistic.isPending(row.entry.id)) return { v: 1, ok: false,
      error: { code: "busy", message: "entry is pending" } }
    if (!root.requestDelete(row.entry.id, true)) return { v: 1, ok: false,
      error: { code: "busy", message: "entry is pending" } }
    return { v: 1, ok: true }
  }

  // `select` indices come only from the current filter, never a raw bucket.
  function ipcSelect(token) {
    if (!root.open) return { v: 1, ok: false,
      error: { code: "unavailable", message: "panel is closed" } }
    if (root.filtered.length === 0) return root._ipcEmpty(false)
    const at = CL.ipcIndex(token)
    if (at === null || at >= root.filtered.length) return root._ipcMiss()
    const entry = root.filtered[at]
    if (CL.isIpcProtected(entry)) return root._ipcMiss()
    if (root._panels.length === 0) return { v: 1, ok: false,
      error: { code: "unavailable", message: "no panel" } }
    const verdict = root._panels[0].seatIpcEntry(at, entry)
    if (verdict === "busy") return { v: 1, ok: false,
      error: { code: "busy", message: "renderer is pending" } }
    if (verdict !== "ok") return root._ipcMiss()
    return { v: 1, ok: true }
  }

  function ipcCopyEntry(pinned, token) {
    if (root._ipcBucketSize(pinned) === 0) return root._ipcEmpty(pinned)
    const row = root._ipcResolve(pinned, token)
    if (!row) return root._ipcMiss()
    if (root.entryHasMissingFile(row.entry)) return root._ipcMiss()
    if (!root.copyEntry(row.entry)) return { v: 1, ok: false,
      error: { code: "busy", message: "copy not admitted" } }
    return { v: 1, ok: true }
  }

  function ipcStatus() {
    // A typed frame, not a JSON string: the router used to pass the
    // string through its text adapter, so `-j` printed a quoted blob.
    return { v: 1, ok: true, data: {
      visible: root.visible,
      total: root.history.length,
      pinned: root.pinnedCount,
      mode: root.showPinned ? "pinned" : "regular",
      count: root.filtered.length,
      streaming: root.streaming,
      service: root.serviceState,
      quiesced: root._quiesced,
      clipboard: "service"
    }, format: { kind: "record" } }
  }

  Component.onCompleted: {
    // Connect when the service is already up; a refused connect arms
    // the reconnect backoff.
    svcSocket.connected = true
    Registry.offer("clipboard", {
      title: "Clipboard",
      description: "Browse clipboard history and selections",
      verbNames: Catalog.topLevelVerbs("clipboard")
    })
    // In-process bridge target for EmojiPicker's `writePublicText` copy.
    Registry.register(root.tag, root)
    root._ipcRegistered = IpcRouter.register("clipboard", root, {
      "clipboard.window.open": function (a, ctx) {
        return root.ipcWindow(ctx.words.indexOf("pinned") >= 0 ? "pinned" : "open")
      },
      "clipboard.window.close": function () { return root.ipcWindow("close") },
      "clipboard.window.toggle": function (a, ctx) {
        return root.ipcWindow(ctx.words.indexOf("pinned") >= 0 ? "togglePinned" : "toggle")
      },
      "clipboard.list.regular": function () { return root.ipcBucketList(false) },
      "clipboard.list.pinned": function () { return root.ipcBucketList(true) },
      "clipboard.list.current": function () { return root.ipcCurrentList() },
      "clipboard.pin": function (a) { return root.ipcPin(a.INDEX, false) },
      "clipboard.unpin": function (a) { return root.ipcPin(a.INDEX, true) },
      "clipboard.purge.regular": function (a) { return root.ipcPurge(a.INDEX, false) },
      "clipboard.purge.pinned": function (a) { return root.ipcPurge(a.INDEX, true) },
      "clipboard.clear.regular": function () { return root.clearBucket(false, true) },
      "clipboard.clear.pinned": function () { return root.clearBucket(true, true) },
      "clipboard.select": function (a) { return root.ipcSelect(a.INDEX) },
      "clipboard.copy.entry": function (a) {
        return root.ipcCopyEntry(a.BUCKET === "pinned", a.INDEX)
      },
      "clipboard.quiesce": function () { return root.ipcQuiesce(true) },
      "clipboard.unquiesce": function () { return root.ipcQuiesce(false) },
      // Injected status/ping are text-adapted by the router, not frames.
      "clipboard.status": function () { return root.ipcStatus() },
      "clipboard.ping": function () { return "pong" }
    })
  }

  Component.onDestruction: {
    Registry.unregister(root.tag)
    IpcRouter.unregister("clipboard", root)
    SurfaceClaim.release(root._claimToken)
    root._claimToken = null
    reconnect.stop()
    syncWatchdog.stop()
    svcSocket.connected = false
  }

  // The overlay view needs a PanelWindow backend, which exists only
  // with screens; loading it by URL behind the live screen set keeps
  // offscreen construction of this singleton possible (the type is
  // not resolved until a screen exists) and stays hotplug-safe.
  Loader {
    active: Quickshell.screens.length > 0
    source: Qt.resolvedUrl("ClipboardView.qml")
  }
}
