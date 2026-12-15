pragma ComponentBehavior: Bound

import QtQml
import Quickshell
import qs.common

// The MPD Player's native backend client (protocol 1). The backend owns the
// MPD connections, the artwork cache and lyrics resolution; this object is
// a thin asynchronous adapter over the shared NativeBackend transport, the
// same shape as MediaPlayerBackend. Unsolicited backend events arrive on
// the inherited `event` signal: `changed` carries a full snapshot,
// `message` carries one client-to-client MPD message.
NativeBackend {
  id: root

  readonly property string configuredPath: String(
    Quickshell.env("VIBRANIUM_MPD_PLAYER_BACKEND") ?? "")
  readonly property string nativeRoot: {
    var configured = String(Quickshell.env("VIBRANIUM_NATIVE_ROOT") ?? "").replace(/\/+$/, "")
    if (configured !== "") return configured
    var home = String(Quickshell.env("HOME") ?? "").replace(/\/+$/, "")
    return home !== "" ? home + "/.local/lib/vibranium" : ""
  }
  readonly property string backendPath: root.configuredPath !== ""
    ? root.configuredPath
    : root.nativeRoot !== ""
      ? root.nativeRoot + "/current/bin/vb-mpd-player"
      : ""

  // Backend-side supersession: release(owner) sends cancelRead when a
  // queued replacement-keyed operation is withdrawn (shared contract).
  cancelReadCommand: "cancelRead"

  command: [root.backendPath]
  serviceName: "mpdPlayer"
  requiredProtocol: 1
  buildHint: "The native MPD Player backend is missing or incompatible. Run vb-update to install it."
  stoppedMessage: "The MPD Player backend stopped."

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
  // configure(), this bypasses the same-connection short-circuit that
  // leaves a backing-off retry untouched.
  function forceReconnect(onOk, onFail) {
    if (!root.acceptingRequests) return
    root.request("reconnect", {}, onOk, onFail)
  }

  function reconnect(settings) {
    root.forceReconnect()
  }
}
