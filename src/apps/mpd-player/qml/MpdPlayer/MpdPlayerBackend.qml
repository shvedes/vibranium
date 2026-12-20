pragma Singleton
pragma ComponentBehavior: Bound

import QtQml

// The MPD Player's native backend client (protocol 1). The backend owns the
// MPD connections, the artwork cache and lyrics resolution. Since the
// single-process refactor the Service runs in-process on a dedicated worker
// thread; this object keeps the same asynchronous request/event surface the
// shared NativeBackend transport exposed. Unsolicited backend events arrive
// on `event`: `changed` carries a full snapshot, `message` carries one
// client-to-client MPD message.
QtObject {
  id: root

  readonly property var _backendBridge: typeof vbMpdBackend !== "undefined"
    ? vbMpdBackend : null

  property bool acceptingRequests: true
  property string cancelReadCommand: "cancelRead"
  property string cancelOperationCommand: ""

  readonly property bool ready: root._backendBridge ? root._backendBridge.ready : false
  readonly property bool starting: root._backendBridge ? root._backendBridge.starting : false
  readonly property bool stopping: root._backendBridge ? root._backendBridge.stopping : false
  readonly property bool failed: root._backendBridge ? root._backendBridge.failed : false
  readonly property string failure: root._backendBridge ? root._backendBridge.failure : ""
  readonly property string lastError: root._backendBridge ? root._backendBridge.lastError : ""
  readonly property bool available: root.ready || root.starting

  signal event(var payload)

  property Connections bridgeEvents: Connections {
    target: root._backendBridge
    function onEvent(payload) { root.event(payload) }
  }

  function _syncBridge() {
    if (!root._backendBridge) return
    root._backendBridge.acceptingRequests = root.acceptingRequests
    root._backendBridge.cancelReadCommand = root.cancelReadCommand
    root._backendBridge.cancelOperationCommand = root.cancelOperationCommand
  }

  Component.onCompleted: root._syncBridge()
  onAcceptingRequestsChanged: root._syncBridge()

  function start() {
    if (!root._backendBridge) return
    root._syncBridge()
    root._backendBridge.start()
  }

  function stop(shutdownCommand) {
    if (!root._backendBridge) return
    root._backendBridge.stop(shutdownCommand ?? "")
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

  signal snapshotChanged(var snapshot, var subsystems)
  signal mpdMessage(string channel, string text)
  // Library index status (`library` event): {ready, building, revision,
  // songs, albums, artists, genres, buildMs, error?}. A new `revision`
  // means the index was rebuilt; library views refresh from it.
  signal libraryChanged(var status)

  property Connections events: Connections {
    target: root
    function onEvent(payload) {
      if (payload === null || payload === undefined) return
      if (payload.event === "changed")
        root.snapshotChanged(payload.snapshot ?? ({}), payload.subsystems ?? [])
      else if (payload.event === "message")
        root.mpdMessage(String(payload.channel ?? ""), String(payload.text ?? ""))
      else if (payload.event === "library")
        root.libraryChanged(payload)
    }
  }

  function requestOwned(command, args, onOk, onFail, owner) {
    return root.request(command, args, onOk, onFail, undefined, owner)
  }

  function releaseOwner(owner) {
    root.release(owner)
  }

  function startSession() {
    root.acceptingRequests = true
    root.start()
  }

  function endSession() {
    root.acceptingRequests = false
    root.stop("shutdown")
  }

  // Connection and preference block. Empty host/port/password/timeout
  // mean auto: the backend resolves env, then mpd.conf, then builtins, and
  // never overrides a value the user typed here.
  function configure(settings, onOk, onFail) {
    if (!root.acceptingRequests) return
    root.request("configure", {
      host: settings.host ?? "",
      port: Math.round(Number(settings.port) || 0),
      socketPath: settings.socketPath ?? "",
      password: settings.password ?? "",
      timeoutMs: Math.round(Number(settings.timeoutMs) || 0),
      musicDirectory: settings.musicDirectory ?? "",
      lyricsSource: settings.lyricsSource ?? "embedded-first",
      artworkMode: settings.artworkMode ?? "mpd-first",
      artistBanners: settings.artistBanners === true,
      fanartApiKey: settings.fanartApiKey ?? ""
    }, onOk, onFail)
  }

  function disconnect() {
    if (!root.acceptingRequests) return
    root.request("disconnect", {})
  }

  // Force an immediate reconnect with the current config. Unlike
  // configure, this bypasses the same-connection short-circuit that
  // leaves a backing-off retry untouched.
  function forceReconnect(onOk, onFail) {
    if (!root.acceptingRequests) return
    root.request("reconnect", {}, onOk, onFail)
  }

  function reconnect(settings) {
    root.forceReconnect()
  }
}
