pragma ComponentBehavior: Bound

// qmllint disable uncreatable-type signal-handler-parameters
import QtQuick
import Quickshell.Wayland
import qs.common

import Vibranium.Common.Ui 1.0

// The region and window targets share the snipping bar surface.
LayerSurface {
  id: picker

  signal chosen(string mode)
  // Window picked inside this surface, output-local logical rect.
  signal windowShot(real x, real y, real w, real h, string address)
  signal regionShot(real x, real y, real w, real h, var grab, int grabFrameW, int grabFrameH)
  signal failed(string reason)
  signal cancelled()

  readonly property var modes: ["region", "window", "screen"]
  readonly property var modeIcons: ({ region: "selection", window: "window", screen: "monitor" })
  property int focusIndex: 0

  // The active mode. Push-toggle semantics: exactly one mode is active at a
  // time, region is active right away on open, and activating a mode keeps
  // the bar in place rather than closing it.
  property string activeMode: "region"

  readonly property int barTopMargin: 12
  readonly property int barSpacing: 8
  readonly property int buttonShadowBlur: 8
  readonly property int buttonSize: 52
  readonly property int iconSize: Math.round(picker.buttonSize * 27 / 46)
  // The live offset, used in window mode. A transient IPC hide keeps
  // barEnabled true but must not reserve the bar's height.
  readonly property real liveBarRevealTop: DesktopLayoutState.barVisible
    && DesktopLayoutState.barPosition === "top" ? DesktopLayoutState.barHeight : 0
  // Region mode shows a frame frozen before the bar changed, so its chrome
  // keeps the offset from the freeze. Window mode is live and follows the bar.
  property real _frozenBarTop: 0
  readonly property real barRevealTop: picker.activeMode === "region"
    ? picker._frozenBarTop : picker.liveBarRevealTop
  readonly property real veilOpacity: 0.55
  readonly property int barWidth: picker.modes.length * picker.buttonSize
    + (picker.modes.length - 1) * picker.barSpacing
  readonly property int barHeight: picker.buttonSize

  // Window availability is the service's live projection, the same value
  // the native selector draws its rects from. An empty workspace and a
  // fullscreen window both leave nothing sensible to shoot; one window stays
  // selectable because a click still asks the user to pick it.
  readonly property var windowChoices: WindowChoices.windowChoices(picker.screen)
  readonly property string windowState: picker.windowChoices.state
  readonly property bool windowEnabled: picker.windowState === "select"

  onWindowStateChanged: {
    if (!picker.modeEnabledAt(picker.focusIndex)) {
      picker.focusIndex = picker._nextIndex(picker.focusIndex, 1)
    }
    // A mode that can no longer be shot cannot stay active.
    if (picker.activeMode === "window" && !picker.windowEnabled) {
      picker._setMode("region")
    }
  }

  // Whether this surface moves at all: MotionPolicy.enabled, the one
  // shared compositor-wide switch (Hyprland Appearance -> Animations), so
  // the hover fades read the same answer as the rest of the shell instead
  // of a local copy of the key. The gate is `=== true`, which fails
  // closed: a build without the setting, or a settings backend that has
  // not answered yet, reads as "no motion" rather than "all motion".
  readonly property bool animOn: MotionPolicy.enabled

  // The mapped surface stays transparent until the clean frame decodes.
  // Animations drive offsets initialized offscreen, so the first frame
  // cannot paint the bar at its resting position.
  property real _dim: 0
  property real _slide: 0
  // The first y binding must not animate in from zero; live bar visibility
  // changes after construction do.
  property bool _placed: false
  // The entrance belongs to the picker, not to one freeze: returning to
  // region recaptures its frame without replaying the bar's entrance.
  property bool _entranceStarted: false
  readonly property bool windowActive: picker.activeMode === "window"
  readonly property bool regionActive: region.frameReady && picker.activeMode === "region"
  // A return from window mode takes a fresh region freeze. The toolbar is
  // picker chrome, not desktop content, so hide it until that frame lands;
  // _slide keeps its landing value, so the entrance is not replayed.
  readonly property bool _refreezing: picker.activeMode === "region"
    && picker._entranceStarted && !region.frameReady

  function _startEntrance() {
    if (picker._entranceStarted) return
    picker._entranceStarted = true
    if (picker.animOn) entrance.start()
    else {
      picker._dim = picker.veilOpacity
      picker._slide = 1
    }
  }

  SequentialAnimation {
    id: entrance

    NumberAnimation {
      target: picker
      property: "_dim"
      from: 0
      to: picker.veilOpacity
      duration: MotionPolicy.duration(Ui.fastMs)
      easing.type: Easing.OutCubic
    }

    NumberAnimation {
      target: picker
      property: "_slide"
      from: 0
      to: 1
      duration: MotionPolicy.duration(Ui.slowMs)
      easing.type: Easing.OutCubic
    }
  }

  // Latch the freeze's bar offset before the mode edit lands, so a bar that
  // changed while the live window view was up does not make the frozen chrome
  // slide when region mode returns.
  function _setMode(mode) {
    if (mode === "region" && picker.activeMode !== "region")
      picker._frozenBarTop = picker.liveBarRevealTop
    picker.activeMode = mode
  }

  function _activate(i) {
    if (!picker._entranceStarted || !picker.modeEnabledAt(i)) return
    picker.focusIndex = i
    const mode = picker.modes[i]
    picker._setMode(mode)
    if (mode === "screen") picker.chosen("screen")
  }

  function _confirm() {
    if (picker.regionActive && picker.focusIndex === 0 && region.hasSelection) {
      region.acceptSelection()
    } else if (picker.windowActive && picker.modes[picker.focusIndex] === "window") {
      windows.chooseSelected()
    } else {
      picker._activate(picker.focusIndex)
    }
  }

  function modeName(mode) {
    if (mode === "region") return "Region capture"
    if (mode === "window") return "Window capture"
    return "Screen capture"
  }

  // Window is the only conditional mode: region and screen always have a
  // target, so they stay selectable.
  function modeEnabled(mode) {
    return mode !== "window" || picker.windowEnabled
  }

  function modeEnabledAt(index) {
    return picker.modeEnabled(picker.modes[index])
  }

  // The next selectable mode in `delta`'s direction. Region and screen are
  // always enabled, so the walk terminates even with window disabled.
  function _nextIndex(from, delta) {
    let i = from
    for (let step = 0; step < picker.modes.length; step++) {
      i = (i + delta + picker.modes.length) % picker.modes.length
      if (picker.modeEnabledAt(i)) return i
    }
    return from
  }

  function dismiss() {
    picker.visible = false
    entrance.stop()
    picker._dim = 0
    bar.visible = false
  }

  color: "transparent"
  surface: AnnotationActions.pickerLayerNamespace
  // Exclusive while the picker is mapped. The surface is created for one pick
  // and destroyed with it; the release branch keeps the grab from outliving a
  // close that arrives before the destroy.
  WlrLayershell.keyboardFocus: picker.visible
    ? WlrKeyboardFocus.Exclusive : WlrKeyboardFocus.None

  RegionSelection {
    id: region

    anchors.fill: parent
    visible: picker.visible
    screen: picker.screen
    devicePixelRatio: picker.devicePixelRatio
    immediate: true
    // Hold the still frame only in region mode: window mode is live.
    frameActive: picker.activeMode === "region"
    interactive: picker.regionActive
    keyboardSelection: false
    preserveFrame: true
    dimOpacity: picker._dim

    onFrameReadyChanged: {
      if (frameReady) picker._startEntrance()
    }
    onAccepted: (x, y, w, h) => picker.regionShot(x, y, w, h,
      region._grabResult, region.grabFrameW, region.grabFrameH)
    onCancelled: picker.cancelled()
    onFailed: reason => picker.failed(reason)
  }

  WindowSelection {
    id: windows

    anchors.fill: parent
    visible: picker.windowActive
    keyboardSelection: false
    cancelOnEmpty: false
    windows: picker.windowActive ? picker.windowChoices.rects : []
    onChosen: (x, y, w, h, address) => picker.windowShot(x, y, w, h, address)
    onCancelled: picker.cancelled()
  }

  Item {
    id: bar

    width: parent.width
    height: picker.barTopMargin + picker.barHeight + picker.buttonShadowBlur
    y: picker.barRevealTop
    Behavior on y {
      enabled: picker.animOn && picker._placed
      Glide { ms: Ui.slowMs }
    }
    clip: true
    visible: picker._slide > 0 && !picker._refreezing

    Row {
      width: picker.barWidth
      height: picker.barHeight
      anchors.horizontalCenter: parent.horizontalCenter
      y: -height - picker.buttonShadowBlur + picker._slide * bar.height
      spacing: picker.barSpacing

      Repeater {
        model: picker.modes

        delegate: Item {
          id: delegate

          required property string modelData
          required property int index

          property bool focused: picker.focusIndex === delegate.index
          readonly property bool available: picker.modeEnabled(delegate.modelData)
          readonly property bool active: picker.activeMode === delegate.modelData
          property color unfocusedBorder: Qt.tint(Ui.solid("background_1"),
            Ui.tint("foreground_1", delegate.available && pointer.containsMouse ? 0.7 : 0.27))
          Behavior on unfocusedBorder {
            enabled: picker.animOn && delegate.available
            ColorAnim {}
          }
          activeFocusOnTab: delegate.available

          Accessible.role: Accessible.CheckBox
          Accessible.checked: delegate.active
          Accessible.name: picker.modeName(delegate.modelData)
            + (delegate.available ? "" : ", unavailable")
          Accessible.onPressAction: {
            if (delegate.available) picker._activate(delegate.index)
          }

          width: picker.buttonSize
          height: picker.buttonSize

          SoftShadow {
            host: buttonFace
            blur: picker.buttonShadowBlur
            spread: 0
            color: "#55000000"
          }

          Rectangle {
            id: buttonFace

            anchors.fill: parent
            // Corners follow the compositor's decoration rounding, like every
            // other shell surface.
            radius: RoundingPolicy.radius
            color: Ui.solid("background_1")
            border.color: delegate.focused ? Ui.solid("accent") : delegate.unfocusedBorder
            border.width: 2
          }

          Icon {
            anchors.centerIn: parent
            name: picker.modeIcons[delegate.modelData]
            size: picker.iconSize
            colorKey: delegate.active ? "accent" : "foreground_0"
            opacity: delegate.available ? 1 : 0.4
            Behavior on opacity {
              enabled: picker.animOn
              NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
            }
          }

          MouseArea {
            id: pointer

            anchors.fill: parent
            acceptedButtons: Qt.LeftButton | Qt.RightButton
            hoverEnabled: true
            cursorShape: delegate.available ? Qt.PointingHandCursor : Qt.ForbiddenCursor
            onClicked: mouse => {
              if (mouse.button === Qt.RightButton) {
                picker.cancelled()
                return
              }
              picker._activate(delegate.index)
            }
          }
        }
      }
    }
  }

  Component.onCompleted: {
    picker._frozenBarTop = picker.liveBarRevealTop
    picker._placed = true
    WindowChoices.live = true
  }
  Component.onDestruction: WindowChoices.live = false

  FocusScope {
    anchors.fill: parent
    focus: picker.visible
    onVisibleChanged: {
      if (visible) forceActiveFocus()
    }
    onActiveFocusChanged: {
      if (!activeFocus) region.shiftDown = false
    }

    Keys.onPressed: event => {
      if (event.key === Qt.Key_Escape) {
        picker.cancelled()
        event.accepted = true
        return
      }
      if (event.key === Qt.Key_Shift && picker.regionActive) {
        region.shiftDown = true
        event.accepted = true
        return
      }
      if (picker.regionActive && region.dragMode !== "") {
        event.accepted = true
        return
      }
      switch (event.key) {
      case Qt.Key_Q:
        picker.cancelled()
        event.accepted = true
        return
      case Qt.Key_Return:
      case Qt.Key_Enter:
        picker._confirm()
        event.accepted = true
        return
      case Qt.Key_Space:
        if (picker.windowActive) picker._confirm()
        else picker._activate(picker.focusIndex)
        event.accepted = true
        return
      }
      if (picker.windowActive && picker.modes[picker.focusIndex] === "window"
        && windows.moveForKey(event.key)) {
        event.accepted = true
        return
      }
      const back = event.key === Qt.Key_Left
        || (event.key === Qt.Key_Backtab)
        || (event.key === Qt.Key_Tab && (event.modifiers & Qt.ShiftModifier))
      const fwd = event.key === Qt.Key_Right
        || (event.key === Qt.Key_Tab && !(event.modifiers & Qt.ShiftModifier))
      if (fwd) {
        picker.focusIndex = picker._nextIndex(picker.focusIndex, 1)
        event.accepted = true
      } else if (back) {
        picker.focusIndex = picker._nextIndex(picker.focusIndex, -1)
        event.accepted = true
      }
    }

    Keys.onReleased: event => {
      if (event.key === Qt.Key_Shift && region.shiftDown) {
        region.shiftDown = false
        event.accepted = true
      }
    }
  }

  MouseArea {
    anchors.fill: parent
    acceptedButtons: Qt.RightButton
    z: -1
    onClicked: picker.cancelled()
  }
}
