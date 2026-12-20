pragma ComponentBehavior: Bound

// qmllint disable signal-handler-parameters
import QtQuick
import Quickshell
import qs.common
import qs.features.bar
import Vibranium.Common.Ui 1.0

// Night light indicator. shell.nightLight.enabled is the source of truth:
// the settings store converges wshift over its control socket on every write,
// and this module only binds to the key - so the icon flips instantly on
// click, from the settings menu, or from any script that toggles through
// --set-active. Click toggles, wheel steps the temperature; nothing else.
CollapsibleSlot {
  id: root

  readonly property bool vmUnavailable: Quickshell.env("CHASSIS_TYPE") === "vm"

  // Instant: a plain settings binding, no polling.
  readonly property bool active: Settings.value("shell.nightLight.enabled") === true

  // Hidden in a VM. User disable is handled one level up: a disabled id
  // never reaches the filtered layout, so this module is not instantiated
  // at all.
  readonly property bool shown: !root.vmUnavailable

  // Collapsible slot (see CollapsibleSlot.qml): zero width while hidden
  // so it leaves no gap.
  collapseShown: root.shown

  Icon {
    // Pinned to the trailing edge the box grows from (right-anchored zone):
    // the Icon item is slot-sized and paints its glyph centered inside, so
    // a flush-right anchor centers the glyph at rest and holds it
    // screen-fixed while the slot grows (left overflow is clipped).
    //
    // No opacity on the glyph: `active` is a boolean and the accent key
    // already carries it, so a fade would say the same state change twice.
    // Appearing is the slot's own slide.
    anchors.right: parent.right
    anchors.verticalCenter: parent.verticalCenter
    name: "night-light"
    colorKey: "foreground_0"
    accentKey: root.active ? "yellow" : ""
  }

  fillButtons: Qt.LeftButton | Qt.RightButton
  onClicked: mouse => {
    if (mouse.button === Qt.RightButton) return
    root._toggle()
  }

  WheelHandler {
    acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
    onWheel: event => {
      if (!root.active) return
      root._step(event.angleDelta.y > 0 ? 1 : -1)
    }
  }

  // The temperature the filter is on now: the manual value while the
  // schedule is off, or the profile that covers the current minute. The
  // clock ticks at minute precision, so a day/night boundary lands in the
  // tooltip without polling the daemon.
  function _clockMinutes(value) {
    const parts = String(value).split(":")
    return Number(parts[0]) * 60 + Number(parts[1])
  }

  readonly property int tipTemperature: {
    if (!Settings.nightLightSchedule) return Settings.nightLightTemperature
    const now = tipClock.date.getHours() * 60 + tipClock.date.getMinutes()
    const day = root._clockMinutes(Settings.nightLightDayStart)
    const night = root._clockMinutes(Settings.nightLightNightStart)
    const inDay = day <= night
      ? (now >= day && now < night)
      : (now >= day || now < night)
    return inDay ? Settings.nightLightDayTemperature : Settings.nightLightNightTemperature
  }

  SystemClock {
    id: tipClock

    precision: SystemClock.Minutes
  }

  barTipActive: root.shown && root.hovered
  barTipText: (root.active ? "Night Light active" : "Night Light suspended")
    + " - " + root.tipTemperature + " K"

  function _toggle() {
    // Optimistic flip - the pill and icon move on frame one; setOption
    // validates and writes the key, and the store's convergence pushes the
    // same state to the daemon (idempotent, so a repeated click is safe).
    Settings.setOption("shell.nightLight.enabled", !root.active)
  }

  // The wheel changes the stored temperature and leaves the daemon to the
  // store: one write, one packet, no child process per notch. The step is the
  // user's own step option, clamped to the daemon's Kelvin range.
  function _step(direction) {
    const step = Settings.nightLightStep
    const next = Math.max(1000, Math.min(20000, Settings.nightLightTemperature + direction * step))
    if (next === Settings.nightLightTemperature) return
    Settings.setOption("shell.nightLight.temperature", next)
  }
}
