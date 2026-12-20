pragma ComponentBehavior: Bound

// qmllint disable signal-handler-parameters duplicated-name
import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Context 1.0
import Vibranium.Common.Io 1.0
import Vibranium.Host 1.0
import "../Vibranium/Common/Core/text/FileUri.js" as FileUri
import "EqualizerModel.js" as Equalizer
import "MixerModel.js" as Mixer
import "MixerTabs.js" as Tabs

// Native Audio Settings - the surface the bar's volume right-click and the
// Settings "Audio Settings" row open. The authoritative PipeWire graph,
// routing, device profiles, graph links and microphone monitoring live in
// the native backend (src/apps/audio-settings), reached through
// AudioSettingsBackend. The audio coordinator is the equalizer writer; the
// mixer sends equalizer commands to it over D-Bus and keeps graph controls
// in-process. This facade owns presentation-facing state and the backend's
// lifetime; the demand-loaded controller owns the window's graph
// projections. No audio command is shelled out to from QML.
//
// A resident facade over a demand-loaded controller, the same shape as
// features/pass. The singleton cannot be unloaded, so the split is not "hide
// the singleton": UnitGate leases the unit, a Loader holds the controller,
// and the facade releases both after the close has settled. A shell that
// never opens the mixer pays for none of the WINDOW's graph work - no node-set
// observation, no peak monitors, no window and no backend process. The
// equalizer is the deliberate exception in lifetime only: its state lives in
// the backend, which the facade starts lazily on first need (window open)
// and stops when the window closes, while the resident chain unit keeps a
// saved curve applying. Loopback is owned by the audio coordinator.
//
// This file holds no IpcHandler and no `Registry.offer`. Both belong to the
// `app` host (features/apps/AppHost.qml), which is the entry point every app
// is reached through and which dispatches with `Registry.call(name, verb,
//...)`; an app that also declared its own socket would be a second surface
// for the same window. What this singleton registers is its id and its verbs,
// which is what `Registry.call("audioSettings",...)` needs.
QtObject {
  id: root

  readonly property string tag: "audioSettings"
  readonly property string unitId: "audioSettings"

  // Visibility is the state; show/hide/present are the verbs.
  property bool visible: false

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
  // hide. A real window must stay out of it rather than hold a claim it does
  // not need.

  onVisibleChanged: {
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
  // Retained across hide (the controller owns the graph projections
  // and the backend session mirror); created on first demand.
  readonly property string controllerState: controllerLoader.item !== null
    && controllerLoader.item !== undefined ? "ready" : "idle"
  readonly property string controllerError: controllerLoader.status === Loader.Error
    ? "controller failed to load" : ""
  readonly property bool facadeReady: root.tag !== ""
  readonly property int constructions: controllerLoader.item !== null ? 1 : 0

  // --- native backend lifecycle ---
  // Plain app lifecycle: the backend child starts lazily on first
  // need (window open) and stops when the window closes. Nothing is
  // kept resident for persistent features: the equalizer DSP lives
  // in its own systemd unit, and the loopback route is owned by the
  // audio coordinator.
  property AudioSettingsBackend backend: AudioSettingsBackend
  readonly property bool backendReady: root.backend !== null && root.backend !== undefined && root.backend.ready === true
  property bool equalizerLoaded: false

  function ensureBackend() {
    if (root.backend.ready || root.backend.starting) return
    root.backend.startSession()
    root.backend.request("eqGet", {}, root._adoptEqState, function(error) {
      root.equalizerPresetError = String(error !== null && error !== undefined && error.message
        ? error.message : "Equalizer service unavailable")
      root.equalizerLoaded = true
    })
  }

  function releaseBackendIfIdle() {
    if (root.visible) return
    root.backend.endSession()
    root.equalizerLoaded = false
    root.equalizerLive = false
    root.equalizerNodeId = ""
    root.equalizerStarting = false
  }

  function _adoptEqState(state) {
    if (state === null || state === undefined) return
    root._adoptEqDesired(state.desired)
    if (Array.isArray(state.presets)) root.equalizerPresets = state.presets
    root.equalizerLive = state.live === true
    root.equalizerStarting = state.starting === true
    const ref = String(state.nodeRef ?? "")
    const parts = ref.split(":")
    root.equalizerNodeId = parts.length === 3 ? parts[1] : ""
    if (root.equalizerPresetError === "Equalizer service unavailable")
      root.equalizerPresetError = ""
    if (typeof state.error === "string" && state.error !== "")
      root.equalizerPresetError = state.error
    root._adoptActivePreset()
    root.equalizerLoaded = true
  }

  function _adoptEqDesired(desired) {
    if (desired === null || desired === undefined) return
    const same = function(a, b) { return JSON.stringify(a) === JSON.stringify(b) }
    if (Array.isArray(desired.bands) && !same(root.equalizerBands, desired.bands))
      root.equalizerBands = desired.bands.slice()
    if (Array.isArray(desired.frequencies) && !same(root.equalizerFrequencies, desired.frequencies))
      root.equalizerFrequencies = desired.frequencies.slice()
    if (Array.isArray(desired.qualities) && !same(root.equalizerQualities, desired.qualities))
      root.equalizerQualities = desired.qualities.slice()
    if (typeof desired.limiter === "number") root.equalizerLimiter = desired.limiter
    if (typeof desired.preamp === "number") root.equalizerPreamp = desired.preamp
    if (typeof desired.enabled === "boolean") root.equalizerEnabled = desired.enabled
    if (typeof desired.output === "string") root.equalizerOutput = desired.output
    if (typeof desired.outputLabel === "string") root.equalizerOutputLabel = desired.outputLabel
    if (typeof desired.activePreset === "string") root.equalizerPreset = desired.activePreset
    if (Array.isArray(desired.favorites) && !same(root.equalizerFavorites, desired.favorites))
      root.equalizerFavorites = desired.favorites.slice()
  }

  function _sendEqUpdate() {
    root.ensureBackend()
    root.backend.request("eqUpdate", {
      bands: root.equalizerBands,
      frequencies: root.equalizerFrequencies,
      qualities: root.equalizerQualities,
      limiter: root.equalizerLimiter,
      preamp: root.equalizerPreamp,
      enabled: root.equalizerEnabled,
      output: root.equalizerOutput,
      outputLabel: root.equalizerOutputLabel,
      activePreset: root.equalizerPreset,
      favorites: root.equalizerFavorites
    }, function() {}, function(error) {
      root.equalizerPresetError = String(error !== null && error !== undefined && error.message
        ? error.message : "the equalizer backend refused the change")
    })
  }

  function _onBackendEvent(payload) {
    if (payload === null || payload === undefined) return
    if (payload.event === "eqState") {
      root._adoptEqState(payload)
    } else if (payload.event === "graphState" && payload.state === "disconnected") {
      root.equalizerLive = false
      root.equalizerNodeId = ""
      root.equalizerStarting = false
    }
  }

  property Connections backendLink: Connections {
    target: root.backend

    function onEvent(payload) { root._onBackendEvent(payload) }
  }

  // Follow an external default-output change (the bar island's picker, which
  // Audio routes through its equalizer signal). The EQ selector reaches the
  // same writer through _applyEqualizerOutput.
  function followExternalDefault(node) {
    if (node === null || node === undefined) return false
    const name = String(node.name ?? "")
    if (name === "") return false
    return root._applyEqualizerOutput(name, String(node.description ?? name))
  }

  // --- public read surface (projected) ---
  readonly property bool routingReady: controllerLoader.item !== null
    ? controllerLoader.item.routingReady : false
  readonly property string routingError: controllerLoader.item !== null
    ? controllerLoader.item.routingError : ""
  readonly property bool routingBusy: controllerLoader.item !== null
    ? controllerLoader.item.routingBusy : false
  // Devices and streams, as flat arrays. Empty while the controller is gone,
  // which is what a consumer sees between two opens rather than a dangling
  // reference to a window that no longer exists.
  readonly property var outputDevices: controllerLoader.item !== null
    ? controllerLoader.item.outputDevices : []
  readonly property var inputDevices: controllerLoader.item !== null
    ? controllerLoader.item.inputDevices : []
  readonly property var playbackStreams: controllerLoader.item !== null
    ? controllerLoader.item.playbackStreams : []
  readonly property var captureStreams: controllerLoader.item !== null
    ? controllerLoader.item.captureStreams : []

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
  // width; `preamp` is the chain trim in decibels. The hidden.state.json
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
  // graph with a backend parameter write, so a fader is audible while it is dragged
  // rather than on a restart.
  readonly property string equalizerChainSink: "vibranium_eq"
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
  property bool equalizerLive: false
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
  // writes as they land, so two overlapping backend metadata children could finish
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
  // for another whole-ladder write before the previous the backend exits, and the
  // older one must not land after the newer one. The pending flag keeps only
  // the newest curve; the next write reads the current arrays.
  property bool _gainApplyBusy: false
  property bool _gainApplyPending: false
  // One a backend snapshot at a time. The timer is a cadence, not a permit: a slow dump
  // must not have another full graph walk launched on top of it. The generation
  // retires a dump that started before the chain was restarted.
  property bool _probeBusy: false
  property int _probeGeneration: 0
  // The newest stream-move pass. A pass is cancelled when the output changes
  // again, so moves aimed at the old device cannot trail the new choice.
  property int _moveGeneration: 0

  // No bar/OSD consumer exists in this process: the coordinator
  // applies the EQ itself, so nothing publishes these facts onward.

  // Persistence (state document, presets, filter-chain config) is owned by
  // the backend: it reads, validates and writes those files atomically, and
  // this facade only mirrors the desired curve the backend publishes back.

  function _nodeNamed(name) {
    const wanted = String(name ?? "")
    if (wanted === "") return null
    const list = AudioNodes.nodes || []
    for (let i = 0; i < list.length; i++) {
      const node = list[i]
      if (node === null || node === undefined) continue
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
    const node = root._defaultSinkNode()
    if (node === null || node === undefined) return null
    return root._nodeNamed(Mixer.nodeName(node))
  }

  // Follow the current default when the EQ is turned on. A device chosen
  // while the filter was disabled is the one the user hears, so it is the one
  // the filter should attach to; the choice is persisted by the backend.
  function _adoptCurrentOutput() {
    const node = root._currentOutputNode()
    if (node === null) return false
    const name = Mixer.nodeName(node)
    const label = String(node.description ?? name)
    if (name === root.equalizerOutput && label === root.equalizerOutputLabel) return false
    root.equalizerOutput = name
    root.equalizerOutputLabel = label
    root._sendEqUpdate()
    return true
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

  // The selected name is only a selection while a valid file backs it. The
  // backend keeps the session document consistent with the directory it
  // scanned, so this only mirrors that verdict locally and says why a
  // missing or corrupt file dropped the selection.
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
    root.equalizerPresetError = entry === null
      ? "preset \"" + name + "\" is missing"
      : "preset \"" + name + "\" is invalid: " + entry.reason
    root.equalizerPreset = ""
    root.equalizerActivePreset = null
  }

  function refreshEqualizerPresets() {
    root.ensureBackend()
    root.backend.request("eqPresetList", {}, function(result) {
      if (result !== null && result !== undefined) {
        if (Array.isArray(result.presets)) root.equalizerPresets = result.presets
        if (Array.isArray(result.favorites)) root.equalizerFavorites = result.favorites
      }
      root._adoptActivePreset()
    }, function() {})
    return true
  }

  // A preset load replaces the whole curve, not one field. The output and
  // the power switch belong to the session, so loading a curve does not
  // silently retarget an EQ that is currently playing through another
  // device. Validation, normalization and the file read are the backend's;
  // the reply (and the eqState event that precedes it) carry the curve back.
  function selectEqualizerPreset(name) {
    const entry = root._presetEntry(name)
    if (entry === null) {
      root.equalizerPresetError = "preset is not in the list"
      return false
    }
    root.ensureBackend()
    root.backend.request("eqPresetLoad", { name: entry.name },
      function(result) {
        if (result !== null && result !== undefined) {
          root._adoptEqDesired(result.desired)
          if (result.entry !== null && result.entry !== undefined)
            root.equalizerActivePreset = result.entry
        }
        root.equalizerPresetError = ""
      }, function(error) {
        root.equalizerPresetError = String(error !== null && error !== undefined && error.message
          ? error.message : "preset is invalid")
      })
    return true
  }

  // Saving is an explicit backend operation: the name is the filename stem,
  // and an existing file is replaced atomically there. On success the
  // backend's eqState event refreshes the picker list; the selection is
  // adopted here from the reply so the dirty mark is honest immediately.
  function saveEqualizerPreset(name) {
    const id = Equalizer.presetId(name)
    if (id === "") {
      root.equalizerPresetError = "preset name is not usable"
      return false
    }
    root.ensureBackend()
    root.backend.request("eqPresetSave", { name: id },
      function(result) {
        root.equalizerPreset = id
        if (result !== null && result !== undefined && result.entry !== null && result.entry !== undefined)
          root.equalizerActivePreset = result.entry
        root.equalizerPresetError = ""
      }, function(error) {
        root.equalizerPresetError = String(error !== null && error !== undefined && error.message
          ? error.message : "could not write preset")
      })
    return true
  }

  // Deleting is restricted to a preset the backend's scan actually returned.
  // The working curve is left in place: deleting its file makes the curve
  // unsaved, not silent or flat.
  function deleteEqualizerPreset(name) {
    const entry = root._presetEntry(name)
    if (entry === null) return false
    root.ensureBackend()
    root.backend.request("eqPresetDelete", { name: entry.name },
      function() {
        root.equalizerPresets = root.equalizerPresets.filter(item => item.name !== entry.name)
        root.equalizerFavorites = root.equalizerFavorites.filter(item => item !== entry.name)
        if (root.equalizerPreset === entry.name) {
          root.equalizerPreset = ""
          root.equalizerActivePreset = null
        }
        root.equalizerPresetError = ""
      }, function() {
        root.equalizerPresetError = "could not remove preset"
      })
    return true
  }

  function setEqualizerGain(index, gain) {
    const at = Math.round(index)
    if (!(at >= 0 && at < root.equalizerBands.length)) return false
    const next = Equalizer.clampGain(gain)
    // A drag emits continuously, but the ladder is half-decibel steps. A move
    // that snaps to the value already stored is not a new curve, and writing it
    // would restart the timers and spend a the backend for no change.
    if (Math.abs(next - root.equalizerBands[at]) < 0.001) return false
    // Copy-on-write off the published array: a drag delivers moves faster than
    // a binding re-evaluation, and the next move has to build on the value this
    // one produced rather than on what the window last drew.
    const gains = root.equalizerBands.slice()
    gains[at] = next
    root.equalizerBands = gains
    root._sendEqUpdate()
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
    root._sendEqUpdate()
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
    root._sendEqUpdate()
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
    root._sendEqUpdate()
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
    root._sendEqUpdate()
    return true
  }

  function setEqualizerLimiter(value) {
    const next = Equalizer.clampLimiter(value)
    if (Math.abs(next - root.equalizerLimiter) < 0.001) return false
    root.equalizerLimiter = next
    root._sendEqUpdate()
    return true
  }

  function setEqualizerPreamp(value) {
    const next = Equalizer.clampPreamp(value)
    if (Math.abs(next - root.equalizerPreamp) < 0.001) return false
    root.equalizerPreamp = next
    root._sendEqUpdate()
    return true
  }

  function toggleEqualizer() {
    return root.setEqualizerEnabled(!root.equalizerEnabled)
  }

  function setEqualizerEnabled(on) {
    const next = on === true
    if (next === root.equalizerEnabled) return true
    root.equalizerEnabled = next
    if (!next) {
      // Unlink only, in the backend: stopping the unit removes the chain
      // node and makes the session manager re-elect the default, which
      // players read as an output change. The resident client stays up.
      root._sendEqUpdate()
      return true
    }
    // A default switch made while the EQ was off is the device the user
    // means now. Adopt it before turning the filter back on so the curve
    // applies to what is already playing.
    root._adoptCurrentOutput()
    if (root.equalizerOutput === "") return false
    root._sendEqUpdate()
    root.ensureBackend()
    return true
  }

  // Every output choice lands here, whichever surface asked for it: the EQ
  // selector (which also moves the system default) and the bar island (which
  // has already moved it). One writer for the target: the backend retargets
  // the smart filter, moves application streams onto the new device, and
  // persists the choice. The entry points differ only in who owns the
  // default write.
  //
  // The choice persists even when the chain fails to come up: the output is
  // the user's choice, and a failure to start is not a reason to forget
  // which device they picked.
  function _applyEqualizerOutput(name, label) {
    const sink = String(name ?? "").trim()
    if (sink === "") return false
    const text = String(label ?? "")
    root.equalizerOutput = sink
    root.equalizerOutputLabel = text
    // Choosing a device is the command to apply it; the power button is what
    // turns that off again.
    root.equalizerEnabled = true
    root._sendEqUpdate()
    root.ensureBackend()
    return true
  }

  // The tab's selector also chooses the system default. A write of the value
  // already in the policy default still emits a default-device change, and
  // players such as Spotify pause on that event, so only a real change reaches
  // PipeWire. The shared action above owns everything after the write.
  function selectEqualizerOutput(name, label) {
    const sink = String(name ?? "").trim()
    if (sink === "") return false
    const node = root._nodeNamed(sink)
    const current = PipeWireState.sinkNode
    if (node !== null && (current === null || Mixer.nodeName(current) !== sink)) {
      PipeWireState.setDefaultSink(node)
    }
    return root._applyEqualizerOutput(sink, label)
  }


  // A target that leaves the graph takes the filter's prerequisite with it.
  // The default has already moved to the device that is still playing, so
  // follow it through the same output action instead of leaving the EQ
  // pinned to a node that no longer exists. A transient null default is
  // ignored until it names a real device. Chain-node retirement and restart
  // recovery are the backend's business (it watches the graph itself).
  // Default-sink follow over the coordinator's default names:
  // when the default moves to a real device, retarget the EQ to
  // it through the same output action (its backend-side sink
  // watch still owns chain-node retirement).
  property string _lastDefaultSinkName: ""

  property Connections defaultSinkWatch: Connections {
    target: AudioSettingsBackend

    function onObserveChanged() {
      const name = String(AudioSettingsBackend.defaultSinkName ?? "")
      if (name === "" || name === root._lastDefaultSinkName) return
      root._lastDefaultSinkName = name
      root._followDefaultSink(name)
    }
  }

  function _followDefaultSink(name) {
    if (!root.equalizerEnabled) return
    if (String(name ?? "") === root.equalizerOutput) return
    if (root.equalizerOutput !== "" && root._equalizerTargetPresent()) return
    const node = root._nodeNamed(name)
    if (node === null) return
    root._applyEqualizerOutput(name, String(node.description ?? name))
  }

  Component.onCompleted: {
    root.bindContext()
    root.appVisible = vbAudio.startHidden !== true
    if (vbAudio.startNew)
      root.pendingTab = "apps"
    if (root.appVisible && vbAudio.startTab !== "")
      root.pendingTab = vbAudio.startTab
    // The backend is started lazily (see ensureBackend): a shell that never
    // opens the mixer pays nothing for it,
    // and a saved curve keeps applying through the resident chain unit,
    // whose baked config the backend rewrites on its next start. The
    // facade's bindings into Audio publish the placeholder defaults until
    // the first eqGet lands; Audio already treats an empty target as "no
    // tap", so that interval is inert.
    // A reload with the window open lands here with visible already true and
    // nothing behind it - the controller is not built and no surface state is
    // memory - so the open is replayed through show after clearing the
    // flag: the controller comes back exactly as it was.
    if (root.visible) {
      root.visible = false
      root.show()
    }
  }

  Component.onDestruction: {
    closeSettle.stop()
    idleRelease.stop()
    root.backend.disconnectOnly()
    // The equalizer unit deliberately outlives this singleton. Stopping it
    // here would take the chain node out of the graph and move every linked
    // stream back to hardware, which is the reload interruption this unit
    // exists to prevent. PartOf=graphical-session stops it with the session.
    // The backend process itself ends with the facade; its shutdown path
    // removes any monitor links it owns before exiting.
    root._teardownController()
  }

  // --- open / close ---
  //
  // The three verbs, and the facade's whole interactive surface. They are
  // functions and NOT a property pair: a `readonly property bool open` beside
  // `function open` is one name in QML, the function wins, and every read of
  // the property then returns a function object - which is truthy, so a
  // binding guarded on "is the mixer open" quietly passes while the window is
  // shut. `visible` is the state; `open` is the verb.
  // A tab requested before the window maps lives here. It is applied to the
  // controller BEFORE `visible` goes true, so the window's first read of its
  // tab is the requested one; a close cancels the pending option.
  property string pendingTab: ""

  function _applyPendingTab() {
    if (root.pendingTab === "" || controllerLoader.item === null) return
    if (!Tabs.isValid(root.pendingTab)) {
      root.pendingTab = ""
      return
    }
    controllerLoader.item.initialTab = root.pendingTab
    root.pendingTab = ""
  }

  function show() {
    if (root.visible) return true
    root._keepResidentOnHide = false
    // Demand first: without a controller there is no window to show, so
    // `visible` must not be set either. The demand is asynchronous;
    // the arrival edge completes the show.
    if (root._demandController() === null) {
      root._showWanted = true
      return true
    }
    root.ensureBackend()
    root._applyPendingTab()
    closeSettle.stop()
    root.visible = true
    return true
  }
  function hide() {
    // A close cancels a tab intent that never got applied: the next open is a
    // fresh summon, not a continuation of one the user dismissed.
    root.pendingTab = ""
    const loading = root._showWanted
    root._showWanted = false
    if (!root.visible && !loading) return
    root.visible = false
    // The window is gone the tick the facade hides it; the settle outlasts
    // that by a frame and a half so nothing is torn down under a surface the
    // compositor is still unmapping. A window that hides and opens again
    // inside the settle stops it.
    closeSettle.restart()
  }
  // The three verbs the `app` host dispatches. Each answers whether the window
  // is up afterwards rather than a bare true, so a caller that reached an
  // unavailable unit learns it from the verb and not only from `status`.
  // `present` is the idempotent operation the app host calls. Opening an
  // already open mixer focuses the live window; it never toggles it shut.
  function present() {
    if (root.visible) {
      if (controllerLoader.item !== null) controllerLoader.item.focusWindow()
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

  // The two explicit tab operations behind `app call audioSettings...`.
  // openTab is the whole operation: when the window is already up it selects
  // the tab rather than parking a pending choice that present never applies.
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
    if (!Tabs.isValid(tab) || !root.visible || controllerLoader.item === null) return false
    return controllerLoader.item.selectTab(tab) === true
  }
  function selectedTab() {
    const ctrl = controllerLoader.item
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
    const ctrl = root._demandController()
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
    const ctrl = controllerLoader.item
    return ctrl !== null && (ctrl.moveBusy === true || ctrl.routingBusy === true)
  }

  // Boot's unit teardown hook calls this by name on every facade, so the shared
  // lease teardown is republished under the name the hook owns.
  function teardownController() {
    return root._teardownController()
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
    if (root.controllerState !== "ready" || controllerLoader.item === null) return false
    if (root.visible) return false
    // An IPC route keeps the lease even with no window: its callback belongs
    // to Audio, and handing the controller back now would cancel the move.
    if (root._routePending) {
      idleRelease.restart()
      return false
    }
    // A routing move in flight belongs to the controller and reports
    // through a callback that lives there, so releasing now would drop the
    // answer that was about to publish the route.
    if (controllerLoader.item.routingBusy === true || controllerLoader.item.moveBusy === true) {
      idleRelease.restart()
      return false
    }
    const released = root._teardownController() === true
    if (released)
      root.releaseBackendIfIdle()
    return released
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
    const unit = null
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

  // The controller, retained across hide: created on first demand
  // and destroyed only by _teardownController (idle release).
  property Loader controllerLoader: Loader {
    id: controllerLoader

    active: false
    asynchronous: true
    source: Qt.resolvedUrl("AudioSettingsController.qml")
    onLoaded: {
      if (item !== null && item !== undefined)
        item.app = root
    }
    onStatusChanged: {
      if (status === Loader.Error) {
        console.warn("audioSettings: controller failed to load")
      }
    }
  }

  // The settle outlasts the window's own disappearance by a frame and a half.
  // Bounded and one-shot: an open that arrives first stops it.
  property Timer closeSettle: Timer {
    id: closeSettle
    interval: Ui.fastMs + 80
    repeat: false
    onTriggered: {
      // A route still owns the controller: wait for an IPC callback or the
      // window's own committed move rather than tearing the graph down under
      // an in-flight the backend child.
      if (root._routePending
          || (controllerLoader.item !== null && controllerLoader.item.moveBusy === true)) {
        closeSettle.restart()
        return
      }
      root._teardownController()
      root.releaseBackendIfIdle()
      // A toggle hides the window but keeps the process resident for the
      // next activation; an explicit close still ends the standalone app.
      if (root._keepResidentOnHide) {
        root._keepResidentOnHide = false
        return
      }
      // Standalone app: closing the window ends the app. The shell
      // host has no vbAudio context and keeps its singleton.
      if (typeof vbAudio !== "undefined" && vbAudio !== null) vbAudio.quitNow()
    }
  }

  // The grace a demand that opened no window keeps its controller for. Long
  // enough that an open immediately behind a status call reuses the graph
  // observation the first demand already paid for, short enough that the
  // residue is gone within a second. Bounded and one-shot: a later demand
  // re-arms it and the window's own open or close stops it.
  property Timer idleRelease: Timer {
    id: idleRelease
    interval: 1200
    repeat: false
    onTriggered: root._releaseIfIdle()
  }

  // ------------------------------------------------------------- standalone
  // Context binding, the session contract, and the verbs the C++ entry
  // invokes. The backend child owns EQ application while it lives; the
  // audio coordinator owns loopback, and this facade only forwards EQ
  // intentions and projects state.

  property bool appVisible: false

  onAppVisibleChanged: {
    if (root.appVisible && !root.visible)
      root.show()
  }

  readonly property QtObject themeAdapter: QtObject {
    id: themeAdapter

    readonly property var _fallbacks: ({
        background_0: "#141414",
        background_1: "#242424",
        background_2: "#393939",
        background_3: "#434343",
        foreground_0: "#dfdfdf",
        foreground_1: "#d5d5d5",
        accent: "#8a8a8a",
        red: "#877070",
        green: "#728872",
        yellow: "#8d8872",
        blue: "#728391",
        cyan: "#728b8d",
        orange: "#8f7d70",
        purple: "#7d7691",
        pink: "#c46e8f",
        white: "#e1cdb7"
    })
    property var colors: _fallbacks

    function color(key) {
      const v = colors[key]
      if (v !== undefined)
        return v
      return _fallbacks[key] !== undefined ? _fallbacks[key] : "#000000"
    }

    function publishPalette() {
      let doc = null
      try { doc = JSON.parse(paletteView.text()) } catch (e) { return }
      if (doc === null || typeof doc !== "object")
        return
      const next = {}
      let changed = false
      for (const key of Object.keys(_fallbacks)) {
        next[key] = doc[key] !== undefined ? doc[key] : _fallbacks[key]
        if (next[key] !== colors[key])
          changed = true
      }
      if (changed)
        colors = next
    }
  }

  property VbFileView paletteView: VbFileView {
    id: paletteView

    path: VbPaths.vibraniumState + "/theme/qs.json"
    watchChanges: true
    printErrors: false
    onFileChanged: paletteView.reload()
    onLoaded: themeAdapter.publishPalette()
  }

  readonly property QtObject hostAdapter: QtObject {
    property var screens: VbHost.screens
    property string fontFamily: VbHost.fontFamily !== "" ? VbHost.fontFamily : "Sans"
    function env(name) {
      const v = VbHost.env(name)
      return v === undefined || v === null ? "" : String(v)
    }
  }

  readonly property QtObject pathsAdapter: QtObject {
    property string home: VbPaths.home
    property string config: VbPaths.configHome
    property string state: VbPaths.vibraniumState
    property string cache: VbPaths.cacheHome
    property string runtime: VbPaths.vibraniumRuntime
    function toFileUrl(path) {
      return FileUri.toUri(path, { blankNull: true, bareRoot: true })
    }
    function normalizeFileUrl(url) {
      return toFileUrl(FileUri.fromUri(url))
    }
  }

  readonly property QtObject execAdapter: QtObject {
    function detached(argv) {
      return VbHost.execDetached(argv)
    }
  }

  function bindContext() {
    VbContext.theme = themeAdapter
    VbContext.icons = Icons
    VbContext.appIcons = AppIcons
    VbContext.host = hostAdapter
    VbContext.paths = pathsAdapter
    VbContext.exec = execAdapter
  }

  property bool _showWanted: false
  property bool _keepResidentOnHide: false

  function _demandController() {
    if (controllerLoader.item !== null && controllerLoader.item !== undefined)
      return controllerLoader.item
    controllerLoader.active = true
    if (controllerLoader.item !== null && controllerLoader.item !== undefined)
      controllerLoader.item.app = root
    return controllerLoader.item
  }

  // The async controller arrival edge: a show that demanded it
  // completes then (backend start + pending tab + visible), because
  // the demand itself cannot materialize the item synchronously.
  property Connections controllerArrivalWatch: Connections {
    target: controllerLoader
    function onItemChanged() {
      const item = controllerLoader.item
      if (item === null || item === undefined) return
      item.app = root
      if (root._showWanted) {
        root._showWanted = false
        root.ensureBackend()
        root._applyPendingTab()
        closeSettle.stop()
        root.visible = true
      }
    }
    function onStatusChanged() {
      if (controllerLoader.status === Loader.Error && root._showWanted) {
        root._showWanted = false
        console.warn("audioSettings: controller failed to load")
        vbAudio.quitNow()
      }
    }
  }

  function _teardownController() {
    const item = controllerLoader.item
    controllerLoader.active = false
    return item !== null && item !== undefined
  }

  // --- session (window tab only) ----------------------------------------------

  readonly property var sessionKey: [root.selectedTab() ?? "", root.visible]

  function sessionSnapshot() {
    return { version: 1, tab: String(root.selectedTab() ?? "apps") }
  }

  function restoreSession(sessionJson) {
    let session = null
    try { session = JSON.parse(String(sessionJson ?? "")) } catch (e) { session = null }
    const tab = session !== null && typeof session === "object"
      ? String(session.tab ?? "") : ""
    if (vbAudio.startHidden) {
      root.pendingTab = tab
      return true
    }
    if (tab !== "" && root.visible && controllerLoader.item !== null
        && controllerLoader.item !== undefined) {
      root.selectTab(tab)
      return true
    }
    if (tab !== "")
      root.pendingTab = tab
    root.presentWindow()
    return true
  }

  // --- verbs --------------------------------------------------------------------

  function presentWindow() {
    return root.present()
  }

  function hideWindow() {
    root.hide()
    return true
  }

  function requestQuit() {
    root.appVisible = false
    root.hide()
    vbAudio.quitNow()
  }

  function mpToggle() {
    if (root.visible || root._showWanted) {
      root._keepResidentOnHide = true
      root.hide()
      return "hidden"
    }
    const created = controllerLoader.item === null
    root.show()
    return created ? "created" : "shown"
  }

  function mpGracefulClose() {
    root.hide()
    root.requestQuit()
    return "closed"
  }

  function mpStatus() {
    const st = JSON.parse(root.status())
    const mapped = controllerLoader.item?.window?.win?.visible === true
    return {
      windows: mapped ? 1 : 0,
      visible: mapped,
      busy: false,
      dirty: false,
      path: "",
      tab: st.tab ?? "",
      connected: root.backendReady === true
    }
  }

  function mpOpenUri(uri) {
    void uri
    return root.presentWindow()
  }

  function mpOpenUris(uris) {
    void uris
    return root.presentWindow()
  }

  function mpNew() {
    return root.presentWindow()
  }

  function mpOpenTab(tab) {
    return root.openTab(String(tab ?? ""))
  }

  // --- probes (test seams) ---------------------------------------------------
  //
  // --probe-open/--probe-drive JSON steps ({do:"waitBackend"},
  // {do:"wait",ms}, {do:"kvStatus"}, {do:"present"}, {do:"hide"},
  // {do:"quit"}); --probe-open presents at the default tab.

  readonly property bool _probeOpen: vbAudio.probeMode === "open"
  readonly property bool _probeDrive: vbAudio.probeMode === "drive"
  property int _probeElapsed: 0
  property bool _probeOpened: false
  property bool _probeReported: false
  property var _driveSteps: []
  property int _driveIndex: 0
  property bool _driveWaiting: false
  property int _driveWaitUntil: 0

  property VbFileView driveView: VbFileView {
    id: driveView

    path: vbAudio.driveFile || ""
    printErrors: false
    onLoaded: root._readDriveFile()
  }

  function _readDriveFile() {
    if (!vbAudio.driveFile)
      return
    if (!driveView.loaded || driveView.text() === "")
      return
    let doc = null
    try { doc = JSON.parse(driveView.text()) } catch (e) { doc = null }
    if (Array.isArray(doc)) {
      root._driveSteps = doc
      console.log("KV drive_steps=" + doc.length)
    } else {
      console.log("KV drive_error=actions-file-unparseable")
    }
  }

  function _probeKvStatus(tag) {
    const st = root.mpStatus()
    console.log("KV " + tag + " " + JSON.stringify({
      backend_ready: root.backendReady === true,
      visible: root.visible,
      icons: Icons.indexedCount,
      windows: st.windows,
      busy: st.busy,
      dirty: st.dirty,
      path: st.path,
      page: st.tab,
      connected: st.connected,
      equalizerPreamp: root.equalizerPreamp,
      equalizerEnabled: root.equalizerEnabled,
      equalizerError: root.equalizerPresetError
    }))
  }

  property Timer probeTimer: Timer {
    id: probeTimer

    interval: 100
    repeat: true
    running: root._probeOpen || root._probeDrive
    onTriggered: {
      root._probeElapsed += interval
      if (root._probeOpen)
        root._probeOpenTick()
      else
        root._probeDriveTick()
    }
  }

  function _probeOpenTick() {
    if (!root._probeOpened) {
      root._probeOpened = true
      root.show()
      return
    }
    if (root._probeReported)
      return
    if (controllerLoader.item === null || controllerLoader.item === undefined
        || root.backendReady !== true || !root.equalizerLoaded)
      return
    if (!Icons.ready)
      return
    root._probeReported = true
    root._probeKvStatus("open")
    console.log("KV DONE=open")
    probeTimer.stop()
    root.requestQuit()
  }

  function _probeDriveTick() {
    if (root._driveWaiting) {
      if (root._probeElapsed < root._driveWaitUntil)
        return
      root._driveWaiting = false
      root._driveIndex++
      if (root._driveIndex >= root._driveSteps.length) {
        console.log("KV DONE=drive")
        probeTimer.stop()
        root.requestQuit()
      }
      return
    }
    if (root._driveIndex >= root._driveSteps.length) {
      if (root._driveSteps.length === 0 && vbAudio.driveFile && driveView.loaded)
        root._readDriveFile()
      return
    }
    const step = root._driveSteps[root._driveIndex] || {}
    const doWhat = String(step.do ?? "")
    let wait = false
    if (doWhat === "waitBackend") {
      if (root.backendReady !== true)
        return
      console.log("KV step" + root._driveIndex + "_backend_ready=true")
    } else if (doWhat === "wait") {
      root._driveWaiting = true
      root._driveWaitUntil = root._probeElapsed + Number(step.ms || 0)
      return
    } else if (doWhat === "kvStatus") {
      root._probeKvStatus("step" + root._driveIndex)
    } else if (doWhat === "present") {
      console.log("KV step" + root._driveIndex + "_present="
        + String(root.presentWindow()))
    } else if (doWhat === "hide") {
      console.log("KV step" + root._driveIndex + "_hide="
        + String(root.hideWindow()))
    } else if (doWhat === "quit") {
      console.log("KV DONE=drive-quit")
      probeTimer.stop()
      root.requestQuit()
      return
    } else {
      console.log("KV step" + root._driveIndex + "_unknown=" + doWhat)
    }
    root._driveWaiting = true
    root._driveWaitUntil = root._probeElapsed + (wait ? 300 : 0)
  }

}
