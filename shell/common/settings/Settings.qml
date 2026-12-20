pragma Singleton
pragma ComponentBehavior: Bound
import QtQml
import Quickshell
import Quickshell.Io
import qs.common
import "SettingsLib.js" as SL
import "ShardStore.js" as ShardStore
import "../text/UnitIpc.js" as UnitIpc
import Vibranium.Common.Core 1.0

// Schema-driven settings store. Single source of truth for every managed
// option:
//
// schema $VIBRANIUM/shell/common/settings/catalog.jsonc (one file:
// settings `pages` plus menu `menus`)
// user ~/.config/vibranium/settings.json (sparse overrides)
//
// File layout: EVERYTHING except "options" lives under the "shell"
// namespace - shell.wallpaper.*, shell.lockscreen.*,
// shell.statusbar.* - because those belong to the Quickshell shell.
// "options" holds the VIBRANIUM_* env-projected overrides. The old
// flat layout (top-level wallpaper/lockscreen/statusbar) folds into
// shell.* on load and is rewritten in normalized shape on next flush.
// bash env $VIBRANIUM_RUNTIME/settings.env (atomic swap,
// single bash contract; a watcher re-renders it if the file
// is deleted or tampered with while the shell runs)
//
// Validation happens here, once, on the write path. Bash scripts never
// validate - they source an already-valid env projection. The menu binds
// rows through var-keyed items and listens to optionChanged for reverse
// sync; IPC target "settings" exposes get/set/toggle/dump/reload, and
// status reports the fault state and the rejected-override count.
//
// Persistence is non-destructive: a rejected override runs the session on
// the schema default and never reaches the file, and a file the store
// cannot read (malformed, unreadable, unwritable) is left exactly as it is
// while the fault holds the write back.
//
// Ownership split: the pure algorithm of validation, schema indexing,
// composition and the raw-section shape lives in SettingsLib.js, and this
// file keeps every VALUE, every watcher, every signal and every write. The
// functions below that remain here are committing wrappers - they read this
// store's state, hand it to a pure helper and publish the result back into
// the same fields, so the lib is never a second copy of anything. Watchers,
// the rev counter and the invalidation path are deliberately untouched.
//
// Extra sections of settings.json outside the schema (wallpa)
// stay file-native: preserved verbatim on every flush, mutated through
// their typed setters below. A key under shell the schema does not manage
// is carried the same way, as a foreign field, whoever once read it. The
// statusbar subtree is schema-managed (enabled/position/showBorder/
// layout + module toggles).
//
// Daemon client: this
// store is a client of vibranium - it reads settings.pub.json gated by
// the manifest revision and writes through `vibranium settings
// transact` behind an optimistic local apply, so the daemon stays the
// single writer of settings.json and settings.env. There is no direct
// settings.json read or write path in this file. The public API below
// (value, setOption, toggleOption, the shards, values, rev, ready, the
// typed projections) is unchanged.
Singleton {
  id: root

  // Eager-boot hook for shell.qml, matching the Menu/Wallpaper pattern.
  readonly property string tag: "settings"

  // Flips true once schema + user data landed; consumers gate first paint.
  property bool ready: false

  // Coarse "something changed" signal, bumped on every mutation. DEFERRED:
  // _commit schedules the bump instead of doing it inline, so for up to one
  // event-loop turn `rev` still names the PREVIOUS generation while `values`
  // already holds the new one. Consequences, both intentional:
  //
  // - a reader that captures rev in a binding is simply re-evaluated a
  // turn later. Every such reader also captures `values` (through
  // value), which IS replaced synchronously, so nothing settles late.
  // - a reader that READS rev as a value and compares it against something
  // recorded earlier (a cache signature, a "did it change" probe) can
  // observe the gap and is wrong. Do not do that. Sign such a structure
  // on `values`, whose replacement is synchronous in both writers
  // (_commit, _publish). Menu._buildFromFile's bundle cache is the one
  // such reader in the tree.
  //
  // The two signal mutations outside _commit (a source/write fault, a raw
  // section edit) bump rev synchronously: nothing defers them, so they are
  // not part of the gap this comment is about.
  property int rev: 0

  // Parsed schema: ordered category sections plus canonical key lookup.
  property var _schema: null
  readonly property var sections: root._schema ? root._schema.sections : []

  // Resolved values, sharded by key so a one-key write does not re-evaluate
  // every reader in the tree.
  //
  // A binding captures every property its expression reads. `value(key)` used
  // to read `values` and nothing else, so writing ONE key replaced the map
  // and re-evaluated all 64 value readers - measured at 30ms of synchronous
  // UI-thread stall before the menu even heard a toggle had happened. That is
  // O(readers) per write, the wrong shape for a keyed lookup.
  //
  // So the map is split eight ways and `value` reads only the shard its key
  // hashes to: a write replaces one shard and re-evaluates roughly an eighth
  // of the readers. The shards must be eight SEPARATE properties - an indexed
  // read into one `var` array captures the whole array and every shard would
  // invalidate together, which is the thing being fixed.
  //
  // Hash collisions cost a little redundant work and can never miss an
  // update, which is the right way round for an invalidation scheme. The
  // eight-way split is arbitrary; it only divides ~64 readers into ~8 groups.
  property var _shard0: ({})

  property var _shard1: ({})

  property var _shard2: ({})

  property var _shard3: ({})

  property var _shard4: ({})

  property var _shard5: ({})

  property var _shard6: ({})

  property var _shard7: ({})

  // The whole map, for the few readers that iterate it. Derived from the
  // shards, so the shards stay the single source of truth and this cannot
  // drift from them. It notifies whenever any shard does, which is exactly
  // the old behavior for whole-store readers.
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
  // that never changes; value asked for it again on every binding
  // re-evaluation (62 call sites, re-run per rev) for an answer already
  // known. Mutated in place, not published, for the reason the other maps
  // here are: this is a lookup table, not state a binding observes.
  property var _shardMemo: Object.create(null)

  // The store itself is ShardStore.js: the sharding rule, the per-shard map
  // and its republish, and the whole-set replace. HyprlandSettings publishes
  // the same eight maps and now shares them rather than keeping a second copy
  // of the rule, which is how the two could disagree about a key's shard.
  //
  // These four forwarders keep every call site in this file spelled the same
  // as before.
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

  // Sparse user overrides, keyed canonically. Only normalized,
  // schema-valid values live here: this map is the single input to
  // persistence, so an invalid raw override cannot reach the file.
  property var _overrides: ({})

  // Parsed source of the last resolve, kept verbatim for diagnostics.
  // Unlike _lastRaw it is never rewritten by a commit or a flush.
  property var _raw: ({})

  // One message per override the schema rejected on the last load.
  property var _issues: []

  // Fault state. "" is healthy. A source fault ("malformed" | "unreadable")
  // means the user file is not something this store may write over; a
  // write fault ("readonly") means the write itself failed. Either one
  // blocks the user-file write while the session keeps running on schema
  // defaults and a freshly rendered env projection.
  property string fault: ""
  property string writeFault: ""
  readonly property bool faulted: root.fault !== "" || root.writeFault !== ""

  // Keys committed since the last flush; survives a publication re-apply
  // while a daemon transaction is in flight.
  property var _dirty: ({})

  // Last parsed user file this store is still willing to persist from,
  // kept verbatim for foreign-section preservation.
  property var _lastRaw: {}

  // --- vibranium publication client ---
  //
  // The daemon resolves VIBRANIUM_RUNTIME first, and the
  // publication dir hangs off it; $XDG_RUNTIME_DIR/vibranium is the same
  // place when VIBRANIUM_RUNTIME is unset.
  readonly property string _runtimeBase: {
    const rt = Paths.vibraniumRuntime
    if (rt !== "" && rt !== null && rt !== undefined) return rt
    const xdg = Quickshell.env("XDG_RUNTIME_DIR")
    return (xdg !== null && xdg !== "" ? xdg : "") + "/vibranium"
  }
  readonly property string _pubDir: root._runtimeBase + "/pub"
  readonly property string _pubManifestPath: root._pubDir + "/manifest.json"
  readonly property string _pubSettingsPath: root._pubDir + "/settings.pub.json"
  readonly property string _hooksDonePath: root._runtimeBase + "/hooks.done"

  // True once a manifest-verified publication has been adopted: from then
  // on this store is the daemon's client in the steady state (before the
  // first adoption it still writes only through the daemon CLI).
  property bool _pubMode: false

  // Revision/epoch of the last adopted publication. An epoch change is a
  // gap: the next adoption replaces every shard.
  property int _pubRevision: -1
  property string _pubEpoch: ""
  property bool _pubPending: false
  property bool _pubForceAdopt: false
  property bool _pubLoadFailed: false

  // Migration quiesce: when true, every write path of this
  // store (schema commits, raw sections, the misc projection's own store is
  // quiesced alongside) refuses exactly like a write fault, while reads -
  // shards, publications, the direct file load - keep working. Set only by
  // quiesce below, cleared only by unquiesce.
  property bool _quiesced: false

  signal optionChanged(string key, var value)
  signal optionError(string key, string message)

  readonly property bool wallpaperEnabled: root.value("shell.wallpaper.enabled") !== false
  // The bar's master switch is a schema option (values.read, instant) that
  // flushes to the same shell.statusbar.enabled leaf; raw statusbar readers
  // that also name it stay in sync via the flush-echo. Guarded to true
  // before the schema catalog lands.
  readonly property bool statusbarEnabled: root.value("shell.statusbar.enabled") !== false
  readonly property bool statusbarShowBorder: root.value("shell.statusbar.showBorder") === true
  // SystemUpdates island heavy-backlog caution (red box + red total).
  // Default on; the island folds every consumer off the same flag.
  readonly property bool statusbarSystemUpdatesHeavyWarning: root.value("shell.statusbar.systemUpdatesHeavyWarning") !== false

  readonly property bool blurBackground: root.value("shell.lockscreen.blurBackground") !== false
  readonly property string lockscreenBlurPower: {
        const v = root.value("shell.lockscreen.blurPower")
    return root.blurPowerLevels.indexOf(v) >= 0 ? v : "medium"
  }
  // Backdrop source mode. Any malformed or missing value resolves to screen
  // so pre-existing configs keep the captured-screen backdrop unchanged.
  // "none" paints the plain theme background and skips the backdrop layer.
  readonly property string lockscreenBackgroundMode: {
        const v = root.value("shell.lockscreen.backgroundMode")
    return v === "background" || v === "none" ? v : "screen"
  }
  // Backdrop vignette level. Unknown or missing values resolve to off so
  // pre-existing configs keep the unmodified backdrop.
  readonly property string lockscreenVignette: {
        const v = root.value("shell.lockscreen.vignette")
    return root.vignetteLevels.indexOf(v) >= 0 ? v : "off"
  }
  // The one backdrop dim level, used whether or not the backdrop is blurred.
  readonly property int lockscreenDim: {
        const v = root.value("shell.lockscreen.dim")
    return typeof v === "number" && v >= 0 && v <= 100 ? v : 50
  }
  // Shared scrim for the MenuLib overlays. The cap mirrors the catalog range:
  // an out-of-band config never lands as an unreadable or invisible surface.
  readonly property bool menuDimBackground: root.value("shell.menu.dimBackground") !== false
  readonly property real menuDimLevel: {
        const v = root.value("shell.menu.dimLevel")
    return Math.max(15, Math.min(75, typeof v === "number" ? v : 45)) / 100
  }
  // Same floor idea for the card halo: an out-of-band value cannot dim it
  // below a still-visible alpha.
  readonly property int menuShadowIntensity: {
        const v = root.value("shell.menu.shadowIntensity")
    return Math.max(25, Math.min(100, typeof v === "number" ? v : 30))
  }
  readonly property bool lockscreenClock: root.value("shell.lockscreen.clock") === true
  readonly property bool lockscreenDate: root.value("shell.lockscreen.date") === true
  readonly property bool lockscreenSeconds: root.value("shell.lockscreen.seconds") === true
  readonly property bool lockscreenNowPlaying: root.value("shell.lockscreen.nowPlaying") !== false
  readonly property bool lockscreenPauseMusic: root.value("shell.lockscreen.pauseMusic") !== false
  // Idle fade of the password field. Deliberately off by default: the delay
  // mirrors the catalog range, so a hand-edited store cannot turn the timer
  // into an immediate or an unreachable fade.
  readonly property bool lockscreenAutohide: root.value("shell.lockscreen.autohide") === true
  readonly property int lockscreenAutohideDelay: {
    const v = root.value("shell.lockscreen.autohideDelay")
    return typeof v === "number" && v >= 3 && v <= 300 ? Math.round(v) : 15
  }
  // Grace is a master switch over a window length. The lock surface consumes
  // one effective seconds value, so a disabled switch folds it to zero. The
  // bounds mirror the catalog range, so an edited store cannot arm an
  // unbounded or unreachable window.
  readonly property bool lockscreenGrace: root.value("shell.lockscreen.grace") !== false
  readonly property int lockscreenGraceSeconds: {
    if (!root.lockscreenGrace) return 0
    const v = root.value("shell.lockscreen.graceSeconds")
    return typeof v === "number" && v >= 1 && v <= 60 ? Math.round(v) : 5
  }
  // The always-on copy of the capture dots for when the bar cannot be seen
  // (a fullscreen toplevel covers the bar's Bottom layer surface). Default
  // on: an indicator that vanishes under a fullscreen app is the case the
  // overlay exists for, and a capture is exactly what a user must not miss.
  readonly property bool privacyOverlay: root.value("shell.privacy.overlay") !== false

  // There is deliberately no log-level projection here. The log is configured
  // by `VIBRANIUM_SHELL_LOG` alone, so this store has no `shell.log` or
  // `shell.logScopes` key to project - and no reason to know the log layer
  // exists. A settings option the logger does not read is worse than none: it
  // looks like it works.
  // Corner the overlay dots sit in. A malformed persisted value resolves to
  // top-right so a file that predates the setting, or an edited one, keeps a
  // corner rather than collapsing the row off-screen.
  readonly property string privacyPosition: {
        const v = root.value("shell.privacy.position")
    return root.privacyPositions.indexOf(v) >= 0 ? v : "top-right"
  }

  // --- night light (shell.nightLight.*) ---
  // The filter state lives in wshift, outside the shell, so these projections
  // carry the settings-side intent that the convergence in _commit pushes into
  // the daemon. The schema owns validation; a malformed persisted value falls
  // back to the schema default here.
  readonly property bool nightLightEnabled: root.value("shell.nightLight.enabled") === true

  // Kelvin bounds match the daemon's own range (1000..20000), so a value this
  // store accepts is never refused on the way through the socket.
  function _kelvin(v, fallback) {
    return typeof v === "number" && v >= 1000 && v <= 20000 ? Math.round(v) : fallback
  }
  function _gamma(v, fallback) {
    return typeof v === "number" && v >= 0 && v <= 200 ? Math.round(v) : fallback
  }
  // HH:MM, the one shape the daemon parses for a profile window.
  function _clock(v, fallback) {
    return typeof v === "string" && /^([01][0-9]|2[0-3]):[0-5][0-9]$/.test(v) ? v : fallback
  }

  readonly property int nightLightTemperature: root._kelvin(root.value("shell.nightLight.temperature"), 3000)
  readonly property int nightLightGamma: root._gamma(root.value("shell.nightLight.gamma"), 100)
  readonly property int nightLightStep: {
    const v = root.value("shell.nightLight.step")
    return typeof v === "number" && v >= 50 && v <= 1000 ? Math.round(v) : 100
  }
  readonly property bool nightLightSchedule: root.value("shell.nightLight.schedule.enabled") === true
  readonly property string nightLightDayStart: root._clock(root.value("shell.nightLight.schedule.dayStart"), "07:00")
  readonly property string nightLightNightStart: root._clock(root.value("shell.nightLight.schedule.nightStart"), "19:00")
  readonly property int nightLightDayTemperature: root._kelvin(root.value("shell.nightLight.schedule.dayTemperature"), 6500)
  readonly property int nightLightNightTemperature: root._kelvin(root.value("shell.nightLight.schedule.nightTemperature"), 3000)
  readonly property int nightLightDayGamma: root._gamma(root.value("shell.nightLight.schedule.dayGamma"), 100)
  readonly property int nightLightNightGamma: root._gamma(root.value("shell.nightLight.schedule.nightGamma"), 100)

  // One convergence request for the whole night-light namespace, built from
  // the committed values so a burst of slider writes sends one packet per
  // flush rather than one per tick. The daemon owns the fade, the schedule
  // clock and the config file; this store never writes wshift's config and
  // never runs its CLI.
  function _nightLightRequest() {
    return {
      cmd: "nightlight",
      enabled: root.nightLightEnabled,
      temperature: root.nightLightTemperature,
      gamma: root.nightLightGamma,
      schedule: {
        enabled: root.nightLightSchedule,
        dayStart: root.nightLightDayStart,
        nightStart: root.nightLightNightStart,
        dayTemperature: root.nightLightDayTemperature,
        nightTemperature: root.nightLightNightTemperature,
        dayGamma: root.nightLightDayGamma,
        nightGamma: root.nightLightNightGamma
      }
    }
  }

  // The convergence is one owned child, not a queued shell command: the reply
  // is read back so a refusal (a blocked CTM client, a dead daemon) is
  // reported instead of silently leaving the UI out of step.
  property string nightLightFault: ""
  property bool _nightLightPending: false
  property var _nightLightNext: null

  function _applyNightLight() {
    // A write landed mid-request: keep only the newest snapshot, so a dragged
    // slider sends one trailing packet instead of a backlog of stale ones.
    if (root._nightLightPending) {
      root._nightLightNext = root._nightLightRequest()
      return
    }
    const request = root._nightLightRequest()
    root._nightLightPending = true
    root._nightLightProc = nightLightComponent.createObject(root, {
      command: ["vb-core-shift", JSON.stringify(request)]
    })
    if (root._nightLightProc === null) {
      root._nightLightSettle(127, "could not start vb-core-shift")
      return
    }
    const proc = root._nightLightProc
    proc.exited.connect(code => {
      // The watchdog may have retired this request and started the next one;
      // a late exit of the retired child must not settle the new request.
      if (root._nightLightProc !== proc) return
      root._nightLightSettle(code, String(proc.stderr.text || "").trim())
    })
    root._nightLightProc.running = true
    // A missing executable never reports an exit, so the watchdog is the only
    // thing that clears the request in that case. The client gives up after
    // two seconds; a second of slack lets it write its own error first.
    nightLightWatch.restart()
  }

  // One terminal transition per request: clear the pending flag, report the
  // refusal, release the child, then send the coalesced follow-up if any.
  function _nightLightSettle(code, error) {
    nightLightWatch.stop()
    const proc = root._nightLightProc
    root._nightLightProc = null
    if (proc !== null) {
      proc.running = false
      proc.destroy()
    }
    if (!root._nightLightPending) return
    root._nightLightPending = false
    root.nightLightFault = code === 0 ? "" : (error !== "" ? error : "wshift refused the request")
    if (code !== 0) Log.at("settings").warn("night light: " + root.nightLightFault)
    if (root._nightLightNext !== null) root._applyNightLight()
  }

  // Schema-managed key: read the shard-backed option, not the raw map. The
  // raw view is owned by the flush echo, so it still holds the previous
  // position for one tick after a commit; the bar reads the option directly.
  // Guarded like the other projections so a malformed persisted value cannot
  // collapse the bar off-screen.
  readonly property string statusbarPosition: {
        const v = root.value("shell.statusbar.position")
    return root.statusbarPositions.indexOf(v) >= 0 ? v : "top"
  }

  // Zone layout: single source of truth for the bar (shell.statusbar.layout,
  // default in settings.jsonc). Zones hold EVERY known slot in its last
  // dragged order - including disabled ones - while `disabled` is a dumb
  // on/off list of static module ids. Disabled ids keep their zone gaps,
  // so re-enabling restores order. Owned dynamic modules (caffeine, timer,
  // recording, readingMode, update) live in zones too but never enter
  // `disabled`: they cannot be disabled, only re-arranged, and control
  // their own visibility internally. The store holds a schema-valid
  // layout, so the single structural gate (SL.validateLayout) is all the
  // read path needs; a rejected value falls back to the schema default.
  readonly property var statusbarLayout: {
        const check = SL.validateLayout(root.value("shell.statusbar.layout"))
    if (!check.error) return check.value
    const opt = root.byKey("shell.statusbar.layout")
    return opt !== null ? opt.default : { left: [], center: [], right: [], disabled: [] }
  }

  readonly property var blurPowerLevels: ["low", "medium", "high"]
  readonly property var vignetteLevels: ["off", "small", "medium", "large", "gigantic"]
  readonly property var statusbarPositions: ["top", "bottom"]
  readonly property var privacyPositions: ["top-right", "top-left", "bottom-right", "bottom-left"]

  // --- idle daemon settings (shell.idle) ---
  //
  // Persisted as one object under the idle namespace: an enabled flag
  // plus a strictly increasing timer list in seconds. SettingsLib owns the
  // contract - one positive integer seconds/minutes field, known actions,
  // known declared class, strict order - and a write path here rejects
  // rather than committing a list that breaks it. An empty list is legal in
  // any state: a daemon with nothing armed simply never fires.
  //
  // A row's declared class is what the daemon's inhibitor guard reads, so
  // the shipped rows declare theirs: a lock command guarded by the idle
  // blockers, a suspend command by the sleep blockers. Every timer is a
  // command - there is no lock or suspend action to pick - so the shipped
  // list is the project's own session verbs, the same two the catalog
  // ships.

  // The shipped list answers only when the schema never landed. The catalog
  // default is the one source of truth while it exists, so the two cannot
  // drift into a shape mismatch that makes every timer commit look deviant.
  readonly property var _fallbackIdleTimers: [
    { seconds: 600, action: "command", command: "vb-shell session lock", commandClass: "lock" },
    { seconds: 900, action: "command", command: "vb-shell session suspend", commandClass: "suspend" }
  ]

  readonly property var _defaultIdleTimers: {
    const opt = root.byKey("shell.idle.timers")
    if (opt !== null && Array.isArray(opt.default)) return opt.default.slice()
    return root._fallbackIdleTimers.slice()
  }

  readonly property bool idleEnabled: root.value("shell.idle.enabled") !== false

  // Validated timer list from the store. Structural validation lives in
  // SettingsLib (one validator, unit-tested); the fallback to the default
  // list is the feature policy: the daemon must always arm. A valid empty
  // list stays empty in any state - nothing armed, nothing fires. Rows
  // stored before the class field existed are reconciled on read against
  // the session verbs Vibranium itself runs, so a stored lock or suspend
  // timer reaches the inhibitor guard instead of running ungated.
  readonly property var idleTimers: {
        const list = root.value("shell.idle.timers")
    if (SL.validateIdleTimers(list) !== "") return root._defaultIdleTimers.slice()
    return SL.normalizeIdleTimers(list)
  }

  // Write-path validation used by Settings and the idle IPC surface.
  // Returns "" when `list` is a legal timer list, else an error string.
  // Pure logic lives in SettingsLib (unit-tested); this stays a thin
  // wrapper so the daemon and IPC keep calling Settings.
  function validateIdleTimers(list) {
    return SL.validateIdleTimers(list)
  }

  // Whether the read path declares this command on its own, which is what
  // stops a writer from "clearing" a declaration that comes straight back.
  function declaresOwnCommand(command) {
    return SL.declaresOwnCommand(command)
  }

  // Commit a validated timer list. Returns an error string when
  // rejected; on success the prior configuration is replaced atomically.
  function setIdleTimers(list) {
    if (root._quiesced) return "the settings writer is quiesced"
    const err = root.validateIdleTimers(list)
    if (err !== "") {
      return err
    }
    root._commit("shell.idle.timers", SL.buildIdleTimerRows(list), "")
    return ""
  }

  // Commit the enabled flag. Returns an error string when rejected. The
  // accepted spellings are SettingsLib's; the message names this key.
  function setIdleEnabled(v) {
    if (root._quiesced) return "the settings writer is quiesced"
    const check = SL.coerceBool(v)
    if (!check.ok) return "enabled must be true or false"
    root._commit("shell.idle.enabled", check.value, "")
    return ""
  }

  Component.onCompleted: {
    IpcRouter.register("settings", root, {
      "settings.get": function (a) { return ipc.get(a.key) },
      "settings.set": function (_a, c) { return ipc.set(c.tokens.key, c.tokens.json) },
      "settings.toggle": function (a) { return ipc.toggle(a.key) },
      "settings.dump": function () { return ipc.dump() },
      "settings.reload": function () { return ipc.reload() },
      // Constant in-process bridge to the resident fontPicker registration.
      // No arbitrary member is selected from an argv name.
      "settings.fonts.reload": function () { return Registry.call("fontPicker", "refresh") },
      "settings.status": function () { return ipc.status() },
      "settings.ping": function () { return ipc.ping() },
      "settings.quiesce": function () { return ipc.quiesce() },
      "settings.unquiesce": function () { return ipc.unquiesce() }
    })
    Registry.offer("settings", {
      title: "Settings",
      description: "Read and write shell settings",
      verbNames: [
        "dump",
        "get",
        "reload",
        "set",
        "toggle",
        "status",
        "help",
        "ping",
        "quiesce",
        "unquiesce",
      ]
    })
    // Single deterministic boot chain: schema scan, then the manifest
    // watcher's publication adoption (parked in _adoptFromManifest until
    // the schema exists, then retried from _schemaDone).
    root._loadSchema()
  }
  Component.onDestruction: {
    IpcRouter.unregister("settings", root)
  }

  // --- generic store API ---

  // Non-copying read for hot bindings. A reader's binding captures
  // `values` through this property read, so replacing the map is what
  // re-evaluates it. It must NOT also capture `rev`: a commit replaces
  // `values` and bumps `rev`, and a reader bound to both would be
  // evaluated once per write, doubling the store's invalidation cost on
  // every toggle. Consumers that need the broader "something changed"
  // signal capture `rev` themselves and keep doing so.
  function value(key) {
    // Reads the key's shard, NOT `values`: that read is the dependency the
    // caller's binding takes, and it is narrow on purpose - see the note on
    // _shard0.
    return root._shardOfMap(key)[key]
  }

  function setOption(key, v, hook) {
    const opt = root.byKey(key)
    if (!opt) {
      root.optionError(key, "unknown option")
      return false
    }
    // misc.* values are owned by MiscSettings (the daemon misc pair) and
    // are never persistable here: a settings transact would not carry
    // them, so committing one would report success, change nothing on
    // disk, and be reverted by the next publish. Route the write to the
    // store that owns the pair.
    if (root._quiesced) {
      root._setWriteFault("quiesced")
      root.optionError(key, "the settings writer is quiesced")
      return false
    }
    if (opt.misc) return root._setMisc(key, v)
    const check = SL.validateValue(opt, v)
    if (!check.ok) {
      root.optionError(key, check.error)
      return false
    }
    // A generic write of the timer list takes the same canonical path as
    // setIdleTimers: a legacy minutes row lands as seconds, and only known
    // fields are persisted.
    root._commit(key, key === "shell.idle.timers" && opt.type === "timers"
      ? SL.buildIdleTimerRows(check.value) : check.value, hook || "")
    return true
  }

  // The misc half of setOption. MiscSettings validates with the same option
  // record and the same SettingsLib rule, and its optionChanged is what
  // refreshes this store's shard for the key.
  function _setMisc(key, v) {
    const check = SL.validateValue(root.byKey(key), v)
    if (!check.ok) {
      root.optionError(key, check.error)
      return false
    }
    if (typeof MiscSettings === "undefined" || !MiscSettings.ready) {
      root.optionError(key, "the misc settings store is not ready")
      return false
    }
    if (!MiscSettings.setOption(key, check.value)) {
      root.optionError(key, "the misc settings store refused the value")
      return false
    }
    return true
  }

  function toggleOption(key, hook) {
    const cur = root.value(key)
    return root.setOption(key, !(cur === true), hook)
  }

  function byKey(key) {
    return root._schema && root._schema.byKey[key] !== undefined ? root._schema.byKey[key] : null
  }

  // Evaluate a normalized showIf list against current values. Transitive
  // + cycle-safe (see SettingsLib.conditionsMet).
  function conditionsMet(showIf) {
    if (!root._schema) return true
    root.rev
    return SL.conditionsMet(root._schema.byKey, root.values, showIf)
  }

  // Coalesced rev bump. A commit invalidates the whole dependent set
  // twice: once by replacing `values`, once by bumping `rev`. Both passes
  // are synchronous and each one is expensive, so doing them in the same
  // turn made every settings write a single stall of roughly the sum of
  // the two - and `optionChanged`, which is what a listener such as the
  // menu's conditional reveal waits on, could not be delivered until the
  // second pass had finished. Deferring the bump keeps both signals and
  // their meaning; it only moves one pass to the next turn, which halves
  // the worst-case stall and lets the commit be observed immediately.
  // Coalesced so a burst of commits in one tick costs one bump, not one
  // per commit.
  property bool _revPending: false

  function _bumpRev() {
    root.rev++
  }

  function _scheduleRevBump() {
    if (root._revPending) return
    root._revPending = true
    // The flag is cleared BEFORE the bump, so a commit raised from inside
    // the bump's own invalidation pass schedules a fresh bump instead of
    // being swallowed: no write can lose its bump.
    Qt.callLater(() => {
      root._revPending = false
      root._bumpRev()
    })
  }

  function _commit(key, v, hook) {
    // Quiesce defense in depth: setOption/setIdle* gate first, so this only
    // catches a future caller that reaches the funnel directly.
    if (root._quiesced) {
      root.optionError(key, "the settings writer is quiesced")
      return
    }
    // Read BEFORE the shard is replaced: the line reports a transition, so
    // both sides of it have to be real values rather than the new one twice.
    // The shard map is read directly rather than through `value` so this
    // does not touch `rev` - a commit that registered a dependency on the
    // store's own invalidation would be a cycle. A `setOption` refused
    // upstream never reaches here, so this fires on a change, not an attempt.
    const before = root._shardOfMap(key)[key]

    // One key changes, so one shard is replaced. `values` is derived and
    // follows; nothing here rebuilds the whole map for the readers that
    // iterate it.
    root._putShard(key, v)

    // Every option change is one INFO line, under a CLAIMED `settings` scope
    // rather than the derived `settings.settings`: the file and the domain are
    // not the same name, and `at` is what that is for.
    //
    // The values go through `summarize` and never through `stringify` - a bar
    // layout is a thirty-field object and an array is never joined, so neither
    // is printed whole.
    const line = Log.at("settings")
    if (key.indexOf(".") < 0) {
      // A key with NO dot is an `env.*` projection: bare names
      // (`RECORDING_FPS`), landing in `settings.json:options`, and the one
      // option family whose value a user can paste a token into. The name is a
      // fixed catalog enum and is safe; the value is not, so both sides are
      // hidden and what remains is the key alone.
      //
      // DEBUG, not INFO: a line carrying a key name and two `<hidden>`s answers
      // almost nothing at the level a reader is reading for "what did the shell
      // do", and these writes are the store maintaining a projection rather
      // than a person changing a setting. The rendered env file is
      // daemon-owned output and no path reads values back out of it.
      line.debug(key + ": <hidden>, env projection")
    } else {
      line.info(key + ": " + LogSpec.summarize(before) + " > " + LogSpec.summarize(v))
      // Whether the new value deviates from the schema default is what decides
      // if it is written to the user file at all, so a setting that "did not
      // save" is almost always this rather than a failed write. The default is
      // read again here rather than reusing the `def` further down, which is
      // declared after this block and would be a reference before its
      // initialisation.
      line.debug(key + " " + (SL.valuesEqual(v, root.byKey(key).default)
        ? "matches the default, not written"
        : "deviant, written as an override"))
    }

    // Overlay rule: the user file holds deviants only. A value that
    // matches the schema default holds no override - setting an option
    // back to its default removes it from the file again. The comparison
    // itself is SettingsLib's, so the store and its test simulation run
    // one definition of "this value is a deviant".
    const def = root.byKey(key).default
    const ov = Object.assign({}, root._overrides)
    if (SL.valuesEqual(v, def)) delete ov[key]
    else ov[key] = v
    root._overrides = ov
    root._dirty[key] = true

    // The signal goes out while `rev` still names the previous generation -
    // by design, and the deferred bump is what keeps it that way: the signal
    // and the bump are one event-loop turn apart. A handler that
    // needs to know "the store moved" must read `values` (or the signal's
    // own payload), never `rev`; see the note on `rev`.
    root.optionChanged(key, v)
    root._scheduleRevBump()

    // The optimistic value is already in the shard above, so the UI
    // never waits on the daemon. The CommitQueue carries it to
    // `vibranium settings transact`; the reply decides the revert on
    // failure and carries the hook to run on success.
    // The pre-write value is kept once per key as the revert base.
    const qkey = "set:" + key
    if (!(qkey in root._baseValues)) root._baseValues[qkey] = before
    root._queueOp({ kind: "set", qkey: qkey, key: key, value: v, hook: hook || "", section: "" })
    // Night light lives in wshift, outside the shell. Every key of that
    // namespace must converge the daemon from EVERY write path: the bar
    // indicator is optional and absent when hidden or disabled, which left the
    // settings rows inert. The request is built at flush time from the
    // committed values, so a burst of writes sends one packet.
    if (key.indexOf("shell.nightLight.") === 0) root._pendingNightLight = true
    root._scheduleFlush()
  }

  // --- schema loading ---

  // What keeps the set all-or-nothing is that parseUnifiedCatalog throws
  // on an empty or unreadable file (JSON.parse of the stripped text),
  // the caller's try/catch drops the catalog, and the store is left with
  // no options. That is why the failure is reported rather than
  // swallowed: a store with no options is a settings page that says
  // nothing, and the reason belongs in the log.
  function _loadSchema() {
    // The unified catalog: one file holding settings `pages` plus menu
    // `menus`. It is the only catalog - there is no second copy to fall
    // back to, so a catalog that cannot be read leaves the store with
    // no options and says why.
    // One read and one parse for all three stores (see SettingsCatalog). The
    // catalog is ~5k lines, and each store paying for it on the floor was
    // three blocking parses of the same bytes before the first frame.
    const catalog = SettingsCatalog.load()
    if (!catalog) {
      Log.error("settings: " + SettingsCatalog.error)
      root._schemaDone()
      return
    }
    // This store owns the shell/env groups: hypr pages ride the same file
    // for the Hyprland store, and misc.* options resolve here too so
    // menuPages can carry MiscSettings' live cursor values into the one
    // menu tree (MiscSettings stays the single writer). The group
    // is the ownership - including the items-only page (bar-modules), which
    // carries no option to infer it from.
    const kept = []
    for (let i = 0; i < catalog.sections.length; i++) {
      const pg = catalog.sections[i]
      if (pg.group !== "shell" && pg.group !== "env") continue
      kept.push(pg)
    }
    root._collected = kept
    root._collectedRootWidth = catalog.rootWidth || 0
    root._collectedRootTitle = catalog.rootTitle || ""
    root._schemaDone()
  }

  property int _collectedRootWidth: 0
  property string _collectedRootTitle: ""

  function _schemaDone() {
    root._schema = SL.buildSchema(root._collected, root._collectedRootWidth, root._collectedRootTitle)
    root._collected = []
    // Seed the shards from the schema defaults so readers see the
    // catalog values before the first publication lands (the adoption
    // below, in this same turn when a manifest is already parked,
    // replaces them with the daemon's resolved values).
    const init = {}
    for (const k in root._schema.byKey) init[k] = root._schema.byKey[k].default
    root._replaceAllShards(root._overlayMisc(init))
    root.ready = true
    // A manifest that landed before the schema existed is adopted now:
    // _adoptFromManifest parks on !_schema, and this is its retry edge.
    // The !pubMode arm covers a parked adoption whose flag a failed
    // load cleared before this edge ran.
    if (root._pubPending || !root._pubMode) {
      root._pubPending = false
      root._adoptFromManifest(pubManifest.text())
    }
  }

  property var _collected: []

  // The one writer of `fault`, so a transition is one event and cannot be
  // missed by a reader watching the property. A clear is a transition like
  // any other: a session that reads unreadable and then parses again is worth
  // seeing on both ends, and `kind` is the whole claim - nothing about the
  // user's file travels with it.
  function _setFault(kind) {
    if (root.fault === kind) return
    root.fault = kind
    root.rev++
  }

  // The write half, kept apart because the two clear on different evidence: a
  // source fault outlives a reload until the file parses again, while a write
  // fault retires on the next save that lands.
  function _setWriteFault(kind) {
    if (root.writeFault === kind) return
    root.writeFault = kind
    root.rev++
  }

  // --- daemon publication adoption ---
  //
  // One manifest FileView (watchChanges) is the only publication edge: on
  // a revision change it reads settings.pub.json through the blockLoading
  // pubLoader and accepts it only when its revision equals the manifest
  // revision. A mismatch is a torn read in flight - the adoption is
  // dropped and the next manifest change retries, so a half-written
  // publication can never be adopted. An absent manifest
  // stays silent (no publication to adopt yet).

  function _shardMapAt(i) {
    if (i === 0) return root._shard0
    if (i === 1) return root._shard1
    if (i === 2) return root._shard2
    if (i === 3) return root._shard3
    if (i === 4) return root._shard4
    if (i === 5) return root._shard5
    if (i === 6) return root._shard6
    return root._shard7
  }

  function _setShardMapAt(i, m) {
    if (i === 0) root._shard0 = m
    else if (i === 1) root._shard1 = m
    else if (i === 2) root._shard2 = m
    else if (i === 3) root._shard3 = m
    else if (i === 4) root._shard4 = m
    else if (i === 5) root._shard5 = m
    else if (i === 6) root._shard6 = m
    else root._shard7 = m
  }

  // Replace only the shards whose keys actually changed (structural
  // comparison, SettingsLib.valuesEqual), so a one-key publication does
  // not re-evaluate every shard's readers. An epoch change forces every
  // shard: the new epoch is a full resync, not a delta.
  function _replaceChangedShards(nextMap, forceAll) {
    const grouped = [{}, {}, {}, {}, {}, {}, {}, {}]
    for (const k in nextMap) grouped[root._shardOf(k)][k] = nextMap[k]
    for (let i = 0; i < 8; i++) {
      if (forceAll) {
        root._setShardMapAt(i, grouped[i])
        continue
      }
      const cur = root._shardMapAt(i)
      const nxt = grouped[i]
      let same = Object.keys(cur).length === Object.keys(nxt).length
      if (same) {
        for (const k in nxt) {
          if (!SL.valuesEqual(cur[k], nxt[k])) {
            same = false
            break
          }
        }
      }
      if (!same) root._setShardMapAt(i, nxt)
    }
  }

  function _onManifestLoaded() {
    root._adoptFromManifest(pubManifest.text())
  }

  function _onManifestFailed(error) {
    // No publication (yet): the seeded defaults stand until the
    // watchChanges watcher re-fires when the manifest appears. A
    // failed load must not forget a parked adoption either: the
    // schema retry edge still owes this store its first publication.
    root._pubPending = true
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

    // The blockLoading read is synchronous on assignment; a failed load
    // (signalled out of band, as userLoader does) abandons this pass -
    // the next manifest change retries.
    root._pubLoadFailed = false
    pubLoader.path = ""
    pubLoader.path = root._pubSettingsPath
    if (root._pubLoadFailed) return
    let pub = null
    try {
      pub = JSON.parse(pubLoader.text())
    } catch (e) {
      return
    }
    if (pub === null || typeof pub !== "object") return
    // The torn-read gate: same revision = same values.
    if (pub.revision !== mrev) return
    root._applyPublication(pub, mepoch, force)
  }

  function _applyPublication(pub, epoch, forceAll) {
    const src = pub.values !== null && typeof pub.values === "object" ? pub.values : {}
    const next = root._overlayMisc(src)

    // Re-stamp optimistic writes that have not settled yet (in flight
    // first, queued second so the newest value per key wins): a
    // publication that predates their commit must not flip the UI back.
    for (const qk in root._inflightOps) {
      const op = root._inflightOps[qk]
      if (op.kind === "set") next[op.key] = op.value
    }
    for (const qk2 in root._queuedOps) {
      const op2 = root._queuedOps[qk2]
      if (op2.kind === "set") next[op2.key] = op2.value
    }

    const prev = root.values
    root._replaceChangedShards(next, forceAll)

    root._pubMode = true
    root._pubRevision = pub.revision
    root._pubEpoch = epoch !== "" ? epoch
      : (typeof pub.epoch === "string" ? pub.epoch : root._pubEpoch)
    root._dirty = {}

    // Deviant overrides, by the same overlay rule _commit applies.
    const ov = {}
    for (const k in next) {
      const opt = root.byKey(k)
      if (opt !== null && !SL.valuesEqual(next[k], opt.default)) ov[k] = next[k]
    }
    root._overrides = ov
    if (pub.raw !== null && typeof pub.raw === "object") {
      root._lastRaw = pub.raw
      root._raw = pub.raw
    } else {
      root._raw = {}
    }
    root._issues = []

    const flipped = SL.changedKeys(prev, root.values)
    for (let i = 0; i < flipped.length; i++) {
      const key = flipped[i]
      root.optionChanged(key, root.values[key])
      if (key.indexOf("shell.nightLight.") === 0) root._pendingNightLight = true
    }
    root._scheduleRevBump()

    // The publication's fault is the daemon's last-good verdict (an
    // unreadable settings.json keeps publishing with fault set).
    root._setFault(typeof pub.fault === "string" ? pub.fault : "")

    if (!root.ready) root.ready = true
    root._scheduleFlush()
  }

  // settings.reload in daemon mode: re-read the publication. The reload
  // edge re-runs _onManifestLoaded; the forced pass below adopts from
  // the already-loaded manifest text in the same turn.
  function _reloadPublication() {
    root._pubForceAdopt = true
    pubManifest.reload()
    try {
      root._adoptFromManifest(pubManifest.text())
    } catch (e) { }
  }

  // settings.reload: re-read the publication. The daemon is the only
  // writer and the only read path, so this never touches settings.json.
  function _reload() {
    root._reloadPublication()
  }

  // --- migration quiesce ---
  //
  // quiesce flushes the pending commit queue once, then refuses every
  // new write on this store (and on MiscSettings, whose two keys ride
  // this store's schema) until unquiesce. Reads are untouched.
  // The reply names the settings.json bytes on disk at reply time by
  // sha256, so the migration tool can hand them to the new writer's
  // import check. Idempotent: a second quiesce changes nothing and
  // re-reads the file. In pubMode the flush only STARTS the commit-queue
  // drain - a daemon transaction already in flight is not synchronously
  // drainable from an IPC reply (no async reply exists); the flag still
  // gates every new write from this turn on.
  function quiesce() {
    if (!root._quiesced) {
      root.flush()
      root._quiesced = true
      root._setWriteFault("quiesced")
    }
    let misc = null
    try {
      if (typeof MiscSettings !== "undefined") misc = MiscSettings.quiesce()
    } catch (e) { misc = null }
    const d = root._quiesceData()
    d.misc = misc
    return d
  }

  function unquiesce() {
    root._quiesced = false
    if (root.writeFault === "quiesced") root._setWriteFault("")
    try {
      if (typeof MiscSettings !== "undefined") MiscSettings.unquiesce()
    } catch (e) { }
    root.flush()
    return root._quiesceData()
  }

  function _quiesceData() {
    let sha = null
    try {
      userLoader.path = ""
      userLoader.path = Paths.settingsFile
      if (userLoader.waitForJob()) sha = root._sha256(userLoader.text())
    } catch (e) { sha = null }
    return {
      quiesced: root._quiesced,
      file: "settings.json",
      path: Paths.settingsFile,
      sha256: sha,
      pubMode: root._pubMode,
      revision: root._pubRevision
    }
  }

  // SHA-256 over the UTF-8 bytes of `text`, pure JS: QML has no synchronous
  // crypto and an IPC reply cannot wait for a child. Identical copies live
  // in the other quiescing singletons (each owns its own durable file);
  // keep them byte-identical - verified against sha256sum in the
  // migration rehearsal.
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

  // Split SettingsLib's "key: reason - using default" into its two halves.
  // The key is everything before the first ": ", so a reason carrying a
  // colon of its own stays whole inside the message, and the fixed
  // "using default" tail is policy the event name already carries.

  // --- raw (non-schema) section accessors ---

  // --- raw-section public surface ---
  //
  // For components owning a non-schema settings namespace under shell.*
  // (e.g. the AppLauncher's plugin registry). Read returns the LIVE
  // object - treat it as read-only; writes go through setRawSection so
  // rev bumps and the flush pipeline stay on one path.

  function rawSection(section) {
    root.rev
    return SL.rawSectionOf(root._lastRaw, section)
  }

  function setRawSection(section, key, value) {
    root._mutateRaw(section, key, value)
  }

  // Typed setters preserved for existing widget call sites.

  function toggleWallpaper() {
    root.toggleOption("shell.wallpaper.enabled")
  }

  function toggleBlurBackground() {
    root.setOption("shell.lockscreen.blurBackground", !(root.blurBackground === true))
  }

  function toggleLockscreenNowPlaying() {
    root.setOption("shell.lockscreen.nowPlaying", !(root.lockscreenNowPlaying === true))
  }

  function toggleLockscreenPauseMusic() {
    root.setOption("shell.lockscreen.pauseMusic", !(root.lockscreenPauseMusic === true))
  }

  function cycleLockscreenBlurPower() {
    const next = root.blurPowerLevels[(root.blurPowerLevels.indexOf(root.lockscreenBlurPower) + 1) % root.blurPowerLevels.length]
    root.setOption("shell.lockscreen.blurPower", next)
  }

  // Mutate a raw section of the user file. Raw sections live under the
  // shell namespace, like everything except "options"; the shape of the
  // edit is SettingsLib's, the republish is this store's.
  //
  // This path emits no optionChanged, so `rev` and the republish are the only
  // reports a raw write makes.
  function _mutateRaw(section, key, v) {
    if (root._quiesced) {
      root._setWriteFault("quiesced")
      root.optionError("shell." + section + "." + key, "the settings writer is quiesced")
      return
    }
    // Optimistic raw write: the live raw view moves now, the daemon
    // commits it through the same CommitQueue, and a failed reply
    // restores the leaf kept as the revert base.
    const sec = SL.rawSectionOf(root._lastRaw, section)
    const beforeLeaf = sec !== null ? sec[key] : undefined
    root._lastRaw = SL.writeRawSection(root._lastRaw, section, key, v)
    root.rev++
    const qkey = "setRaw:" + section + "/" + key
    if (!(qkey in root._baseValues)) root._baseValues[qkey] = beforeLeaf
    root._queueOp({ kind: "setRaw", qkey: qkey, key: key, value: v, hook: "", section: section })
  }

  // --- commit queue (vibranium settings transact, 7.2) ---
  //
  // One in-flight Process at a time. Writes issued while a transaction
  // is in flight merge into the queued batch behind it, last value per
  // key, so a slider drag is at most one running transaction plus one
  // queued - the same shape as _nightLightNext.
  // expectedRevision 0 is the unconditional single-key-set form; the
  // daemon still applies the batch atomically.
  //
  // Replies: exit 0 clears the batch and runs hooks from
  // result.changed;
  // exit 2 reverts the optimistic values and warns; exit 3/4 (and a
  // spawn/watchdog failure, mapped to unavailable) reverts and raises
  // the write fault through _setWriteFault.
  property var _queuedOps: ({})
  property var _inflightOps: ({})
  // qkey -> value before the first unsettled optimistic write of that
  // key: the revert target. Retired per key when its batch settles.
  property var _baseValues: ({})
  property var _transactProc: null
  property int _opSeq: 0
  property int _hooksDoneRevision: -1
  property bool _hooksDoneLoaded: false

  function _queueOp(op) {
    op.seq = ++root._opSeq
    root._queuedOps[op.qkey] = op
    root._scheduleFlush()
  }

  function _wireOp(op) {
    if (op.kind === "setRaw")
      return { op: "setRaw", section: op.section, key: op.key, value: op.value }
    return { op: "set", key: op.key, value: op.value }
  }

  function _drainCommitQueue() {
    if (root._transactProc !== null) return
    const qkeys = Object.keys(root._queuedOps)
    if (qkeys.length === 0) return
    const batch = root._queuedOps
    root._queuedOps = {}
    root._inflightOps = batch
    const ops = []
    for (let i = 0; i < qkeys.length; i++) ops.push(root._wireOp(batch[qkeys[i]]))
    const payload = JSON.stringify({ expectedRevision: 0, ops: ops })

    let proc = null
    try {
      proc = transactComponent.createObject(root, {
        command: ["vibranium", "--json", "settings", "transact"],
        stdinEnabled: true
      })
    } catch (e) {
      proc = null
    }
    if (proc === null) {
      root._settleTransact(127, "", "could not start vibranium")
      return
    }
    root._transactProc = proc
    // started is the only feed edge: the write channel accepts data
    // only from a running child, and closing stdin right after the
    // write is the EOF the daemon reads the frame on.
    proc.started.connect(() => {
      if (root._transactProc !== proc) return
      try { proc.write(payload) } catch (e) { }
      proc.stdinEnabled = false
    })
    proc.exited.connect((code) => {
      if (root._transactProc !== proc) return
      const out = String(proc.stdout.text || "")
      const err = String(proc.stderr.text || "").trim()
      root._transactProc = null
      try { proc.destroy() } catch (e) { }
      root._settleTransact(code, out, err)
    })
    proc.running = true
    // A missing executable never reports an exit, so the watchdog is
    // the only thing that settles the batch in that case.
    transactWatch.restart()
  }

  function _transactExpire() {
    const proc = root._transactProc
    if (proc === null) return
    root._transactProc = null
    try {
      proc.running = false
      proc.destroy()
    } catch (e) { }
    root._settleTransact(124, "", "vibranium did not answer")
  }

  function _settleTransact(code, out, errText) {
    transactWatch.stop()
    const batch = root._inflightOps
    root._inflightOps = {}
    let reply = null
    const body = String(out || "").trim()
    if (body !== "") {
      try { reply = JSON.parse(body) } catch (e) { reply = null }
    }

    if (code === 0 && reply !== null) {
      root._setWriteFault("")
      root._runReplyHooks(reply)
      for (const qk in batch) {
        // A newer write of the same key is queued behind this batch:
        // its revert base becomes the value just committed.
        if (qk in root._queuedOps) root._baseValues[qk] = batch[qk].value
        else delete root._baseValues[qk]
      }
    } else {
      const msg = reply !== null && typeof reply.error === "string" && reply.error !== ""
        ? reply.error
        : (String(errText || "").trim() !== "" ? String(errText).trim()
          : "vibranium settings transact failed")
      root._revertBatch(batch, msg)
      if (code === 2) {
        Log.at("settings").warn("settings transact rejected: " + msg)
      } else {
        const kind = code === 3 ? "conflict"
          : (reply !== null && typeof reply.code === "string" && reply.code !== ""
            ? reply.code : "unavailable")
        root._setWriteFault(kind)
        Log.at("settings").warn("settings transact failed (" + kind + "): " + msg)
      }
    }

    if (Object.keys(root._queuedOps).length > 0) root._drainCommitQueue()
  }

  // Restore each settled key to its pre-write value. A key with a newer
  // queued write keeps its optimistic value and its revert base - the
  // queued transaction decides for itself when it settles.
  function _revertBatch(batch, msg) {
    for (const qk in batch) {
      if (qk in root._queuedOps) continue
      const op = batch[qk]
      const base = root._baseValues[qk]
      delete root._baseValues[qk]
      if (op.kind === "setRaw") {
        root._lastRaw = SL.writeRawSection(root._lastRaw, op.section, op.key, base)
        root.rev++
        root.optionError("shell." + op.section + "." + op.key, msg)
      } else {
        root._putShard(op.key, base)
        const opt = root.byKey(op.key)
        if (opt !== null) {
          const ov = Object.assign({}, root._overrides)
          if (SL.valuesEqual(base, opt.default)) delete ov[op.key]
          else ov[op.key] = base
          root._overrides = ov
        }
        delete root._dirty[op.key]
        root.optionChanged(op.key, base)
        root.optionError(op.key, msg)
      }
    }
    root._scheduleRevBump()
  }

  // Hooks: executed by the shell that issued the write,
  // right after exit 0, once per (revision, key). hooks.done records
  // the last revision whose hooks ran, so a shell restart never
  // replays them; a write whose shell died first is only logged by
  // the publication it left behind.
  function _runReplyHooks(reply) {
    const rev = typeof reply.revision === "number" ? reply.revision : -1
    if (!root._hooksDoneLoaded) {
      root._hooksDoneLoaded = true
      try {
        if (hooksDoneView.waitForJob()) {
          const n = parseInt(hooksDoneView.text(), 10)
          if (!isNaN(n)) root._hooksDoneRevision = n
        }
      } catch (e) { }
    }
    if (rev >= 0 && rev <= root._hooksDoneRevision) return
    const changed = reply.result !== null && typeof reply.result === "object"
      && Array.isArray(reply.result.changed) ? reply.result.changed : []
    const seen = {}
    for (let i = 0; i < changed.length; i++) {
      const c = changed[i]
      if (c === null || typeof c !== "object") continue
      const id = rev + "|" + (typeof c.key === "string" ? c.key : "")
      if (seen[id] === true) continue
      seen[id] = true
      if (typeof c.hook === "string" && c.hook.trim() !== "") root.runHook(c.hook)
    }
    if (rev >= 0) {
      root._hooksDoneRevision = rev
      try { hooksDoneView.setText(String(rev) + "\n") } catch (e) { }
    }
  }

  // --- flush pipeline (coalesced daemon commits) ---

  // Coalesced flush: one event-loop tick batches rapid commits.
  property bool _flushPending: false

  function _scheduleFlush() {
    if (root._flushPending) return
    root._flushPending = true
    Qt.callLater(() => root._flushSoon())
  }

  function _flushSoon() {
    root._flushPending = false
    root.flush()
  }

  function flush() {
    if (!root._schema || !root.ready) return

    // vibranium owns settings.json and settings.env, so
    // this flush writes neither file. It drains the commit queue and
    // converges night light; publication adoption is the read-back.
    // Hooks run from transact replies, not from here. A quiesced flush
    // still drains work committed before the flag (quiesce flushes once
    // before setting it); new writes refuse at _commit.
    root._dirty = {}
    root._drainCommitQueue()
    if (root._pendingNightLight) {
      root._pendingNightLight = false
      root._applyNightLight()
    }
  }

  property bool _pendingNightLight: false
  property var _nightLightProc: null

  Component {
    id: nightLightComponent

    Process {
      stdout: StdioCollector {}
      stderr: StdioCollector {}
    }
  }

  Timer {
    id: nightLightWatch
    interval: 3000
    repeat: false
    onTriggered: root._nightLightSettle(124, "wshift did not answer")
  }

  function runHook(cmd) {
    const c = String(cmd).split("%v").join("")
    if (c.trim() === "") return
    const proc = hookComponent.createObject(root, {
      command: ["/bin/bash", "-c", c]
    })
    proc.exited.connect(proc.destroy)
    proc.running = true
  }

  // --- misc.* projection ---
  //
  // The two cursor options are declared by the catalog (General page) but
  // WRITTEN by MiscSettings through the daemon misc pair. This store owns their
  // schema entries, so the two have to agree or one row renders one value
  // and persists another: the live values are projected into the shards and
  // kept current by MiscSettings' own change signal.
  function _miscValues() {
    if (typeof MiscSettings === "undefined" || !MiscSettings.ready) return null
    const src = MiscSettings.values
    return src !== null && typeof src === "object" ? src : null
  }

  function _overlayMisc(map) {
    const misc = root._miscValues()
    if (misc === null || root._schema === null) return map
    const out = Object.assign({}, map)
    for (const k in misc) {
      if (root._schema.byKey[k] !== undefined) out[k] = misc[k]
    }
    return out
  }

  function _syncMisc() {
    const misc = root._miscValues()
    if (misc === null || root._schema === null) return
    for (const k in misc) {
      if (root._schema.byKey[k] === undefined) continue
      if (root._shardOfMap(k)[k] !== misc[k]) root._putShard(k, misc[k])
    }
  }

  Connections {
    target: MiscSettings

    // A picker write lands here directly: no user-file round trip and no
    // bundle rebuild is involved in a cursor change.
    function onOptionChanged(key, value) {
      if (root._schema !== null && root._schema.byKey[key] !== undefined) root._putShard(key, value)
    }
    function onReadyChanged() {
      root._syncMisc()
    }
  }

  // Menu integration: the page descriptors this store contributes to the one
  // menu tree (see SL.buildPages). Descriptors, not text - the menu normalizes
  // each store's pages once per generation and appends them by reference, so
  // this half is never serialized here and never parsed back on the other
  // side. Hypr pages belong to HyprlandSettings; this half carries shell/env
  // (and the misc.* options, whose live values ride the shards above).
  //
  // Signed on synchronous identity, not on `rev`: a commit replaces `values`
  // in the same turn but bumps `rev` a turn later, so a rev-signed cache builds
  // the menu from stale rows for one frame. The misc values map is the other
  // synchronous input - MiscSettings owns the two cursor options and projects
  // them into the shards; its own `rev` stays a coarse diagnostic only.
  property var _pageCache: null
  property var _pageValues: null
  property var _pageSchema: null
  property var _pageMisc: null
  property var _pageMiscOpts: null
  function menuPages() {
    if (!root._schema || !root.ready) return null
    const sval = root.values
    const schema = root._schema
    const mval = root._miscValues()
    // Live misc.* option definitions (enum choices owned by
    // MiscSettings): their identity is part of the cache signature,
    // so a republished enum rebuilds the pages instead of serving
    // the catalog seed values forever.
    const mopts = (typeof MiscSettings !== "undefined" && MiscSettings.ready)
      ? MiscSettings._byKey : null
    if (root._pageCache !== null && root._pageValues === sval
      && root._pageSchema === schema && root._pageMisc === mval
      && root._pageMiscOpts === mopts) return root._pageCache
    // Overlay the live definitions onto a schema clone (the shared
    // schema is never written): buildPages snapshots option fields
    // into rows, groups included via byKey.
    let effSchema = schema
    if (mopts !== null) {
      const srcSecs = schema.sections || schema.pages || []
      let changed = false
      const secs = []
      for (let i = 0; i < srcSecs.length; i++) {
        const sec = srcSecs[i]
        if (!sec || !Array.isArray(sec.options)) { secs.push(sec); continue }
        let opts = null
        for (let j = 0; j < sec.options.length; j++) {
          const o = sec.options[j]
          if (o && typeof o.key === "string" && o.key.startsWith("misc.") && mopts[o.key]) {
            if (opts === null) opts = sec.options.slice()
            if (opts[j] !== mopts[o.key]) { opts[j] = mopts[o.key]; changed = true }
          }
        }
        secs.push(opts === null ? sec : Object.assign({}, sec, { options: opts }))
      }
      if (changed) {
        const byKey = Object.assign({}, schema.byKey || {})
        for (const k in mopts) {
          if (k.startsWith("misc.")) byKey[k] = mopts[k]
        }
        effSchema = Object.assign({}, schema, { sections: secs, pages: secs, byKey: byKey })
      }
    }
    // Shared with the menu's page cache, so nothing may write to the pages
    // returned here: the one reorder copies the page it touches.
    root._pageCache = SL.buildPages(effSchema, sval)
    root._pageValues = sval
    root._pageSchema = schema
    root._pageMisc = mval
    root._pageMiscOpts = mopts
    return root._pageCache
  }

  // Cheap link-target probe for menu joins: names `pageId` either the
  // settings root or a generated category page? Reads the already-parsed
  // schema - no bundle build, no stringify.
  function menuHasPage(pageId) {
    if (!root._schema || !root.ready) return false
    if (pageId === "settings") return true
    const pages = root._schema.pages || root._schema.sections || []
    for (let i = 0; i < pages.length; i++) {
      if (pages[i].page === pageId) return true
    }
    return false
  }

  // --- processes / file views ---

  // Parked reader for the quiesce hash only (see _quiesceData): it reads
  // settings.json bytes for the migration reply, never values. No
  // blockLoading: combined with a missing file it deadlocks waitForJob.
  // Without it a failed load simply returns false.
  FileView {
    id: userLoader

    printErrors: false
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

  // Parked blockLoading reader for settings.pub.json, loaded fresh on
  // each adoption pass - see _adoptFromManifest for the revision gate.
  FileView {
    id: pubLoader

    blockLoading: true
    printErrors: false
    onLoadFailed: (error) => { root._pubLoadFailed = true }
  }

  // Last revision whose reply hooks ran.
  FileView {
    id: hooksDoneView

    path: root._hooksDonePath
    atomicWrites: true
    printErrors: false
  }

  Component {
    id: transactComponent

    Process {
      stdout: StdioCollector {}
      stderr: StdioCollector {}
    }
  }

  // The transact watchdog mirrors nightLightWatch: a missing
  // vibranium binary never reports an exit, so a deadline is the only
  // settlement. Five seconds matches the daemon's own client deadline
  //.
  Timer {
    id: transactWatch
    interval: 5000
    repeat: false
    onTriggered: root._transactExpire()
  }

  Component {
    id: hookComponent

    Process {
      stdout: StdioCollector {}
      stderr: StdioCollector {}
    }
  }

  // --- ipc ---

  IpcHandler {
    id: ipc
    target: "settings"
    function help(command: string): string {
      return UnitIpc.help("settings", "Settings", "Read and write shell settings", [
        { name: "dump", help: "all stored values" },
        { name: "get", help: "(key) read one value" },
        { name: "reload", help: "re-read the store" },
        { name: "set", help: "(key, value) write one value" },
        { name: "toggle", help: "flip a boolean key" },
        { name: "quiesce", help: "flush, then refuse writes (migration)" },
        { name: "unquiesce", help: "accept writes again (migration rollback)" },
      ], command)
    }
    function status(): string {
      return JSON.stringify({
        unit: "settings",
        healthy: !root.faulted,
        fault: root.fault,
        writeFault: root.writeFault,
        quiesced: root._quiesced,
        issues: root._issues.length
      })
    }
    function ping(): string { return "pong" }

    function get(key: string): string {
      if (root.byKey(key) === null) return JSON.stringify({
        error: "unknown option"
      })
      return JSON.stringify({
        key: key,
        value: root.value(key)
      })
    }

    function set(key: string, json: string): string {
      let v
      try {
        v = JSON.parse(json)
      } catch (e) {
        return "error: invalid JSON value"
      }
      return root.setOption(key, v) ? "ok" : "error"
    }

    function toggle(key: string): string {
      return root.toggleOption(key) ? "ok" : "error"
    }

    function dump(): string {
      return JSON.stringify(root.values)
    }

    // Re-reads the publication; a fault carried by a publication clears
    // when a later adoption parses clean again.
    function reload(): string {
      root._reload()
      return "ok"
    }

    function quiesce(): string {
      return JSON.stringify(root.quiesce())
    }

    function unquiesce(): string {
      return JSON.stringify(root.unquiesce())
    }
  }
}
