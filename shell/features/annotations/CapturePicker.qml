pragma ComponentBehavior: Bound

// qmllint disable uncreatable-type signal-handler-parameters
import QtQuick
import Quickshell.Wayland
import qs.common
import qs.services as Services

// Unified capture picker: one shortcut opens this modal overlay, three
// standalone icon buttons choose region, screen or window. No panel
// chrome - the buttons float centered over the dim veil, with the same
// hover language as the annotation toolbar. Keyboard: arrows/TAB move,
// Enter/Space picks, Esc/right-click backs out.
LayerSurface {
  id: picker

  signal chosen(string mode)
  signal cancelled()

  readonly property var modes: ["region", "screen", "window"]
  readonly property var modeIcons: ({ region: "selection", screen: "monitor", window: "window" })
  property int focusIndex: 0

  // Window availability is the service's live projection, the same value
  // the native selector draws its rects from. An empty workspace and a
  // fullscreen window both leave nothing sensible to shoot; one window stays
  // selectable because the selector still asks the user to pick it.
  readonly property string windowState: Services.Screenshots.windowChoices(picker.screen).state
  readonly property bool windowEnabled: picker.windowState === "select"

  onWindowStateChanged: {
    if (!picker.modeEnabledAt(picker.focusIndex)) {
      picker.focusIndex = picker._nextIndex(picker.focusIndex, 1)
    }
  }

  // Whether this surface moves at all: MotionPolicy.enabled, the one
  // shared compositor-wide switch (Hyprland Appearance -> Animations), so
  // the hover fades read the same answer as the rest of the shell instead
  // of a local copy of the key. The gate is `=== true`, which fails
  // closed: a build without the setting, or a settings backend that has
  // not answered yet, reads as "no motion" rather than "all motion".
  readonly property bool animOn: MotionPolicy.enabled

  function _activate(i) {
    if (!picker.modeEnabledAt(i)) return
    picker.focusIndex = i
    picker.chosen(picker.modes[i])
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
    veil.opacity = 0
    pickRow.visible = false
  }

   color: "transparent"
  surface: AnnotationActions.pickerLayerNamespace
  // Exclusive while the picker is mapped. The surface is created for one pick
  // and destroyed with it; the release branch keeps the grab from outliving a
  // close that arrives before the destroy.
  WlrLayershell.keyboardFocus: picker.visible
    ? WlrKeyboardFocus.Exclusive : WlrKeyboardFocus.None

  Rectangle {
    id: veil

    anchors.fill: parent
    color: "#000000"
    opacity: 0.55
  }

  Row {
    id: pickRow

        anchors.centerIn: parent
        spacing: 24

    Repeater {
      model: picker.modes

      delegate: Item {
        id: delegate

        required property string modelData
        required property int index

        property bool hovered: false
        property bool focused: picker.focusIndex === delegate.index
        readonly property bool available: picker.modeEnabled(delegate.modelData)
        enabled: delegate.available
        opacity: delegate.available ? 1 : 0.4
        Behavior on opacity {
          enabled: picker.animOn
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }
        activeFocusOnTab: delegate.available

        Accessible.role: Accessible.Button
        Accessible.name: picker.modeName(delegate.modelData)
          + (delegate.available ? "" : ", unavailable")
        Accessible.onPressAction: {
          if (delegate.available) picker._activate(delegate.index)
        }

        width: 112
        height: 112

        Rectangle {
          anchors.fill: parent
          // Corners follow the compositor's decoration rounding, like every
          // other shell surface.
          radius: RoundingPolicy.radius
          color: Ui.solid("background_1")
          border.color: delegate.focused ? Ui.solid("accent")
            : Ui.tint("foreground_1", delegate.available && delegate.hovered ? 0.7 : 0.35)
          border.width: delegate.focused ? 2 : 1
          Behavior on border.color {
            enabled: picker.animOn
            ColorAnim {}
          }
        }

        Icon {
          anchors.centerIn: parent
          name: picker.modeIcons[delegate.modelData]
          size: 56
        }

        HoverHandler {
          id: pickerHover
          onHoveredChanged: delegate.hovered = pickerHover.hovered
        }

        MouseArea {
          anchors.fill: parent
          acceptedButtons: Qt.LeftButton | Qt.RightButton
          hoverEnabled: true
          cursorShape: Qt.PointingHandCursor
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

  FocusScope {
    anchors.fill: parent
    focus: picker.visible
    onVisibleChanged: {
      if (visible) forceActiveFocus()
    }

    Keys.onEscapePressed: event => {
      picker.cancelled()
      event.accepted = true
    }
    Keys.onReturnPressed: event => {
      picker._activate(picker.focusIndex)
      event.accepted = true
    }
    Keys.onEnterPressed: event => {
      picker._activate(picker.focusIndex)
      event.accepted = true
    }
    Keys.onSpacePressed: event => {
      picker._activate(picker.focusIndex)
      event.accepted = true
    }
    Keys.onPressed: event => {
      // `q` is the keyboard-first exit alongside Escape, so the picker can be
      // dismissed without reaching for the top-left corner.
      if (event.key === Qt.Key_Q) {
        picker.cancelled()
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
  }

  MouseArea {
    anchors.fill: parent
    acceptedButtons: Qt.RightButton
    z: -1
    onClicked: picker.cancelled()
  }
}
