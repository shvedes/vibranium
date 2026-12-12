pragma ComponentBehavior: Bound

import QtQml
import Quickshell
import qs.common

// The Audio Settings native backend client (protocol 1). The backend owns
// the authoritative audio graph (PipeWire registry), device profiles and
// routes, stream routing, graph links, microphone monitoring, the persistent
// loopback route, and the whole equalizer lifecycle (state file, presets,
// filter-chain config, systemd user unit, smart-filter metadata and live
// parameters). This object stays a thin asynchronous adapter: the facade and
// controller keep presentation and interaction, and send intentions here.
//
// Lifetime is the facade's decision, not this object's: it starts lazily on
// first need (window open, equalizer activation, loopback enable) and stops
// only when neither the equalizer nor the loopback needs it. See
// native/apps/audio-settings/ARCHITECTURE.md.
NativeBackend {
  id: root

  readonly property string configuredPath: String(
    Quickshell.env("VIBRANIUM_AUDIO_SETTINGS_BACKEND") ?? "")
  readonly property string nativeRoot: {
    var configured = String(Quickshell.env("VIBRANIUM_NATIVE_ROOT") ?? "").replace(/\/+$/, "")
    if (configured !== "") return configured
    var home = String(Quickshell.env("HOME") ?? "").replace(/\/+$/, "")
    return home !== "" ? home + "/.local/lib/vibranium" : ""
  }
  readonly property string backendPath: root.configuredPath !== ""
    ? root.configuredPath
    : root.nativeRoot !== ""
      ? root.nativeRoot + "/current/bin/vb-audio-settings"
      : ""

  command: [root.backendPath]
  serviceName: "audioSettingsBackend"
  requiredProtocol: 1
  buildHint: "The native Audio Settings backend is missing or incompatible. Run vb-update to install it."
  stoppedMessage: "The native Audio Settings backend stopped."
  startupTimeout: 8000

  function startSession() {
    root.acceptingRequests = true
    root.start()
  }

  function endSession() {
    root.stop("shutdown")
  }
}
