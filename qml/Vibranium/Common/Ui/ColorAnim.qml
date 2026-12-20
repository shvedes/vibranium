pragma ComponentBehavior: Bound

// qmllint disable signal-handler-parameters
import QtQuick
import Vibranium.Common.Ui 1.0

// Standard color tween: Ui.fastMs. Drop-in for `Behavior on color`-style
// blocks; override pace per use via `ms:`.
//
// Imperative reuse should set `releaseTarget: false` and manage `target`
// itself; see Glide.qml for the full reuse discussion. The default `true`
// releases the target on stop, as before.
ColorAnimation {
  id: root

  // Pace-requested duration. Consumers set `ms:`, never `duration:`, so the
  // MotionPolicy gate below cannot be silently replaced by an override.
  property int ms: Ui.fastMs
  property bool releaseTarget: true

  // The same single motion gate the number tween carries; see Glide.qml for
  // why it has to be the duration and what an overriding consumer owes.
  duration: MotionPolicy.duration(root.ms)

  // No per-frame tick, and that is a fact about the type. See Glide.qml for
  // the full mechanism: neither NumberAnimation nor ColorAnimation exposes
  // `currentValue`, so there is no signal to hang a per-frame reading on and
  // no value to read.
  onStopped: if (root.releaseTarget) target = null
}
