pragma Singleton
pragma ComponentBehavior: Bound

// qmllint disable signal-handler-parameters duplicated-name
import QtQuick
import Quickshell
import Quickshell.Io
import Qt.labs.folderlistmodel
import qs.common
import qs.services as Core
import "EqualizerModel.js" as Equalizer
import "MixerModel.js" as Mixer
import "MixerTabs.js" as Tabs

// Native Audio Settings - the surface the bar's volume right-click and the
// Settings "Audio Settings" row open. The graph work is native to the PipeWire
// state it is already talking to, with two documented edges: routing a stream
// to another device leaves the process, because Quickshell 0.3.1's
// `Quickshell.Services.Pipewire` exposes no link creation and neither
// `org.pipewire` nor `org.pulseaudio.Server` has a Move method; and the
// equalizer's live control uses the PipeWire command-line tools for the one
// metadata and Props surface Quickshell does not expose. Both are argv arrays
// with ids as separate elements and no shell anywhere on the path.
//
// A resident facade over a demand-loaded controller, the same shape as
// features/pass. The singleton cannot be unloaded, so the split is not "hide
// the singleton": UnitGate leases the unit, a Loader holds the controller,
// and the facade releases both after the close has settled. A shell that
// never opens the mixer pays for none of the WINDOW's graph work - no node-set
// observation, no peak monitors, no window, no stream-routing child. The
// equalizer is the deliberate exception: its small document, resident service
// and chain probe live on the facade at boot, because a saved curve has to
// keep applying while the window is closed.
//
// This file holds no IpcHandler and no `Registry.offer`. Both belong to the
// `app` host (features/apps/AppHost.qml), which is the entry point every app
// is reached through and which dispatches with `Registry.call(name, verb,
// ...)`; an app that also declared its own socket would be a second surface
// for the same window. What this singleton registers is its id and its four
// verbs, which is what `Registry.call("audioSettings", ...)` needs.
Singleton {
  id: root

  readonly property string tag: "audioSettings"
  readonly property string unitId: "audioSettings"

  // Reload survival for visibility (memory-only, never disk): the binding
  // reads through persist, imperative sets write back below.
  PersistentProperties {
    id: persist
    reloadableId: "audioSettings-visible"
    property bool visible: false
  }
  property bool visible: persist.visible

  // This window takes no part in the shell's exclusive-surface protocol, and
  // that is a fact about what it is rather than a shortcut past the mechanism.
  //
  // The protocol keeps one current holder per claim id and fires the previous
  // holder's stored closer as soon as another id claims. That is right for a
  // `WlrLayershell` overlay, which competes with every other overlay for the
  // screen - the menu, the launcher and the pass panel cannot all be up at
  // once - and the mixer copied it from features/pass, which is one.
  //
  // This window is a regular toplevel: it maps as an xdg_toplevel and appears
  // under `hyprctl clients`, not under `hyprctl layers`, and two toplevels
  // coexist by definition, because leaving the mixer open beside a browser is
  // the whole use. So this surface competes for nothing, and taking part in
  // the protocol is exactly what made the compositor close it whenever the
  // menu opened - the menu's claim fired the closer stored here, which was
  // hide(). A real window must stay out of it rather than hold a claim it does
  // not need.

  onVisibleChanged: {
    persist.visible = visible
    // Either direction hands the controller's lifetime to the window: an open
    // cancels a release the grace had pending, and a close is already
    // closeSettle's, so the idle timer has nothing left to decide.
    idleRelease.stop()
    // Nothing belongs here beyond that. The facade holds no graph state of its
    // own, and the controller refreshes the routing map from its own `wanted`
    // handler, so an open has nothing to repeat: what it cannot inherit is the
    // state of the world a moment later, and that refresh already reads fresh.
  }

  // --- controller lifecycle ---
  // The lease, the state and the Loader are the shared UnitLease; what each
  // facade keeps is when to give the controller back.
  readonly property string gateOwner: "audioSettings-facade"

  UnitLease {
    id: lease
    unitId: root.unitId
    owner: root.gateOwner
    controllerComponent: controllerComp
  }

  readonly property alias controllerState: lease.phase
  readonly property alias controllerError: lease.error
  // The facade is ready as soon as this singleton exists; the boot drain
  // waits for that, not for a controller.
  readonly property bool facadeReady: root.tag !== ""
  readonly property alias constructions: lease.constructions

  // --- public read surface (projected) ---
  readonly property bool routingReady: lease.controller !== null
    ? lease.controller.routingReady : false
  readonly property string routingError: lease.controller !== null
    ? lease.controller.routingError : ""
  readonly property bool routingBusy: lease.controller !== null
    ? lease.controller.routingBusy : false
  // Devices and streams, as flat arrays. Empty while the controller is gone,
  // which is what a consumer sees between two opens rather than a dangling
  // reference to a window that no longer exists.
  readonly property var outputDevices: lease.controller !== null
    ? lease.controller.outputDevices : []
  readonly property var inputDevices: lease.controller !== null
    ? lease.controller.inputDevices : []
  readonly property var playbackStreams: lease.controller !== null
    ? lease.controller.playbackStreams : []
  readonly property var captureStreams: lease.controller !== null
    ? lease.controller.captureStreams : []

  // --- equalizer ---
  //
  // The band gains live here rather than on the window, and that placement is
  // the feature: this singleton is constructed by the boot drain, so the ladder
  // is read from disk when the shell loads, not when the mixer is first opened.
  // A window that is closed and reopened in the same session reads the same
  // curve back, and closing the mixer leaves the chain running, so the EQ is not
  // something the window owns.
  //
  // The presets live in ~/.config/vibranium/equalizer, one *.json curve per
  // file. `bands` is an array of the 32 ISO ladder gains, and `frequencies`
  // and `qualities` are parallel arrays for the per-band retune and filter
  // width; `preamp` is the chain trim in decibels. The hidden .state.json
  // beside them carries the working curve, the selected preset, the physical
  // output and the power switch. A missing or malformed state document
  // normalizes to a flat default ladder; a malformed preset is listed with its
  // reason and never loaded, and a corrupt file that the state named as active
  // is dropped with that reason shown.
  //
  // Unlike the old state-backed control surface, these values now drive a real
  // filter chain. `pipewire -c <config>` runs in the resident
  // vibranium-equalizer.service, with one peaking biquad chain, a hard clamp
  // and a linear preamp stage per channel (see Equalizer.chainConfig), so a
  // shell restart does not tear the filter out from under the streams already
  // linked to it.
  // The chain's sink is called vibranium_eq and is a WirePlumber SMART FILTER:
  // its capture side names the selected physical output, and WirePlumber links
  // streams to the chain without making it the default. The hardware stays the
  // system default, so there is no virtual default and no stream move on toggle
  // or on a shell reload. Live moves are written straight into the running
  // graph with `pw-cli set-param`, so a fader is audible while it is dragged
  // rather than on a restart.
  readonly property string equalizerChainSink: Core.Audio.equalizerTapName
  readonly property string equalizerChainConfig: Paths.vibraniumRuntime + "/eq-chain.conf"
  readonly property string equalizerUnitName: "vibranium-equalizer"
  readonly property string equalizerUnit: root.equalizerUnitName + ".service"
  readonly property string equalizerJobOwner: "audioSettings:eq"
  // The stream-move pass has its own owner so a new output choice can retire
  // the previous pass without touching gain writes or the metadata writer.
  readonly property string equalizerMoveOwner: "audioSettings:eq-move"

  property var equalizerBands: Equalizer.flat()
  // A peak ceiling in decibels and a whole-chain trim. The limiter is a hard
  // clamp per channel placed after the biquads and before the preamp; the
  // preamp is then one linear stage per channel. Both are session state and
  // belong to the saved curve, but neither is a band: the ladder can be flat
  // while the chain has a ceiling and a trim.
  property real equalizerLimiter: 0
  property real equalizerPreamp: 0
  // The ladder's per-band centre and Q. Arrays parallel to `equalizerBands`:
  // keeping the gains where every consumer already expects them means a band
  // can be retuned without changing the shape every fader binds to.
  property var equalizerFrequencies: Equalizer.frequenciesFor(Equalizer.defaultCount)
  property var equalizerQualities: Equalizer.autoQualities(Equalizer.defaultCount)
  // One entry per file the preset directory returned: { name, file, path,
  // valid, reason, limiter, preamp, bands, frequencies, qualities }. Invalid
  // files stay in the list with their reason so the picker can explain what
  // is wrong instead of silently pretending the directory is empty.
  property var equalizerPresets: []
  // Preset names pinned to the top of the picker. This is list state, not
  // curve state: a preset file keeps only its curve, and the favorites ride
  // in the hidden state document beside the working curve. Sorted here so the
  // picker orders by the stored value rather than by click history.
  property var equalizerFavorites: []
  // The first state write creates the preset directory. This records that the
  // directory model has been re-aimed after such a write, so later fader saves
  // do not re-aim it on every debounce tick.
  property bool _presetFolderCorrected: false
  // A refresh blanks the folder before re-aiming it. While that transition is
  // in flight the model can briefly describe the working directory or an empty
  // folder; no scan may treat that as the preset directory.
  property bool _presetReloading: false
  property int _presetReloadGeneration: 0
  // The selected preset's stem, or "" for an unsaved working curve.
  property string equalizerPreset: ""
  // The parsed entry behind `equalizerPreset`, replaced by every directory
  // scan. It is the source the dirty comparison reads; the arrays above remain
  // the one working curve every other consumer binds to.
  property var equalizerActivePreset: null
  property string equalizerPresetError: ""
  readonly property bool equalizerPresetDirty: {
    const preset = root.equalizerActivePreset
    if (preset === null || preset === undefined || preset.valid !== true) return false
    const presetLimiter = isFinite(Number(preset.limiter)) ? Number(preset.limiter) : 0
    const presetPreamp = isFinite(Number(preset.preamp)) ? Number(preset.preamp) : 0
    return Math.abs(root.equalizerLimiter - presetLimiter) >= 0.001
      || Math.abs(root.equalizerPreamp - presetPreamp) >= 0.001
      || !Equalizer.sameLadder(root.equalizerBands, root.equalizerFrequencies,
        root.equalizerQualities, preset.bands, preset.frequencies, preset.qualities)
  }
  readonly property string equalizerPresetOwner: "audioSettings:preset"
  property string equalizerOutput: ""
  property string equalizerOutputLabel: ""
  // The persisted power switch. Off unlinks the smart filter, which returns the
  // audio to the hardware instantly; the client stays resident and unlinked, so
  // the switch is a metadata write rather than a node leaving the graph. On
  // re-links the same client. The curve stays stored. On by default: a missing
  // document means the feature has never been configured, and starting on lets
  // the first open pick an output directly instead of asking for a power press
  // before the selector will respond.
  property bool equalizerEnabled: true
  property string equalizerNodeId: ""
  property bool equalizerStarting: false
  // Live means the adopted id is still in the published node set and still
  // names the chain sink. The id survives a missed graph update, so a plain
  // non-empty check would let the UI write metadata at a dead node.
  readonly property bool equalizerLive: root._equalizerNodePresent()
  property int equalizerProbeTries: 0
  // True while a saved output has not appeared in the graph yet. The node set
  // is the readiness edge for the device: a shell can start before the
  // session's sink, and the saved choice is kept until that node is published
  // rather than being retried against a clock and then forgotten.
  property bool _waitingForTarget: false
  // A chain that started but never connected is retried before the target is
  // declared unusable. Two is enough to ride out a socket that was briefly
  // busy, and few enough that a real failure is not a spin.
  property int equalizerRestarts: 0
  // A resident chain from before the limiter and preamp stages has no lL/lR
  // or pL/pR controls. The first adoption of one restarts the service once so
  // the graph it reads is the one this shell writes; the markers on the node
  // make that a one-time migration rather than a restart on every start.
  property bool _stageMigrationTried: false

  // The smart-filter metadata writer is serialized. WirePlumber applies these
  // writes as they land, so two overlapping pw-metadata children could finish
  // out of order and leave the filter on the previous target or power state.
  // One write at a time; the newest pending target wins; and only the write
  // that is still current may flip the power on.
  property bool _smartTargetBusy: false
  property string _smartTargetPending: ""
  property bool _smartTargetEnablePending: false
  property bool _smartPowerBusy: false
  property bool _smartPowerPendingSet: false
  property bool _smartPowerPending: false

  // The live gain writer is serialized for the same reason: a drag can ask
  // for another whole-ladder write before the previous pw-cli exits, and the
  // older one must not land after the newer one. The pending flag keeps only
  // the newest curve; the next write reads the current arrays.
  property bool _gainApplyBusy: false
  property bool _gainApplyPending: false
  // One pw-dump at a time. The timer is a cadence, not a permit: a slow dump
  // must not have another full graph walk launched on top of it. The generation
  // retires a dump that started before the chain was restarted.
  property bool _probeBusy: false
  property int _probeGeneration: 0
  // The newest stream-move pass. A pass is cancelled when the output changes
  // again, so moves aimed at the old device cannot trail the new choice.
  property int _moveGeneration: 0

  // The parallel state Audio publishes to the bar and the OSD. These are
  // derived from the one owner below rather than copied at each write site, so
  // a target or power change cannot leave one consumer on an old value.
  Binding {
    target: Core.Audio
    property: "equalizerTargetName"
    value: root.equalizerOutput
  }
  Binding {
    target: Core.Audio
    property: "equalizerActive"
    value: root.equalizerEnabled
  }

  // The working curve and its session fields. Plain JSON text rather than an
  // adapted document: the file is small, the shape is checked in one place, and
  // the read is blocking on purpose - the chain must not start from a default
  // flat curve and then jump to the saved one a frame later. setText() is the
  // atomic write; a failed write is reported rather than silently pretending
  // the document was saved.
  FileView {
    id: eqStateStore

    path: Paths.equalizerStateFile
    atomicWrites: true
    printErrors: false
    onSaveFailed: (error) => console.warn("equalizer state: " + String(error))
    // The state write creates the equalizer directory on first boot. A
    // FolderListModel aimed at a directory that did not exist can flash the
    // working directory's rows, or an empty listing, before settling to Null,
    // so the first write always re-aims once. After that, only an un-fresh
    // model is re-aimed; an empty real directory must survive fader saves.
    onSaved: {
      if (!root._presetFolderCorrected || !root._presetModelFresh()) {
        root._presetFolderCorrected = true
        root._refreshPresetFolder()
      }
    }
  }

  // Preset reads are synchronous because a scan has to know whether a file is
  // usable before it publishes a row. One reader is re-aimed at each file; the
  // directory itself is observed by the model below.
  FileView {
    id: presetReader

    printErrors: false
  }

  // A preset save is an explicit action, so it is allowed to block until the
  // file is complete. That is also what makes the immediate cache update honest:
  // by the time this returns, the file the next scan will read exists.
  FileView {
    id: presetWriter

    atomicWrites: true
    blockWrites: true
    printErrors: false
    // Set by the save below and cleared by a failure. FileView emits saved()
    // synchronously in blocking mode, or emits nothing when setText() is a
    // no-op because the file already holds these bytes.
    property bool writeOk: true
    onSaved: presetWriter.writeOk = true
    onSaveFailed: (error) => {
      presetWriter.writeOk = false
      root.equalizerPresetError = "could not write preset"
      console.warn("equalizer preset: " + String(error))
    }
  }

  // The directory is the list. Additions and removals arrive through the
  // model; edits to a file's contents are picked up by the next scan (a load
  // also reads the selected file again).
  FolderListModel {
    id: presetModel

    folder: Paths.toFileUrl(Paths.equalizerDir)
    nameFilters: ["*.json"]
    showDirs: false
    showDotAndDotDot: false
    showFiles: true
    showHidden: false
    sortField: FolderListModel.Name

    onCountChanged: root._queuePresetScan()
    onStatusChanged: {
      if (status === FolderListModel.Ready) root._queuePresetScan()
    }
  }

  // The chain config is only read when the unit starts, and it changes on
  // discrete actions rather than per fader frame. A blocking atomic write makes
  // the ordering a fact: when setText() returns, a following systemctl start
  // sees the complete file. The shell never reads this file back; the service
  // is its one reader.
  FileView {
    id: eqChainFile

    path: root.equalizerChainConfig
    atomicWrites: true
    blockWrites: true
    printErrors: false
    onSaveFailed: (error) => console.warn("equalizer chain config: " + String(error))
  }

  // The filter chain outlives this singleton. It runs as the installed
  // vibranium-equalizer.service rather than a child process: restarting the
  // shell service kills its whole cgroup, which removed vibranium_eq, forced
  // WirePlumber to move every stream back to hardware, and made players such
  // as Spotify treat the reload as an output change. The unit is outside that
  // cgroup and is PartOf the graphical session, so it survives a shell reload
  // but still ends with the desktop session.
  //
  // An output change talks to the live filter through WirePlumber's filters
  // metadata instead of restarting the service. The power switch only toggles
  // the filter's link; the service itself stays up for the session.

  // The adopted chain node, still present and still the EQ's capture node.
  // The id is graph state and can be retired by a service restart without the
  // shell asking, so a live check reads the current list rather than trusting
  // the stored id forever.
  function _equalizerNodePresent() {
    if (root.equalizerNodeId === "") return false
    const nodes = Core.PipeWireState.nodes
    if (nodes === null || nodes === undefined) return false
    for (let i = 0; i < nodes.length; i++) {
      const node = nodes[i]
      if (node === null || node === undefined) continue
      if (String(node.id ?? "") !== root.equalizerNodeId) continue
      return Mixer.nodeName(node) === root.equalizerChainSink
    }
    return false
  }

  // The node set is the observable edge that says the chain has arrived. The
  // shell already holds every node through PipeWireState, so the first look
  // needs no child process and no cadence. `pw-dump` remains the fallback for
  // a graph update that was missed; it is not the primary readiness signal.
  function _chainHasPreamp(properties) {
    if (properties === null || properties === undefined) return false
    const raw = properties["filter.smart.preamp"]
    return raw === true || String(raw ?? "") === "true"
  }

  function _chainHasLimiter(properties) {
    if (properties === null || properties === undefined) return false
    const raw = properties["filter.smart.limiter"]
    return raw === true || String(raw ?? "") === "true"
  }

  function _migrateOldChain() {
    if (root._stageMigrationTried) return false
    root._stageMigrationTried = true
    root._writeEqualizerChain()
    root._restartEqualizerService()
    return true
  }

  function _adoptEqualizerNodeFromGraph() {
    if (root.equalizerNodeId !== "" || root.equalizerOutput === "") return false
    // A resident client can publish its sink before the hardware it targets.
    // Adopting it then would write metadata at a device that is not in the
    // graph yet; the target's own node edge is what starts this chain.
    if (!root._equalizerTargetPresent()) return false
    const nodes = Core.PipeWireState.nodes
    if (nodes === null || nodes === undefined) return false
    for (let i = 0; i < nodes.length; i++) {
      const node = nodes[i]
      if (node === null || node === undefined) continue
      if (node.isStream || node.ready !== true) continue
      if (Mixer.nodeName(node) !== root.equalizerChainSink) continue
      const id = String(node.id ?? "")
      if (id === "") continue
      if (!root._chainHasLimiter(node.properties)
          || !root._chainHasPreamp(node.properties)) {
        // The old node can outlive the restart request for a few graph
        // updates. Refuse it rather than adopting a chain whose live writes
        // would fail; the new node carries both markers and takes this path.
        // Keep walking an already-staged list: the replacement may be in this
        // same update, and a false return lets a starting caller write the
        // config and ask systemd again instead of parking in `starting`.
        if (root._stageMigrationTried) continue
        return root._migrateOldChain()
      }
      root._commitEqualizerNode(id)
      return true
    }
    return false
  }

  // One completion path for both discoveries: the graph edge and the dump
  // fallback. Nothing else in either caller repeats the metadata/gain sync.
  function _commitEqualizerNode(nodeId) {
    root.equalizerNodeId = String(nodeId)
    root.equalizerStarting = false
    root.equalizerRestarts = 0
    root._waitingForTarget = false
    eqProbe.stop()
    // The target and power state can have moved while the node was arriving.
    // Sync the smart-filter metadata to the current document before the first
    // audio frame; this is two tiny writes, not a route or a restart.
    if (root.equalizerEnabled) root._setSmartTarget(root.equalizerOutput, true)
    else {
      root._setSmartTarget(root.equalizerOutput, false)
      root._setSmartDisabled(true)
    }
    root._applyEqualizerGains()
  }

  function _readEqualizer() {
    let document = null
    if (eqStateStore.waitForJob()) {
      try { document = JSON.parse(eqStateStore.text()) } catch (e) { document = null }
    }
    if (document === null || typeof document !== "object" || Array.isArray(document)) {
      // A first boot has no state file. The default ladder stays in place; the
      // first save creates the directory and the document together.
      return
    }
    // The tab is fixed at the ISO 32-band ladder. A document written while the
    // count was adjustable is resampled onto it rather than read at its old
    // length: the stored curve survives, but the topology cannot differ from
    // the one the UI and the live filter graph draw.
    const bands = Array.isArray(document.bands)
      ? Equalizer.resample(document.bands, Equalizer.defaultCount)
      : Equalizer.flat(Equalizer.defaultCount)
    const frequencies = Equalizer.normalizeFrequencies(document.frequencies,
      Equalizer.defaultCount)
    const qualities = Equalizer.normalizeQualities(document.qualities,
      Equalizer.defaultCount)
    // A stored ladder can be out of frequency order after a retune or a hand
    // edit. The plot and the filter chain are both indexed by position, so the
    // three arrays are sorted together once, here, rather than drawn shuffled
    // until the user deletes the document.
    const ladder = Equalizer.sortLadder(bands, frequencies, qualities)
    root.equalizerBands = ladder.bands
    root.equalizerFrequencies = ladder.frequencies
    root.equalizerQualities = ladder.qualities
    // The limiter and preamp arrived after the first state documents. No
    // field means the chain had no ceiling or trim, not a value to guess at.
    root.equalizerLimiter = typeof document.limiter === "number"
      ? Equalizer.clampLimiter(document.limiter) : 0
    root.equalizerPreamp = typeof document.preamp === "number"
      ? Equalizer.clampPreamp(document.preamp) : 0
    root.equalizerPreset = typeof document.active === "string"
      ? Equalizer.presetId(document.active) : ""
    root.equalizerFavorites = Equalizer.normalizeFavorites(document.favorites)
    root.equalizerOutput = typeof document.output === "string"
      ? document.output.trim() : ""
    root.equalizerOutputLabel = typeof document.outputLabel === "string"
      ? document.outputLabel : ""
    // Older documents had no flag. A saved output means the user had already
    // applied the EQ, so absence keeps it on instead of silently bypassing it
    // on the first boot after this field was added. Audio reads the target and
    // power through the bindings above, not through a copy written here.
    root.equalizerEnabled = typeof document.enabled === "boolean"
      ? document.enabled : (root.equalizerOutput !== "")
  }

  function _saveEqualizer() {
    const document = ({})
    document.version = Equalizer.presetVersion
    document.active = root.equalizerPreset
    document.favorites = root.equalizerFavorites
    document.output = root.equalizerOutput
    document.outputLabel = root.equalizerOutputLabel
    document.enabled = root.equalizerEnabled
    document.limiter = root.equalizerLimiter
    document.preamp = root.equalizerPreamp
    document.bands = root.equalizerBands
    document.frequencies = root.equalizerFrequencies
    document.qualities = root.equalizerQualities
    eqStateStore.setText(JSON.stringify(document))
  }

  function _presetPath(name) {
    const id = Equalizer.presetId(name)
    return id === "" ? "" : Paths.equalizerDir + "/" + Equalizer.presetFileName(id)
  }

  function _presetEntry(name) {
    const id = Equalizer.presetId(name)
    if (id === "") return null
    const list = root.equalizerPresets
    for (let i = 0; i < list.length; i++) {
      if (list[i].name === id) return list[i]
    }
    return null
  }

  function _readPresetText(path) {
    presetReader.path = ""
    presetReader.path = path
    if (!presetReader.waitForJob()) return null
    return presetReader.text()
  }

  // A directory scan is asynchronous because FolderListModel is. Coalescing
  // the count/status edges into one turn means one file read per preset rather
  // than one read per signal a directory listing happens to emit.
  property bool _presetScanQueued: false

  function _queuePresetScan() {
    if (root._presetScanQueued) return
    root._presetScanQueued = true
    // A queue raised by the blank half of a refresh is stale by the time it
    // runs. The generation drops it; the model's post-assignment events raise
    // the queue that actually describes the preset directory.
    const generation = root._presetReloadGeneration
    Qt.callLater(function() {
      root._presetScanQueued = false
      if (generation !== root._presetReloadGeneration) {
        // Events raised during the newer refresh saw the queue already busy.
        // Re-arm rather than drop them, so the stable aim still gets a scan.
        root._queuePresetScan()
        return
      }
      root._scanPresets()
    })
  }

  // A model aimed at a missing directory can report Ready with the working
  // directory's rows before it settles to Null. Status alone is not proof: a
  // Ready listing with rows outside the preset directory is the flash, and
  // scanning it would publish unrelated files as presets. An empty listing is
  // fresh only when the model is Ready; a missing directory contributes no
  // rows anyway.
  function _presetModelFresh() {
    if (presetModel.status !== FolderListModel.Ready) return false
    if (presetModel.count === 0) return true
    const first = String(presetModel.get(0, "filePath") ?? "")
    return first.lastIndexOf(Paths.equalizerDir + "/", 0) === 0
  }

  function _scanPresets() {
    if (root._presetReloading || !root._presetModelFresh()) return
    const out = []
    for (let i = 0; i < presetModel.count; i++) {
      const file = String(presetModel.get(i, "fileName") ?? "")
      if (file.charAt(0) === "." || !/\.json$/i.test(file)) continue
      const id = Equalizer.presetFromFileName(file)
      if (id === "") continue
      const path = Paths.equalizerDir + "/" + file
      const parsed = Equalizer.parsePreset(root._readPresetText(path) ?? "")
      out.push({
        name: id,
        file: file,
        path: path,
        valid: parsed.ok === true,
        reason: parsed.reason,
        limiter: parsed.limiter,
        preamp: parsed.preamp,
        bands: parsed.bands,
        frequencies: parsed.frequencies,
        qualities: parsed.qualities
      })
    }
    out.sort((a, b) => a.name.localeCompare(b.name))
    root.equalizerPresets = out
    root._adoptActivePreset()
  }

  // The selected name is only a selection while a valid file backs it. Clearing
  // the name on a missing or corrupt file leaves the working curve untouched
  // and turns the next save into an explicit new preset rather than a write
  // into a file the picker already knows is broken.
  function _adoptActivePreset() {
    if (root.equalizerPreset === "") {
      root.equalizerActivePreset = null
      return
    }
    const name = root.equalizerPreset
    const entry = root._presetEntry(name)
    if (entry !== null && entry.valid === true) {
      root.equalizerActivePreset = entry
      return
    }
    // Keep the working curve, but say why the file it came from is no longer
    // a preset the picker can load. The old selection is dropped so the next
    // save is an explicit new file rather than a write into a broken one.
    root.equalizerPresetError = entry === null
      ? "preset \"" + name + "\" is missing"
      : "preset \"" + name + "\" is invalid: " + entry.reason
    root.equalizerPreset = ""
    root.equalizerActivePreset = null
    root._saveEqualizer()
  }

  // FolderListModel watches additions and removals, but a model aimed at a
  // directory that did not exist yet has no watcher to re-arm. Re-aiming after
  // the first save is what makes the file the user just wrote visible without
  // a shell restart.
  function _refreshPresetFolder() {
    const url = Paths.toFileUrl(Paths.equalizerDir)
    const generation = ++root._presetReloadGeneration
    root._presetReloading = true
    // Re-aiming at the URL the model already holds is a no-op. Blank it now and
    // assign the same URL on the next turn, which is the settled pattern the
    // theme roots use for exactly this model. Scans stay gated until that
    // assignment; the model's own status/count events then queue the scan.
    if (String(presetModel.folder) === url) presetModel.folder = ""
    Qt.callLater(function() {
      if (generation !== root._presetReloadGeneration) return
      presetModel.folder = url
      root._presetReloading = false
    })
  }

  function refreshEqualizerPresets() {
    // This is the explicit repair point: a directory created after boot, or a
    // flash listing, is re-aimed here rather than from a status handler, so a
    // missing directory cannot make the model chase its own flash in a loop.
    if (root._presetModelFresh()) root._scanPresets()
    else root._refreshPresetFolder()
  }

  function _upsertPreset(entry) {
    const next = []
    const list = root.equalizerPresets
    for (let i = 0; i < list.length; i++) {
      if (list[i].name !== entry.name) next.push(list[i])
    }
    next.push(entry)
    next.sort((a, b) => a.name.localeCompare(b.name))
    root.equalizerPresets = next
  }

  // A preset load replaces the whole curve, not one field. The output and the
  // power switch belong to the session, so loading a curve does not silently
  // retarget an EQ that is currently playing through another device.
  function selectEqualizerPreset(name) {
    const entry = root._presetEntry(name)
    if (entry === null) {
      root.equalizerPresetError = "preset is not in the list"
      return false
    }
    // The directory scan is a cache, not the file. Re-read the selected file so
    // a hand edit made while the menu was open is validated against the bytes
    // that will actually be loaded rather than against the previous scan.
    const parsed = Equalizer.parsePreset(root._readPresetText(entry.path) ?? "")
    if (parsed.ok !== true) {
      root._upsertPreset({
        name: entry.name,
        file: entry.file,
        path: entry.path,
        valid: false,
        reason: parsed.reason,
        limiter: 0,
        preamp: 0,
        bands: [],
        frequencies: [],
        qualities: []
      })
      root.equalizerPresetError = "preset is invalid: " + parsed.reason
      return false
    }
    const loaded = {
      name: entry.name,
      file: entry.file,
      path: entry.path,
      valid: true,
      reason: "",
      limiter: parsed.limiter,
      preamp: parsed.preamp,
      bands: parsed.bands,
      frequencies: parsed.frequencies,
      qualities: parsed.qualities
    }
    eqSave.stop()
    root.equalizerBands = loaded.bands.slice()
    root.equalizerFrequencies = loaded.frequencies.slice()
    root.equalizerQualities = loaded.qualities.slice()
    root.equalizerLimiter = loaded.limiter
    root.equalizerPreamp = loaded.preamp
    root.equalizerPreset = loaded.name
    root.equalizerActivePreset = loaded
    root.equalizerPresetError = ""
    root._writeEqualizerChain()
    eqApply.restart()
    root._saveEqualizer()
    return true
  }

  // Saving is an explicit file operation: the name is the filename stem, and
  // an existing file is replaced atomically. The cache is updated immediately
  // from the values just written so the picker and the dirty mark do not wait
  // for the directory watcher's next turn.
  function saveEqualizerPreset(name) {
    const id = Equalizer.presetId(name)
    if (id === "") {
      root.equalizerPresetError = "preset name is not usable"
      return false
    }
    const path = root._presetPath(id)
    presetWriter.writeOk = true
    // Clear the view before aiming it: a reused FileView can otherwise treat a
    // new path holding the same bytes as the previous path as a no-op, leaving
    // the new file unwritten. The empty path drops that cached body.
    presetWriter.path = ""
    presetWriter.path = path
    presetWriter.setText(Equalizer.presetDocument(root.equalizerBands,
      root.equalizerFrequencies, root.equalizerQualities,
      root.equalizerLimiter, root.equalizerPreamp))
    if (!presetWriter.writeOk) return false
    const entry = {
      name: id,
      file: Equalizer.presetFileName(id),
      path: path,
      valid: true,
      reason: "",
      limiter: root.equalizerLimiter,
      preamp: root.equalizerPreamp,
      bands: root.equalizerBands.slice(),
      frequencies: root.equalizerFrequencies.slice(),
      qualities: root.equalizerQualities.slice()
    }
    root._upsertPreset(entry)
    root.equalizerPreset = id
    root.equalizerActivePreset = entry
    root.equalizerPresetError = ""
    root._saveEqualizer()
    root._refreshPresetFolder()
    return true
  }

  // Deleting is restricted to a file the directory scan actually returned, and
  // that scan built the path from the directory and the listed file name. A
  // typed name was sanitized before it could become a preset, so a name cannot
  // escape the preset directory. The working curve is left in place: deleting
  // its file makes the curve unsaved, not silent or flat.
  function deleteEqualizerPreset(name) {
    const entry = root._presetEntry(name)
    if (entry === null) return false
    const command = Exec.rmCmd([entry.path])
    if (command === null) {
      root.equalizerPresetError = "could not remove preset"
      return false
    }
    const job = Exec.runJob(command, root.equalizerPresetOwner, {
      timeoutMs: 3000,
      onFinished: function(result) {
        if (result === null || result === undefined || result.code !== "ok") {
          root.equalizerPresetError = "could not remove preset"
          return
        }
        const wasActive = root.equalizerPreset === entry.name
        const next = root.equalizerPresets.filter(item => item.name !== entry.name)
        root.equalizerPresets = next
        root.equalizerFavorites = root.equalizerFavorites.filter(item => item !== entry.name)
        if (wasActive) {
          root.equalizerPreset = ""
          root.equalizerActivePreset = null
        }
        root._saveEqualizer()
        root.equalizerPresetError = ""
        root._refreshPresetFolder()
      },
      onFailed: function() {
        root.equalizerPresetError = "could not remove preset"
      }
    })
    if (job === null) {
      root.equalizerPresetError = "could not remove preset"
      return false
    }
    return true
  }

  function setEqualizerGain(index, gain) {
    const at = Math.round(index)
    if (!(at >= 0 && at < root.equalizerBands.length)) return false
    const next = Equalizer.clampGain(gain)
    // A drag emits continuously, but the ladder is half-decibel steps. A move
    // that snaps to the value already stored is not a new curve, and writing it
    // would restart the timers and spend a pw-cli for no change.
    if (Math.abs(next - root.equalizerBands[at]) < 0.001) return false
    // Copy-on-write off the published array: a drag delivers moves faster than
    // a binding re-evaluation, and the next move has to build on the value this
    // one produced rather than on what the window last drew.
    const gains = root.equalizerBands.slice()
    gains[at] = next
    root.equalizerBands = gains
    eqApply.restart()
    eqSave.restart()
    return true
  }

  // The reset is absolute: gains, centres, Q and the chain trim all return to
  // their factory values. A curve with every gain at zero but a retuned band
  // is not flat, and leaving that band behind was the half-reset this action
  // used to do.
  function flatEqualizer() {
    const hadPreset = root.equalizerPreset !== ""
    const total = root.equalizerBands.length
    root.equalizerBands = Equalizer.flat(total)
    root.equalizerFrequencies = Equalizer.frequenciesFor(total)
    root.equalizerQualities = Equalizer.autoQualities(total)
    // Reset means the neutral chain, not just a flat ladder. Leaving a saved
    // ceiling or trim behind made the button unable to recover the 0 dB state.
    root.equalizerLimiter = 0
    root.equalizerPreamp = 0
    // Reset on a loaded preset is a detach, not an edit of that file. The
    // resulting flat curve is the generic working curve, not an unsaved
    // preset; Save no longer offers to overwrite the file that was reset away
    // from, and the chip simply reads "No preset".
    if (hadPreset) {
      root.equalizerPreset = ""
      root.equalizerActivePreset = null
    }
    root.equalizerPresetError = ""
    // The service reads this file when it restarts, so the factory ladder must
    // be there as well as in the live writes below.
    root._writeEqualizerChain()
    eqApply.restart()
    eqSave.restart()
    return true
  }

  // Retune one band, and one band's filter width. Both are live writes to the
  // running chain, so the curve changes under the pointer instead of after a
  // restart; the stored document is the same value a restart would read.
  function setEqualizerFrequency(index, hz) {
    const at = Math.round(index)
    if (!(at >= 0 && at < root.equalizerFrequencies.length)) return false
    // The ladder is an ordered axis: a band may be retuned inside the gap its
    // neighbours leave, but not past them. Sorting after the write would move
    // the bar out from under the pointer and make the selected index and the
    // value disagree, so the boundary is enforced here instead. The outer
    // ends stay open - entering 16 Hz on the first band is its own value, not
    // a retune to 16.01 - and duplicate neighbours leave no gap to edit.
    const total = root.equalizerFrequencies.length
    // The gap is measured from the neighbours themselves, before either end
    // is clamped to the audible range. Clamping first made a neighbour at
    // 16 Hz produce an upper bound of 16 Hz, which let the next band land on
    // the same centre the ladder must keep distinct.
    const lower = at > 0
      ? Number(root.equalizerFrequencies[at - 1]) + 0.01
      : Equalizer.lowFrequency
    const upper = at < total - 1
      ? Number(root.equalizerFrequencies[at + 1]) - 0.01
      : Equalizer.highFrequency
    if (!isFinite(lower) || !isFinite(upper) || lower > upper) return false
    const value = Math.max(lower, Math.min(upper, Equalizer.clampFrequency(hz)))
    if (Math.abs(value - root.equalizerFrequencies[at]) < 0.001) return false
    const next = root.equalizerFrequencies.slice()
    next[at] = value
    root.equalizerFrequencies = next
    eqApply.restart()
    eqSave.restart()
    return true
  }

  function setEqualizerQuality(index, q) {
    const at = Math.round(index)
    if (!(at >= 0 && at < root.equalizerQualities.length)) return false
    const value = Equalizer.clampQuality(q)
    if (Math.abs(value - root.equalizerQualities[at]) < 0.001) return false
    const next = root.equalizerQualities.slice()
    next[at] = value
    root.equalizerQualities = next
    eqApply.restart()
    eqSave.restart()
    return true
  }

  // The limiter ceiling and chain trim are single values, not a ladder. They
  // ride the same debounced apply and save paths as a band edit, so the UI, the
  // state document and the filter graph settle together.
  // Favorites are a list operation, not a curve edit: toggling one does not
  // mark the preset dirty or change what the filter plays. It writes the state
  // document directly so the next shell load has the same ordering.
  function toggleEqualizerFavorite(name) {
    const id = Equalizer.presetId(name)
    if (id === "") return false
    const next = root.equalizerFavorites.slice()
    const at = next.indexOf(id)
    if (at >= 0) next.splice(at, 1)
    else next.push(id)
    root.equalizerFavorites = Equalizer.normalizeFavorites(next)
    root._saveEqualizer()
    return true
  }

  function setEqualizerLimiter(value) {
    const next = Equalizer.clampLimiter(value)
    if (Math.abs(next - root.equalizerLimiter) < 0.001) return false
    root.equalizerLimiter = next
    eqApply.restart()
    eqSave.restart()
    return true
  }

  function setEqualizerPreamp(value) {
    const next = Equalizer.clampPreamp(value)
    if (Math.abs(next - root.equalizerPreamp) < 0.001) return false
    root.equalizerPreamp = next
    eqApply.restart()
    eqSave.restart()
    return true
  }

  function toggleEqualizer() {
    return root.setEqualizerEnabled(!root.equalizerEnabled)
  }

  function setEqualizerEnabled(on) {
    const next = on === true
    if (next === root.equalizerEnabled) return true
    root.equalizerEnabled = next
    root._saveEqualizer()
    if (!next) {
      // A switch-off is also the end of a boot waiting for a missing device.
      // Reconnecting that device while the EQ is off must not start it.
      root._waitingForTarget = false
      // Unlink only. Stopping the unit removes vibranium_eq from the graph and
      // makes WirePlumber re-elect the default, which players such as Spotify
      // read as an output change and answer by pausing. The resident client
      // stays up and idle behind the disabled metadata.
      root._writeEqualizerChain()
      if (root.equalizerLive) root._setSmartDisabled(true)
      return true
    }
    // A default switch made while the EQ was off is the device the user means
    // now. Adopt it before turning the filter back on so the curve applies to
    // what is already playing.
    root._adoptCurrentOutput()
    if (root.equalizerOutput === "") return false
    root._writeEqualizerChain()
    if (root.equalizerLive) {
      // A client the session started before this shell, or one this facade
      // adopted at boot, is already up: retarget first, then enable.
      return root._setSmartTarget(root.equalizerOutput, true)
    }
    root.equalizerRestarts = 0
    return root._startEqualizerChain()
  }

  // Every output choice lands here, whichever surface asked for it: the EQ
  // selector (which also moves the system default) and the bar island (which
  // has already moved it). One writer for the target, the document and the
  // live metadata; the entry points differ only in who owns the default write.
  //
  // The choice persists even when the chain fails to come up: the output is the
  // user's choice, and a failure to start is not a reason to forget which
  // device they picked.
  function _applyEqualizerOutput(name, label) {
    const sink = String(name ?? "").trim()
    if (sink === "") return false
    const text = String(label ?? "")
    const changed = sink !== root.equalizerOutput
    root._waitingForTarget = false
    root.equalizerOutput = sink
    root.equalizerOutputLabel = text
    // Choosing a device is the command to apply it; the power button is what
    // turns that off again.
    root.equalizerEnabled = true
    root._saveEqualizer()
    // The service reads this file whenever it starts, so a live output change
    // must leave the new target on disk as well as in the running metadata.
    root._writeEqualizerChain()
    if (root.equalizerLive) {
      root._setSmartTarget(sink, true)
      if (changed) root._moveStreamsTo(sink)
      return true
    }
    root.equalizerRestarts = 0
    return root._startEqualizerChain()
  }

  // The tab's selector also chooses the system default. A write of the value
  // already in the policy default still emits a default-device change, and
  // players such as Spotify pause on that event, so only a real change reaches
  // PipeWire. The shared action above owns everything after the write.
  function selectEqualizerOutput(name, label) {
    const sink = String(name ?? "").trim()
    if (sink === "") return false
    const node = root._nodeNamed(sink)
    const current = Core.PipeWireState.sinkNode
    if (node !== null && (current === null || Mixer.nodeName(current) !== sink)) {
      Core.PipeWireState.setDefaultSink(node)
    }
    return root._applyEqualizerOutput(sink, label)
  }

  // Write the ladder and the chain trim into both channels of the running
  // filter in one pw-cli invocation. A drag step is one child, so the graph
  // cannot see a half-applied curve between the two channels.
  function _applyEqualizerGains() {
    if (!root.equalizerEnabled || root.equalizerNodeId === "") {
      root._gainApplyPending = false
      return false
    }
    if (root._gainApplyBusy) {
      // The next write reads the arrays again, so only the newest curve has to
      // be remembered. Keeping one pending flag also prevents a long pw-cli
      // from collecting a queue of stale ladders.
      root._gainApplyPending = true
      return true
    }
    root._gainApplyBusy = true
    root._gainApplyPending = false
    const parts = []
    for (let i = 0; i < root.equalizerBands.length; i++) {
      const freq = Equalizer.clampFrequency(root.equalizerFrequencies[i])
      const q = Equalizer.clampQuality(root.equalizerQualities[i]).toFixed(3)
      const gain = Equalizer.clampGain(root.equalizerBands[i]).toFixed(3)
      parts.push('"b' + i + 'L:Freq" ' + freq)
      parts.push('"b' + i + 'L:Q" ' + q)
      parts.push('"b' + i + 'L:Gain" ' + gain)
      parts.push('"b' + i + 'R:Freq" ' + freq)
      parts.push('"b' + i + 'R:Q" ' + q)
      parts.push('"b' + i + 'R:Gain" ' + gain)
    }
    const ceiling = Number(Equalizer.limiterAmplitude(root.equalizerLimiter).toFixed(6))
    const low = ceiling === 0 ? 0 : -ceiling
    parts.push('"lL:Min" ' + low)
    parts.push('"lL:Max" ' + ceiling)
    parts.push('"lR:Min" ' + low)
    parts.push('"lR:Max" ' + ceiling)
    const preamp = Number(Equalizer.preampLinear(root.equalizerPreamp).toFixed(6))
    parts.push('"pL:Mult" ' + preamp)
    parts.push('"pR:Mult" ' + preamp)
    const params = '{ params = [ ' + parts.join(" ") + ' ] }'
    const job = Exec.runJob(["pw-cli", "set-param", root.equalizerNodeId, "Props", params],
      root.equalizerJobOwner, {
        timeoutMs: 3000,
        onFinished: function() {
          root._gainApplyBusy = false
          if (root._gainApplyPending) {
            root._gainApplyPending = false
            root._applyEqualizerGains()
          }
        },
        onFailed: function() {
          root._gainApplyBusy = false
          // A curve that arrived during the failed write is newer than the one
          // pw-cli rejected. Keep the newest pending curve instead of dropping
          // the last drag step with the failed process.
          if (root._gainApplyPending) {
            root._gainApplyPending = false
            root._applyEqualizerGains()
          }
        }
      })
    if (job === null) {
      root._gainApplyBusy = false
      return false
    }
    return true
  }

  // The one lookup for a physical output by name. The node set is already
  // resident in the shell, so this costs no child process and no Pulse cache
  // wait; a pactl round trip was the first half of the old enable delay.
  function _nodeNamed(name) {
    const wanted = String(name ?? "")
    if (wanted === "") return null
    const list = Core.PipeWireState.nodes || []
    for (let i = 0; i < list.length; i++) {
      const node = list[i]
      if (Mixer.nodeName(node) !== wanted) continue
      if (Mixer.classify(node) !== "outputDevice") continue
      if (Mixer.isVirtualFilterNode(node)) continue
      return node
    }
    return null
  }

  function _equalizerTargetPresent() {
    return root._nodeNamed(root.equalizerOutput) !== null
  }

  // The hardware the system is playing to right now, if it is a real output.
  // With the EQ as a smart filter this is the raw default; the filter is not a
  // default candidate and never appears here. Audio resolves the hardware
  // behind a legacy default tap, so an upgrade does not adopt the tap itself.
  function _currentOutputNode() {
    const node = Core.Audio.sink
    if (node === null || node === undefined) return null
    return root._nodeNamed(Mixer.nodeName(node))
  }

  // Follow the current default when the EQ is turned on. A device chosen
  // while the filter was disabled is the one the user hears, so it is the one
  // the filter should attach to; the saved document follows it too.
  function _adoptCurrentOutput() {
    const node = root._currentOutputNode()
    if (node === null) return false
    const name = Mixer.nodeName(node)
    const label = String(node.description ?? name)
    if (name === root.equalizerOutput && label === root.equalizerOutputLabel) return false
    root.equalizerOutput = name
    root.equalizerOutputLabel = label
    root._saveEqualizer()
    return true
  }

  // Runtime control of the smart filter. The chain owns the filter graph; the
  // WirePlumber policy owns the links, and these two metadata keys are the
  // supported way to flip them without restarting either.
  function _setSmartDisabled(disabled) {
    if (root.equalizerNodeId === "") return false
    root._smartPowerPending = disabled === true
    root._smartPowerPendingSet = true
    root._flushSmartPower()
    return true
  }

  // One metadata write at a time, with the power write taking precedence over
  // the target write. An "off" requested while a target is in flight waits for
  // that target rather than racing it; a later "on" waits for the off to land
  // and then retargets. The final state is therefore the last request, not the
  // last process to exit.
  function _flushSmartPower() {
    if (root._smartPowerBusy || root._smartTargetBusy) return false
    if (!root._smartPowerPendingSet || root.equalizerNodeId === "") return false
    const disabled = root._smartPowerPending
    root._smartPowerPendingSet = false
    root._smartPowerBusy = true
    const job = Exec.runJob(["pw-metadata", "-n", "filters", root.equalizerNodeId,
      "filter.smart.disabled", disabled ? "true" : "false", "Spa:String:JSON"],
      root.equalizerJobOwner, {
        timeoutMs: 2000,
        onFinished: function() {
          root._smartPowerBusy = false
          if (root._smartPowerPendingSet) root._flushSmartPower()
          else root._flushSmartTarget()
        },
        onFailed: function() {
          root._smartPowerBusy = false
          // A request queued behind this one is newer, not part of the failed
          // write; dropping it here would leave the last press unapplied.
          if (root._smartPowerPendingSet) root._flushSmartPower()
          else root._flushSmartTarget()
        }
      })
    if (job === null) {
      root._smartPowerBusy = false
      if (root._smartPowerPendingSet) root._flushSmartPower()
      return false
    }
    return true
  }

  function _setSmartTarget(name, enableAfter) {
    if (root.equalizerNodeId === "" || name === "") return false
    root._smartTargetPending = String(name)
    root._smartTargetEnablePending = enableAfter === true
    // An enable request owns the final state. A queued disable from a previous
    // press is not allowed to win after the user has asked for sound again;
    // an in-flight one cannot be recalled, so the target write waits for it.
    if (enableAfter === true && !root._smartPowerBusy) root._smartPowerPendingSet = false
    root._flushSmartTarget()
    return true
  }

  function _flushSmartTarget() {
    if (root._smartTargetBusy || root._smartPowerBusy) return false
    if (root._smartTargetPending === "" || root.equalizerNodeId === "") return false
    const name = root._smartTargetPending
    const enable = root._smartTargetEnablePending
    root._smartTargetPending = ""
    root._smartTargetBusy = true
    const target = "{ node.name = " + JSON.stringify(name) + " }"
    const job = Exec.runJob(["pw-metadata", "-n", "filters", root.equalizerNodeId,
      "filter.smart.target", target, "Spa:String:JSON"], root.equalizerJobOwner, {
      timeoutMs: 2000,
      onFinished: function(result) {
        root._smartTargetBusy = false
        const landed = result !== null && result !== undefined && result.code === "ok"
        // Enable only after the target write has landed, and only if this is
        // still the current request. A newer target, a queued power command,
        // an off switch or a different output supersedes this completion.
        if (landed && enable && root._smartTargetPending === ""
            && !root._smartPowerPendingSet
            && name === root.equalizerOutput
            && root.equalizerEnabled) {
          root._setSmartDisabled(false)
        }
        if (!root._flushSmartPower()) root._flushSmartTarget()
      },
      onFailed: function() {
        root._smartTargetBusy = false
        // The pending target, if any, was queued after this write began. It is
        // still the newest request and has to run; clearing it would lose the
        // output change that arrived while the failed one was in flight.
        if (!root._flushSmartPower()) root._flushSmartTarget()
      }
    })
    if (job === null) {
      root._smartTargetBusy = false
      if (!root._flushSmartPower()) root._flushSmartTarget()
      return false
    }
    return true
  }

  // Move app streams to a newly chosen physical device. The smart filter then
  // intercepts them on the way in; this is only for an output CHANGE, never for
  // the power toggle, whose existing streams WirePlumber re-links by itself.
  function _moveStreamsTo(sink) {
    const target = String(sink ?? "")
    if (target === "") return
    // A new choice retires the previous pass: the old `pactl list` is dropped,
    // and every move it already spawned is killed before any move aimed at the
    // new target is launched. Moves that already landed cannot be undone, but
    // the new pass then moves the same streams to the new device, so the last
    // choice is the one left in effect.
    root._moveGeneration++
    ProcessRegistry.cancelOwner(root.equalizerMoveOwner)
    const generation = root._moveGeneration
    Exec.runJob(["pactl", "list", "sink-inputs"], root.equalizerMoveOwner, {
      timeoutMs: 3000,
      onFinished: result => {
        if (generation !== root._moveGeneration) return
        root._moveEqualizerStreams(result, target)
      }
    })
  }

  // The chain config is read only when the unit starts. Every power change
  // rewrites it, so a unit restart lands on the same side of the switch as the
  // UI even while the shell is not there to correct the metadata.
  function _writeEqualizerChain() {
    if (root.equalizerOutput === "") return
    eqChainFile.setText(Equalizer.chainConfig(root.equalizerOutput, root.equalizerBands,
      root.equalizerFrequencies, root.equalizerQualities, root.equalizerEnabled,
      root.equalizerLimiter, root.equalizerPreamp))
  }

  function _startEqualizerService(done) {
    // The unit is installed and enabled, but its runtime config does not exist
    // at login. Starting it here is what makes the ConditionPathExists guard
    // safe: eqChainFile writes synchronously, so a successful write is complete
    // before this process starts and systemd reads the file.
    //
    // The caller's readiness work waits for this command to finish. Probing
    // the graph while systemd is still reading the unit would spend the try
    // budget on a client that has not been launched yet.
    const finish = typeof done === "function" ? done : function() {}
    let settled = false
    const settle = function() {
      if (settled) return
      settled = true
      finish()
    }
    const job = Exec.runJob(["systemctl", "--user", "start", root.equalizerUnit],
      root.equalizerJobOwner, {
        timeoutMs: 5000,
        onFinished: result => {
          if (result !== null && result !== undefined && result.code !== "ok") {
            const message = String(result.stderr ?? "").trim()
            if (message !== "") console.warn("equalizer service: " + message)
          }
          settle()
        },
        onFailed: settle
      })
    if (job === null) settle()
  }

  function _restartEqualizerService() {
    eqProbe.stop()
    // A restart replaces the graph the old probe was reading. Retire an
    // in-flight dump so its result cannot adopt the node that just went away.
    root._probeGeneration++
    const job = Exec.runJob(["systemctl", "--user", "restart", root.equalizerUnit],
      root.equalizerJobOwner, {
        timeoutMs: 5000,
        onFinished: result => {
          if (root.equalizerOutput === "" || root.equalizerNodeId !== "") return
          // The unit may have been collected after a crash. Recreate it
          // instead of leaving the retry stuck on a name systemd no longer
          // knows. The probe waits for that start as well.
          if (result === null || result === undefined || result.code !== "ok") {
            root._startEqualizerService(function() {
              if (root.equalizerOutput === "" || root.equalizerNodeId !== "") return
              root.equalizerProbeTries = 0
              eqProbe.restart()
            })
            return
          }
          root.equalizerProbeTries = 0
          eqProbe.restart()
        }
      })
    // A child that could not spawn would otherwise stop the probe with the
    // "applying" spinner still up; let the fallback retry reach its limit.
    if (job === null) {
      root.equalizerProbeTries = 0
      eqProbe.restart()
    }
  }

  function _startEqualizerChain() {
    if (root.equalizerOutput === "") return false
    root.equalizerStarting = true
    root.equalizerNodeId = ""
    root._probeGeneration++
    eqProbe.stop()
    eqChainStart.stop()
    // A shell can start before the session's sink is published. The node set
    // is the readiness edge: keep the saved choice and wait for that device to
    // be published instead of retrying against a clock and then giving up.
    if (!root._equalizerTargetPresent()) {
      root.equalizerStarting = false
      root._waitingForTarget = true
      return false
    }
    root._waitingForTarget = false
    // A resident chain can already be in the graph when the output changed or
    // a previous start was interrupted: adopt it rather than asking systemd to
    // start a second client, and let the one completion path sync its metadata
    // and gains.
    if (root._adoptEqualizerNodeFromGraph()) return true
    // The config is only read by a service that is not running yet. A live
    // filter keeps its audio; adoption below rewrites its target, power and
    // gains through metadata and pw-cli, so no stream is moved by a reload.
    // The enabled flag is baked into the initial smart-filter property so a
    // client started while off is never linked for even one buffer.
    root._writeEqualizerChain()
    eqChainStart.interval = 0
    eqChainStart.restart()
    return true
  }

  function _probeEqualizerChain() {
    if (root.equalizerOutput === "" || root.equalizerNodeId !== "") {
      eqProbe.stop()
      return
    }
    // The timer is a cadence, not a permit. A slow full-graph dump used to let
    // the next tick launch another one, so the probes overlapped and the try
    // budget expired while old dumps were still in flight. One at a time means
    // each try is a real observation and the 40 count is a real limit.
    if (root._probeBusy) return
    if (root.equalizerProbeTries >= 40) {
      eqProbe.stop()
      // A service that loads an empty context stays alive but never creates
      // its sink. Restarting it re-reads a complete config; after two tries the
      // target is reported as not applied rather than spinning.
      if (root.equalizerRestarts < 2) {
        root.equalizerRestarts++
        root._restartEqualizerService()
      } else {
        root.equalizerStarting = false
      }
      return
    }
    root.equalizerProbeTries++
    root._probeBusy = true
    const generation = root._probeGeneration
    const job = Exec.runJob(["pw-dump"], root.equalizerJobOwner, {
      timeoutMs: 4000,
      onFinished: function(result) {
        root._probeBusy = false
        if (generation !== root._probeGeneration) return
        root._adoptEqualizerNode(result)
      },
      onFailed: function() {
        root._probeBusy = false
      }
    })
    if (job === null) root._probeBusy = false
  }

  function _adoptEqualizerNode(result) {
    if (root.equalizerNodeId !== "") return
    if (root.equalizerOutput === "") return
    if (result === null || result === undefined || result.code !== "ok") return
    let dump = null
    try { dump = JSON.parse(String(result.stdout ?? "")) } catch (e) { return }
    if (!Array.isArray(dump)) return
    let nodeId = ""
    for (let i = 0; i < dump.length; i++) {
      const info = dump[i].info
      const props = info !== null && info !== undefined ? info.props : null
      if (props === null || props === undefined) continue
      if (String(props["node.name"] ?? "") !== root.equalizerChainSink) continue
      if (!root._chainHasLimiter(props) || !root._chainHasPreamp(props)) {
        if (!root._stageMigrationTried) {
          root._migrateOldChain()
          return
        }
        // An old client can linger beside its replacement in one dump; keep
        // looking for the marked node instead of stopping on the stale copy.
        continue
      }
      nodeId = String(dump[i].id ?? "")
      break
    }
    if (nodeId === "") return
    root._commitEqualizerNode(nodeId)
  }

  // Move app streams, and only app streams, when the output itself changes.
  // The chain's playback leg is a sink input too, and moving it is
  // WirePlumber's job. Server-side streams (the filter legs) all report
  // "Client: n/a"; a real player has a client, so the two exclusions together
  // leave exactly the audio that should pass through the EQ. The power toggle
  // never calls this: a smart filter re-links the existing streams itself.
  function _moveEqualizerStreams(result, sink) {
    if (result === null || result === undefined || result.code !== "ok") return
    const target = String(sink ?? "")
    if (target === "" || target !== root.equalizerOutput) return
    const ownStreamLine = 'node.name = "' + root.equalizerChainSink + '_output"'
    const lines = String(result.stdout ?? "").split("\n")
    const targets = []
    let index = ""
    let serverStream = false
    let ownStream = false
    const settle = () => {
      if (index !== "" && !serverStream && !ownStream) targets.push(index)
    }
    for (let i = 0; i < lines.length; i++) {
      const line = lines[i]
      const head = /^Sink Input #(\d+)$/.exec(line)
      if (head !== null) {
        settle()
        index = head[1]
        serverStream = false
        ownStream = false
        continue
      }
      if (index === "") continue
      if (/^\s*Client: n\/a\s*$/.test(line)) serverStream = true
      if (line.trim() === ownStreamLine) ownStream = true
    }
    settle()
    for (let i = 0; i < targets.length; i++) {
      if (target !== root.equalizerOutput) return
      Exec.runJob(["pactl", "move-sink-input", targets[i], target],
        root.equalizerMoveOwner, { timeoutMs: 3000 })
    }
  }

  Timer {
    id: eqApply
    interval: 60
    repeat: false
    onTriggered: root._applyEqualizerGains()
  }

  Timer {
    id: eqSave
    interval: 400
    repeat: false
    onTriggered: {
      root._saveEqualizer()
      // A fader drag only writes the live graph between saves, so the service's
      // restart config would otherwise keep the curve from before the drag.
      // The timer is debounced, not periodic: a continuous drag restarts it and
      // writes nothing until the hand stops.
      root._writeEqualizerChain()
    }
  }

  // The config file is written by _startEqualizerChain before this timer runs.
  // This path runs at boot, after a failed start, and when a switch-on finds no
  // resident client.
  Timer {
    id: eqChainStart
    interval: 0
    repeat: false
    onTriggered: {
      if (root.equalizerOutput === "") return
      root.equalizerStarting = true
      root.equalizerProbeTries = 0
      // Unconditional: `systemctl start` on a live unit is a no-op, and a
      // reload can ask while the unit is already coming up. Asking "is the node
      // already there" instead could skip the start and leave the probe waiting
      // for a client that was never launched.
      root._startEqualizerService(function() {
        if (root.equalizerOutput === "" || root.equalizerNodeId !== "") return
        root.equalizerProbeTries = 0
        eqProbe.restart()
      })
    }
  }

  // The graph edge is the first look. This timer is the documented fallback
  // for a node-set update that was missed, and the budget that turns a service
  // which never creates its sink into a reported failure instead of a spinner.
  // `_probeBusy` keeps a slow dump from being joined by another.
  Timer {
    id: eqProbe
    interval: 100
    repeat: true
    onTriggered: root._probeEqualizerChain()
  }

  // The bar island's output picker. Audio has already written the new default
  // (the smart filter keeps the hardware as default), so this only follows it:
  // retarget the filter, move the streams that stayed on the old device, and
  // persist the choice. It must not call selectEqualizerOutput, which would
  // write the default a second time and start a new chain.
  Connections {
    target: Core.Audio

    function onEqualizerOutputRequested(node) {
      if (node === null || node === undefined) return
      const name = String(node.name ?? "")
      if (name === "") return
      root._applyEqualizerOutput(name, String(node.description ?? name))
    }
  }

  // A target that leaves the graph takes the filter's prerequisite with it.
  // The default has already moved to the device that is still playing, so
  // follow it through the same output action instead of leaving the EQ pinned
  // to a node that no longer exists. Shell writes are covered earlier; this is
  // the unplug/profile-switch path, where the backend moved the default on its
  // own. A transient null default is ignored until it names a real device.
  Connections {
    target: Core.PipeWireState

    function onSinkChanged() {
      if (!root.equalizerEnabled) return
      // A first boot can finish before the session's default sink exists. The
      // saved target path below waits for that node; this branch is the same
      // readiness edge for a shell that has no saved target yet, so the filter
      // attaches to the first real device instead of staying "no output".
      if (root.equalizerOutput === "") {
        const first = root._currentOutputNode()
        if (first === null) return
        const firstName = Mixer.nodeName(first)
        if (firstName === "") return
        root._applyEqualizerOutput(firstName, String(first.description ?? firstName))
        return
      }
      if (root._equalizerTargetPresent()) return
      const node = root._currentOutputNode()
      if (node === null) return
      const name = Mixer.nodeName(node)
      if (name === "" || name === root.equalizerOutput) return
      root._applyEqualizerOutput(name, String(node.description ?? name))
    }

    // A resident service can still be restarted under the shell (a crash, a
    // systemd action, a session tool). The id adopted at startup then names a
    // node that no longer exists; every metadata and gain write would be
    // aimed at it, while the UI kept saying the chain was live. Notice the
    // retirement once, clear the id, and rebuild the chain through the same
    // path a first start uses.
    function onNodesChanged() {
      if (root._waitingForTarget && root.equalizerOutput !== ""
          && root._equalizerTargetPresent()) {
        root._waitingForTarget = false
        root._startEqualizerChain()
        return
      }
      if (root._adoptEqualizerNodeFromGraph()) return
      if (root.equalizerNodeId === "" || root._equalizerNodePresent()) return
      root.equalizerNodeId = ""
      root.equalizerStarting = false
      // The replacement may already be in the same update that retired the
      // old node. Adopt it before paying for a service restart and a dump.
      if (root._adoptEqualizerNodeFromGraph()) return
      if (root.equalizerOutput !== "") root._startEqualizerChain()
    }
  }

  Component.onCompleted: {
    // The file first, so the ladder, target and power state exist before
    // anything can read them, and before the chain's config is written. This is
    // the shell-load half of "I boot and it applies forever".
    root._readEqualizer()
    // The directory model may have scanned before the state document named the
    // active preset. Ask again now that both answers exist.
    root.refreshEqualizerPresets()
    // A default chosen while the shell was down is the device that is playing
    // now; follow it instead of attaching the filter to a stale saved target.
    root._adoptCurrentOutput()
    root._saveEqualizer()
    // The document may have been normalized on read. Keep the service's copy
    // on the same curve even when this boot does not start the client below.
    root._writeEqualizerChain()
    // The client starts even when the switch is off: its initial metadata is
    // disabled, so it comes up unlinked and quiet. That keeps the node present,
    // which is what makes a later power-off a metadata write instead of a node
    // disappearing from the graph.
    if (root.equalizerOutput !== "") root._startEqualizerChain()
    Registry.register("audioSettings", root)
    // A reload with the window open lands here with visible already true and
    // nothing behind it - the controller is not built and no surface state is
    // memory - so the open is replayed through show() after clearing the flag:
    // the controller comes back exactly as it was.
    if (root.visible) {
      root.visible = false
      root.show()
    }
  }

  Component.onDestruction: {
    // The bindings into Audio die with this singleton and RestoreNone leaves
    // their last values behind. Reset them first so the bar never retargets an
    // equalizer whose controller no longer exists, then let the resident unit
    // keep playing the curve it was last given.
    Core.Audio.equalizerTargetName = ""
    Core.Audio.equalizerActive = false
    closeSettle.stop()
    idleRelease.stop()
    // A debounced save still pending at shutdown is flushed synchronously. The
    // file view is about to die, and its normal setText() is asynchronous, so
    // the write mode is switched for this one call rather than losing the last
    // fader move with the process.
    if (eqSave.running) {
      eqStateStore.blockWrites = true
      root._saveEqualizer()
      root._writeEqualizerChain()
    }
    eqApply.stop()
    eqSave.stop()
    eqProbe.stop()
    eqChainStart.stop()
    // The equalizer unit deliberately outlives this singleton. Stopping it
    // here would take vibranium_eq out of the graph and move every linked
    // stream back to hardware, which is the reload interruption this unit
    // exists to prevent. PartOf=graphical-session stops it with the session.
    ProcessRegistry.cancelOwner(root.equalizerJobOwner)
    ProcessRegistry.cancelOwner(root.equalizerMoveOwner)
    ProcessRegistry.cancelOwner(root.equalizerPresetOwner)
    // The controller goes before the lease does, so no gate observer ever sees
    // the unit released while its child is still alive. The controller's own
    // destruction drops the node-set observation and the in-flight `pactl`
    // child.
    lease.teardown()
    Registry.unregister("audioSettings")
  }

  // --- open / close ---
  //
  // The three verbs, and the facade's whole interactive surface. They are
  // functions and NOT a property pair: a `readonly property bool open` beside
  // `function open()` is one name in QML, the function wins, and every read of
  // the property then returns a function object - which is truthy, so a
  // binding guarded on "is the mixer open" quietly passes while the window is
  // shut. `visible` is the state; `open()` is the verb.
  // A tab requested before the window maps lives here. It is applied to the
  // controller BEFORE `visible` goes true, so the window's first read of its
  // tab is the requested one; a close cancels the pending option.
  property string pendingTab: ""

  function _applyPendingTab() {
    if (root.pendingTab === "" || lease.controller === null) return
    if (!Tabs.isValid(root.pendingTab)) {
      root.pendingTab = ""
      return
    }
    lease.controller.initialTab = root.pendingTab
    root.pendingTab = ""
  }

  function show() {
    if (root.visible) return true
    // Demand first: without a controller there is no window to show, so
    // `visible` must not be set either.
    if (lease.demand() === null) return false
    root._applyPendingTab()
    closeSettle.stop()
    root.visible = true
    return true
  }
  function hide() {
    // A close cancels a tab intent that never got applied: the next open is a
    // fresh summon, not a continuation of one the user dismissed.
    root.pendingTab = ""
    if (!root.visible) return
    root.visible = false
    // The window is gone the tick the facade hides it; the settle outlasts
    // that by a frame and a half so nothing is torn down under a surface the
    // compositor is still unmapping. A window that hides and opens again
    // inside the settle stops it.
    closeSettle.restart()
  }
  // The three verbs the `app` host dispatches. Each answers whether the window
  // is up afterwards rather than a bare true, so a caller that reached an
  // unavailable unit learns it from the verb and not only from `status()`.
  // `present` is the idempotent operation the app host calls. Opening an
  // already open mixer focuses the live window; it never toggles it shut.
  function present() {
    if (root.visible) {
      if (lease.controller !== null) lease.controller.focusWindow()
      return true
    }
    return root.show()
  }
  // Wrappers kept for the in-process Registry callers. They are not public
  // IPC spellings: the host owns those.
  function open() { return root.present() }
  function close() { root.hide(); return !root.visible }
  function toggle() {
    if (root.visible) {
      root.hide()
      return false
    }
    return root.show()
  }

  // The two explicit tab operations behind `app call audioSettings ...`.
  // openTab is the whole operation: when the window is already up it selects
  // the tab rather than parking a pending choice that present() never applies.
  function openTab(tab) {
    if (!Tabs.isValid(tab)) return false
    if (root.visible) {
      const selected = root.selectTab(tab)
      root.present()
      return selected
    }
    root.pendingTab = tab
    return root.present()
  }
  function selectTab(tab) {
    if (!Tabs.isValid(tab) || !root.visible || lease.controller === null) return false
    return lease.controller.selectTab(tab) === true
  }
  function selectedTab() {
    const ctrl = lease.controller
    if (ctrl !== null && ctrl.window !== null && ctrl.window !== undefined) return ctrl.window.tab
    if (root.pendingTab !== "") return root.pendingTab
    return null
  }

  // The one in-process route hook Audio uses. It demands the controller
  // invisibly and hands over the live objects plus Audio's own callback; no
  // argv text reaches this method.
  property bool _routePending: false

  function routeFromIpc(node, device, capture, done) {
    // Audio keeps one route slot, but its deadline can retire a request whose
    // controller callback is still outstanding. A second acceptance would
    // overwrite the first callback and leave the old slot unreleased.
    if (root._routePending) return false
    const ctrl = lease.demand()
    if (ctrl === null) return false
    // The controller can finish synchronously (a dead node is refused before
    // a move is armed), and it can throw on a malformed one. The facade sees
    // one completion either way: a second report must not release a lease the
    // next route already owns, and a throw must not leave `_routePending`
    // holding the close and idle releases open forever.
    let settled = false
    const wrapped = function (ok) {
      if (settled) return
      settled = true
      root._routePending = false
      if (typeof done === "function") done(ok === true)
    }
    root._routePending = true
    let accepted = false
    try {
      accepted = ctrl.routeFromIpc(node, device, capture, wrapped) === true
    } catch (ignored) {
      accepted = false
    }
    if (!accepted) {
      wrapped(false)
      return false
    }
    return true
  }
  function routeBusy() {
    const ctrl = lease.controller
    return ctrl !== null && (ctrl.moveBusy === true || ctrl.routingBusy === true)
  }

  // Boot's unit teardown hook calls this by name on every facade, so the shared
  // lease teardown is republished under the name the hook owns.
  function teardownController() {
    return lease.teardown()
  }

  // --- idle release ---
  // The close settle only runs when a window was opened, so the one demand that
  // opens nothing - a `status` verb arriving first - had no way back to
  // teardown: the node-set observation, the peak monitors and the window all
  // stayed resident with no window and visible false. The release is
  // armed where the controller is built, so no demand site has to remember to
  // give it back.
  function _releaseIfIdle() {
    // Only a controller the facade accepted: a refused or failed demand
    // reports its own state to the next caller, and a timer landing on it
    // would restate that as "unloaded". A window that is up owns its
    // controller outright - the close settle is the path that gives it back.
    if (root.controllerState !== "ready" || lease.controller === null) return false
    if (root.visible) return false
    // An IPC route keeps the lease even with no window: its callback belongs
    // to Audio, and handing the controller back now would cancel the move.
    if (root._routePending) {
      idleRelease.restart()
      return false
    }
    // A `pactl list` in flight belongs to the controller and reports through a
    // callback that lives there, so releasing now would drop the parse that
    // was about to publish the routing map.
    if (lease.controller.routingBusy === true || lease.controller.moveBusy === true) {
      idleRelease.restart()
      return false
    }
    return lease.teardown()
  }

  // --- verbs ---
  //
  // Fixed arity, because Quickshell's IpcHandler enforces exact arity and the
  // `app` host forwards what it was given. The host owns `list`, `help` and
  // `ping`; what an app answers for itself is how it opens, how it closes and
  // what it currently holds.
  //
  // Nothing here reports a node id, a Pulse index, a device name or a stream
  // name: the status verb is a counter set and a state, and a mixer that put a
  // graph detail in an IPC reply would publish the graph to anything able to
  // reach the socket.
  function status() {
    const unit = UnitGate.state(root.unitId)
    return JSON.stringify({
      visible: root.visible,
      controller: root.controllerState,
      controllerError: root.controllerError,
      constructions: root.constructions,
      routingReady: root.routingReady,
      routingError: root.routingError,
      routingBusy: root.routingBusy,
      tab: root.selectedTab(),
      outputs: root.outputDevices.length,
      inputs: root.inputDevices.length,
      playback: root.playbackStreams.length,
      capture: root.captureStreams.length,
      owners: unit === null ? 0 : unit.ownerCount
    })
  }

  // The controller, and nothing else: a Loader with no source until the first
  // demand, so a facade that is only a registry entry holds no node
  // observation, no peak monitor, no window and no `pactl` child.
  Component {
    id: controllerComp

    AudioSettingsController {}
  }

  // The settle outlasts the window's own disappearance by a frame and a half.
  // Bounded and one-shot: an open that arrives first stops it.
  Timer {
    id: closeSettle
    interval: Ui.fastMs + 80
    repeat: false
    onTriggered: {
      // A route still owns the controller: wait for an IPC callback or the
      // window's own committed move rather than tearing the graph down under
      // an in-flight `pactl` child.
      if (root._routePending
          || (lease.controller !== null && lease.controller.moveBusy === true)) {
        closeSettle.restart()
        return
      }
      lease.teardown()
    }
  }

  // The grace a demand that opened no window keeps its controller for. Long
  // enough that an open immediately behind a status call reuses the graph
  // observation the first demand already paid for, short enough that the
  // residue is gone within a second. Bounded and one-shot: a later demand
  // re-arms it and the window's own open or close stops it.
  Timer {
    id: idleRelease
    interval: 1200
    repeat: false
    onTriggered: root._releaseIfIdle()
  }
}
