pragma Singleton
pragma ComponentBehavior: Bound
import QtQml
import Quickshell
import Quickshell.Io
import Quickshell.Services.Pipewire
import qs.common
import qs.services as Core
import "../../common/text/IpcCatalog.js" as Catalog
import "../../common/text/IpcProtocol.js" as Protocol
import "../../common/audio/AudioNodeKind.js" as Kind

import "AudioIpc.js" as Ipc
import Vibranium.Common.Core 1.0

// Audio service: volume and microphone policy for the whole shell.
// Binds Pipewire's default sink/source through the one PipeWire state owner
// (audio/PipeWireState) - no backend, no bash shims, no child processes, and no
// tracker of its own. Owns step/max/mute policy, the OSD triggers, and the
// `vb-shell audio...` gateway surface. The bar widgets and the island delegate
// here; external callers go through IPC.
//
// Where the device state comes from: PipeWireState holds the two
// PwObjectTrackers (one per default device), the volume/mute reads they keep
// alive, the peak monitor and the link-group observation the privacy service
// reads. The devices are the same objects, reached through the owner; every
// policy below - step, caps, boost fade, OSD, IPC surface - is here.
Singleton {
  id: root

  readonly property string tag: "audio"

  // --- settings (reactive via Settings.rev inside Settings.value) ---

  readonly property real step: {
    const v = Settings.value("shell.volume.step")
    return typeof v === "number" && v > 0 ? v / 100 : 0.05
  }
  readonly property real maxVolume: {
    const v = Settings.value("shell.volume.allowAboveHundred")
    return v === true ? 2.0 : 1.0
  }
  readonly property real maxSourceVolume: {
    const v = Settings.value("shell.volume.micAllowAboveHundred")
    return v === true ? 2.0 : 1.0
  }
  readonly property bool visualFeedback: Settings.value("shell.volume.visualFeedback") !== false
  readonly property bool loopbackEnabled: Settings.value("shell.audio.loopback") === true
  // Desired intent only: the audio coordinator owns and reconciles the
  // loopback route. Kept in the status shape for callers that expect it.
  readonly property string loopbackError: ""
  // Boost toggled off while the sink sits above 100%: glide down to the
  // cap instead of snapping (or lingering boosted until the next volume
  // keypress). Boost toggled back on: glide up to the previously saved
  // boosted level. Silent (no OSD): the toggle wasn't a volume action.
  // Only ever lowers on the way down, only ever raises on the way up.
  onMaxVolumeChanged: {
    const increased = root.maxVolume > root._prevMax
    root._prevMax = root.maxVolume
    if (!root.sink || !root.sink.audio) return
    if (root.sink.audio.volume > root.maxVolume) {
      root._onBoostDisabled()
    } else if (increased) {
      root._onBoostEnabled()
    }
  }

  // Previous cap, so the change handler knows the direction: disabling
  // must never raise the volume, enabling must never lower it.
  property real _prevMax: 1.0

  // Mic boost needs no fade channel: disabling above the cap snaps
  // the source back to it (the sink glide above stays untouched).
  onMaxSourceVolumeChanged: {
    if (root.source && root.source.audio && root.source.audio.volume > root.maxSourceVolume)
      root.source.audio.volume = root.maxSourceVolume
  }

  // In-memory mirror of the boost state file (the pre-fade boosted
  // volume). The file outlives shell restarts; this avoids a disk read
  // on the common toggle-off/toggle-on round trip.
  property real _savedBoost: 0

  // --- pipewire nodes ---
  //
  // The shell's ONE PipeWire state owner holds the trackers and publishes the
  // devices; this service keeps only the policy that acts on them. The
  // published device is null until the graph and the node itself are ready
  // (pre-ready objects are documented as incomplete), which every read and
  // write below already survives: a null device is a state this file has
  // always handled.
  // The shell's equalizer is a WirePlumber smart filter, so the hardware stays
  // the backend's default and `sink` already names it. The mixer publishes the
  // physical target here for the old tap fallback below and for the island's
  // output picker, which has to retarget the filter instead of switching the
  // default past it. One answer for every consumer keeps the bar, the island,
  // the OSD and the output slider on the device the user hears.
  property string equalizerTargetName: ""
  // True only while the EQ is switched on. Off unlinks the smart filter but
  // leaves its unit resident, so a default change then is an ordinary device
  // change.
  property bool equalizerActive: false

  // The backend persists its EQ desired state (enabled + target
  // output) in the equalizer state file it loads at startup. This
  // service is a reader of that file: the tap unwrap above follows
  // the adopted values, so no live connection to the backend is
  // held for EQ state.
  FileView {
    id: eqStateView

    path: Paths.equalizerStateFile
    watchChanges: true
    printErrors: false
    onFileChanged: eqStateView.reload()
    onLoaded: root._adoptEqState(eqStateView.text())
  }

  function _adoptEqState(text) {
    let doc = null
    try { doc = JSON.parse(String(text || "")) } catch (e) { return }
    if (doc === null || typeof doc !== "object") return
    root.equalizerActive = doc.enabled === true
    root.equalizerTargetName = typeof doc.output === "string" ? doc.output : ""
  }
  readonly property string equalizerTapName: "vibranium_eq"
  readonly property var equalizerPhysicalSink: root._physicalSink(Core.PipeWireState.sink)
  readonly property var sink: root.equalizerPhysicalSink !== null
    ? root.equalizerPhysicalSink : Core.PipeWireState.sink
  readonly property var source: Core.PipeWireState.source

  // Legacy fallback for a session still running the old default-sink tap: the
  // physical node behind it has to be bound by the shell's one object tracker,
  // or its volume/mute are the unbound reads the PwNode documentation warns
  // about. The smart filter never makes `vibranium_eq` the default, so this is
  // null in the normal path; a stale tap still gets the right device.
  Binding {
    target: Core.PipeWireState
    property: "tappedSink"
    value: root.equalizerPhysicalSink
  }

  // The island's device picker writes through here rather than straight at
  // PipeWireState. The default is written normally - the hardware is the
  // default under a smart filter - and the active filter is told to follow it.
  // The signal is that follow-up, not a replacement for the write: moving the
  // default without retargeting would leave the EQ on the old device.
  signal equalizerOutputRequested(var node)

  function setDefaultSink(node) {
    if (node === null || node === undefined) return false
    const changed = Core.PipeWireState.setDefaultSink(node)
    // The equalizer targets a physical output. A virtual default (a loopback
    // or another filter) is a valid sink but not a valid EQ target; following
    // it would persist an output the EQ selector cannot show and point the
    // chain at a route it cannot filter.
    if (changed && root.equalizerActive && !Kind.virtual(node)) {
      root.equalizerOutputRequested(node)
    }
    return changed
  }

  function _physicalSink(raw) {
    if (raw === null || raw === undefined) return null
    if (String(raw.name ?? "") !== root.equalizerTapName) return null
    if (root.equalizerTargetName === "") return null
    const nodes = root.nodes
    if (nodes === null || nodes === undefined) return null
    for (let i = 0; i < nodes.length; i++) {
      const node = nodes[i]
      if (node === null || node === undefined) continue
      if (node.isStream || !node.isSink) continue
      if (String(node.name ?? "") === root.equalizerTargetName) return node
    }
    return null
  }

  // --- read-only state for bindings ---

  readonly property real sinkVolume: root.sink && root.sink.audio ? root.sink.audio.volume : 0
  readonly property bool sinkMuted: root.sink && root.sink.audio ? root.sink.audio.muted : false
  readonly property real sourceVolume: root.source && root.source.audio ? root.source.audio.volume : 0
  readonly property bool sourceMuted: root.source && root.source.audio ? root.source.audio.muted : false
  // Nothing audible: the explicit mute, or a level driven to zero. The
  // glyph's red off-mark reads this; the mute verbs, the toggles and the
  // "Muted" readouts keep the raw flags above, because a level the user
  // turned down is not a mute anyone performed.
  readonly property bool sinkSilent: DeviceIcons.silentFor(root.sinkVolume, root.sinkMuted)
  readonly property bool sourceSilent: DeviceIcons.silentFor(root.sourceVolume, root.sourceMuted)

  // --- mute transitions ---
  //
  // A sink and a source are the only two mute transitions a session produces,
  // and they are what a reader needs to answer "why is there no sound".
  //
  // Observed from the published state, not from the write that asks for it:
  // the two toggles, the island's own icons, the percent setter and a delta
  // keypress all land on these properties, and a write the backend refuses
  // raises no change, so a transition is only seen for one that landed.
  //
  // The device rides along with the value in a single observation because the
  // two signals are independent: a switch to a device that comes up already
  // muted moves both, and comparing the value alone would read the switch as a
  // mute. A different node re-seeds rather than reporting - a device that
  // arrives muted is a device fact, not a mute anyone performed.
  readonly property var _sinkMuteState: ({ node: root.sink, muted: root.sinkMuted })
  readonly property var _sourceMuteState: ({ node: root.source, muted: root.sourceMuted })
  // null until the device's first sighting; the handlers below are the seed.
  property var _sinkMuteSeen: null
  property var _sourceMuteSeen: null

  on_SinkMuteStateChanged: {
    root._sinkMuteSeen = root._muteTransition(root._sinkMuteSeen, root._sinkMuteState)
  }

  on_SourceMuteStateChanged: {
    root._sourceMuteSeen = root._muteTransition(root._sourceMuteSeen, root._sourceMuteState)
  }

  // A transition is one device carrying a different value. The node object is
  // the identity: the numeric PipeWire id the neutral mechanism keys its
  // trackers on is graph state, and the shell's redaction contract forbids
  // naming it on any surface.
  function _muteTransition(seen, now) {
    const event = seen !== null && seen.node === now.node && seen.muted !== now.muted
    return { node: now.node, muted: now.muted, event: event }
  }

  // --- boost fade ---

  // Current glide state. _fadeFrom/_fadeTo are real sink volumes; the
  // duration scales with their distance so a 200%->100% drop glides
  // longer than a 120%->100% one.
  property bool _fading: false
  property real _fadeFrom: 0
  property real _fadeTo: 0
  property double _fadeStart: 0
  property real _fadeDur: 300

  // Boost turned off with the sink above the cap: remember the boosted
  // level (memory + state file) BEFORE gliding, then fade down to it.
  function _onBoostDisabled() {
    const audio = root.sink && root.sink.audio
    if (!audio) return
    const cur = audio.volume
    if (cur <= root.maxVolume) return
    root._savedBoost = cur
    root._writeBoostFile(cur)
    root._boostFadeReason = "boost-disabled"
    root._fadeVolumeTo(root.maxVolume)
  }

  // Boost turned back on: glide up to the remembered boosted level, if
  // it still sits above the current volume. Same curve as the way down,
  // mirrored (the interpolation below is symmetric in its endpoints).
  function _onBoostEnabled() {
    const audio = root.sink && root.sink.audio
    if (!audio) return
    let target = root._savedBoost
    if (!(target > 0)) target = root._readBoostFile()
    // Boost re-enabled with nothing remembered: the glide cannot run, so a
    // boost toggle appears to do nothing.
    if (!(target > 0)) return
    target = Math.min(target, root.maxVolume)
    if (target <= audio.volume + 0.005) return
    root._boostFadeReason = "boost-enabled"
    root._fadeVolumeTo(target)
  }

  // Start a glide from the live volume to `target`. Near-zero spans snap.
  function _fadeVolumeTo(target) {
    if (!root.sink || !root.sink.audio) return
    const from = root.sink.audio.volume
    const span = Math.abs(target - from)
    if (span < 0.005) {
      root.sink.audio.volume = target
      return
    }
    root._fadeFrom = from
    root._fadeTo = target
    root._fadeStart = Date.now()
    root._fadeDur = Range.clamp(150 + 500 * span, 150, 900)
    root._fading = true
    root._boostFadeReason = ""
    fadeTimer.restart()
  }

  // Why the current glide is running. A fade has exactly two causes - boost
  // turned off (glide DOWN to the cap) and boost turned on (glide UP to the
  // remembered level).
  property string _boostFadeReason: ""

  function _cancelFade(why) {
    if (!root._fading) return
    root._fading = false
    fadeTimer.stop()
    root._boostFadeReason = ""
  }

  // One fade step. Loudness is logarithmic, so a linear amplitude ramp
  // would dive fast then crawl - interpolate in the log domain with a
  // smootherstep ease on the progress instead, which reads as a steady
  // glide. Near-silence clamps at 0.01 for the log math; the final step
  // lands exactly on target.
  function _fadeTick() {
    if (!root.sink || !root.sink.audio) {
      root._cancelFade("sink-gone")
      return
    }
    let p = (Date.now() - root._fadeStart) / Math.max(1, root._fadeDur)
    if (p >= 1) {
      root.sink.audio.volume = root._fadeTo
      root._cancelFade("landed")
      return
    }
    if (p < 0) p = 0
    const e = p * p * p * (p * (p * 6 - 15) + 10)
    const lo = Math.log(Math.max(0.01, root._fadeFrom))
    const hi = Math.log(Math.max(0.01, root._fadeTo))
    root.sink.audio.volume = Math.exp(lo + (hi - lo) * e)
  }

  // Persist the pre-fade boosted volume before gliding down, so the
  // matching fade-up can restore it (even across shell restarts).
  // Lives in the unified shell-owned cache ($VIBRANIUM_CACHE/shell.json,
  // "audio" section) - debounced atomic write, no processes involved.
  function _writeBoostFile(v) {
    ShellCache.setSection("audio", { boostedVolume: v })
  }

  // Read back the saved boosted level; 0 when absent or invalid.
  function _readBoostFile() {
    const v = ShellCache.number("audio", "boostedVolume", 0)
    if (isFinite(v) && v > 1.0 && v <= 2.0) return v
    return 0
  }

  // Volume glide tick, named (~60fps): the fade interpolates per tick,
  // so the cadence is the frame rate, not a poll.
  readonly property int fadeTickMs: 16
  Timer {
    id: fadeTimer

    interval: root.fadeTickMs
    repeat: true
    onTriggered: root._fadeTick()
  }

  // A new sink (device switch) carries its own level: drop any glide
  // aimed at the old device and clamp hard when above the cap. The clamp is a
  // write the user did not ask for, so it happens before anything else that
  // might still be holding the old device's target.
  onSinkChanged: {
    root._cancelFade("device-switch")
    if (root.sink && root.sink.audio && root.sink.audio.volume > root.maxVolume) {
      root.sink.audio.volume = root.maxVolume
    }
  }

  // --- actions ------------------------------------------------------------
  //
  // One owner per default-device fact. Every user-facing write of a sink or
  // source level lands on setSinkVolume/setSourceVolume, and every write of
  // a mute flag lands on setSinkMuted/setSourceMuted. The island sliders call
  // the level setters directly so a drag stays synchronous - one node write
  // per pointer move, no IPC hop - and the verbs below add OSD on top.
  //
  // Cancelling a boost fade is part of setSinkVolume, not a caller's job: a
  // fade tick arriving after a drag would otherwise glide away from the level
  // the user just chose. The mute-lift rule lives here too, so a
  // step or a drag whose result is above zero is always a request to hear the
  // device. A result of exactly zero keeps the current mute, which is what
  // slider-to-zero has always done.
  function setSinkVolume(v) {
    if (!root.sink || !root.sink.audio) return
    root._cancelFade("slider")
    const next = Range.clamp(Number(v), 0, root.maxVolume)
    if (!isFinite(next)) return
    if (root.sink.audio.muted && next > 0) root.setSinkMuted(false)
    root.sink.audio.volume = next
  }

  function setSourceVolume(v) {
    if (!root.source || !root.source.audio) return
    const next = Range.clamp(Number(v), 0, root.maxSourceVolume)
    if (!isFinite(next)) return
    if (root.source.audio.muted && next > 0) root.setSourceMuted(false)
    root.source.audio.volume = next
  }

  function setSinkMuted(muted) {
    if (!root.sink || !root.sink.audio) return
    root.sink.audio.muted = !!muted
  }

  function setSourceMuted(muted) {
    if (!root.source || !root.source.audio) return
    root.source.audio.muted = !!muted
  }

  function adjustSink(delta) {
    if (!root.sink || !root.sink.audio) return
    // Clamp like bash: beyond the cap snaps to the cap instead of refusing.
    // A step that leaves the level above zero lifts the mute, whichever way
    // the step went: a decrease from a muted device is as much a request to
    // hear it as an increase is.
    root.setSinkVolume(root.sink.audio.volume + delta)
    root._showSinkOSD()
  }

  function adjustSource(delta) {
    if (!root.source || !root.source.audio) return
    root.setSourceVolume(root.source.audio.volume + delta)
    root._showSourceOSD()
  }

  function toggleSinkMute() {
    if (!root.sink || !root.sink.audio) return
    root.setSinkMuted(!root.sink.audio.muted)
    root._showSinkOSD()
  }

  function toggleSourceMute() {
    if (!root.source || !root.source.audio) return
    root.setSourceMuted(!root.source.audio.muted)
    root._showSourceOSD()
  }

  // Absolute set in percent. 0 also mutes (bash set_volume parity);
  // any other value unmutes. The mute-at-zero is deliberate and stays here:
  // setSinkVolume(0) from the slider keeps the existing mute, while this verb
  // explicitly mutes - both render the same off glyph.
  function setSinkPercent(pct) {
    const p = Math.round(Number(pct))
    if (!(p >= 0) || !(p <= 200)) return
    if (!root.sink || !root.sink.audio) return
    if (p === 0) {
      root.setSinkVolume(0)
      root.setSinkMuted(true)
    } else {
      root.setSinkVolume(p / 100)
    }
    root._showSinkOSD()
  }

  // --- OSD ---

  // Level icon for a 0..1 volume fraction, canonicalized in
  // common/theme/DeviceIcons.js. Single tiered asset: volume-max
  // renders every level through dimTiers below, so this never names
  // per-tier files (volume-low/mid ship no SVGs and would paint blank).
  // Central helper so the bar module, both islands and the OSD resolve
  // through here instead of hand-rolling their own splits.
  function volumeIconFor(volume, muted) {
    return DeviceIcons.volumeIconFor(volume, muted)
  }

  // Wave groups kept opaque on the tiered volume-max glyph,
  // canonicalized in common/theme/DeviceIcons.js: 0 = whole glyph,
  // 1 = speaker only, 2 = speaker + inner wave, 3 = everything.
  // volume-off has no tiers and gets 0.
  function volumeDimTiersFor(volume, muted) {
    return DeviceIcons.volumeDimTiersFor(volume, muted)
  }

  // Whether a level reads as silence (muted or at zero). Canonical in
  // common/theme/DeviceIcons.js; consumers color the off glyph with it
  // and keep the raw mute flag for their own readouts and toggles.
  function silentFor(volume, muted) {
    return DeviceIcons.silentFor(volume, muted)
  }

  function _sinkBar() {
    return Range.clamp(Math.round(root.sinkVolume / root.maxVolume * 100), 0, 100)
  }

  function _sourceBar() {
    return Range.clamp(Math.round(root.sourceVolume / root.maxSourceVolume * 100), 0, 100)
  }

  function _sinkIcon() {
    return root.volumeIconFor(root.sinkVolume, root.sinkMuted)
  }

  function _showSinkOSD() {
    if (!root.visualFeedback) return
    // The last argument is the OSD's "nothing audible" half: the off-mark
    // goes red and the meter reads empty. A level at zero is that state
    // even when the sink is not muted, and the fill is already zero then.
    Registry.call("osd", "show", "volume", root._sinkBar(), "", root._sinkIcon(), root.sinkSilent)
  }

  function _showSourceOSD() {
    if (!root.visualFeedback) return
    Registry.call("osd", "show", "microphone", root._sourceBar(), "",
      root.sourceMuted ? "mic-off" : "mic-on", root.sourceSilent)
  }

  // --- the audio gateway --------------------------------------------------
  // Every row below is a typed gateway command registered with IpcRouter.
  // No human-readable reply is parsed, no PipeWire id or property dump is
  // published, and no tracker, window or backend child is created by a read.

  function _ok(data, format) { return Protocol.ok(data, format) }
  function _error(code, message) { return Protocol.error(code, message) }

  // Opaque live references. A QML identity Map mints `n<incarnation>.<seq>`
  // per object; the reverse index resolves only currently live objects. A
  // ref from an earlier shell generation cannot match, and an object that
  // left the graph is removed on the shared set's change.
  property var _refs: new Map()
  property var _byRef: Object.create(null)
  property int _refSeq: 0
  readonly property var nodes: Core.PipeWireState.nodes
  readonly property bool graphReady: Core.PipeWireState.graphReady

  function _reconcileRefs() {
    const live = new Map()
    const byRef = Object.create(null)
    const list = root.nodes || []
    for (let i = 0; i < list.length; i++) {
      const node = list[i]
      if (node === null || node === undefined) continue
      let ref = root._refs.get(node)
      if (typeof ref !== "string") {
        root._refSeq++
        ref = "n" + IpcRouter.incarnation + "." + root._refSeq
      }
      live.set(node, ref)
      byRef[ref] = node
    }
    root._refs = live
    root._byRef = byRef
    // A route whose object just left the graph has no live destination.
    if (root._routeSlot !== null && !live.has(root._routeSlot.node)) {
      root._finishRoute(false, "not-found")
    }
  }

  Connections {
    target: Core.PipeWireState
    function onNodesChanged() { root._reconcileRefs() }
  }

  function _refOf(node) {
    const ref = root._refs.get(node)
    return typeof ref === "string" ? ref : ""
  }

  // Resolve one ref against the live set. `kind` may be null for "any audio
  // node"; `stream` restricts to application streams; `device` to devices.
  function _resolve(ref, kind, stream, device) {
    if (!root.graphReady) return { error: "unavailable" }
    if (typeof ref !== "string" || ref === "") return { error: "invalid-argument" }
    const node = root._byRef[ref]
    if (node === null || node === undefined || !root._refs.has(node)) return { error: "not-found" }
    const actual = Kind.classify(node)
    if (actual === null || !Kind.isDeviceKind(actual) && !Kind.isStreamKind(actual)) {
      return { error: "invalid-argument" }
    }
    if (kind !== null && actual !== kind) return { error: "invalid-argument" }
    if (stream === true && (!Kind.isStreamKind(actual) || !Kind.isApplicationStream(node))) {
      return { error: "invalid-argument" }
    }
    if (device === true && !Kind.isDeviceKind(actual)) return { error: "invalid-argument" }
    let audio = null
    try { audio = node.audio } catch (ignored) { audio = null }
    if (!audio) return { error: "invalid-argument" }
    return { node: node, kind: actual, audio: audio }
  }

  function _table(rows, columns) {
    return _ok(rows, { kind: "table", columns: columns })
  }

  function _devicesTable(isSink) {
    if (!root.graphReady) return _error("unavailable", "graph not ready")
    root._reconcileRefs()
    const rows = []
    const wanted = isSink ? "outputDevice" : "inputDevice"
    const effective = isSink ? root.sink : root.source
    const configured = isSink ? Pipewire.preferredDefaultAudioSink : Pipewire.preferredDefaultAudioSource
    const list = root.nodes || []
    for (let i = 0; i < list.length; i++) {
      const node = list[i]
      if (!node || !node.audio) continue
      const kind = Kind.classify(node)
      if (kind !== wanted) continue
      const row = Ipc.deviceRow(node, root._refOf(node), kind,
        node === effective, node === configured)
      if (row !== null) rows.push(row)
    }
    return _table(Ipc.sortRows(rows), [
      { key: "id", heading: "ID" }, { key: "name", heading: "Name" },
      { key: "direction", heading: "Direction" }, { key: "virtual", heading: "Virtual" },
      { key: "monitor", heading: "Monitor" }, { key: "default", heading: "Default" },
      { key: "configuredDefault", heading: "Configured" },
      { key: "percent", heading: "Percent" }, { key: "muted", heading: "Muted" }
    ])
  }

  function _appsTable() {
    if (!root.graphReady) return _error("unavailable", "graph not ready")
    root._reconcileRefs()
    const rows = []
    const list = root.nodes || []
    for (let i = 0; i < list.length; i++) {
      const node = list[i]
      if (!node || !node.audio || !Kind.isApplicationStream(node)) continue
      const kind = Kind.classify(node)
      const row = Ipc.appRow(node, root._refOf(node), kind)
      if (row !== null) rows.push(row)
    }
    return _table(Ipc.sortRows(rows), [
      { key: "id", heading: "ID" }, { key: "name", heading: "Name" },
      { key: "app", heading: "App" }, { key: "direction", heading: "Direction" },
      { key: "percent", heading: "Percent" }, { key: "muted", heading: "Muted" }
    ])
  }

  function _adjust(isSink, sign, stepArg) {
    const frac = Ipc.stepFraction(stepArg, root.step)
    if (frac === null) return _error("invalid-argument", "step must be 1-200")
    const device = isSink ? root.sink : root.source
    if (!device || !device.audio) return _error("unavailable", "device not ready")
    const answer = root._ipcAdjust(isSink, sign, false, frac)
    if (answer !== "ok") return _error("unavailable", "device not ready")
    return _ok()
  }

  // Read-only level projection: the default device's own audio object is
  // read through the existing level adapter. No write, no OSD and no
  // controller demand.
  function _getLevel(isSink) {
    const device = isSink ? root.sink : root.source
    if (!device || !device.audio) return _error("unavailable", "device not ready")
    return _ok(Ipc.levelOf(device), { kind: "record" })
  }

  function _toggleMute(isSink) {
    const device = isSink ? root.sink : root.source
    if (!device || !device.audio) return _error("unavailable", "device not ready")
    if (isSink) root.toggleSinkMute()
    else root.toggleSourceMute()
    return _ok()
  }

  // Absolute percent. The source branch mirrors setSinkPercent: its own cap,
  // its own unmute-on-positive and its own OSD, and it never touches the sink.
  function _setPercent(isSink, n) {
    const p = Math.round(Number(n))
    if (!isFinite(p) || p < 0 || p > 200) return _error("invalid-argument", "level must be 0-200")
    const device = isSink ? root.sink : root.source
    if (!device || !device.audio) return _error("unavailable", "device not ready")
    if (isSink) {
      root.setSinkVolume(Range.clamp(p / 100, 0, root.maxVolume))
      if (p === 0) root.setSinkMuted(true)
      else if (device.audio.muted) root.setSinkMuted(false)
      root._showSinkOSD()
    } else {
      root.setSourceVolume(Range.clamp(p / 100, 0, root.maxSourceVolume))
      if (p === 0) root.setSourceMuted(true)
      else if (device.audio.muted) root.setSourceMuted(false)
      root._showSourceOSD()
    }
    return _ok()
  }

  function _setDefault(isSink, ref) {
    const found = _resolve(ref, isSink ? "outputDevice" : "inputDevice", false, true)
    if (found.error) return _error(found.error, "device not usable")
    const pref = isSink ? Pipewire.preferredDefaultAudioSink : Pipewire.preferredDefaultAudioSource
    if (pref === found.node) return _ok()
    const changed = isSink
      ? root.setDefaultSink(found.node)
      : Core.PipeWireState.setDefaultSource(found.node)
    if (!changed) return _error("unavailable", "default device could not be set")
    return _ok()
  }

  function _streamSet(ref, n, mute) {
    const found = _resolve(ref, null, true, false)
    if (found.error) return _error(found.error, "stream not usable")
    if (mute === null) {
      const p = Math.round(Number(n))
      if (!isFinite(p) || p < 0 || p > 150) return _error("invalid-argument", "level must be 0-150")
      // The slider's own rule: clamp to 150%, lift mute on a positive write,
      // and keep an explicit mute at zero.
      Kind.applyVolume(found.audio, p / 100, 1.5)
    } else {
      found.audio.muted = mute === true
    }
    return _ok()
  }

  // --- one outstanding route slot ---
  property var _routeSlot: null
  property var _routeHistory: []
  property int _routeSeq: 0
  readonly property int routeTerminalLimit: 8
  readonly property int routeTerminalTtlMs: 60000
  readonly property int routeDeadlineMs: 12000

  Timer {
    id: routeDeadline
    interval: root.routeDeadlineMs
    repeat: false
    onTriggered: {
      if (root._routeSlot !== null) root._finishRoute(false, "timeout")
    }
  }

  function _finishRoute(ok, code) {
    const slot = root._routeSlot
    if (slot === null) return
    root._routeSlot = null
    if (root._coordPending !== null && root._coordPending.slotId === slot.id) {
      root._coordPending = null
      root._stopCoordProc()
    }
    routeDeadline.stop()
    const now = Date.now()
    const rows = root._routeHistory.filter(function (r) {
      return now - r.at < root.routeTerminalTtlMs
    })
    rows.unshift({ id: slot.id, state: ok === true ? "done" : "failed",
      code: ok === true ? null : (code || "backend"), at: now })
    root._routeHistory = rows.slice(0, root.routeTerminalLimit)
  }

  // Backend route client: one spawned backend visit per accepted
  // route. The visit adopts the graph snapshot refs (joined by
  // PipeWire id, the one identity both observations share), sends
  // one routeStream request, and the child exits on settle - no
  // resident coordinator. The route deadline above remains the
  // backstop for a visit that never answers; _finishRoute retires
  // the pending visit with its slot.
  readonly property string _backendPath: {
    const configured = String(Quickshell.env("VIBRANIUM_AUDIO_SETTINGS_BACKEND") ?? "")
    if (configured !== "") return configured
    const nativeRoot = String(Quickshell.env("VIBRANIUM_NATIVE_ROOT") ?? "").replace(/\/+$/, "")
    if (nativeRoot !== "") return nativeRoot + "/current/bin/vb-app-audio-settings"
    const home = String(Quickshell.env("HOME") ?? "").replace(/\/+$/, "")
    return Paths.generationRoot !== "" && Paths.shareRoot === Paths.vibraniumHome && Paths.binRoot !== "" ? Paths.binRoot + "/vb-app-audio-settings" : home !== "" ? home + "/.local/lib/vibranium/current/bin/vb-app-audio-settings" : ""
  }
  property var _coordPending: null
  property var _coordRefById: ({})
  property int _coordNextId: 1

  Process {
    id: coordProc

    stdinEnabled: true
    stdout: SplitParser {
      onRead: (line) => root._onCoordLine(line)
    }
    stderr: StdioCollector {}
    onExited: (code, status) => {
      if (root._coordPending !== null) {
        const pending = root._coordPending
        root._coordPending = null
        if (root._routeSlot !== null && root._routeSlot.id === pending.slotId)
          root._finishRoute(false, "backend")
      }
    }
  }

  function _stopCoordProc() {
    if (!coordProc.running) return
    try { coordProc.write(JSON.stringify({ id: 0, cmd: "shutdown", interactive: true }) + "\n") } catch (e) { }
    coordProc.running = false
  }

  function _coordNodeKey(node) {
    if (node === null || node === undefined) return ""
    let id = null
    try { id = node.id } catch (ignored) { return "" }
    if (typeof id === "string") return /^\d+$/.test(id.trim()) ? id.trim() : ""
    if (typeof id !== "number" || !isFinite(id) || id < 0) return ""
    return String(Math.round(id))
  }

  function _sendCoord(marker) {
    coordProc.write(marker + "\n")
  }

  function _onCoordLine(line) {
    const pending = root._coordPending
    if (pending === null) return
    let msg = null
    try { msg = JSON.parse(String(line || "")) } catch (e) { return }
    if (msg === null || typeof msg !== "object") return
    if (msg.event === "observe" || msg.event === "graphSnapshot") {
      const snap = msg.event === "observe"
        ? (msg.snapshot !== null && typeof msg.snapshot === "object" ? msg.snapshot : null)
        : msg
      const refs = {}
      const nodes = snap !== null && Array.isArray(snap.nodes) ? snap.nodes : []
      for (let i = 0; i < nodes.length; i++) {
        const node = nodes[i]
        if (node !== null && typeof node === "object"
            && node.id !== null && node.id !== undefined
            && typeof node.ref === "string" && node.ref !== "")
          refs[String(node.id)] = node.ref
      }
      root._coordRefById = refs
      root._sendCoordRoute()
      return
    }
    if (msg.event === "ready") return
    if (pending.requestId === 0 || String(msg.id ?? "") !== String(pending.requestId)) return
    root._coordPending = null
    root._stopCoordProc()
    if (root._routeSlot === null || root._routeSlot.id !== pending.slotId) return
    root._finishRoute(msg.ok === true, msg.ok === true ? null : "backend")
  }

  function _sendCoordRoute() {
    const pending = root._coordPending
    if (pending === null || pending.requestId !== 0) return
    const streamRef = String(root._coordRefById[pending.streamKey] ?? "")
    const deviceRef = String(root._coordRefById[pending.deviceKey] ?? "")
    if (streamRef === "" || deviceRef === "") {
      root._coordPending = null
      root._stopCoordProc()
      if (root._routeSlot !== null && root._routeSlot.id === pending.slotId)
        root._finishRoute(false, "backend")
      return
    }
    pending.requestId = root._coordNextId++
    root._coordPending = pending
    root._sendCoord(JSON.stringify({
      id: pending.requestId, cmd: "routeStream", interactive: true,
      streamRef: streamRef, deviceRef: deviceRef, capture: pending.capture === true
    }))
  }

  function _streamRoute(ref, deviceRef, verbose) {
    if (root._routeSlot !== null) return _error("busy", "a route is already pending")
    const found = _resolve(ref, null, true, false)
    if (found.error) return _error(found.error, "stream not usable")
    const target = _resolve(deviceRef, null, false, true)
    if (target.error) return _error(target.error, "device not usable")
    const capture = found.kind === "captureStream"
    const needed = capture ? "inputDevice" : "outputDevice"
    if (target.kind !== needed) return _error("invalid-argument", "wrong device direction")
    if (Kind.monitor(target.node)) return _error("invalid-argument", "monitor is not a route target")
    // A coordinator visit already in flight means its route slot is
    // taken; the slot check above covers the ordinary case.
    if (root._coordPending !== null) return _error("busy", "mixer routing is busy")

    root._routeSeq++
    const id = "r" + IpcRouter.incarnation + "." + root._routeSeq
    root._routeSlot = { id: id, node: found.node, device: target.node, at: Date.now() }
    routeDeadline.restart()
    const streamKey = root._coordNodeKey(found.node)
    const deviceKey = root._coordNodeKey(target.node)
    if (streamKey === "" || deviceKey === "" || root._backendPath === "") {
      root._finishRoute(false, "unavailable")
      return _error("unavailable", "mixer refused the route")
    }
    root._coordPending = {
      slotId: id, streamKey: streamKey, deviceKey: deviceKey,
      capture: capture === true, requestId: 0
    }
    coordProc.command = [root._backendPath, "--vb-backend", "--route-only"]
    coordProc.running = true
    // The request id used to be minted and dropped, leaving no way to poll the
    // one outstanding slot. It is published only on request so the ordinary
    // order stays silent.
    return verbose === true
      ? _ok({ state: "accepted", requestId: id }, { kind: "record" })
      : _ok()
  }

  function _routeStatus(request) {
    if (typeof request !== "string") return _error("invalid-argument", "request id required")
    if (root._routeSlot !== null && root._routeSlot.id === request) {
      return _ok({ state: "pending", code: null }, { kind: "record" })
    }
    for (let i = 0; i < root._routeHistory.length; i++) {
      if (root._routeHistory[i].id === request) {
        const r = root._routeHistory[i]
        return _ok({ state: r.state, code: r.code }, { kind: "record" })
      }
    }
    return _error("not-found", "unknown route request")
  }

  function _status() {
    return _ok(Ipc.statusFields(root.sinkVolume, root.sinkMuted,
      root.sourceVolume, root.sourceMuted, root.step, root.maxVolume,
      root.maxSourceVolume, root.visualFeedback, root.loopbackEnabled,
      root.loopbackError, root.graphReady,
      root._refOf(root.sink), root._refOf(root.source)), { kind: "record" })
  }

  Component.onCompleted: {
    // A shell reload has no live route requests; terminal history is memory.
    root._routeHistory = []
    root._routeSlot = null
    root._reconcileRefs()
    Registry.offer("audio", {
      title: "Audio",
      description: "Control volume and microphone levels",
      verbNames: Catalog.topLevelVerbs("audio")
    })
    Registry.register(root.tag, root)
    IpcRouter.register("audio", root, {
      "audio.volume.up": function (a) { return root._adjust(true, 1, a.N) },
      "audio.volume.down": function (a) { return root._adjust(true, -1, a.N) },
      "audio.volume.toggle": function () { return root._toggleMute(true) },
      "audio.volume.get": function () { return root._getLevel(true) },
      "audio.microphone.up": function (a) { return root._adjust(false, 1, a.N) },
      "audio.microphone.down": function (a) { return root._adjust(false, -1, a.N) },
      "audio.microphone.toggle": function () { return root._toggleMute(false) },
      "audio.microphone.get": function () { return root._getLevel(false) },
      "audio.volume.set": function (a) { return root._setPercent(true, a.N) },
      "audio.microphone.set": function (a) { return root._setPercent(false, a.N) },
      "audio.sink.list": function () { return root._devicesTable(true) },
      "audio.source.list": function () { return root._devicesTable(false) },
      "audio.sink.set": function (a) { return root._setDefault(true, a.ID) },
      "audio.source.set": function (a) { return root._setDefault(false, a.ID) },
      "audio.stream.list": function () { return root._appsTable() },
      "audio.stream.set": function (a) { return root._streamSet(a.ID, a.N, null) },
      "audio.stream.mute": function (a) { return root._streamSet(a.ID, null, a.BOOL) },
      "audio.stream.route": function (a, c) {
        return root._streamRoute(a.ID, a.DEVICE, c.words.indexOf("verbose") >= 0)
      },
      "audio.stream.route-status": function (a) { return root._routeStatus(a.REQUEST) },
      "audio.status": function () { return root._status() },
      "audio.ping": function () { return _ok("pong", { kind: "text" }) }
    })
  }
  Component.onDestruction: {
    IpcRouter.unregister("audio", root)
    Registry.unregister(root.tag)
  }

  // Shared adjust path. `quiet` suppresses the OSD for this call only, and an
  // explicit step (a validated fraction) overrides the configured one without
  // changing that setting. The gateway validates the `step` keyword before
  // arriving here; a missing device is still a refusal.
  //
  // The rule belongs to adjustSink/adjustSource. This function only translates
  // the device check and the verb's verdict; even the quiet branch calls the
  // same primitive, without OSD, instead of restating clamp/mute/fade here.
  function _ipcAdjust(isSink, sign, quiet, explicitStep) {
    const device = isSink ? root.sink : root.source
    if (!device || !device.audio) return "error: no device"
    const amount = explicitStep === undefined || explicitStep === null ? root.step : explicitStep
    const d = sign * amount
    if (isSink) {
      if (quiet) root.setSinkVolume(root.sinkVolume + d)
      else root.adjustSink(d)
    } else {
      if (quiet) root.setSourceVolume(root.sourceVolume + d)
      else root.adjustSource(d)
    }
    return "ok"
  }
}
