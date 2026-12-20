pragma Singleton
pragma ComponentBehavior: Bound

import QtQml

// Standalone stand-in for the shell Audio service's read surface
// the mixer binds (volume policy + icon choices). The values
// mirror Audio.qml's rules over the daemon publication; the
// equalizer target/active facts the facade publishes into Audio
// in the shell live on the facade here instead (the coordinator
// owns EQ application, so nothing needs to publish them).
QtObject {
  id: root

  readonly property real maxVolume: 1.0
  readonly property real maxSourceVolume: 1.0
  readonly property real step: 0.05
  readonly property bool visualFeedback: true
  readonly property string equalizerTapName: "vibranium_eq"

  // The sink/source the rows compare against: descriptor nodes
  // from AudioNodes by coordinator default names.
  readonly property var sink: root._byName(AudioSettingsBackend.defaultSinkName)
  readonly property var source: root._byName(AudioSettingsBackend.defaultSourceName)

  signal equalizerOutputRequested(var node)

  function _byName(name) {
    const wanted = String(name ?? "")
    if (wanted === "")
      return null
    const list = AudioNodes.nodes ?? []
    for (let i = 0; i < list.length; i++) {
      if (String(list[i].name ?? "") === wanted)
        return list[i]
    }
    return null
  }

  function setDefaultSink(node) {
    if (node === null || node === undefined) return false
    const ref = String(node.ref ?? "")
    if (ref === "")
      return false
    AudioSettingsBackend.request("setDefault",
      { ref: ref, isSink: true }, function() {}, function() {})
    return true
  }

  // Mirrors DeviceIcons (the shell Audio service's canonical
  // rules): silent is muted or at/below SILENT_LEVEL; the icon is
  // the single tiered volume-max asset (volume-off when silent).
  function silentFor(volume, muted) {
    const v = Number(volume ?? 0)
    return muted === true || !isFinite(v) || v <= 0.01
  }

  function volumeIconFor(volume, muted) {
    return root.silentFor(volume, muted) ? "volume-off" : "volume-max"
  }

  function volumeDimTiersFor(volume, muted) {
    if (root.silentFor(volume, muted)) return 0
    const v = Number(volume ?? 0)
    if (v < 1 / 3) return 1
    if (v < 2 / 3) return 2
    return 3
  }
}
