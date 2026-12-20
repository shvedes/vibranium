pragma Singleton

import QtQml

// Standalone stand-in for the shell's AudioNodes tracker. The
// live PipeWire node graph (and with it the per-stream gain node
// the player's volume boost writes to) is a shell-side QS
// Pipewire fact; this process has no Pipewire QML host. The
// inert shape keeps VideoPlayback's gain path null-safe: it
// falls back to QAudioOutput's own clamped volume. Restoring
// the boost for the standalone app rides the audio
// coordinator, not a second graph tracker here.
QtObject {
  readonly property int rev: 0
  readonly property var nodes: []

  function observeSet(owner) { return null }
  function observe(owner, node) { return null }
  function release(handle) {}
}
