pragma Singleton
pragma ComponentBehavior: Bound
import QtQml
import Quickshell
import Quickshell.Io
import Vibranium.Host 1.0
import qs.common
import "SettingsLib.js" as SL
import "ShardStore.js" as ShardStore
import "../text/IpcCatalog.js" as IpcCatalog
import "../text/IpcProtocol.js" as Protocol
import "../text/UnitIpc.js" as UnitIpc

// Native Hyprland settings store - a thin client of the daemon.
//
// Mirrors Settings.qml but for hyprland lua configs. This store never
// reads the catalog, never runs hyprctl and never touches a lua file:
// the schema (hypr subset of catalog.jsonc) and every value arrive
// in hypr.pub.json, writes go through coalesced `vibranium hypr
// set|smartgaps|preset` child transactions, live observation is
// fetched by the daemon itself over the compositor IPC socket
// (`vibranium hypr observe`, also driven there by configreloaded
// events), and reloads go through `vibranium hypr reload`. The C++
// daemon (domains/hypr) is the only Hyprland config implementation;
// the generic page/validation helpers in SettingsLib.js only render
// and check what the daemon published. HyprlandSettings owns its
// pages, Settings owns shell/env. Menu merges both bundles so
// navigation sees one tree: Settings -> Hyprland.
//
// Values bind per key to hypr.pub.json. The daemon's pendingObservation
// list selects desired values for changed keys. Other keys use observed
// values when available and desired values otherwise. Every persisted
// write reloads (option, smart gaps, animation preset) through the
// coalescer below.
Singleton {
    id: root
    readonly property string tag: "hyprlandSettings"
    property bool ready: false
    property int rev: 0

    // Resolved values, sharded by key so a one-key write does not re-evaluate
    // every reader of the store.
    //
    // A binding captures every property its expression reads. A value(key)
    // that reads only `values` replaces the whole map on a one-key write and
    // re-evaluates all ~64 value readers - measured at 30ms of synchronous
    // UI-thread stall before the menu hears the toggle. That is O(readers) per
    // write, the wrong shape for a keyed lookup.
    //
    // The map is split eight ways and value reads only the shard its key
    // hashes to: a write replaces one shard and re-evaluates roughly an eighth
    // of the readers. The shards must be eight SEPARATE properties - an indexed
    // read into one `var` array captures the whole array and every shard would
    // invalidate together, which is the cost this split removes.
    //
    // Hash collisions cost a little redundant work and can never miss an
    // update, which is the right way round for an invalidation scheme.
    property var _shard0: ({})

    property var _shard1: ({})

    property var _shard2: ({})

    property var _shard3: ({})

    property var _shard4: ({})

    property var _shard5: ({})

    property var _shard6: ({})

    property var _shard7: ({})

    // The whole map, for the few readers that iterate it (dump, conditionsMet,
    // menuPages). Derived from the shards, so the shards stay the single source
    // of truth and this cannot drift from them. It notifies whenever any shard
    // does, which is what whole-store readers need.
    readonly property var values: {
      const m = {}
      for (const k in root._shard0) m[k] = root._shard0[k]
      for (const k in root._shard1) m[k] = root._shard1[k]
      for (const k in root._shard2) m[k] = root._shard2[k]
      for (const k in root._shard3) m[k] = root._shard3[k]
      for (const k in root._shard4) m[k] = root._shard4[k]
      for (const k in root._shard5) m[k] = root._shard5[k]
      for (const k in root._shard6) m[k] = root._shard6[k]
      for (const k in root._shard7) m[k] = root._shard7[k]
      return m
    }

    // key -> shard index. The hash walks every character of the key and the
    // keys are catalog literals, so the mapping is a pure function of a string
    // that never changes; computing it again on every binding re-evaluation
    // would be wasted work. Mutated in place, not published: this is a lookup
    // table, not state a binding observes.
    property var _shardMemo: Object.create(null)

    // The store itself is ShardStore.js, shared with Settings.qml: the
    // sharding rule, the per-shard map and its republish, and the whole-set
    // replace. These four forwarders keep every call site in this file
    // spelled the same as before.
    function _shardOf(key) {
      return ShardStore.shardOf(root._shardMemo, key)
    }

    function _shardOfMap(key) {
      return ShardStore.shardMap(root, root._shardMemo, key)
    }

    function _putShard(key, v) {
      ShardStore.put(root, root._shardMemo, key, v)
    }

    function _replaceAllShards(map) {
      ShardStore.replaceAll(root, root._shardMemo, map)
    }

    property var _schema: null
    readonly property var pages: root._schema ? root._schema.pages : []
    readonly property var sections: root.pages
    property var _byKey: ({})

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

    // True once a manifest-verified hypr publication has been adopted:
    // from then on this store is the daemon's client in the steady state
    // (before the first adoption the seeded schema defaults stand as values).
    property bool _pubMode: false
    property int _pubRevision: -1
    property string _pubEpoch: ""

    // The daemon client: properties carry Snapshot/pub bodies (bus when
    // owned, verified publication files otherwise - the client owns that
    // fallback), transact() writes. No child processes from this store.
    VbDaemonClient {
        id: daemonClient
        autoConnect: true
        onHyprChanged: root._onDaemonHypr()
        onTransactFinished: (ok, revision, resultJson, errorCode, errorMessage) =>
            root._onTransactFinished(ok, revision, errorMessage)
    }
    // Revision of the last commit this shell issued, from its reply. The
    // manifest adoption can lag a commit by a turn, so the observation
    // readback names the newest revision this store knows either way.
    property int _commitRevision: -1

    // Migration quiesce: when true, setOption/toggle and the
    // IPC set paths refuse like a write fault, while reads (values, the
    // live fetch, publication adoption) keep working. Set only by
    // quiesce below, cleared only by unquiesce.
    property bool _quiesced: false

    signal optionChanged(string key, var value)
    signal optionError(string key, string message)

    Component.onCompleted: {
      Registry.offer("hyprlandSettings", {
        title: "Hyprland settings",
        description: "View and edit live Hyprland settings",
        verbNames: IpcCatalog.topLevelVerbs("hyprlandSettings")
      })
      IpcRouter.register("hyprlandSettings", root, {
        "hyprlandSettings.get": function (a) { return root._ipcGet(a.KEY) },
        "hyprlandSettings.set.value": function (a, c) {
          return root._ipcSet(a.KEY, c.tokens.JSON, c.words.indexOf("verbose") >= 0)
        },
        "hyprlandSettings.set.toggle": function (a, c) {
          return root._ipcToggle(a.KEY, c.words.indexOf("verbose") >= 0)
        },
        "hyprlandSettings.dump": function () { return root._ok(root.values, { kind: "value" }) },
        "hyprlandSettings.reload": function () { return root._ipcReload() },
        "hyprlandSettings.status": function () { return root._ipcStatus() },
        "hyprlandSettings.ping": function () { return root._ok("pong", { kind: "text" }) },
        "hyprlandSettings.quiesce": function () { return root._ok(root.quiesce(), root._record()) },
        "hyprlandSettings.unquiesce": function () { return root._ok(root.unquiesce(), root._record()) }
      })
      // No schema load here: the schema arrives with the first daemon
      // publication (see _onDaemonHypr); the client snapshots at start.
    }
    Component.onDestruction: {
        IpcRouter.unregister("hyprlandSettings", root)
    }

    // --- gateway -----------------------------------------------------------
    // The native `toggle` spelling is retired. The only toggle path is
    // `set <KEY> --toggle`, a second grammar leaf beside `set <KEY> <JSON>`;
    // a JSON string "--toggle" is still data on the other leaf.

    function _ok(data, format) { return Protocol.ok(data, format) }
    function _error(code, message) { return Protocol.error(code, message) }
    function _record() { return { kind: "record" } }

    function _ipcGet(key) {
        const opt = root.byKey(key)
        if (opt === null) return root._error("not-found", "unknown option")
        return root._ok(root.value(key), { kind: "value" })
    }

    function _verboseRecord(key, verbose) {
        return verbose === true
            ? root._ok({ key: key, value: root.value(key) }, root._record())
            : root._ok()
    }

    function _ipcSet(key, token, verbose) {
        const opt = root.byKey(key)
        if (opt === null) return root._error("not-found", "unknown option")
        let value
        try { value = JSON.parse(String(token)) } catch (e) {
            return root._error("invalid-argument", "invalid JSON")
        }
        // Quiesced writers refuse before the unchanged-value shortcut: even
        // a no-op set is a set attempt during a migration.
        if (root._quiesced) return root._error("invalid-argument", "the writer is quiesced")
        // A set of the same typed value is unchanged success, not a write.
        // The file editor rejects an identical rewrite, so treating that as a
        // refusal made a harmless no-op look like an invalid argument.
        if (JSON.stringify(root.value(key)) === JSON.stringify(value))
            return root._verboseRecord(key, verbose)
        // Preserve the validator's own verdict; setOption reports rejection
        // through optionError and returns false.
        if (!root.setOption(key, value)) return root._error("invalid-argument", "the option refused the value")
        return root._verboseRecord(key, verbose)
    }

    function _ipcToggle(key, verbose) {
        const opt = root.byKey(key)
        if (opt === null) return root._error("not-found", "unknown option")
        if (opt.type !== "bool" || typeof root.value(key) !== "boolean") {
            return root._error("invalid-argument", "the option is not a boolean")
        }
        if (!root.toggleOption(key)) return root._error("invalid-argument", "the option refused the value")
        return root._verboseRecord(key, verbose)
    }

    function _ipcReload() {
        // Re-read the daemon state (the reload verb's meaning against
        // the daemon); live observation refreshes daemon-side.
        root._reloadPublication()
        return root._ok()
    }

    function _ipcStatus() {
        return root._ok({
            unit: "hyprlandSettings",
            healthy: true,
            ready: root.ready === true,
            quiesced: root._quiesced === true,
            managed: Object.keys(root.values).length
        }, _record())
    }

    // --- generic store API ---

    function value(key) {
        // Reads the key's shard, NOT `values`: that read is the dependency the
        // caller's binding takes, and it is narrow on purpose - see the note on
        // _shard0. Reading `rev` here would re-evaluate every value reader on
        // every write and undo the split.
        return root._shardOfMap(key)[key]
    }

    function byKey(key) {
        return root._byKey[key] !== undefined ? root._byKey[key] : null
    }

    function conditionsMet(showIf) {
        if (!root._schema) return true
        root.rev
        return SL.conditionsMet(root._byKey, root.values, showIf)
    }

    function setOption(key, v, hook) {
        const opt = root.byKey(key)
        if (!opt) {
            root.optionError(key, "unknown option")
            return false
        }
        if (root._quiesced) {
            root.optionError(key, "the writer is quiesced")
            return false
        }
        const check = SL.validateValue(opt, v)
        if (!check.ok) {
            root.optionError(key, check.error)
            return false
        }
        // A set of the value already held is unchanged success, not a write.
        // Committing it would queue a daemon transaction and bump the
        // revision; until observation catches up the store shows desired for
        // every key, so neighbour rows flashed other options on an editor
        // commit that changed nothing.
        if (SL.valuesEqual(root.value(key), check.value)) return true
        const ok = root._commitHypr(key, check.value)
        if (!ok) return false
        if (hook !== undefined && String(hook).trim() !== "") root.runHook(String(hook))
        return true
    }

    function toggleOption(key, hook) {
        const cur = root.value(key)
        return root.setOption(key, !(cur === true), hook)
    }

    function _commitHypr(key, v) {
        if (root._quiesced) {
            root.optionError(key, "the writer is quiesced")
            return false
        }
        const opt = root.byKey(key)
        if (!opt || !opt.hypr) return false
        const meta = opt.hypr
        // Optimistic apply, as in Settings.qml: the shard moves now so the
        // UI never waits on the daemon, and the coalesced queue below
        // carries the write to `vibranium hypr...`. The pre-write value
        // rides with the op as its revert base. There is no direct lua
        // write path: the daemon is the only writer of the hypr files.
        const before = root._shardOfMap(key)[key]
        root._putShard(key, v)
        root.rev++
        root.optionChanged(key, v)
        const kind = meta.kind === "smartGaps" ? "smartGaps"
            : (meta.kind === "animPreset" ? "animPreset" : "option")
        root._queueHyprOp({ kind: kind, key: key, value: v, base: before })
        return true
    }

    // --- hypr commit queue (daemon Transact, in-process) ---
    //
    // One in-flight Transact at a time, same shape as Settings.qml's
    // commit queue: writes issued while a transaction runs merge into
    // the queued batch behind it, last value per key wins. A drain
    // takes a prefix of the queue in arrival order with one kind;
    // every kind becomes `set` ops in one Transact domain call
    // (smartGaps/animPreset are ordinary keys to the daemon).
    // expectedRevision follows the revision rule: a single-key set is
    // unconditional (0); a multi-key batch is conditional on the
    // newest revision this store knows.
    //
    // Replies: success records the committed revision (the daemon
    // reloads and re-observes server-side); _hyprDaemonWatch is the
    // deadline settlement, since a lost Transact reply would stall
    // the queue forever. Failure reverts the optimistic shards to
    // their bases and reports the error.
    property var _hyprQueue: []
    property var _hyprInflight: []
    property bool _hyprTransactBusy: false
    property bool _hyprDrainPending: false

    function _knownRevision() {
        return Math.max(root._pubRevision, root._commitRevision)
    }

    function _queueHyprOp(op) {
        // Last value per key wins within the queued batch; the revert base
        // stays the first op's, so a failure restores the pre-burst value.
        for (let i = 0; i < root._hyprQueue.length; i++) {
            const queued = root._hyprQueue[i]
            if (queued.key === op.key && queued.kind === op.kind) {
                queued.value = op.value
                root._scheduleHyprDrain()
                return
            }
        }
        root._hyprQueue.push(op)
        root._scheduleHyprDrain()
    }

    function _scheduleHyprDrain() {
        if (root._hyprDrainPending) return
        root._hyprDrainPending = true
        Qt.callLater(() => {
            root._hyprDrainPending = false
            root._drainHyprQueue()
        })
    }

    function _drainHyprQueue() {
        if (root._hyprTransactBusy || root._hyprQueue.length === 0) return
        const kind = root._hyprQueue[0].kind
        const batch = []
        while (root._hyprQueue.length > 0 && root._hyprQueue[0].kind === kind) {
            batch.push(root._hyprQueue.shift())
        }
        root._hyprInflight = batch
        const ops = []
        let expected = 0
        if (kind === "smartGaps") {
            ops.push({ op: "set", key: "hypr.general.smart_gaps", value: batch[0].value === true })
        } else if (kind === "animPreset") {
            ops.push({ op: "set", key: "hypr.animations.preset", value: String(batch[0].value) })
        } else {
            for (let i = 0; i < batch.length; i++) ops.push({ op: "set", key: batch[i].key, value: batch[i].value })
            expected = batch.length > 1 ? Math.max(root._knownRevision(), 0) : 0
        }
        root._hyprTransactBusy = true
        daemonClient.transact(expected, "hypr", JSON.stringify(ops))
        hyprDaemonWatch.restart()
    }

    function _onTransactFinished(ok, revision, errorMessage) {
        hyprDaemonWatch.stop()
        const batch = root._hyprInflight
        root._hyprInflight = []
        root._hyprTransactBusy = false
        if (batch.length === 0) return // retired by the watchdog; late finish
        if (ok)
            root._settleHyprOk(batch, revision)
        else
            root._settleHyprFail(batch, String(errorMessage || "").trim() !== ""
                ? String(errorMessage).trim()
                : "vibranium hypr transaction failed")
    }

    function _hyprDaemonExpire() {
        if (!root._hyprTransactBusy) return
        root._hyprTransactBusy = false
        const batch = root._hyprInflight
        root._hyprInflight = []
        root._settleHyprFail(batch, "vibranium did not answer")
    }

    function _settleHyprOk(batch, revision) {
        root._hyprInflight = []
        if (typeof revision === "number") {
            root._commitRevision = revision
            if (revision > root._pubRevision) root._pubRevision = revision
        }
        // The daemon reloads the compositor after accepted hypr commits
        // (throttled there) and publishes observations itself; this
        // store only drains the next batch.
        if (root._hyprQueue.length > 0) root._drainHyprQueue()
    }

    function _settleHyprFail(batch, msg) {
        root._hyprInflight = []
        for (let i = 0; i < batch.length; i++) {
            const op = batch[i]
            let superseded = false
            for (let q = 0; q < root._hyprQueue.length; q++) {
                if (root._hyprQueue[q].key === op.key) { superseded = true; break }
            }
            // A newer queued write of the same key keeps its optimistic
            // value; its own transaction decides when it settles.
            if (!superseded) {
                root._putShard(op.key, op.base)
                root.optionChanged(op.key, op.base)
            }
            root.optionError(op.key, msg)
        }
        root.rev++
        Log.error("hyprlandSettings: hypr transaction failed: " + msg)
        if (root._hyprQueue.length > 0) root._drainHyprQueue()
    }

    // --- settings load phases ---
    //
    // `ready` has FOUR writers in this store and they are four different
    // arrivals, not four copies of one: an empty daemon schema, no option
    // with a compositor handle, a daemon fetch failure, and a daemon
    // fetch success. Routing them through one function is what keeps the
    // four distinguishable, and `source` is the fact that distinguishes them.
    function _markReady() {
        root.ready = true
    }

    // --- pages for the menu tree ---

    // This store's half of the one menu tree: page descriptors from the same
    // builder Settings uses, cached per generation. No stringify here, no
    // synthetic index page (Settings owns that) and no second normalization
    // on the menu's side - see SL.buildPages and MenuLib.mergePages.
    function menuPages() {
        if (!root._schema || !root.ready) return null
        // One build per store generation: the menu asks on every container
        // load, and this half is the larger part of the catalog.
        if (root._pageCache !== null && root._pageRev === root.rev) return root._pageCache
        root._pageCache = SL.buildPages(root._schema, root.values).pages
        root._pageRev = root.rev
        return root._pageCache
    }
    function menuHasPage(pageId) {
        if (!root._schema || !root.ready) return false
        if (root._schema.pages) {
            for (let i = 0; i < root._schema.pages.length; i++) if (root._schema.pages[i].page === pageId) return true
        }
        return false
    }

    property var _pageCache: null
    property int _pageRev: -1

    // --- daemon publication adoption ---
    //
    // The daemon client is the only publication edge: it verifies the
    // manifest set itself (bus Snapshot when owned, files fallback
    // otherwise) and emits hyprChanged with the current body. The bus
    // path pushes every commit and observation; the files path is read
    // at start and on refresh() (the manifest watcher below triggers
    // that while no bus owner exists).
    //
    // The daemon lists changed keys awaiting readback in
    // `pendingObservation`. Those keys use `desired`. Other keys use
    // `observed` where available, with `desired` covering keys such as
    // smartGaps and presets that have no ctl readback.

    function _onDaemonHypr() {
        let pub = null
        try { pub = JSON.parse(String(daemonClient.hypr || "")) } catch (e) { return }
        if (pub === null || typeof pub !== "object") return
        if (typeof pub.revision !== "number") return
        if (!root._schema) {
            if (pub.schema === null || typeof pub.schema !== "object" || !Array.isArray(pub.schema.pages))
                return
            root._initSchema(pub.schema)
            if (!root._schema) return
        }
        root._applyHyprPublication(pub, String(daemonClient.epoch || ""))
    }

    function _applyHyprPublication(pub, epoch) {
        const desiredMap = pub.desired !== null && typeof pub.desired === "object" ? pub.desired : {}
        // Only trust the observed shadow when it was captured at this exact
        // publication revision; a stale observation must never overwrite a
        // newer desired value (same rule as the host motion bridge).
        const observedCurrent = typeof pub.revision === "number"
            && typeof pub.observedRevision === "number"
            && pub.observedRevision === pub.revision
        const observedMap = observedCurrent && pub.observed !== null && typeof pub.observed === "object"
            ? pub.observed : {}
        const pending = new Set(Array.isArray(pub.pendingObservation) ? pub.pendingObservation : [])
        const next = Object.assign({}, desiredMap, observedMap)
        for (const k in next) {
            if (pending.has(k)) next[k] = desiredMap[k]
        }

        // Keep optimistic writes visible until their daemon publication.
        for (let i = 0; i < root._hyprInflight.length; i++) {
            const op = root._hyprInflight[i]
            next[op.key] = op.value
        }
        for (let q = 0; q < root._hyprQueue.length; q++) {
            const queued = root._hyprQueue[q]
            next[queued.key] = queued.value
        }

        root._pubMode = true
        root._pubRevision = pub.revision
        root._pubEpoch = epoch !== "" ? epoch
            : (typeof pub.epoch === "string" ? pub.epoch : root._pubEpoch)

        const flipped = []
        for (const k in next) {
            const opt = root._byKey[k]
            if (!opt) continue
            const check = SL.validateValue(opt, next[k])
            if (!check.ok) continue
            if (!SL.valuesEqual(root._shardOfMap(k)[k], check.value)) {
                root._putShard(k, check.value)
                flipped.push(k)
            }
        }
        for (let i = 0; i < flipped.length; i++) {
            root.optionChanged(flipped[i], root._shardOfMap(flipped[i])[flipped[i]])
        }
        if (flipped.length > 0) root.rev++
        const presets = Array.isArray(pub.presets) ? pub.presets : []
        const presetsKey = presets.join("\n")
        if (presetsKey !== root._pubPresetsKey) {
            root._pubPresetsKey = presetsKey
            root._pubPresets = presets.slice()
            root._refreshAnimPresetValues()
        }
        root._markReady()
    }

    // --- migration quiesce ---
    //
    // quiesce refuses every new write from this turn on. The reply
    // names each hypr file's sha256 plus a combined hash
    // over the sorted "name:sha256" lines, and the daemon publication
    // revision. The daemon queue is only started, not synchronously
    // drained (no async IPC reply exists); the flag gates new writes
    // from this turn on either way.
    function quiesce() {
        if (!root._quiesced) {
            root._quiesced = true
        }
        return root._quiesceData()
    }

    function unquiesce() {
        root._quiesced = false
        return root._quiesceData()
    }

    function _quiesceData() {
        const files = {}
        const defs = [
            ["input.lua", Paths.hyprInputFile],
            ["look-and-feel.lua", Paths.hyprAppearanceFile],
            ["advanced.lua", Paths.hyprAdvancedFile],
            ["smart-gaps.lua", Paths.hyprSmartGapsFile],
            ["animations.lua", Paths.hyprAnimationsFile]
        ]
        let combined = ""
        for (let i = 0; i < defs.length; i++) {
            const name = defs[i][0]
            const path = defs[i][1]
            let sha = null
            try {
                root._quiesceLoadFailed = false
                quiesceReader.path = ""
                quiesceReader.path = path
                // waitForJob pumps the event loop so onLoadFailed fires
                // for a missing file (verified: the signal alone is not
                // synchronous on assignment despite blockLoading).
                quiesceReader.waitForJob()
                if (!root._quiesceLoadFailed) sha = root._sha256(quiesceReader.text())
            } catch (e) { sha = null }
            files[name] = { path: path, sha256: sha }
            combined += name + ":" + (sha === null ? "" : sha) + "\n"
        }
        return {
            quiesced: root._quiesced,
            file: "hypr files",
            files: files,
            sha256: root._sha256(combined),
            pubMode: root._pubMode,
            revision: root._knownRevision()
        }
    }

    // Parked blockLoading reader for the quiesce hashes: a missing file
    // must read as absent (sha256 null), not as empty content, so the
    // load failure is tracked out of band like the publication loaders.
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

    // hyprlandSettings.reload in daemon mode: re-read the daemon state.
    function _reloadPublication() {
        daemonClient.refresh()
    }

    // --- schema loading ---

    // The schema arrives inside the daemon publication (pub.schema):
    // the hypr subset of catalog.jsonc, extracted daemon-side. This
    // store never reads the catalog file itself; it only normalizes
    // the published subset through the shared page builder parse.
    function _initSchema(schema) {
        let catalog = null
        try {
            catalog = SL.parseUnifiedCatalog(JSON.stringify(schema))
        } catch (e) {
            catalog = null
        }
        if (!catalog || !catalog.sections || catalog.sections.length === 0) {
            Log.error("hyprlandSettings: daemon schema did not parse")
            root._schemaDoneEmpty()
            return false
        }
        const hyprPages = []
        const hyprByKey = {}
        for (let i = 0; i < catalog.sections.length; i++) {
            const pg = catalog.sections[i]
            // The group is the ownership - including the items-only nav
            // pages (hyprland, hyprland-edit, hyprland-appearance), which
            // carry no option to infer it from.
            if (pg.group !== "hypr") continue
            hyprPages.push(pg)
            for (let o = 0; o < pg.options.length; o++) hyprByKey[pg.options[o].key] = pg.options[o]
        }
        root._hyprCollected = hyprPages
        root._hyprByKey = hyprByKey
        root._collectedRootWidth = catalog.rootWidth
        root._collectedRootTitle = catalog.rootTitle
        root._schemaDone()
        return true
    }

    function _schemaDoneEmpty() {
        root._schema = { sections: [], pages: [], byKey: {}, rootWidth: 0, rootTitle: "" }
        root._byKey = {}
        // The catalog indexed to nothing. Not a failure - a hypr/ directory that
        // does not exist is a normal checkout - but it means the page has no
        // options at all, which looks identical to a parse bug from the outside
        // and should not.
        root._markReady()
    }

    function _schemaDone() {
        const secs = root._hyprCollected || []
        const byKey = root._hyprByKey || {}
        root._schema = { sections: secs, pages: secs, byKey: byKey, rootWidth: root._collectedRootWidth, rootTitle: root._collectedRootTitle }
        root._byKey = byKey
        root._hyprCollected = []
        root._hyprByKey = {}

        // Seed values from defaults. A schema load moves every key, so this is
        // the rare path that replaces all eight shards.
        const init = {}
        for (const k in byKey) init[k] = byKey[k].default
        root._replaceAllShards(init)
        root.rev++

        // Keep the catalog's own preset enum: _refreshAnimPresetValues
        // republishes the option with the merged list, so reading
        // opt.values later would keep deleted custom presets forever.
        const presetOpt = byKey["hypr.animations.preset"]
        root._animPresetCatalogValues = presetOpt && Array.isArray(presetOpt.values) ? presetOpt.values.slice() : null

        // The preset refresh merges the published shelf inventory into
        // the option enum first, so a custom preset validates on boot.
        // The publication that carried the schema is applied by the
        // caller (_onDaemonHypr) right after this returns.
        root._refreshAnimPresetValues()
    }

    property var _hyprCollected: []
    property var _hyprByKey: ({})
    property int _collectedRootWidth: 0
    property string _collectedRootTitle: ""

    // Preset shelf inventory (bare names from both shelves, merged
    // daemon-side and published in hypr.pub.json `presets`; the daemon
    // watches the shelves, so a preset added mid-session republishes
    // here without a restart). The shelf listing fills the option
    // enum only; the selected preset value itself comes from the
    // daemon publication.
    property var _animCustomNames: []
    property var _pubPresets: []
    property var _animPresetCatalogValues: null
    property string _pubPresetsKey: ""
    // One catalog parse feeds Settings and the menu builder. A dynamic enum
    // must publish a fresh record through this store's index and schema;
    // editing the shared catalog object would change every reader of it.
    function _republishOption(key, old, next) {
        const byKey = Object.assign({}, root._byKey)
        byKey[key] = next
        root._byKey = byKey
        const schema = root._schema
        if (!schema) return
        const schemaByKey = Object.assign({}, schema.byKey || {})
        schemaByKey[key] = next
        const secs = schema.sections || []
        const sections = []
        for (let i = 0; i < secs.length; i++) {
            const sec = secs[i]
            if (Array.isArray(sec.options) && sec.options.indexOf(old) >= 0) {
                const options = sec.options.slice()
                options[options.indexOf(old)] = next
                sections.push(Object.assign({}, sec, { options: options }))
            } else sections.push(sec)
        }
        root._schema = Object.assign({}, schema, {
            sections: sections, pages: sections, byKey: schemaByKey,
        })
    }

    function _refreshAnimPresetValues() {
        const key = "hypr.animations.preset"
        const opt = root._byKey[key]
        if (!opt) return
        const bundled = Array.isArray(root._animPresetCatalogValues) ? root._animPresetCatalogValues.slice()
            : (Array.isArray(opt.values) ? opt.values.slice() : [])
        const customs = Array.isArray(root._pubPresets) ? root._pubPresets.slice() : []
        root._animCustomNames = customs.slice()
        const names = bundled.slice()
        const extra = []
        const seen = {}
        for (let i = 0; i < names.length; i++) seen[names[i]] = true
        for (let i = 0; i < customs.length; i++) {
            if (!seen[customs[i]]) { seen[customs[i]] = true; extra.push(customs[i]) }
        }
        extra.sort()
        const labels = Object.assign({}, opt.valueLabels || {})
        for (let i = 0; i < extra.length; i++) {
            if (labels[extra[i]] === undefined)
                labels[extra[i]] = extra[i].charAt(0).toUpperCase() + extra[i].slice(1)
        }
        root._republishOption(key, opt, Object.assign({}, opt, {
            values: names.concat(extra),
            valueLabels: labels,
        }))
        root.rev++
    }

    // Files-fallback edge: while no daemon owns the bus name, the
    // client reads publications from disk; a manifest change is the
    // cue to re-read. When the bus owns the name, PropertiesChanged
    // pushes every change and this watcher stays silent.
    FileView {
        id: hyprPubManifest

        path: root._pubManifestPath
        watchChanges: true
        printErrors: false
        onFileChanged: hyprPubManifest.reload()
        onLoaded: { if (daemonClient.source !== "bus") daemonClient.refresh() }
    }

    // Shared 5s deadline for the in-flight Transact above: a lost
    // reply would stall the commit queue forever, so the deadline is
    // the settlement (the same shape as Settings.qml's transact watchdog).
    Timer {
        id: hyprDaemonWatch
        interval: 5000
        repeat: false
        onTriggered: root._hyprDaemonExpire()
    }

    Component {
        id: hookComponent
        Process {
            stdout: StdioCollector {}
            stderr: StdioCollector {}
        }
    }

    // ipc
    IpcHandler {
        target: "hyprlandSettings"
        function help(command: string): string {
          return UnitIpc.help("hyprlandSettings", "Hyprland settings", "View and edit live Hyprland settings", [
            { name: "dump", help: "edited config values" },
            { name: "get", help: "(key) read one value" },
            { name: "reload", help: "re-read the config" },
            { name: "set", help: "(key, value) write one value" },
            { name: "quiesce", help: "flush, then refuse writes (migration)" },
            { name: "unquiesce", help: "accept writes again (migration rollback)" },
          ], command)
        }
        function status(): string {
          return JSON.stringify({ unit: "hyprlandSettings", healthy: true, quiesced: root._quiesced === true })
        }
        function quiesce(): string { return JSON.stringify(root.quiesce()) }
        function unquiesce(): string { return JSON.stringify(root.unquiesce()) }
        function ping(): string { return "pong" }
        function get(key: string): string {
            if (root.byKey(key) === null) return JSON.stringify({error:"unknown option"})
            return JSON.stringify({key:key, value: root.value(key)})
        }
        function set(key: string, json: string): string {
            let v; try { v = JSON.parse(json) } catch(e) { return "error: invalid JSON" }
            return root.setOption(key, v) ? "ok" : "error"
        }
        function dump(): string { return JSON.stringify(root.values) }
        function reload(): string { root._reloadPublication(); return "ok" }
    }
}
