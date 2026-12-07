pragma Singleton
pragma ComponentBehavior: Bound

import QtQml
import Quickshell
import Quickshell.Io
import qs.common
import "SettingsLib.js" as SL
import "ShardStore.js" as ShardStore
import "../log/LogSpec.js" as Spec
import "../text/UnitIpc.js" as UnitIpc

// Schema-driven settings store. Single source of truth for every managed
// option:
//
//   schema    $VIBRANIUM/shell/common/settings/catalog.jsonc (one file:
//             settings `pages` plus menu `menus`)
//   user      ~/.config/vibranium/settings.json          (sparse overrides)
//
//   File layout: EVERYTHING except "options" lives under the "shell"
//   namespace - shell.wallpaper.*, shell.lockscreen.*,
//   shell.statusbar.* - because those belong to the Quickshell shell.
//   "options" holds the VIBRANIUM_* env-projected overrides. The old
//   flat layout (top-level wallpaper/lockscreen/statusbar) folds into
//   shell.* on load and is rewritten in normalized shape on next flush.
//   bash env  $VIBRANIUM_RUNTIME/settings.env            (atomic swap,
//             single bash contract; a watcher re-renders it if the file
//             is deleted or tampered with while the shell runs)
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
// the rev counter and the invalidation path are deliberately untouched
// (spec 09's measurement of rev breadth is still open).
//
//   Extra sections of settings.json outside the schema (wallpaper)
//   stay file-native: preserved verbatim on every flush, mutated through
//   their typed setters below. A key under shell the schema does not manage
//   is carried the same way, as a foreign field, whoever once read it. The
//   statusbar subtree is schema-managed (enabled/position/showBorder/
//   layout + module toggles).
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
  //   - a reader that captures rev in a binding is simply re-evaluated a
  //     turn later. Every such reader also captures `values` (through
  //     value()), which IS replaced synchronously, so nothing settles late.
  //   - a reader that READS rev as a value and compares it against something
  //     recorded earlier (a cache signature, a "did it change" probe) can
  //     observe the gap and is wrong. Do not do that. Sign such a structure
  //     on `values`, whose replacement is synchronous in both writers
  //     (_commit, _publish). Menu._buildFromFile's bundle cache is the one
  //     such reader in the tree.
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
  // So the map is split eight ways and `value()` reads only the shard its key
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
  // that never changes; value() asked for it again on every binding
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

  // True while a failed load has not yet reported why. A missing and an
  // unreadable file fail the blocking load identically, so the write path
  // stays closed until the queued loadFailed code tells them apart.
  property bool _readPending: false

  // Keys committed since the last flush; survives external-edit re-apply.
  property var _dirty: ({})

  // Last parsed user file this store is still willing to persist from,
  // kept verbatim for foreign-section preservation.
  property var _lastRaw: {}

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
      // Constant in-process bridge to the existing fontPicker registration.
      // No arbitrary member is selected from an argv name.
      "settings.fonts.reload": function () { return Registry.call("fontPicker", "refresh") },
      "settings.status": function () { return ipc.status() },
      "settings.ping": function () { return ipc.ping() }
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
      ]
    })
    // Watch governor for external edits (K2) - replaces FileView watchers
    root._settingsWatchUnsub = Watch.subscribe(Paths.settingsFile, (text) => {
      root._loadUser()
    })

    root._envWatchUnsub = Watch.subscribe(Paths.runtimeEnvFile, (text) => {
      root._restoreRuntimeEnv(text)
    })
    // Single deterministic boot chain: schema scan -> user load. Runtime
    // and state dirs exist by then - created at session startup.
    root._loadSchema()
  }
  Component.onDestruction: {
    IpcRouter.unregister("settings", root)
    if (root._settingsWatchUnsub) root._settingsWatchUnsub()
    if (root._envWatchUnsub) root._envWatchUnsub()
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
    // misc.* values are file-backed by MiscSettings (cursor-theme.json) and
    // are never persistable here: composeManaged skips them, so committing
    // one would report success, change nothing on disk, and be reverted by
    // the next publish. Route the write to the store that owns the file.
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
    // Read BEFORE the shard is replaced: the line reports a transition, so
    // both sides of it have to be real values rather than the new one twice.
    // The shard map is read directly rather than through `value()` so this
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
    // not the same name, and `at()` is what that is for.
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
      // than a person changing a setting. An earlier version of this comment
      // claimed the rendered env file is watched and re-imported as options,
      // making these lines an echo on every shell start. That was wrong -
      // `_restoreRuntimeEnv` only renders and then normalises, and no path
      // reads values back out of that file.
      line.debug(key + ": <hidden>, env projection")
    } else {
      line.info(key + ": " + Spec.summarize(before) + " > " + Spec.summarize(v))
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

    if (hook !== "") root._pendingHooks.push(hook)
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
    root._loadUser()
  }

  property var _collected: []

  // --- user data ---

  // A missing file and an unreadable one fail the blocking load the same
  // way, so the verdict arrives out of band (see _onLoadFailed) and the
  // write path stays closed until it does.
  function _loadUser() {
    // The first call arrives from the file watcher's subscribe, which delivers
    // the current contents immediately, so it runs before the schema chain has
    // built one - and _applyUserData would drop the result on its
    // `!root._schema` guard. That made it a blocking read of settings.json
    // whose only effect was to be discarded. The schema path calls this again
    // once it is ready, so there is nothing to read before then.
    if (!root._schema) return
    //
    // Reads go through a parked loader: the watched settingsView may be in
    // a failed state (file not created yet) and must never be read from.
    userLoader.path = ""
    userLoader.path = Paths.settingsFile
    const ok = userLoader.waitForJob()
    root._readPending = !ok
    root._applyUserData(ok ? userLoader.text() : "")
  }

  // FileViewError: 2 is FileNotFound, every other code means the file is
  // there but cannot be read. The classification is SettingsLib's; an
  // unreadable file is the user's content nobody has read yet, so it is
  // reported and left alone.
  function _onLoadFailed(error) {
    root._readPending = false
    root._setFault(SL.loadFault(error))
  }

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

  function _applyUserData(rawText) {
    // Boot race: the user file can land before the schema scan finishes.
    // _loadUser() runs again after the schema is up, so just wait here.
    if (!root._schema) return

    // Own flushes re-trigger the watch and resolve to identical values,
    // so re-applying is a cheap no-op, not a loop: no key flips, no flush.

    const source = SL.parseUserSource(rawText)
    // A malformed file is never rewritten. The session falls back to the
    // schema defaults, persistence is blocked, and the fault clears only
    // when a later read parses again - a hand fix or an explicit
    // backed-up migration. The parsed source is dropped, so _lastRaw
    // keeps naming the last file this store is willing to write from.
    let parsed = source.fault === "" ? source.raw : {}

    if (source.fault === "") {
      root._lastRaw = parsed
    }

    const resolved = SL.resolve(root._schema, parsed)

    // Keys committed since the last flush exist only in memory - an
    // external edit must not evict them. Re-stamp the dirty set onto the
    // freshly resolved maps before publishing.
    const stamped = SL.reapplyPending(resolved.values, resolved.validOverrides,
      root._schema.byKey, root._dirty, root.values)
    resolved.values = stamped.values
    resolved.validOverrides = stamped.validOverrides
    root._publish(resolved)

    // A read that parsed outranks an earlier verdict: the file is a source
    // again, so an unreadable fault is over. A write fault is not - it
    // clears on the next successful save.
    root._setFault(source.fault)

    if (!root.ready) {
      root.ready = true
    // First pass also seeds the env projection so early scripts see real
    // values even if nothing was ever changed. One tick of delay gives a
    // failed load's reason time to land, so nothing is written on a guess.
      root._scheduleFlush()
    }
  }

  // An option value as a reader wants it: a scalar as itself, a structured
  // value by what it actually is.
  //
  // The part count is `Object.keys(v).length`, NOT `v.length`. A `layout`
  // value is `{left, center, right, disabled}` - four named parts and no
  // length - so reading `.length` off it yields `undefined` and the count
  // prints as "undefined-part", which is worse
  // than no line at all. Naming the parts is the useful half anyway: the
  // zones it holds are the thing a reader would ask.
  //
  // The parts read `left 3, center 2` and not `left=3 center=2` because the
  // sentence is already "{key} updated to {value}". An `=` inside the value
  // would be indistinguishable from the `key=value` form this deliberately
  // does not use, and the line would look like it was setting a second
  // option.

  function _publish(resolved) {
    const prev = root.values
    const prevIssues = root._issues
    // A resolve can move any key, so every shard is replaced. This is the
    // rare bulk path (schema load, file reload).
    //
    // misc.* values are owned by MiscSettings, so they are overlaid here
    // rather than reset to the catalog default: the two keys riding the
    // General page must not flip for a turn every time the user file is
    // re-read, and `values` must never disagree with the cursor picker.
    root._replaceAllShards(root._overlayMisc(resolved.values))
    root._overrides = resolved.validOverrides
    root._raw = resolved.raw
    root._issues = resolved.issues

    // One rejected override is a setting the user believes they saved. The
    // count rides IPC status; the reason is the only thing that says which
    // key and why, so each new issue is logged once instead of sitting
    // invisible behind `settings status`.
    if (root._issues.length > 0 && root._issues.join("|") !== prevIssues.join("|")) {
      const line = Log.at("settings")
      for (let i = 0; i < root._issues.length; i++) line.warn(root._issues[i])
    }

    // Emit one change per externally-flipped key so bound views resettle.
    // The key set is SettingsLib's; the signals stay here.
    const flipped = SL.changedKeys(prev, root.values)
    for (let i = 0; i < flipped.length; i++) {
      const key = flipped[i]
      const next = root.values[key]
      root.optionChanged(key, next)
    }
    root.rev++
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
    root._lastRaw = SL.writeRawSection(root._lastRaw, section, key, v)
    root.rev++
    root._scheduleFlush()
  }

  // --- flush pipeline (coalesced atomic writes + hooks) ---

  property var _pendingHooks: []

  // Coalesced flush: one event-loop tick batches rapid commits.
  property bool _flushPending: false

  // Last text written to the bash projection. A render that matches it is
  // not a write, and not writing also means no watcher event comes back.
  property string _lastEnvText: ""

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

    // The user file is rewritten only from a source this store has read
    // and only while no fault stands. The managed view is composed from
    // the last parsed source plus the valid override map: managed leaves
    // are written (or pruned when back at default) one by one, never by
    // deleting whole section objects, an invalid managed leaf keeps the
    // user's own value, and foreign fields pass through verbatim. Hypr and
    // misc keys are owned by their own stores.
    const out = root.faulted || root._readPending
      ? null
      : SL.composeManaged(root._schema, root._lastRaw, root._overrides)

    if (out !== null) {
      // Adopt the flushed shape as the live raw view BEFORE writing: raw
      // readers (wallpaperEnabled, statusbarPosition, rawSection) must see
      // schema commits immediately, not on the next external reload - the
      // write echo comes back through the watcher and resolves to the same
      // values, so this assignment is their only update path.
      root._lastRaw = out
      settingsView.setText(JSON.stringify(out, null, 2) + "\n")
      // Only a write that landed retires the dirty set: an accepted commit
      // the store could not persist stays memory-only and keeps surviving
      // external reloads, exactly like a commit from the last tick.
      root._dirty = {}
    }
    // The else branch is the one flush that writes nothing, and the only place
    // in the store where a commit is silently not persisted. It is correct - an
    // unreadable file must not be overwritten, and a read still in flight would
    // be written from stale raw - so the dirty set simply survives to the next
    // flush that lands.

    // Derived from the validated in-memory values, so the bash projection
    // stays correct even while the user file is held back. A render that
    // matches the last one written is not a write: every write echoes back
    // through the watcher, so skipping it also skips the echo.
    const expected = SL.renderEnv(root._schema, root.values)
    if (expected !== root._lastEnvText) {
      root._lastEnvText = expected
      runtimeEnv.setText(expected)
    }

    if (root._pendingHooks.length > 0) {
      const hooks = root._pendingHooks.splice(0, root._pendingHooks.length)
      for (let h = 0; h < hooks.length; h++) root.runHook(hooks[h])
    }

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

  // Self-heal for the bash projection. Any watcher event (deletion,
  // hand edit, our own write echo) re-renders from live values and
  // rewrites unless the file already holds exactly that content.
  //
  // `text` is the body the watcher just handed over, so the tamper check
  // costs no read of its own; null means the file is absent or unreadable,
  // which is exactly the case the restore exists for.
  function _restoreRuntimeEnv(text) {
    if (!root._schema || !root.ready) return
    const expected = SL.renderEnv(root._schema, root.values)
    root._lastEnvText = expected
    if (typeof text === "string" && text === expected) return
    runtimeEnv.setText(expected)
  }

  // --- misc.* projection ---
  //
  // The two cursor options are declared by the catalog (General page) but
  // WRITTEN by MiscSettings, from cursor-theme.json. This store owns their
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
  function menuPages() {
    if (!root._schema || !root.ready) return null
    const sval = root.values
    const schema = root._schema
    const mval = root._miscValues()
    if (root._pageCache !== null && root._pageValues === sval
      && root._pageSchema === schema && root._pageMisc === mval) return root._pageCache
    // Shared with the menu's page cache, so nothing may write to the pages
    // returned here: the one reorder copies the page it touches.
    root._pageCache = SL.buildPages(schema, sval)
    root._pageValues = sval
    root._pageSchema = schema
    root._pageMisc = mval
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


  // Writer for the user file; watcher via Watch governor (K2)
  FileView {
    id: settingsView

    path: Paths.settingsFile
    atomicWrites: true
    printErrors: false
    // A failed write means the file is not writable: hold persistence
    // until a write lands again instead of failing silently on every
    // commit. The env projection keeps flowing either way.
    onSaved: root._setWriteFault("")
    onSaveFailed: root._setWriteFault("readonly")
  }
  property var _settingsWatchUnsub: null

  FileView {
    id: userLoader

    // No blockLoading: combined with a missing file it deadlocks
    // waitForJob. Without it a failed load simply returns false.
    printErrors: false
    onLoadFailed: (error) => root._onLoadFailed(error)
  }

  FileView {
    id: runtimeEnv

    path: Paths.runtimeEnvFile
    atomicWrites: true
    printErrors: false
  }

  // Paranoia net via Watch governor (K2)
  property var _envWatchUnsub: null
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
      ], command)
    }
    function status(): string {
      return JSON.stringify({
        unit: "settings",
        healthy: !root.faulted,
        fault: root.fault,
        writeFault: root.writeFault,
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

    // Re-reads the user file; a source that parses again clears the fault.
    function reload(): string {
      root._loadUser()
      return "ok"
    }
  }
}
