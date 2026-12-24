pragma ComponentBehavior: Bound

// qmllint disable signal-handler-parameters duplicated-name
import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Host 1.0
import "MixerModel.js" as Model
import "GraphModel.js" as Graph

// Demand-loaded child of the AudioSettings facade. Everything the mixer reads
// off the graph and everything the window draws is built here and goes with
// it, so a shell that never opens the mixer never pays for any of it.
//
// Ownership split, after the native migration:
//
// Row lists (devices, streams, graph nodes) are projected from the shared
// AudioNodes node set, exactly as before. They are presentation state over
// the shell's one PipeWire observation, published with the same
// identity-stability discipline so rows do not rebuild on every tick.
//
// Everything Quickshell's PipeWire surface cannot express - ports, device
// profiles and routes, stream routing targets, link creation by port pair,
// the monitor route - is owned by the native backend (root.app.backend,
// owned by the facade). This controller mirrors the backend's snapshot and
// deltas into the shapes the rows already read (port name maps, card map,
// stream targets) and sends every such write to the backend. No external
// audio command is invoked from here.
//
// Peak meters stay with PipeWireState's Quickshell monitors: already a
// native, refcounted mechanism, retained deliberately (see the backend
// architecture document). This controller keeps excluding the shell's own
// peak taps from every list, which is what breaks the self-observation loop.
//
// The four row lists and the link projection are published as properties
// rather than as bindings over the graph, and all five are the same
// anti-flicker discipline: the graph republishes its whole node set on any node
// arriving or leaving, so a binding would rebuild every row several times a
// second, and rows that rebuild tear their peak holds down and take them again.
// `MixerModel.stableList` returns the incumbent when the members are unchanged,
// `MixerModel.deviceLinks` does the same for a device's pairs, and both rebuilds
// are coalesced behind `Qt.callLater` and a short timer - the pair the bar's
// volume island uses.
Item {
  id: root

  // Set when construction itself could not finish, so the facade can answer
  // unavailable instead of reporting a controller that is not there.
  property string startupError: ""

  // --- idempotent presentation and the fixed IPC route hook ---
  // The facade holds the pending tab until a window actually maps, so this
  // property is read once at window construction and never written by the
  // window itself.
  property string initialTab: ""
  property var app: null
  readonly property var window: windowLoader.item

  function focusWindow() {
    if (root.window === null || root.window === undefined) return false
    const win = root.window.win
    if (win === null || win === undefined) return false
    // The existing on-visible activation handles a window still waiting for a
    // primary screen; this is the mapped path only, and it is a request to the
    // compositor, not a claim that it complied.
    win.requestActivate()
    return true
  }

  function selectTab(tab) {
    if (root.window === null || root.window === undefined) {
      root.initialTab = tab
      return true
    }
    root.window.tab = tab
    return true
  }

  // True while a move job is in flight. The UI's own route actions and the
  // one IPC slot share this controller; a second IPC request while either is
  // active is refused by the facade before it reaches here.
  property bool moveBusy: false
  property var _moveDone: null
  property int _routeRequestSeq: 0
  property var _routeWaiter: null

  // One fixed in-process hook for Audio's stream routing. The caller passes
  // the live node objects and a closure it owns; the move itself is a backend
  // request keyed by generation-fenced references resolved from those node's
  // PipeWire ids, so a stale object can never name a different node.
  function routeFromIpc(node, device, capture, done) {
    if (typeof done !== "function") return false
    if (root.moveBusy) return false
    if (node === null || node === undefined || device === null || device === undefined) return false
    try {
      if (node.isStream !== (capture !== true) || device.isStream !== false
        || (typeof node.id !== "number" && typeof node.id !== "string")
        || (typeof device.id !== "number" && typeof device.id !== "string")) {
        done(false)
        return false
      }
    } catch (ignored) {
      done(false)
      return false
    }
    return root.routeStream(node, device, capture, done)
  }

  function _finishIpcMove(ok) {
    root.moveBusy = false
    const done = root._moveDone
    root._moveDone = null
    if (typeof done === "function") done(ok)
  }

  // Refuse a route before a move has been armed. The one pending slot is
  // answered through the same path on every refusal.
  function _refuseIpcMove(done) {
    if (typeof done !== "function") return
    done(false)
  }

  // --- the graph ---
  readonly property var nodes: AudioNodes.nodes
  readonly property bool graphReady: PipeWireState.graphReady

  // --- native backend mirror ---
  // The backend's snapshot and deltas, mirrored into lookup maps. References
  // are the backend's generation-fenced "epoch:id:serial" strings; the join
  // to a Quickshell node object is by PipeWire global id, which is the one
  // identity both observations share. A node id with no live backend
  // reference is unroutable rather than guessed at.
  property var _refById: ({})
  property var _nodeNameByRef: ({})
  property var _linkRefById: ({})
  property var _portRecordsById: ({})
  property var _portByPath: ({})
  property var _backendDevicesById: ({})
  property var _backendTargets: ({})
  property double _snapshotAt: 0

  readonly property string backendTag: "audioSettingsBackend"

  function backendRefOfNode(node) {
    if (node === null || node === undefined) return ""
    const key = Model.nodeKey(node)
    if (key === "") return ""
    return String(root._refById[key] ?? "")
  }

  function hasBackendRef(nodeKey) {
    return nodeKey !== "" && String(root._refById[String(nodeKey)] ?? "") !== ""
  }

  function _requestSnapshot() {
    root.app.ensureBackend()
    root.app.backend.request("snapshot", {}, function(result) {
      if (result !== null && result !== undefined && result.snapshot !== null && result.snapshot !== undefined)
        root._adoptSnapshot(result.snapshot)
    }, function() {})
  }

  Connections {
    target: root.app !== null && root.app !== undefined ? root.app.backend : null
    function onObserveChanged() {
      AudioNodes.publish(root.app.backend.observeNodes, root.app.backend.observeLinks)
    }
    function onGraphChanged() {
      AudioNodes.publish(root.app.backend.observeNodes, root.app.backend.observeLinks)
    }
  }

  function _adoptSnapshot(snap) {
    const refs = {}
    const names = {}
    const targets = {}
    const nodes = Array.isArray(snap.nodes) ? snap.nodes : []
    for (let i = 0; i < nodes.length; i++) {
      const node = nodes[i]
      const id = String(node.id ?? "")
      if (id === "" || typeof node.ref !== "string") continue
      refs[id] = node.ref
      names[node.ref] = String(node.name ?? "")
      if (typeof node.targetRef === "string" && node.targetRef !== "") {
        const deviceId = String(node.targetRef).split(":")[1] ?? ""
        if (deviceId !== "") targets[id] = deviceId
      }
    }
    root._refById = refs
    root._nodeNameByRef = names
    root._backendTargets = targets
    const ports = {}
    const list = Array.isArray(snap.ports) ? snap.ports : []
    for (let i = 0; i < list.length; i++) {
      const port = list[i]
      if (port !== null && port !== undefined && port.id !== null && port.id !== undefined)
        ports[String(port.id)] = port
    }
    root._portRecordsById = ports
    const devices = {}
    const devs = Array.isArray(snap.devices) ? snap.devices : []
    for (let i = 0; i < devs.length; i++) {
      const dev = devs[i]
      if (dev !== null && dev !== undefined && dev.id !== null && dev.id !== undefined)
        devices[String(dev.id)] = dev
    }
    root._backendDevicesById = devices
    const links = {}
    const linkList = Array.isArray(snap.links) ? snap.links : []
    for (let i = 0; i < linkList.length; i++) {
      const link = linkList[i]
      if (link !== null && link !== undefined && link.id !== null && link.id !== undefined
        && typeof link.ref === "string")
        links[String(link.id)] = link.ref
    }
    root._linkRefById = links
    root._snapshotAt = Date.now()
    root.routingError = ""
    root._rebuildPortMaps()
    root._rebuildCards()
  }

  function _rebuildPortMaps() {
    const outs = {}
    const ins = {}
    const byPath = {}
    for (const id in root._portRecordsById) {
      const port = root._portRecordsById[id]
      const nodeName = String(root._nodeNameByRef[port.nodeRef] ?? "")
      const portName = String(port.name ?? "")
      if (nodeName === "" || portName === "") continue
      byPath[nodeName + ":" + portName] = port
      const map = port.direction === "output" ? outs : ins
      if (map[nodeName] === undefined) map[nodeName] = [portName]
      else map[nodeName].push(portName)
    }
    for (const name in outs) outs[name].sort()
    for (const name in ins) ins[name].sort()
    root._portByPath = byPath
    root._outputPorts = outs
    root._inputPorts = ins
    root.portsAt = Date.now()
    root.portsError = ""
  }

  function _rebuildCards() {
    const cards = []
    const ids = Object.keys(root._backendDevicesById).sort(function(a, b) { return Number(a) - Number(b) })
    for (let k = 0; k < ids.length; k++) {
      const device = root._backendDevicesById[ids[k]]
      const props = device.properties !== null && device.properties !== undefined ? device.properties : {}
      const profiles = []
      const raw = Array.isArray(device.profiles) ? device.profiles : []
      for (let i = 0; i < raw.length; i++) {
        const p = raw[i]
        let description = String(p.description ?? "")
        if (p.name === "off" && Number(p.sinks) === 0 && Number(p.sources) === 0
          && description.toLowerCase() === "off")
          description = "Off (disabled)"
        profiles.push({
          index: Number(p.index ?? i),
          name: String(p.name ?? ""),
          description: description,
          available: p.available === true,
          sinks: Number(p.sinks ?? 0),
          sources: Number(p.sources ?? 0)
        })
      }
      cards.push({
        index: 0,
        name: String(props["device.name"] ?? ""),
        driver: "",
        description: String(props["device.description"] ?? ""),
        active: String(device.currentProfileName ?? ""),
        objectId: String(device.id ?? ""),
        alsa: String(props["api.alsa.card"] ?? props["alsa.card"] ?? ""),
        key: "",
        ref: String(device.ref ?? ""),
        profiles: profiles
      })
    }
    const out = Model.emptyCardProfiles()
    out.cards = cards
    Model.indexCards(out)
    root._cards = out
    root.configAt = Date.now()
    root.configError = ""
    root._recomputeDisabled()
  }

  function _onBackendEvent(payload) {
    if (payload === null || payload === undefined) return
    const kind = String(payload.event ?? "")
    if (kind === "graphSnapshot") {
      root._adoptSnapshot(payload)
    } else if (kind === "graphState" && payload.state === "disconnected") {
      root.routingError = String(payload.message ?? "audio backend disconnected")
      root.configError = root.routingError
    } else if (kind === "nodeAdded" || kind === "nodeChanged") {
      const node = payload.node
      if (node !== null && node !== undefined && node.id !== null && node.id !== undefined && typeof node.ref === "string") {
        const refs = Object.assign({}, root._refById)
        refs[String(node.id)] = node.ref
        root._refById = refs
        const names = Object.assign({}, root._nodeNameByRef)
        names[node.ref] = String(node.name ?? "")
        root._nodeNameByRef = names
      }
    } else if (kind === "nodeRemoved") {
      const refs = Object.assign({}, root._refById)
      delete refs[String(payload.id ?? "")]
      root._refById = refs
    } else if (kind === "portAdded" || kind === "portChanged") {
      const port = payload.port
      if (port !== null && port !== undefined && port.id !== null && port.id !== undefined) {
        const ports = Object.assign({}, root._portRecordsById)
        ports[String(port.id)] = port
        root._portRecordsById = ports
        root._rebuildPortMaps()
      }
    } else if (kind === "portRemoved") {
      const ports = Object.assign({}, root._portRecordsById)
      delete ports[String(payload.id ?? "")]
      root._portRecordsById = ports
      root._rebuildPortMaps()
    } else if (kind === "deviceAdded" || kind === "deviceChanged") {
      const device = payload.device
      if (device !== null && device !== undefined && device.id !== null && device.id !== undefined) {
        const devices = Object.assign({}, root._backendDevicesById)
        devices[String(device.id)] = device
        root._backendDevicesById = devices
        root._rebuildCards()
      }
    } else if (kind === "deviceRemoved") {
      const devices = Object.assign({}, root._backendDevicesById)
      delete devices[String(payload.id ?? "")]
      root._backendDevicesById = devices
      root._rebuildCards()
    } else if (kind === "linkAdded" || kind === "linkChanged") {
      const link = payload.link
      if (link !== null && link !== undefined && link.id !== null && link.id !== undefined
        && typeof link.ref === "string") {
        const links = Object.assign({}, root._linkRefById)
        links[String(link.id)] = link.ref
        root._linkRefById = links
      }
    } else if (kind === "linkRemoved") {
      const links = Object.assign({}, root._linkRefById)
      delete links[String(payload.id ?? "")]
      root._linkRefById = links
    } else if (kind === "metadataChanged" && payload.metadataName === "default"
      && (payload.key === "target.object" || payload.key === "target.node")) {
      const targets = Object.assign({}, root._backendTargets)
      const subject = String(payload.subject ?? "")
      const value = String(payload.value ?? "")
      if (subject === "") return
      if (value === "") delete targets[subject]
      else targets[subject] = value
      root._backendTargets = targets
    }
  }

  Connections {
    target: root.app !== null && root.app !== undefined ? root.app.backend : null
    ignoreUnknownSignals: true

    function onEvent(payload) { root._onBackendEvent(payload) }
  }

  // The four row sets, as functions over a node list rather than inline
  // bindings: the policy is this app's either way, and a projection that is a
  // function is one that can be run against a synthetic list.
  //
  // Three things are dropped before classification decides anything:
  //
  // node.audio === null the node is not an audio node at all. `isSink` and
  // `isStream` are false for a PipeWire MIDI bridge or
  // a dummy driver exactly as they are for a
  // microphone, so on this machine the INPUT DEVICES
  // list would open with Dummy-Driver, Freewheel-
  // Driver, Midi-Bridge and bluez_midi.server above
  // the mic. `PwNode.audio` is non-null only for an
  // audio node and is available without binding, which
  // is why this is a usable test before the tracker
  // has anything to say - and it is the same test the
  // bar's volume island applies to its own candidates.
  // a `.monitor` name a source monitor classifies as an input device,
  // which is correct as a classification and wrong as
  // an offer: a monitor exists to be recorded off an
  // output, so listing one makes every machine with a
  // speaker show a duplicate under INPUT DEVICES.
  // the shell's own taps only for the two STREAM kinds, and this is the one
  // that BREAKS A LOOP rather than tidying a list: see
  // MixerModel.isShellTap and the note at its call
  // site below.
  //
  // So classify stays exactly as the two documented booleans define it, and
  // the LIST applies the policy. That is where a policy belongs.
  // A node list that has not arrived yet reads as empty, not as a reason to
  // answer early and differently.
  function _nodes(list) {
    return list === null || list === undefined ? [] : list
  }

  function nodesOfKind(list, kind) {
    const out = []
    const rows = _nodes(list)
    for (let i = 0; i < rows.length; i++) {
      const node = rows[i]
      if (node === null || node === undefined) continue
      if (node.audio === null || node.audio === undefined) continue
      if (Model.isMonitorName(Model.nodeName(node))) continue
      if (Model.classify(node) !== kind) continue
      // The shell's own peak taps are rejected HERE, and that is what breaks
      // the loop that made the Apps tab flicker: a tap this list drops is
      // never drawn, a row never takes a peak handle for it, and no handle
      // means no second tap. Debouncing this same list would only have made
      // the loop slower while still drawing rows for the shell itself. Only
      // the two stream kinds are tested, because a device is never the
      // shell's own capture stream.
      if (Model.isStreamKind(kind) && !Model.isApplicationStream(node)) continue
      out.push(node)
    }
    return out
  }

  // The four published row sets. Plain properties rather than bindings over
  // the node set, because the graph republishes that set WHOLE on any node
  // arriving or leaving - which here includes the shell's own peak taps
  // coming and going - and a binding would rebuild all four lists, and with
  // them every row, several times a second.
  property var _outputDevices: []
  property var _inputDevices: []
  property var _playbackStreams: []
  property var _captureStreams: []

  readonly property var outputDevices: root._outputDevices
  readonly property var inputDevices: root._inputDevices
  readonly property var playbackStreams: root._playbackStreams
  readonly property var captureStreams: root._captureStreams

  // The capture-side list the Recording tab renders. An alias rather than a
  // second array: it is the same rows, filtered once, so the two lists cannot
  // drift apart.
  readonly property var recordingStreams: root._captureStreams

  // The Graph tab's node list: EVERY audio node, all four kinds at once,
  // because the graph is the whole topology and not one column of it.
  property var _graphNodes: []

  readonly property var graphNodes: root._graphNodes

  // The Graph tab's LINK list: the graph's own links grouped into one entry
  // per node pair by Graph.groupLinks, which is written in _recomputeLinks
  // below. A property with one writer rather than a binding, for the same
  // reason deviceLinks is: groupLinks takes the incumbent list as its
  // stability input, and a binding cannot be handed the value it is about to
  // replace.
  property var _graphLinks: []

  readonly property var graphLinks: root._graphLinks

  // The same three drops as nodesOfKind, on a list that is not sorted into a
  // kind. The graph tab draws a node whatever it IS, so what it applies is the
  // policy and not the classification: an unplaceable node is still dropped
  // rather than guessed at, and a node with no audio of its own is not on a
  // canvas.
  //
  // The shell's own peak taps are dropped by the same one test the row lists
  // use. `Model.isApplicationStream` is `!Model.isShellTap`, and `isShellTap`
  // is already both halves - `Model.isShellOwnName` for the name and the
  // peak-detect media class - so naming it once here covers the two. It matters
  // here for the same reason it matters there: a tap that is never drawn is
  // never given a peak handle, and a handle creates another tap.
  function audioNodes(list) {
    const out = []
    const rows = _nodes(list)
    for (let i = 0; i < rows.length; i++) {
      const node = rows[i]
      if (node === null || node === undefined) continue
      if (node.audio === null || node.audio === undefined) continue
      if (Model.isMonitorName(Model.nodeName(node))) continue
      if (Model.classify(node) === null) continue
      if (!Model.isApplicationStream(node)) continue
      out.push(node)
    }
    return out
  }

  // One recomputation, then one publish per set - the four row sets plus the
  // graph tab's own list, which is the same filter without the kind. Each is a
  // stableList, so a graph tick that moved nothing costs no rows - which is
  // what keeps a row from tearing its peak hold down and taking it again on
  // every notification, and what keeps a card on the graph from being rebuilt.
  function _recomputeRows() {
    const nodes = root.nodes
    root._outputDevices = Model.stableList(
      root._outputDevices, root.nodesOfKind(nodes, "outputDevice"))
    root._inputDevices = Model.stableList(
      root._inputDevices, root.nodesOfKind(nodes, "inputDevice"))
    // The shell's EQ chain has a playback leg of its own; it is graph plumbing,
    // not an app the user started, so it never becomes a row in Apps.
    root._playbackStreams = Model.stableList(
      root._playbackStreams,
      root.nodesOfKind(nodes, "playbackStream").filter(n => !Model.isVirtualFilterNode(n)))
    root._captureStreams = Model.stableList(
      root._captureStreams, root.nodesOfKind(nodes, "captureStream"))
    root._graphNodes = Model.stableList(
      root._graphNodes, root.audioNodes(nodes))
    root._recomputeDisabled()
  }

  // The cards the graph has no node for, split by heading: a card whose active
  // profile is the disable profile has no sink and no source, so it is in every
  // list only as its absence. They are the Configuration tab's alone, because
  // the profile picker that turns the card back on is the one control that can
  // act on a device the graph is not carrying. See MixerModel's
  // disabledDeviceNodes for the join and the direction rule.
  property var _disabledOutputs: []
  property var _disabledInputs: []
  readonly property var disabledOutputDevices: root._disabledOutputs
  readonly property var disabledInputDevices: root._disabledInputs

  function _recomputeDisabled() {
    const list = Model.disabledDeviceNodes(root._cards, root.allDevices)
    const out = []
    const ins = []
    for (let i = 0; i < list.length; i++) {
      if (list[i].isSink === true) out.push(list[i])
      else ins.push(list[i])
    }
    root._disabledOutputs = out
    root._disabledInputs = ins
  }

  // A burst of graph notifications must not cost a burst of rebuilds.
  // `Qt.callLater` collapses one burst of notifications into a single timer
  // restart and the timer collapses a burst of turns into a single rebuild:
  // the pair the bar's volume island uses for the same reason. Deferred rather
  // than eager throughout, because the notification is not the work.
  function _scheduleRows() {
    Qt.callLater(() => rowsTimer.restart())
  }

  onNodesChanged: root._scheduleRows()

  Timer {
    id: rowsTimer
    interval: 75
    repeat: false
    onTriggered: root._recomputeRows()
  }

  // Every device, which is the set the link projection covers: the point of the
  // projection is that a DEVICE knows what is attached to it, so a stream is
  // not followed on its own.
  readonly property var allDevices: root.outputDevices.concat(root.inputDevices)

  // device node id -> `{ links: [{ source, target }] }`: the graph's own link
  // list projected onto each device. `links` is deliberately the same shape an
  // AudioNodes handle publishes, because that is what a device row reads and
  // what `attachedStreams` takes.
  //
  // A property with one writer rather than a binding: the projection needs the
  // incumbent map as its stability input, and a binding cannot be handed the
  // value it is about to replace. `_recomputeLinks` is the one writer, and it
  // runs when the device set moves or the graph's links move.
  property var _deviceLinks: ({})

  readonly property var deviceLinks: root._deviceLinks

  // One recomputation, then one publish, coalesced behind the same
  // callLater-plus-timer pair the row sets use: the graph republishes its link
  // list whenever ANY link moves, including the mixer's own peak taps coming
  // and going, so an eager recomputation would be a burst of rebuilds per
  // tick. The projection itself is identity-stable (see
  // MixerModel.deviceLinks), so a tick that moved nothing costs no rows.
  function _recomputeLinks() {
    root._deviceLinks = Model.deviceLinks(
      AudioNodes.linkValues, root.allDevices, root._deviceLinks)
    root._graphLinks = Graph.groupLinks(
      AudioNodes.linkValues, root._graphLinks, Model.nodeKey)
  }

  function _scheduleLinks() {
    Qt.callLater(() => linksTimer.restart())
  }

  onAllDevicesChanged: root._scheduleLinks()

  Connections {
    target: AudioNodes

    function onLinkValuesChanged() { root._scheduleLinks() }
  }

  Timer {
    id: linksTimer
    interval: 75
    repeat: false
    onTriggered: root._recomputeLinks()
  }

  // The node-set observation. It names no node, so it takes no link tracker:
  // it exists to keep the one object tracker over the node set alive, which
  // is a precondition for every volume read in this app.
  property var _nodeSet: null

  // --- stream routing ---
  //
  // Which device a stream plays through or records into, answered by the
  // backend's metadata targets (target.object on the default metadata) with
  // the link topology as fallback for what metadata does not carry - a
  // stream the session manager has not placed, a filter leg, a node
  // registered only to PipeWire. The backend map leads because it is already
  // resolved; a stream in neither is a stream neither source can place.
  readonly property var streamTargets: Model.mergeTargets(
    root._backendTargets, Model.streamTargets(root.deviceLinks))

  property bool routingBusy: false
  property string routingError: ""
  property double routingAt: 0
  readonly property bool routingReady: root._snapshotAt > 0

  // One repaired read: ask the backend for its current snapshot. The reply
  // (and the event stream behind it) is the map; there is no periodic
  // refresh, because every change the map cares about arrives as a backend
  // event.
  function refreshRouting() {
    if (root.routingBusy) return false
    root.routingBusy = true
    const id = root.app.backend.request("snapshot", {}, function(result) {
      root.routingBusy = false
      if (result !== null && result !== undefined && result.snapshot !== null && result.snapshot !== undefined) {
        root._adoptSnapshot(result.snapshot)
        root.routingAt = Date.now()
        root.routingError = ""
      }
    }, function(error) {
      root.routingBusy = false
      root.routingError = String(error !== null && error !== undefined && error.message
        ? error.message : "routing unavailable")
    })
    if (id === 0) root.routingBusy = false
    return id !== 0
  }

  // --- routing a stream ---
  //
  // Both references are the backend's generation-fenced refs for the live
  // nodes, resolved from their PipeWire ids at call time. A node that left
  // the graph (or whose id was reused) resolves to nothing or to a ref the
  // backend refuses, and the move is reported failed rather than aimed at
  // whatever now carries the number. One move at a time, as before.
  function routeStream(node, device, capture, done) {
    if (root.moveBusy) {
      root._refuseIpcMove(done)
      return false
    }
    const streamRef = root.backendRefOfNode(node)
    const deviceRef = root.backendRefOfNode(device)
    if (streamRef === "" || deviceRef === "") {
      root.routingError = "no native reference"
      root._refuseIpcMove(done)
      return false
    }
    if (typeof done === "function") root._moveDone = done
    root.moveBusy = true
    root.routingError = ""
    const id = root.app.backend.request("routeStream", {
      streamRef: streamRef, deviceRef: deviceRef, capture: capture === true
    }, function() {
      root._finishIpcMove(true)
    }, function(error) {
      root.routingError = String(error !== null && error !== undefined && error.message
        ? error.message : "route failed")
      root._finishIpcMove(false)
    })
    if (id === 0) {
      root.moveBusy = false
      root.routingError = "backend unavailable"
      if (typeof done === "function") root._finishIpcMove(false)
      return false
    }
    return true
  }

  // --- device configuration ---
  //
  // Profile/mode selection, disable, and per-channel levels: the fraction of
  // wiremix and pavucontrol this app could not do before. None of it is a card
  // operation in the graph API, so it comes from one the backend's card enumeration read
  // plus the node's own channel map, and only the profile WRITE needs a child.
  //
  // Profile data is CARD data, keyed to a card and not to an index: the backend
  // numbers its objects independently of the graph's, so a node maps to its
  // card through MixerModel.nodeCardKey rather than by position. That join is
  // what makes the index below safe - a backend profile write reads the index
  // against the NODE's own card, so another card's list would set a profile the
  // user never chose.
  property var _cards: Model.emptyCardProfiles()
  // The card map is rebuilt from backend device events (see _rebuildCards);
  // these flags keep the row-facing contract: configReady is "a snapshot
  // has landed", configError is the last backend refusal, and a failed
  // WRITE reports through profileError, never through the read error.
  property bool configBusy: false
  property string configError: ""
  property string profileError: ""
  property double configAt: 0
  readonly property bool configReady: root.configAt > 0

  // One repaired read: the backend snapshot carries every device's profile
  // enumeration. Overlapping refreshes collapse to the in-flight reply plus
  // the event stream behind it.
  function refreshConfiguration() {
    if (root.configBusy) return false
    root.configBusy = true
    root.configError = ""
    const id = root.app.backend.request("snapshot", {}, function(result) {
      root.configBusy = false
      if (result !== null && result !== undefined && result.snapshot !== null && result.snapshot !== undefined) {
        root._adoptSnapshot(result.snapshot)
        root.configError = ""
      }
    }, function(error) {
      root.configBusy = false
      root.configError = String(error !== null && error !== undefined && error.message
        ? error.message : "configuration unavailable")
    })
    if (id === 0) root.configBusy = false
    return id !== 0
  }

  // The card this device belongs to, or null. Every "no card" path is refused
  // rather than guessed: a profile index is read against one specific card,
  // and the wrong card's list is a wrong write rather than a wrong label.
  function _cardFor(deviceNode) {
    const key = Model.nodeCardKey(deviceNode)
    if (key === "") return null
    if (root._cards.ambiguous[key] === true) return null
    const card = root._cards.byKey[key]
    return card === undefined ? null : card
  }

  // The profile list of a device's card, as
  // { current, profiles: [{ index, name, description, available, sinks,
  // sources }], readable, error }.
  function deviceProfiles(deviceNode) {
    if (!root.configReady) {
      return Model.noCardProfiles(root.configError !== ""
        ? root.configError : Model.PROFILE_UNREAD)
    }
    const card = root._cardFor(deviceNode)
    if (card === null) return Model.noCardProfiles(Model.PROFILE_NO_CARD)
    return {
      current: card.active,
      profiles: card.profiles,
      readable: true,
      error: ""
    }
  }

  // Apply a profile by its card-relative index. Index 0 is legal and is the
  // profile that disables the device. The write goes to the backend, which
  // validates the index against the device's own enumerated profile list
  // before setting the device parameter; the observed change arrives back
  // as a device event, not as an assumption here.
  function setDeviceProfile(deviceNode, index) {
    const list = root.deviceProfiles(deviceNode)
    if (list.readable !== true) {
      root.profileError = list.error
      return false
    }
    const card = root._cardFor(deviceNode)
    const ref = card !== null && String(card.ref ?? "") !== ""
      ? String(card.ref) : root.backendRefOfNode(deviceNode)
    if (ref === "") {
      root.profileError = "no native reference"
      return false
    }
    let known = false
    for (let i = 0; i < list.profiles.length; i++) {
      if (list.profiles[i].index === index) {
        known = true
        break
      }
    }
    if (!known) {
      root.profileError = "no such profile"
      return false
    }
    const id = root.app.backend.request("setProfile", { deviceRef: ref, index: index },
      function() { root.profileError = "" },
      function(error) {
        root.profileError = String(error !== null && error !== undefined && error.message
          ? error.message : "profile change failed")
      })
    if (id === 0) {
      root.profileError = "backend unavailable"
      return false
    }
    return true
  }

  // The node's own `PwNodeAudio`, or null.
  function _deviceAudio(deviceNode) {
    if (deviceNode === null || deviceNode === undefined) return null
    try {
      const audio = deviceNode.audio
      return audio === undefined ? null : audio
    } catch (ignored) {
      return null
    }
  }

  // A device's channel map and the per-channel levels behind it, as
  // { names, volumes, channelCount, known }. `names` are the API's own channel
  // names ("FrontLeft",...), and MixerModel.channelLabel is what turns one
  // into text to print.
  //
  // `known` is the test a peak monitor needs: Quickshell's monitor refuses a
  // node whose channels are still `Unknown`, so a device that has not settled
  // is reported as unknown rather than as a set of channel rows that would be
  // wrong.
  //
  // There is NO per-channel mute here, and that is an API limit rather than an
  // omission: `PwNodeAudio` publishes `muted` for the node as a whole and
  // `volumes` for the channels, and nothing else. A row that wanted one would
  // have to invent it.
  function channelInfo(deviceNode) {
    const empty = { names: [], volumes: [], channelCount: 0, known: false }
    const audio = root._deviceAudio(deviceNode)
    if (audio === null) return empty
    let channels = null
    let volumes = null
    try {
      channels = audio.channels
      volumes = audio.volumes
    } catch (ignored) {
      return empty
    }
    if (!Array.isArray(channels)) return empty
    if (!Array.isArray(volumes)) volumes = []
    const names = []
    for (let i = 0; i < channels.length; i++) {
      names.push(Model.channelName(channels[i]))
    }
    return {
      names: names,
      volumes: volumes.slice(),
      channelCount: names.length,
      known: Model.channelsKnown(channels)
    }
  }

  // One channel's level, written through the node's own writable volume list.
  // The list is assigned whole: `PwNodeAudio.volumes` is a float list with a
  // setter, so the new list is the current one with one element replaced, and
  // an assignment into one of its elements would be discarded.
  function setChannelVolume(deviceNode, channel, value) {
    const audio = root._deviceAudio(deviceNode)
    if (audio === null) return false
    if (typeof channel !== "number" || !isFinite(channel)) return false
    const index = Math.round(channel)
    if (index < 0 || index !== channel) return false
    if (typeof value !== "number" || !isFinite(value)) return false
    let volumes = null
    try {
      volumes = audio.volumes
    } catch (ignored) {
      return false
    }
    if (!Array.isArray(volumes) || index >= volumes.length) return false
    const ref = root.backendRefOfNode(deviceNode)
    if (ref === "") return false
    const next = []
    for (let i = 0; i < volumes.length; i++) {
      const level = i === index ? value : Number(volumes[i])
      next.push(Model.linearFromLevel(level))
    }
    const id = root.app.backend.request("setVolume", { ref: ref, channels: next },
      function() {}, function(error) {
        root.routingError = String(error !== null && error !== undefined && error.message
          ? error.message : "volume change failed")
      })
    return id !== 0
  }

  // One node's level, through the backend. The deliberate semantics of the
  // slider path are preserved here, in the one place both rows share: the
  // value is clamped to the row's cap, and a positive write to a muted node
  // lifts the mute (a drag is a request to hear it), while a write to zero
  // keeps the current mute. Observed state comes back through the shared
  // node observation every row already binds to.
  function setNodeVolume(node, value, maximum) {
    const audio = root._deviceAudio(node)
    if (audio === null) return false
    const cap = Number(maximum)
    const v = Number(value)
    if (!isFinite(v) || !isFinite(cap) || cap <= 0) return false
    const next = Math.max(0, Math.min(cap, v))
    const ref = root.backendRefOfNode(node)
    if (ref === "") return false
    // Write the effective level to channelVolumes (linear gain v^3), keeping
    // any per-channel balance. The backend also sets the global volume to 1.0,
    // so the PipeWire node owns one effective level.
    const target = Model.linearFromLevel(next)
    const raw = Array.isArray(node.channelVolumes)
      ? node.channelVolumes.map(function(value) { return Number(value) }) : []
    const map = Array.isArray(audio.channels) ? audio.channels : []
    const count = raw.length > 0 ? raw.length : (map.length > 0 ? map.length : 2)
    let valid = raw.length === count
    let sum = 0
    if (valid) {
      for (let i = 0; i < count; i++) {
        if (!isFinite(raw[i]) || raw[i] < 0) {
          valid = false
          break
        }
        sum += raw[i]
      }
    }
    const average = valid ? sum / count : 0
    const channels = []
    for (let i = 0; i < count; i++)
      channels.push(valid && average > 0 ? target * raw[i] / average : target)
    const args = { ref: ref, channels: channels }
    if (audio.muted === true && next > 0) args.muted = false
    const id = root.app.backend.request("setVolume", args,
      function() {}, function() {})
    return id !== 0
  }

  function setNodeMuted(node, muted) {
    if (root._deviceAudio(node) === null) return false
    const ref = root.backendRefOfNode(node)
    if (ref === "") return false
    const id = root.app.backend.request("setVolume", { ref: ref, muted: muted === true },
      function() {}, function() {})
    return id !== 0
  }

  // Default-device selection through the backend. A sink choice also tells
  // the facade, which owns the equalizer's follow-the-default rule, so both
  // default writers (this one and the bar island's) land on the same action.
  function setDefaultDevice(node, isSink) {
    const ref = root.backendRefOfNode(node)
    if (ref === "") return false
    const id = root.app.backend.request("setDefault", { ref: ref, isSink: isSink === true },
      function() {
        if (isSink === true) root.app.followExternalDefault(node)
      }, function(error) {
        root.routingError = String(error !== null && error !== undefined && error.message
          ? error.message : "default change failed")
      })
    return id !== 0
  }

  // --- ports ---
  //
  // A node's ports, as name maps for the rows that read them by name and as
  // backend records for the writes that need port ids. Both come from the
  // backend's registry observation (snapshot plus port deltas); there is no
  // subscription gap and no periodic re-read. Ports that arrive after the
  // snapshot - a node created while the window is open - land as portAdded
  // events and rebuild the maps here.
  property var _outputPorts: ({})
  property var _inputPorts: ({})
  property string portsError: ""
  property double portsAt: 0
  readonly property bool portsReady: root.portsAt > 0
  readonly property var outputPorts: root._outputPorts
  readonly property var inputPorts: root._inputPorts

  function refreshPorts() {
    root._requestSnapshot()
    return true
  }

  // --- connecting, disconnecting and rerouting ---
  //
  // Three writes, all of them backend requests. The backend validates every
  // pair against its live graph (ports exist, directions and channels meet)
  // before creating anything, creates the native links through the link
  // factory, and reports partial failures per pair; a failed multi-link
  // connect rolls back only the links that operation created. The local
  // plan below is the synchronous preview the gesture already showed the
  // user - the same conservative pairing rule, over the backend's port
  // maps - and execution re-validates in the backend, never trusting it.
  //
  // THE RULE THIS SECTION EXISTS TO KEEP: nothing here runs unless the user
  // asked for that exact pair. Not on a drag, not on a hover, not on the open,
  // not on a layout pass, and not after a write. There is no repair pass, no
  // reconnect on teardown, and no retry: a refused write is reported and stops.
  property bool _linkPending: false
  property string graphError: ""
  property var _linkDone: null

  function _finishQueue(ok) {
    const done = root._linkDone
    root._linkDone = null
    if (done !== null && typeof done === "function") done(ok)
  }

  // What a connect between these two nodes WOULD write, with no backend call.
  // A refusal string when the connect cannot be composed at all, and otherwise
  // `{ pairs, lines, refusals, sourceKey, targetKey, sourceName, targetName,
  // _backendPairs }`. The pairs are preview records for display; the backend
  // pairs carry the ids the execution sends.
  function planConnect(sourceNode, targetNode) {
    if (sourceNode === null || sourceNode === undefined) return "no source node"
    if (targetNode === null || targetNode === undefined) return "no target node"
    const sourceKey = Model.nodeKey(sourceNode)
    const targetKey = Model.nodeKey(targetNode)
    if (sourceKey === "" || targetKey === "") return "a node has no PipeWire id"
    if (sourceKey === targetKey) return "a node cannot be linked to itself"
    if (!root.portsReady) return "ports not read yet"
    const sourceName = Model.nodeName(sourceNode)
    const targetName = Model.nodeName(targetNode)
    if (sourceName === "" || targetName === "") return "a node has no name to match ports by"
    const outputs = Graph.recordsOf(root._outputPorts, sourceName)
    const inputs = Graph.recordsOf(root._inputPorts, targetName)
    if (outputs.length === 0) return sourceName + " has no output ports"
    if (inputs.length === 0) return targetName + " has no input ports"
    const pairing = Graph.pairPorts(outputs, inputs)
    const lines = []
    const backendPairs = []
    for (let i = 0; i < pairing.pairs.length; i++) {
      const pair = pairing.pairs[i]
      lines.push(Graph.portPath(pair.output) + " -> " + Graph.portPath(pair.input))
      const outRec = root._portByPath[Graph.portPath(pair.output)] ?? null
      const inRec = root._portByPath[Graph.portPath(pair.input)] ?? null
      if (outRec !== null && inRec !== null) {
        backendPairs.push({
          outputNodeRef: String(outRec.nodeRef ?? ""),
          outputPortId: Number(outRec.id ?? 0),
          inputNodeRef: String(inRec.nodeRef ?? ""),
          inputPortId: Number(inRec.id ?? 0)
        })
      }
    }
    const refusals = []
    for (let i = 0; i < pairing.refused.length; i++)
      refusals.push(Graph.refusalText(pairing.refused[i]))
    if (pairing.pairs.length === 0)
      return refusals.length === 0 ? "no port pair to make" : refusals.join("; ")
    if (backendPairs.length !== pairing.pairs.length)
      return "ports not read yet"
    return {
      pairs: pairing.pairs,
      lines: lines,
      refusals: refusals,
      sourceKey: sourceKey,
      targetKey: targetKey,
      sourceName: sourceName,
      targetName: targetName,
      _backendPairs: backendPairs
    }
  }

  // Link two nodes. Returns true when the write was submitted, or the refusal
  // string that stopped it before anything was sent. The pairs were already
  // shown by the caller - planConnect is what it showed them from. A
  // multi-link failure is reported on graphError with the backend's own
  // per-pair accounting, and the links it created are rolled back there.
  function connectNodes(sourceNode, targetNode) {
    const plan = root.planConnect(sourceNode, targetNode)
    if (typeof plan === "string") return plan
    return root._dispatchConnect(plan._backendPairs)
  }

  function _dispatchConnect(backendPairs) {
    if (root._linkPending) return "a graph write is already in flight"
    if (!Array.isArray(backendPairs) || backendPairs.length === 0) return "nothing to run"
    root.graphError = ""
    root._linkPending = true
    const id = root.app.backend.request("connectPorts", { pairs: backendPairs, owner: "graph" },
      function(result) {
        root._linkPending = false
        const failed = result !== null && result !== undefined ? Number(result.failed ?? 0) : 0
        if (failed > 0 && Array.isArray(result.failures) && result.failures.length > 0)
          root.graphError = result.failures.join("; ")
        root._finishQueue(failed === 0)
      }, function(error) {
        root._linkPending = false
        root.graphError = String(error !== null && error !== undefined && error.message
          ? error.message : "connect failed")
        root._finishQueue(false)
      })
    if (id === 0) {
      root._linkPending = false
      root.graphError = "backend unavailable"
      root._finishQueue(false)
      return root.graphError
    }
    return true
  }

  // Remove one link group, by the backend references of its link ids. A bare
  // array of ids is accepted too, because that is the other shape a caller
  // holds. One backend request removes the whole group: a stereo connection
  // goes as its link objects rather than leaving one channel open.
  function disconnectLink(target) {
    const ids = root._idsOf(target)
    if (ids.length === 0) return "no link id to remove"
    const refs = []
    for (let i = 0; i < ids.length; i++) {
      const ref = String(root._linkRefById[String(ids[i])] ?? "")
      if (ref !== "") refs.push(ref)
    }
    if (refs.length === 0) return "no link id to remove"
    if (root._linkPending) return "a graph write is already in flight"
    root.graphError = ""
    root._linkPending = true
    const id = root.app.backend.request("disconnectLinks", { links: refs },
      function() {
        root._linkPending = false
        root._finishQueue(true)
      }, function(error) {
        root._linkPending = false
        root.graphError = String(error !== null && error !== undefined && error.message
          ? error.message : "disconnect failed")
        root._finishQueue(false)
      })
    if (id === 0) {
      root._linkPending = false
      root.graphError = "backend unavailable"
      root._finishQueue(false)
      return root.graphError
    }
    return true
  }

  // Reroute: disconnect and connect as one sequence, so the two halves cannot
  // interleave with another action and the connect is never attempted over a
  // cut that failed. The cut is first, because a reroute that added the new
  // link and failed to remove the old one has left the graph with both.
  function rerouteLink(target, targetNode) {
    const sourceNode = root._sourceOf(target)
    if (sourceNode === null) return "the link's source node is not on the canvas"
    const ids = root._idsOf(target)
    if (ids.length === 0) return "no link id to remove"
    const plan = root.planConnect(sourceNode, targetNode)
    if (typeof plan === "string") return plan
    const refs = []
    for (let i = 0; i < ids.length; i++) {
      const ref = String(root._linkRefById[String(ids[i])] ?? "")
      if (ref !== "") refs.push(ref)
    }
    if (refs.length === 0) return "no link id to remove"
    if (root._linkPending) return "a graph write is already in flight"
    root.graphError = ""
    root._linkPending = true
    root.app.backend.request("disconnectLinks", { links: refs }, function() {
      const id = root.app.backend.request("connectPorts", { pairs: plan._backendPairs, owner: "graph" },
        function(result) {
          root._linkPending = false
          const failed = result !== null && result !== undefined ? Number(result.failed ?? 0) : 0
          if (failed > 0 && Array.isArray(result.failures) && result.failures.length > 0)
            root.graphError = result.failures.join("; ")
          root._finishQueue(failed === 0)
        }, function(error) {
          root._linkPending = false
          root.graphError = String(error !== null && error !== undefined && error.message
            ? error.message : "reroute failed")
          root._finishQueue(false)
        })
      if (id === 0) {
        root._linkPending = false
        root.graphError = "backend unavailable"
        root._finishQueue(false)
      }
    }, function(error) {
      root._linkPending = false
      root.graphError = String(error !== null && error !== undefined && error.message
        ? error.message : "reroute failed")
      root._finishQueue(false)
    })
    return true
  }

  function _idsOf(target) {
    if (target === null || target === undefined) return []
    if (Array.isArray(target)) return target
    if (!Array.isArray(target.ids)) return []
    return target.ids
  }

  // The node on the source side of a link group, looked up in this controller's
  // own node list. Null rather than the first node that happens to be present:
  // a reroute whose source the canvas cannot name is refused rather than
  // guessed, and a guess here would cut the wrong link's worth of channels and
  // connect the pair somewhere else.
  function _sourceOf(target) {
    if (target === null || target === undefined) return null
    const key = String(target.sourceKey || "")
    if (key === "") return null
    const nodes = root._graphNodes
    for (let i = 0; i < nodes.length; i++) {
      if (Model.nodeKey(nodes[i]) === key) return nodes[i]
    }
    return null
  }

  // --- the monitor ---
  //
  // "Hear my voice": the input device's capture ports routed into the output
  // device's playback ports. It is a graph link, not a route, and the backend
  // owns it end to end: pairing, creation, and an explicit ownership record
  // for exactly the links this route made. This controller keeps only the
  // toggle state the row reads and the refusal the row prints; the route does
  // not outlive the control that offers it (window close, tab change away from
  // Devices, controller destruction), and every teardown path here asks the
  // backend to remove its own monitor links - by recorded link identity in
  // the backend, never by re-deriving a plan against a graph that has moved.
  //
  // The direction is the capture device's `capture_*` outputs into the sink's
  // `playback_*` inputs (see planMonitor for the full reasoning, including why
  // the sink-monitor direction cannot be composed on a capture-only device).
  // The sink is resolved by the existing hardware-preference rule, and that
  // node is handed to the backend by reference; the backend re-validates both
  // ends against its live graph before linking anything.
  property string monitorKey: ""
  property string monitorSinkName: ""
  // The port pairs the live monitor was made, kept only as a record of what
  // the toggle claimed; teardown itself is by backend ownership, so this is
  // never used to compose a removal.
  property var monitorPairs: []
  property bool monitorRemoving: false
  property string monitorNote: ""
  property string monitorBlocked: ""
  property string monitorNoteKey: ""

  function _note(note, blocked, deviceKey) {
    root.monitorNote = String(note === undefined || note === null ? "" : note)
    root.monitorBlocked = String(blocked === undefined || blocked === null ? "" : blocked)
    root.monitorNoteKey = String(deviceKey === undefined || deviceKey === null ? "" : deviceKey)
  }

  function _clearNote() {
    root.monitorNote = ""
    root.monitorBlocked = ""
    root.monitorNoteKey = ""
  }

  function monitorOn(deviceKey) {
    const key = String(deviceKey === null || deviceKey === undefined ? "" : deviceKey)
    if (key === "") return false
    return root.monitorKey === key && !root.monitorRemoving
  }

  function monitorSink() {
    return Model.resolveMonitorSink(PipeWireState.sink, root.outputDevices)
  }

  function _refuse(note, blocked) {
    return { note: note, blocked: blocked }
  }

  // What a monitor of this device WOULD refuse, checked locally against the
  // backend's port maps before anything is sent: only the refusal shapes the
  // row already prints (wrong kind, no ports, no pairing). The execution -
  // pairing by channel metadata and link creation - is the backend's, and a
  // plan that passes here can still be refused there; that refusal is
  // reported through the same note.
  function planMonitor(deviceNode) {
    if (deviceNode === null || deviceNode === undefined)
      return root._refuse("no input device", Model.MONITOR_FAILED)
    if (Model.classify(deviceNode) !== "inputDevice")
      return root._refuse("only an input device can be monitored", Model.MONITOR_FAILED)
    const deviceKey = Model.nodeKey(deviceNode)
    if (deviceKey === "") return root._refuse("the device has no PipeWire id", Model.MONITOR_FAILED)
    if (!root.portsReady) return root._refuse("ports not read yet", Model.MONITOR_FAILED)
    const sink = root.monitorSink()
    if (sink === null)
      return root._refuse("no output device to monitor into", Model.MONITOR_UNAVAILABLE)
    const sinkKey = Model.nodeKey(sink)
    if (sinkKey === "") return root._refuse("the output device has no PipeWire id", Model.MONITOR_FAILED)
    const sinkName = Model.nodeName(sink)
    const deviceName = Model.nodeName(deviceNode)
    if (sinkName === "" || deviceName === "")
      return root._refuse("a node has no name to match ports by", Model.MONITOR_FAILED)
    const outs = Model.captureOutputs(root._outputPorts, deviceName)
    const ins = Model.playbackInputs(root._inputPorts, sinkName)
    if (outs.length === 0)
      return root._refuse(deviceName + " has no capture ports to hear it from", Model.MONITOR_UNAVAILABLE)
    if (ins.length === 0)
      return root._refuse(sinkName + " has no playback ports to play it on", Model.MONITOR_UNAVAILABLE)
    const pairing = Graph.pairPorts(outs, ins)
    const lines = []
    for (let i = 0; i < pairing.pairs.length; i++)
      lines.push(Graph.portPath(pairing.pairs[i].output) + " -> " + Graph.portPath(pairing.pairs[i].input))
    const refusals = []
    for (let i = 0; i < pairing.refused.length; i++)
      refusals.push(Graph.refusalText(pairing.refused[i]))
    if (pairing.pairs.length === 0)
      return root._refuse(refusals.length === 0 ? "no port pair to make" : refusals.join("; "),
                          Model.MONITOR_UNAVAILABLE)
    return {
      pairs: pairing.pairs,
      lines: lines,
      refusals: refusals,
      sinkKey: sinkKey,
      sinkName: sinkName,
      deviceKey: deviceKey,
      deviceName: deviceName
    }
  }

  // The toggle's one verb. State is published from the backend's answer, not
  // optimistically: a refused monitor that still lit the toggle would be a
  // row claiming a route that is not there - the one state this control must
  // never be in. Partial creation failure is rolled back in the backend, so
  // a refused toggle never leaves a half route behind.
  function toggleMonitor(deviceNode) {
    if (root.monitorOn(Model.nodeKey(deviceNode))) return root.clearMonitor()
    const plan = root.planMonitor(deviceNode)
    if (!Array.isArray(plan.pairs)) {
      root._note(plan.note, plan.blocked, Model.nodeKey(deviceNode))
      return false
    }
    const deviceRef = root.backendRefOfNode(deviceNode)
    const sink = root.monitorSink()
    const sinkRef = sink !== null ? root.backendRefOfNode(sink) : ""
    if (deviceRef === "" || sinkRef === "") {
      root._note("no native reference for this device", Model.MONITOR_FAILED, plan.deviceKey)
      return false
    }
    root._clearNote()
    root.monitorRemoving = true
    const id = root.app.backend.request("monitorStart", { deviceRef: deviceRef, sinkRef: sinkRef },
      function(result) {
        root.monitorRemoving = false
        root.monitorKey = plan.deviceKey
        root.monitorSinkName = result !== null && result !== undefined && result.sinkName
          ? String(result.sinkName) : plan.sinkName
        const pairs = []
        for (let i = 0; i < plan.pairs.length; i++)
          pairs.push({ source: Graph.portPath(plan.pairs[i].output), input: Graph.portPath(plan.pairs[i].input) })
        root.monitorPairs = pairs
        root._clearNote()
      }, function(error) {
        root.monitorRemoving = false
        const blocked = error !== null && error !== undefined && error.code === "unavailable"
          ? Model.MONITOR_UNAVAILABLE : Model.MONITOR_FAILED
        root._note(String(error !== null && error !== undefined && error.message
          ? error.message : "the monitor did not start"), blocked, plan.deviceKey)
      })
    if (id === 0) {
      root.monitorRemoving = false
      root._note("backend unavailable", Model.MONITOR_FAILED, plan.deviceKey)
      return false
    }
    return true
  }

  // Tear the monitor down, from any path. Idempotent: the state is cleared
  // the moment removal is asked for (a toggle reading "on" while the route
  // is on its way out is worse than no toggle), and the backend removes
  // exactly the links it recorded for this route.
  function clearMonitor() {
    if (root.monitorKey === "" && root.monitorPairs.length === 0) return false
    if (root.monitorRemoving) return false
    root.monitorKey = ""
    root.monitorSinkName = ""
    root.monitorPairs = []
    root.monitorRemoving = true
    const id = root.app.backend.request("monitorStop", {},
      function() {
        root.monitorRemoving = false
        root._clearNote()
      }, function(error) {
        root.monitorRemoving = false
        root._note(String(error !== null && error !== undefined && error.message
          ? error.message : "could not remove the monitor"), Model.MONITOR_FAILED, root.monitorNoteKey)
      })
    if (id === 0) {
      root.monitorRemoving = false
      root._note("backend unavailable", Model.MONITOR_FAILED, root.monitorNoteKey)
      return false
    }
    return true
  }

  // The last teardown path. The backend is owned by the facade and outlives
  // this controller, so the removal request still lands: it asks the backend
  // to destroy its monitor-owned links by identity, which is both safe
  // against a moved graph and independent of anything this controller holds.
  function _backstopMonitor() {
    if (root.monitorKey === "" && root.monitorPairs.length === 0) return false
    root.monitorKey = ""
    root.monitorSinkName = ""
    root.monitorPairs = []
    root.monitorRemoving = false
    root.app.backend.request("monitorStop", {}, function() {}, function() {})
    return true
  }

  // --- lifetime ---
  // Whether the window is up, read off the facade rather than owned here: the
  // close settle and the lease both live there, and a second copy of the flag
  // is a second thing that can disagree with the window.
  readonly property bool wanted: root.app !== null && root.app !== undefined ? root.app.visible : false

  // Deferred startup: `app` is assigned by the facade's arrival
  // edge, which runs after this completion handler. The try/catch
  // still turns a throw into startupError (a Loader cannot raise
  // a construction error to its caller).
  function _startWhenAppReady() {
    if (root.app === null || root.app === undefined) return
    try {
      root._nodeSet = AudioNodes.observeSet("audioSettings")
      root.app.ensureBackend()
      root._requestSnapshot()
      // The node set is already published by the time a controller is
      // demanded, so nothing would arrive to trigger the first rebuild: the
      // four lists are seeded here instead, deferred for the same reason
      // every later rebuild is. The link projection is seeded the same way,
      // for the same reason.
      root._scheduleRows()
      root._scheduleLinks()
    } catch (ignored) {
      root.startupError = "startup"
      root.routingError = "backend unavailable"
    }
  }

  Component.onCompleted: root._startWhenAppReady()
  onAppChanged: root._startWhenAppReady()

  Component.onDestruction: {
    // The monitor's backstop goes FIRST: the active route is still
    // on the graph at this point, and everything below is about stopping
    // this controller's work rather than undoing it. The backend (owned by
    // the facade) removes its recorded monitor links.
    root._backstopMonitor()
    rowsTimer.stop()
    linksTimer.stop()
    if (root._nodeSet !== null) {
      AudioNodes.release(root._nodeSet)
      root._nodeSet = null
    }
  }

  onWantedChanged: {
    // The backend snapshot is re-read on the open (a device that arrived
    // while the window was shut is picked up by the open, and the event
    // stream covers everything after it). The monitor is torn down on the
    // way DOWN: the window closing is the earliest of the paths that must
    // stop the route, and the controller is still alive for the facade's
    // whole close settle, so the removal runs normally rather than through
    // the destruction backstop.
    if (!root.wanted) {
      root.clearMonitor()
      return
    }
    root._requestSnapshot()
  }

  Loader {
    id: windowLoader
    active: root.wanted
    sourceComponent: windowComp
  }

  Component {
    id: windowComp

    // Required rather than defaulted: the window is handed the controller so it
    // reads the graph through one owner instead of reaching for a second
    // reference of its own.
    AudioSettingsWindow {
      controller: root
    }
  }
}
