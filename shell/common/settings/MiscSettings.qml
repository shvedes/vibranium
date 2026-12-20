pragma Singleton
pragma ComponentBehavior: Bound
import QtQml
import Quickshell
import Quickshell.Io
import qs.common
import "SettingsLib.js" as SL

// Cursor theme and cursor size - the two options the settings schema
// declares under the General page, in catalog.jsonc.
//
// Historically not persisted in settings.json; the values lived in
// cursor-theme.json (legacy state file). Settings projects this
// singleton's live values onto those two keys, which is the whole of what
// this unit is for: the schema entry is the shape, this is the current
// value.
//
// Daemon client: the cursor
// pair and the discovered pairs come from misc.pub.json (the GTK fallback
// is daemon-side, folded into the published effective pair), and a set
// commits through `vibranium --json cursor set`, which also applies
// the committed pair system-wide before it replies. The daemon font list
// rides the same publication.
//
// The `misc.` key prefix and the unit id name a Misc settings page that
// this tree does not have - `menuHasPage` below returns false for
// everything. The `miscPage` local in
// _loadFallback is not that page: it is a holder for the two option records
// this unit registers. The ids are kept because they are the join key for
// the schema, the IPC target and the log scope, and renaming them is a
// change to three other files rather than a rename.
Singleton {
    id: root
    readonly property string tag: "miscSettings"
    property bool ready: false
    property int rev: 0
    property var values: ({})
    property var _byKey: ({})

    signal optionChanged(string key, var value)

    Component.onCompleted: {
        Registry.register("miscSettings", root)
        root._load()
    }
    Component.onDestruction: Registry.unregister("miscSettings")

    function value(key) {
        root.rev
        return root.values[key]
    }
    function byKey(key) { return root._byKey[key] !== undefined ? root._byKey[key] : null }
    function conditionsMet(showIf) {
        if (!root._byKey) return true
        root.rev
        return SL.conditionsMet(root._byKey, root.values, showIf)
    }
    // This unit publishes no page of its own, so it contributes nothing to
    // the menu tree: the two cursor options are declared by the schema under
    // General, and Settings projects their live values into the pages it
    // already owns. There is deliberately no bundle here and no stub to call
    // - a store joins the tree by handing over pages, or it does not.

    property var _schema: null
    readonly property var pages: root._schema ? root._schema.pages : []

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
    readonly property string _pubMiscPath: root._pubDir + "/misc.pub.json"

    // True once a manifest-verified misc publication has been adopted.
    property bool _pubMode: false
    property int _pubRevision: -1
    property string _pubEpoch: ""
    property bool _pubPending: false
    property bool _pubForceAdopt: false
    property bool _pubLoadFailed: false

    // Migration quiesce: when true, setOption refuses
    // (its existing false surface) and no apply runs, while reads and
    // publication adoption keep working. Reached through Settings'
    // quiesce verb - this singleton has no IPC target of its own - and
    // directly by in-process callers. Cleared only by unquiesce.
    property bool _quiesced: false

    // Last adopted daemon state. cursorPairs entries are
    // {folder, pretty, sizes:[ints]} normalized from whatever shape the
    // publication carried; _pubCursor is the effective pair.
    property var cursorPairs: []
    property var _pubCursor: ({})
    property var fonts: []

    // This store is the smallest of the three and the only one whose external
    // sources are enumerated rather than merged, so `ready` here means "the
    // schema is usable" and deliberately does NOT wait for the publication -
    // the pairs fill an enum, not an option value, and blocking first paint on
    // an adoption would make a missing daemon a slow shell instead of an
    // Adwaita-only picker.
    function _load() {
        // The unified catalog: this store adopts the misc.* options and
        // drops everything else. It is the only catalog - there is no
        // second copy to fall back to, so a catalog that cannot be read
        // leaves the store on its fallback and says why.
        // Shared read + parse with Settings and HyprlandSettings (see
        // SettingsCatalog): this store only projects the misc.* options out
        // of it, so it should not pay for a second pass over the file.
        const catalog = SettingsCatalog.load()
        if (!catalog) {
            Log.error("miscSettings: " + SettingsCatalog.error)
            root._loadFallback()
            return
        }
        if (!root._adoptCatalog(catalog.pages || [])) return
    }
    // Collect every misc.* option across the scanned pages into one
    // synthetic page (no misc.* option rides a page of its own). Returns
    // false when nothing was found (caller falls back).
    function _adoptCatalog(all) {
        const miscOpts = []
        const seenMisc = {}
        for (let i = 0; i < all.length; i++) {
            const pg = all[i]
            for (let j = 0; j < pg.options.length; j++) {
                const o = pg.options[j]
                if (o.misc && !seenMisc[o.key]) {
                    seenMisc[o.key] = true
                    miscOpts.push(o)
                }
            }
        }
        if (miscOpts.length === 0) {
            root._loadFallback()
            return false
        }
        const miscPage = { page: "misc", label: "Misc", options: miscOpts, items: [], errors: [] }
        // Register options from catalog
        for (let i = 0; i < miscPage.options.length; i++) {
            const o = miscPage.options[i]
            root._byKey[o.key] = o
        }
        // Seed values from defaults then system state
        for (let k in root._byKey) root.values[k] = root._byKey[k].default
        root._schema = { sections: [miscPage], pages: [miscPage], byKey: root._byKey, rootWidth: 0, rootTitle: "" }
        // `ready` fires on the seeded defaults; the cursor enum and the
        // effective pair arrive with the publication adoption below (or
        // the manifest watcher's next pass), which is why they are not
        // waited for here.
        root.ready = true
        root.rev++
        // A manifest that landed before the schema existed is adopted
        // now: _adoptFromManifest parks on !_schema, this is its retry.
        if (root._pubPending) {
            root._pubPending = false
            root._adoptFromManifest(miscPubManifest.text())
        }
        return true
    }
    function _loadFallback() {
        // Fallback hard-coded (should not happen)
        const opts = []
        opts.push({ key: "misc.cursorTheme", type: "string", default: "Adwaita", label: "Cursor theme", values: ["Adwaita"], valueLabels: null, hypr: null, misc: true, id: "misc.cursorTheme", env: false, hidden: false, showIf: null, when: "", disabled: "", hook: "", min: undefined, max: undefined, step: 1, unit: "" })
        opts.push({ key: "misc.cursorSize", type: "int", default: 24, label: "Cursor size", values: [24, 32], valueLabels: null, hypr: null, misc: true, id: "misc.cursorSize", env: false, hidden: false, showIf: null, when: "", disabled: "", hook: "", min: undefined, max: undefined, step: 1, unit: " px" })
        for (let i = 0; i < opts.length; i++) {
            const o = opts[i]
            const check = SL.validateValue(o, o.default)
            if (!check.ok) continue
            o.default = check.value
            o.misc = true
            root._byKey[o.key] = o
            root.values[o.key] = o.default
        }
        root._schema = { sections: [{ page: "misc", label: "Misc", options: opts, items: [], errors: [] }], pages: [{ page: "misc", label: "Misc", options: opts, items: [], errors: [] }], byKey: root._byKey, rootWidth: 0, rootTitle: "" }
        // The fallback is two hard-coded options and is unreachable on a
        // checkout that has a catalog.
        root.ready = true
        root.rev++
        if (root._pubPending) {
            root._pubPending = false
            root._adoptFromManifest(miscPubManifest.text())
        }
    }

    // The one publisher of the live pair. Every source lands here - a
    // daemon publication and a daemon set reply - so the schema range
    // clamp and the change signals exist in exactly one place. The size
    // is clamped without asking the
    // catalog's `values` list: that list is the dropdown's suggestion set,
    // and the scan (or the publication pairs) replaces it.
    function _publishCursor(theme, size) {
        const sizeOpt = root._byKey["misc.cursorSize"]
        if (sizeOpt && typeof sizeOpt.min === "number" && typeof sizeOpt.max === "number") {
            const inRange = typeof size === "number" && isFinite(size)
                && size >= sizeOpt.min && size <= sizeOpt.max && Math.floor(size) === size
            if (!inRange) size = sizeOpt.default
        }
        const next = Object.assign({}, root.values)
        const themeChanged = next["misc.cursorTheme"] !== theme
        const sizeChanged = next["misc.cursorSize"] !== size
        next["misc.cursorTheme"] = theme
        next["misc.cursorSize"] = size
        if (themeChanged || sizeChanged) {
            root.values = next
            root.rev++
            if (themeChanged) root.optionChanged("misc.cursorTheme", theme)
            if (sizeChanged) root.optionChanged("misc.cursorSize", size)
        }
    }

    // --- daemon publication adoption ---
    //
    // One manifest FileView (watchChanges) is the only publication edge:
    // on a revision change it reads misc.pub.json through the blockLoading
    // loader and accepts it only when its revision equals the manifest
    // revision. A mismatch is a torn read in flight and is dropped; the
    // next manifest change retries. An absent manifest stays silent (no
    // publication to adopt yet).

    function _onManifestLoaded() {
        root._adoptFromManifest(miscPubManifest.text())
    }

    function _onManifestFailed(error) {
        root._pubPending = false
        root._pubForceAdopt = false
    }

    function _adoptFromManifest(manifestText) {
        if (!root._schema) {
            root._pubPending = true
            return
        }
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
        miscPubLoader.path = ""
        miscPubLoader.path = root._pubMiscPath
        if (root._pubLoadFailed) return
        let pub = null
        try {
            pub = JSON.parse(miscPubLoader.text())
        } catch (e) {
            return
        }
        if (pub === null || typeof pub !== "object") return
        // The torn-read gate: same revision = same values.
        if (pub.revision !== mrev) return
        root._applyMiscPublication(pub, mepoch)
    }

    function _applyMiscPublication(pub, epoch) {
        root._pubMode = true
        root._pubRevision = pub.revision
        root._pubEpoch = epoch !== "" ? epoch
            : (typeof pub.epoch === "string" ? pub.epoch : root._pubEpoch)

        const pairs = root._normalizeCursorPairs(pub.cursorPairs)
        if (pairs.length > 0) {
            root.cursorPairs = pairs
            root.updateThemeOptions(pairs)
            const at = root.values["misc.cursorTheme"]
            const cur = root._pairForTheme(at)
            if (cur !== null && cur.sizes.length > 0) root.updateSizeOptions(cur.sizes, at)
        }

        const cursor = pub.cursor !== null && typeof pub.cursor === "object" ? pub.cursor : null
        if (cursor !== null) {
            const theme = typeof cursor.theme === "string" && cursor.theme.trim() !== ""
                ? cursor.theme.trim() : null
            const parsed = parseInt(cursor.size, 10)
            const size = isNaN(parsed) ? null : parsed
            if (theme !== null || size !== null) {
                root._pubCursor = {
                    theme: theme !== null ? theme : root.values["misc.cursorTheme"],
                    size: size !== null ? size : root.values["misc.cursorSize"]
                }
                root._publishCursor(root._pubCursor.theme, root._pubCursor.size)
                const applied = root._pairForTheme(root._pubCursor.theme)
                if (applied !== null && applied.sizes.length > 0
                    && root.values["misc.cursorTheme"] === root._pubCursor.theme) {
                    root.updateSizeOptions(applied.sizes, root._pubCursor.theme)
                }
            }
        }

        if (Array.isArray(pub.fonts)) root.fonts = pub.fonts.slice()
    }

    // Publication pair shapes are the daemon's discovery records; the
    // picker-side pickers speak {folder, pretty, sizes}. A bare string is
    // a folder with no discovered sizes. Anything without a folder name
    // cannot be an option value and is dropped.
    function _normalizeCursorPairs(raw) {
        const out = []
        if (!Array.isArray(raw)) return out
        for (let i = 0; i < raw.length; i++) {
            const entry = raw[i]
            if (typeof entry === "string") {
                if (entry.trim() !== "") out.push({ folder: entry.trim(), pretty: entry.trim(), sizes: [] })
                continue
            }
            if (entry === null || typeof entry !== "object") continue
            const folder = entry.folder || entry.theme || entry.name || ""
            if (typeof folder !== "string" || folder.trim() === "") continue
            const pretty = entry.pretty || entry.label || entry.display || folder
            const sizes = []
            const rawSizes = Array.isArray(entry.sizes) ? entry.sizes
                : (entry.size !== undefined ? [entry.size] : [])
            for (let s = 0; s < rawSizes.length; s++) {
                const n = parseInt(rawSizes[s], 10)
                if (!isNaN(n) && sizes.indexOf(n) < 0) sizes.push(n)
            }
            sizes.sort((a, b) => a - b)
            out.push({ folder: folder.trim(), pretty: String(pretty), sizes: sizes })
        }
        return out
    }

    function _pairForTheme(theme) {
        const want = String(theme ?? "")
        for (let i = 0; i < root.cursorPairs.length; i++) {
            if (root.cursorPairs[i].folder === want) return root.cursorPairs[i]
        }
        return null
    }

    // --- migration quiesce ---
    //
    // The legacy durable file is cursor-theme.json (the daemon's
    // misc.cursor lives in settings.json, hashed by Settings). A cursor
    // apply already spawned is not synchronously drainable; the flag
    // gates every new set from this turn on.
    function quiesce() {
        root._quiesced = true
        return root._quiesceData()
    }

    function unquiesce() {
        root._quiesced = false
        return root._quiesceData()
    }

    function _quiesceData() {
        const path = Paths.vibraniumState + "/cursor-theme.json"
        let sha = null
        try {
            stateReader.path = ""
            stateReader.path = path
            if (stateReader.waitForJob()) sha = root._sha256(stateReader.text())
        } catch (e) { sha = null }
        return {
            quiesced: root._quiesced,
            file: "cursor-theme.json",
            path: path,
            sha256: sha,
            pubMode: root._pubMode,
            revision: root._pubRevision
        }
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

    // misc reload in daemon mode: re-read the publication.
    function _reloadPublication() {
        root._pubForceAdopt = true
        miscPubManifest.reload()
        try {
            root._adoptFromManifest(miscPubManifest.text())
        } catch (e) { }
    }

    function setOption(key, v) {
        if (root._quiesced) return false
        const opt = root.byKey(key)
        if (!opt) return false
        const check = SL.validateValue(opt, v)
        if (!check.ok) {
            return false
        }
        const beforeTheme = root.values["misc.cursorTheme"]
        const beforeSize = root.values["misc.cursorSize"]
        const next = Object.assign({}, root.values)
        next[key] = check.value
        root.values = next
        root.rev++
        root.optionChanged(key, check.value)
        // Commit the pair through the daemon first, apply on exit 0. A
        // theme change carries the current size; the daemon re-validates
        // the pair and may adjust the size, and its reply pair wins.
        const pair = key === "misc.cursorTheme"
            ? { theme: check.value, size: root.values["misc.cursorSize"] }
            : { theme: root.values["misc.cursorTheme"] || "Adwaita", size: check.value }
        root._cursorSetDaemon(pair, key, check.value, beforeTheme, beforeSize)
        if (key === "misc.cursorTheme") root._scanCursorSizes(check.value)
        return true
    }

    // `vibranium --json cursor set` with a 5s watchdog (a missing binary
    // never reports an exit). One child at a time: a set issued while one
    // runs keeps only the newest pair. On exit 0 the reply pair (the
    // daemon may have adjusted the size for a theme-only change) is
    // published (the daemon applies the pair before replying); on any failure the optimistic
    // pair reverts to the pre-write values.
    property var _cursorDaemonProc: null
    property var _cursorDaemonNext: null
    property var _cursorInflight: null

    function _cursorSetDaemon(pair, key, value, beforeTheme, beforeSize) {
        const request = {
            pair: pair, key: key, value: value,
            beforeTheme: beforeTheme, beforeSize: beforeSize
        }
        if (root._cursorDaemonProc !== null) {
            root._cursorDaemonNext = request
            return
        }
        root._sendCursorSet(request)
    }

    function _sendCursorSet(request) {
        let proc = null
        try {
            proc = cursorDaemonComponent.createObject(root, {
                command: ["vibranium", "--json", "cursor", "set"],
                stdinEnabled: true
            })
        } catch (e) {
            proc = null
        }
        if (proc === null) {
            root._cursorSettle(127, "", request)
            return
        }
        root._cursorDaemonProc = proc
        root._cursorInflight = request
        const payload = JSON.stringify({ theme: request.pair.theme, size: request.pair.size })
        proc.started.connect(() => {
            if (root._cursorDaemonProc !== proc) return
            try { proc.write(payload) } catch (e) { }
            proc.stdinEnabled = false
        })
        proc.exited.connect((code) => {
            if (root._cursorDaemonProc !== proc) return
            const out = String(proc.stdout.text || "")
            root._cursorDaemonProc = null
            cursorDaemonWatch.stop()
            try { proc.destroy() } catch (e) { }
            root._cursorSettle(code, out, request)
        })
        proc.running = true
        cursorDaemonWatch.restart()
    }

    function _cursorSettle(code, out, request) {
        root._cursorInflight = null
        if (code === 0) {
            let reply = null
            const body = String(out || "").trim()
            if (body !== "") {
                try { reply = JSON.parse(body) } catch (e) { reply = null }
            }
            const result = reply !== null && typeof reply === "object" ? reply.result : null
            const adjusted = result !== null && typeof result === "object"
                ? (result.cursor !== null && typeof result.cursor === "object" ? result.cursor : result)
                : null
            if (adjusted !== null) {
                const theme = typeof adjusted.theme === "string" && adjusted.theme.trim() !== ""
                    ? adjusted.theme.trim() : null
                const parsed = parseInt(adjusted.size, 10)
                if (theme !== null || !isNaN(parsed)) {
                    root._pubCursor = {
                        theme: theme !== null ? theme : request.pair.theme,
                        size: !isNaN(parsed) ? parsed : request.pair.size
                    }
                    root._publishCursor(root._pubCursor.theme, root._pubCursor.size)
                }
            }
        } else {
            Log.error("miscSettings: vibranium cursor set failed (exit " + code + ")")
            root._publishCursor(request.beforeTheme, request.beforeSize)
        }
        if (root._cursorDaemonNext !== null) {
            const nextReq = root._cursorDaemonNext
            root._cursorDaemonNext = null
            root._sendCursorSet(nextReq)
        }
    }

    function _cursorDaemonExpire() {
        const proc = root._cursorDaemonProc
        if (proc === null) return
        root._cursorDaemonProc = null
        try {
            proc.running = false
            proc.destroy()
        } catch (e) { }
        // The request that expired is the one in flight; it settles like a
        // nonzero exit, reverting its optimistic pair.
        const expired = root._cursorInflight
        root._cursorInflight = null
        if (expired !== null) {
            Log.error("miscSettings: vibranium cursor set did not answer")
            root._publishCursor(expired.beforeTheme, expired.beforeSize)
        }
        if (root._cursorDaemonNext !== null) {
            const nextReq = root._cursorDaemonNext
            root._cursorDaemonNext = null
            root._sendCursorSet(nextReq)
        }
    }

    // The option records are parsed once by SettingsCatalog and shared with
    // Settings._schema and the menu builder. A scan that changes an enum must
    // publish a fresh record through this store's index and schema; editing
    // the shared object would change every reader of the catalog at once.
    // _replaceBoundOptions below is only the imperative bridge to OptionHost.
    function _publishOption(key, patch) {
        const old = root._byKey[key]
        if (!old) return null
        const next = Object.assign({}, old, patch)
        const byKey = Object.assign({}, root._byKey)
        byKey[key] = next
        root._byKey = byKey
        const schema = root._schema
        if (schema) {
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
        return next
    }

    function _replaceBoundOptions(key) {
        const opt = root._byKey[key]
        if (!opt || !Array.isArray(opt.values)) return false
        const labels = opt.valueLabels && typeof opt.valueLabels === "object"
            ? opt.valueLabels : {}
        const choices = []
        for (let i = 0; i < opt.values.length; i++) {
            const value = opt.values[i]
            const valueKey = String(value)
            choices.push({
                value: value,
                label: labels[valueKey] !== undefined ? String(labels[valueKey]) : valueKey
            })
        }
        return OptionHost.replaceBoundOptions(key, choices)
    }

    function updateThemeOptions(themes) {
        if (!root._byKey["misc.cursorTheme"]) return
        const values = themes.map(t => t.folder)
        const labels = {}
        for (let t of themes) labels[t.folder] = t.pretty
        const cur = root.values["misc.cursorTheme"]
        let allValues = values
        if (values.indexOf(cur) < 0) {
            allValues = [cur].concat(values)
            if (labels[cur] === undefined) labels[cur] = cur
        }
        root._publishOption("misc.cursorTheme", {
            values: allValues, valueLabels: labels,
        })
        root.rev++
        root._replaceBoundOptions("misc.cursorTheme")
    }

    function updateSizeOptions(sizes, theme) {
        if (theme !== undefined && String(theme) !== String(root.values["misc.cursorTheme"])) return false
        if (!Array.isArray(sizes) || sizes.length === 0) return false
        if (!root._byKey["misc.cursorSize"]) return false
        const labels = {}
        for (let s of sizes) labels[String(s)] = String(s) + " px"
        root._publishOption("misc.cursorSize", {
            values: sizes.slice(),
            min: Math.min.apply(null, sizes),
            max: Math.max.apply(null, sizes),
            valueLabels: labels,
        })
        root.rev++
        root._replaceBoundOptions("misc.cursorSize")
        return true
    }

    // Sizes for a theme come from the adopted publication pairs: the
    // pair for the selected theme, when it carries sizes, repins the
    // size enum. No subprocess scan remains.
    function _scanCursorSizes(theme) {
        if (theme === undefined || theme === null || String(theme) === "") return
        const pair = root._pairForTheme(String(theme))
        if (pair !== null && pair.sizes.length > 0) root.updateSizeOptions(pair.sizes, String(theme))
    }

    // Parked reader for the quiesce hash of the legacy cursor state file
    // (see _quiesceData); never a values read path.
    FileView { id: stateReader; printErrors: false }

    // The publication edge: one watched manifest gates
    // every adoption. A missing manifest stays silent (no publication to
    // adopt yet), and the watcher fires again when the file appears.
    FileView {
        id: miscPubManifest

        path: root._pubManifestPath
        watchChanges: true
        printErrors: false
        onFileChanged: miscPubManifest.reload()
        onLoaded: root._onManifestLoaded()
        onLoadFailed: (error) => root._onManifestFailed(error)
    }

    // Parked blockLoading reader for misc.pub.json, loaded fresh on each
    // adoption pass - see _adoptFromManifest for the revision gate.
    FileView {
        id: miscPubLoader

        blockLoading: true
        printErrors: false
        onLoadFailed: (error) => { root._pubLoadFailed = true }
    }

    Component {
        id: cursorDaemonComponent
        Process {
            stdout: StdioCollector {}
            stderr: StdioCollector {}
        }
    }

    // The cursor-set watchdog mirrors Settings.qml's transact watchdog: a
    // missing vibranium binary never reports an exit, so a deadline is
    // the only settlement.
    Timer {
        id: cursorDaemonWatch
        interval: 5000
        repeat: false
        onTriggered: root._cursorDaemonExpire()
    }

}
