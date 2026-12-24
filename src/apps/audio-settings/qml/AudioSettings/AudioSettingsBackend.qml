pragma Singleton
pragma ComponentBehavior: Bound

import QtQml

// The Audio Settings native backend client (protocol 1). Since the
// single-process refactor the Service runs in-process on a dedicated
// worker thread inside the GUI process: the backend owns the authoritative
// PipeWire graph, device profiles and routes, stream routing, graph links
// and microphone monitoring for as long as it lives. The loopback route and
// the equalizer state are owned by the audio coordinator; equalizer commands
// are sent to it over D-Bus and its StateChanged signal is delivered as an
// eqState event. This object keeps the same asynchronous adapter
// and observation surface the shell client exposed: graph snapshots and
// deltas arrive as `observeChanged`/`graphChanged` signals over descriptor
// nodes (the graph's epoch:id:serial refs, never live objects).
//
// Lifetime is the facade's decision, not this object's: it starts lazily on
// first need (window open) and stops unconditionally when the facade
// releases it (window close / facade teardown) - a plain app lifecycle, no
// resident coordinator. The equalizer DSP survives in its own systemd
// unit; the coordinator re-adopts the running chain on the next launch.
QtObject {
  id: root

  readonly property var _backendBridge: typeof vbAudioBackend !== "undefined"
    ? vbAudioBackend : null

  property string serviceName: "audioSettingsBackend"
  property string buildHint: "The native Audio Settings backend is missing or incompatible. Run vb-update to install it."
  property string stoppedMessage: "The native Audio Settings backend stopped."

  property bool acceptingRequests: true

  readonly property bool ready: root._backendBridge ? root._backendBridge.ready : false
  readonly property bool starting: root._backendBridge ? root._backendBridge.starting : false
  readonly property bool stopping: root._backendBridge ? root._backendBridge.stopping : false
  readonly property bool failed: root._backendBridge ? root._backendBridge.failed : false
  readonly property string failure: root._backendBridge ? root._backendBridge.failure : ""
  readonly property string lastError: root._backendBridge ? root._backendBridge.lastError : ""
  readonly property bool available: root.ready || root.starting

  onReadyChanged: {
    if (!root.ready) root.observing = false
  }

  // Observation (coordinator `observe` capability): the descriptor
  // snapshot the GUI projects rows from. `nodes`/`links`/`devices`
  // are the backend's own JSON shapes; `defaultSinkName` /
  // `defaultSourceName` name the current defaults by node.name.
  property var observeNodes: []
  property var observeLinks: []
  property var observeDevices: []
  property string defaultSinkName: ""
  property string defaultSourceName: ""
  property bool observing: false

  signal event(var payload)
  signal observeChanged()
  signal graphChanged()

  property Connections bridgeEvents: Connections {
    target: root._backendBridge
    function onEvent(payload) { root._onBackendEvent(payload) }
  }

  Component.onCompleted: {
    if (root._backendBridge) root._backendBridge.acceptingRequests = root.acceptingRequests
  }
  onAcceptingRequestsChanged: {
    if (root._backendBridge) root._backendBridge.acceptingRequests = root.acceptingRequests
  }

  function startSession() {
    root.acceptingRequests = true
    if (!root._backendBridge) return
    root._backendBridge.acceptingRequests = true
    root._backendBridge.start()
  }

  function endSession() {
    if (!root._backendBridge) return
    root._backendBridge.stop("shutdown")
  }

  // Stop the backend outright (facade teardown / window close in the
  // plain-app lifecycle): the Service dies with its owner.
  function disconnectOnly() {
    if (!root._backendBridge) return
    root._backendBridge.stop("shutdown")
  }

  function request(command, args, onOk, onFail, onEvent, owner) {
    if (!root.acceptingRequests) return 0
    if (!root._backendBridge) return 0
    return root._backendBridge.request(command, args ?? {}, onOk, onFail, onEvent, owner)
  }

  function release(owner) {
    if (root._backendBridge) root._backendBridge.release(owner)
  }

  function withdraw(id) {
    return root._backendBridge ? root._backendBridge.withdraw(id) : false
  }

  function _adoptGraphEvent(payload) {
    const kind = String(payload.event ?? "")
    if (kind === "graphSnapshot") {
      root.observeNodes = Array.isArray(payload.nodes) ? payload.nodes : []
      root.observeLinks = Array.isArray(payload.links) ? payload.links : []
      root.observeDevices = Array.isArray(payload.devices) ? payload.devices : []
      root.defaultSinkName = String(payload.defaultSinkName ?? "")
      root.defaultSourceName = String(payload.defaultSourceName ?? "")
      root.observing = payload.ready === true
      root.observeChanged()
      root.graphChanged()
    } else if (kind === "nodeAdded" || kind === "nodeChanged") {
      root._observeNode(payload.node, kind === "nodeRemoved")
      root.graphChanged()
    } else if (kind === "nodeParams") {
      root._observeNodeParams(payload)
      root.graphChanged()
    } else if (kind === "nodeRemoved") {
      root._observeRemoveNode(payload.id)
      root.graphChanged()
    } else if (kind === "linkAdded" || kind === "linkChanged") {
      root._observeLink(payload.link, false)
      root.graphChanged()
    } else if (kind === "linkRemoved") {
      root._observeRemoveLink(payload.id)
      root.graphChanged()
    } else if (kind === "deviceAdded" || kind === "deviceChanged") {
      root._observeDevice(payload.device, false)
      root.graphChanged()
    } else if (kind === "deviceRemoved") {
      root._observeRemoveDevice(payload.id)
      root.graphChanged()
    }
  }

  function _observeNode(node, remove) {
    if (node === null || node === undefined || node.id === null || node.id === undefined)
      return
    const id = String(node.id)
    const current = root.observeNodes
    let index = -1
    for (let i = 0; i < current.length; i++) {
      const existing = current[i]
      if (existing !== null && existing !== undefined && String(existing.id) === id) {
        index = i
        break
      }
    }
    if (remove) {
      if (index < 0) return
      root.observeNodes = current.slice(0, index).concat(current.slice(index + 1))
    } else if (index >= 0) {
      // Replace in place. Removing and appending a changed node moves its row
      // to the end of the device list while the pointer is on it.
      const next = current.slice()
      next[index] = node
      root.observeNodes = next
    } else {
      root.observeNodes = current.concat([node])
    }
    root.observeChanged()
  }

  function _observeNodeParams(payload) {
    if (payload === null || payload === undefined)
      return
    const key = String(payload.id ?? "")
    if (key === "")
      return
    let found = false
    const next = root.observeNodes.map(function(node) {
      if (node === null || node === undefined || String(node.id) !== key)
        return node
      found = true
      const updated = Object.assign({}, node)
      if (typeof payload.volume === "number" && isFinite(payload.volume))
        updated.volume = payload.volume
      if (typeof payload.volumeKnown === "boolean")
        updated.volumeKnown = payload.volumeKnown
      else if (typeof payload.volume === "number" && isFinite(payload.volume))
        updated.volumeKnown = true
      if (typeof payload.muted === "boolean")
        updated.muted = payload.muted
      if (Array.isArray(payload.channelVolumes))
        updated.channelVolumes = payload.channelVolumes
      if (Array.isArray(payload.channelMap))
        updated.channelMap = payload.channelMap
      return updated
    })
    if (!found)
      return
    root.observeNodes = next
    root.observeChanged()
  }

  function _observeRemoveNode(id) {
    const key = String(id ?? "")
    if (key === "")
      return
    root.observeNodes = root.observeNodes.filter(n => String(n.id) !== key)
    root.observeChanged()
  }

  function _observeLink(link, remove) {
    if (link === null || link === undefined || link.id === null || link.id === undefined)
      return
    const id = String(link.id)
    const next = root.observeLinks.filter(l => String(l.id) !== id)
    if (!remove)
      next.push(link)
    root.observeLinks = next
    root.observeChanged()
  }

  function _observeRemoveLink(id) {
    const key = String(id ?? "")
    if (key === "")
      return
    root.observeLinks = root.observeLinks.filter(l => String(l.id) !== key)
    root.observeChanged()
  }

  function _observeDevice(device, remove) {
    if (device === null || device === undefined || device.id === null || device.id === undefined)
      return
    const id = String(device.id)
    const next = root.observeDevices.filter(d => String(d.id) !== id)
    if (!remove)
      next.push(device)
    root.observeDevices = next
    root.observeChanged()
  }

  function _observeRemoveDevice(id) {
    const key = String(id ?? "")
    if (key === "")
      return
    root.observeDevices = root.observeDevices.filter(d => String(d.id) !== key)
    root.observeChanged()
  }

  function _onBackendEvent(message) {
    if (message === null || typeof message !== "object")
      return
    if (message.event === "ready") {
      const caps = message.capabilities !== null && typeof message.capabilities === "object"
        ? message.capabilities : ({})
      root.observing = caps.observe !== 0
      root.event(message)
      return
    }
    if (message.event === "observe") {
      const snap = message.snapshot !== null && typeof message.snapshot === "object"
        ? message.snapshot : null
      if (snap !== null) {
        root.observeNodes = Array.isArray(snap.nodes) ? snap.nodes : []
        root.observeLinks = Array.isArray(snap.links) ? snap.links : []
        root.observeDevices = Array.isArray(snap.devices) ? snap.devices : []
        root.defaultSinkName = String(snap.defaultSinkName ?? "")
        root.defaultSourceName = String(snap.defaultSourceName ?? "")
        root.observing = true
        root.observeChanged()
        root.graphChanged()
      }
      root.event(message)
      return
    }
    if (typeof message.event === "string") {
      root._adoptGraphEvent(message)
      root.event(message)
      return
    }
  }
}
