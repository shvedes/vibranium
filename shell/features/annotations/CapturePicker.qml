pragma ComponentBehavior: Bound

// qmllint disable uncreatable-type signal-handler-parameters
import QtQuick
import Quickshell.Wayland
import qs.common

import Vibranium.Common.Ui 1.0

// The region and window targets share the snipping bar surface.
LayerSurface {
  id: picker

  // Every shot carries the PNG data URL cut from the one frozen frame, so
  // the delivery tool never has to capture or crop again.
  signal chosen(string mode, string png)
  // Window picked inside this surface, output-local logical rect.
  signal windowShot(real x, real y, real w, real h, string address, string png)
  signal regionShot(real x, real y, real w, real h, var grab, int grabFrameW, int grabFrameH, string png)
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
  // The live offset, read once when the picker opens. A transient IPC hide
  // keeps barEnabled true but must not reserve the bar's height.
  readonly property real liveBarRevealTop: DesktopLayoutState.barVisible
    && DesktopLayoutState.barPosition === "top" ? DesktopLayoutState.barHeight : 0
  // One frozen frame feeds every mode, so the chrome keeps the bar offset
  // latched at open rather than following a bar change outside the frame.
  property real _frozenBarTop: 0
  readonly property real barRevealTop: picker._frozenBarTop
  readonly property real veilOpacity: 0.55
  readonly property int barWidth: picker.modes.length * picker.buttonSize
    + (picker.modes.length - 1) * picker.barSpacing
  readonly property int barHeight: picker.buttonSize

  // Window availability is the service's live projection until the frozen
  // frame lands; the projection is then held with the frame so the outlines
  // and the pixels they outline come from the same moment. An empty
  // workspace and a fullscreen window both leave nothing sensible to shoot;
  // one window stays selectable because a click still asks the user to pick
  // it.
  property var _frozenWindowChoices: null
  readonly property var windowChoices: picker._frozenWindowChoices !== null
    ? picker._frozenWindowChoices : WindowChoices.windowChoices(picker.screen)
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
  // The entrance belongs to the picker, not to one mode switch: the clean
  // frame is held for the whole visit, so switching modes never replays it.
  property bool _entranceStarted: false
  readonly property bool windowActive: picker.activeMode === "window"
  readonly property bool regionActive: regionSelection.frameReady && picker.activeMode === "region"
  // True from the accept until the cropped PNG leaves the export canvas.
  property bool _exporting: false
  property int _exportToken: 0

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

  function _setMode(mode) {
    picker.activeMode = mode
  }

  function _activate(i) {
    if (picker._exporting || !picker._entranceStarted || !picker.modeEnabledAt(i)) return
    picker.focusIndex = i
    const mode = picker.modes[i]
    picker._setMode(mode)
    if (mode === "screen") picker._emitScreen()
  }

  function _confirm() {
    if (picker._exporting) return
    if (picker.regionActive && picker.focusIndex === 0 && regionSelection.hasSelection) {
      regionSelection.acceptSelection()
    } else if (picker.windowActive && picker.modes[picker.focusIndex] === "window") {
      windows.chooseSelected()
    } else {
      picker._activate(picker.focusIndex)
    }
  }

  // Crop one frame-pixel rect out of the frozen frame and hand the PNG data
  // URL to `done` while the surface is still mapped and the frame alive.
  function _beginExport(rect, done) {
    if (picker._exporting) return
    const rawW = Number(rect.w)
    const rawH = Number(rect.h)
    if (!(rawW > 0 && rawH > 0) || regionSelection.frameImage === null
      || regionSelection.frameImage.status !== Image.Ready) {
      picker.failed("region crop export failed")
      return
    }
    const crop = regionSelection.clampFrameRect(rect)
    if (!(crop.w > 0 && crop.h > 0)) {
      picker.failed("region crop export failed")
      return
    }
    picker._exporting = true
    const token = ++picker._exportToken
    exportTimer.restart()
    exportCanvas.render(crop, data => {
      if (token !== picker._exportToken) return
      exportTimer.stop()
      picker._exporting = false
      const png = data === undefined || data === null ? "" : String(data)
      if (!png.startsWith("data:image/png;base64,")) {
        picker.failed("region crop export failed")
        return
      }
      if (typeof done === "function") done(png)
    })
  }

  function _acceptRegion(x, y, w, h) {
    if (picker._exporting) return
    picker._beginExport({ x: x, y: y, w: w, h: h }, png => {
      picker.regionShot(x, y, w, h, regionSelection._grabResult,
        regionSelection.grabFrameW, regionSelection.grabFrameH, png)
    })
  }

  function _acceptWindow(x, y, w, h, address) {
    if (picker._exporting) return
    const rect = regionSelection.frameRectFor(x, y, w, h)
    picker._beginExport(rect, png => {
      picker.windowShot(x, y, w, h, address, png)
    })
  }

  function _emitScreen() {
    if (picker._exporting) return
    const w = regionSelection.framePixelW
    const h = regionSelection.framePixelH
    picker._beginExport({ x: 0, y: 0, w: w, h: h }, png => {
      picker.chosen("screen", png)
    })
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
    exportTimer.stop()
    picker._exporting = false
    picker._exportToken++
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
    id: regionSelection

    anchors.fill: parent
    visible: picker.visible
    screen: picker.screen
    devicePixelRatio: picker.devicePixelRatio
    immediate: true
    // Hold the still frame for every mode: window and screen crop the same
    // clean frame the region target selects from.
    frameActive: true
    interactive: picker.regionActive
    keyboardSelection: false
    preserveFrame: true
    dimOpacity: picker._dim

    onFrameReadyChanged: {
      if (!frameReady) return
      if (picker._frozenWindowChoices === null)
        picker._frozenWindowChoices = WindowChoices.windowChoices(picker.screen)
      picker._startEntrance()
    }
    onAccepted: (x, y, w, h) => picker._acceptRegion(x, y, w, h)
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
    onChosen: (x, y, w, h, address) => picker._acceptWindow(x, y, w, h, address)
    onCancelled: picker.cancelled()
  }

  // The picker's crop export. It paints while the surface is still mapped,
  // then serializes the exact crop as a PNG data URL for the delivery tool.
  Canvas {
    id: exportCanvas

    property var pendingJob: null

    x: 0
    y: 0
    z: -10
    width: 1
    height: 1
    visible: true
    opacity: 0
    contextType: "2d"
    renderStrategy: Canvas.Immediate

    function render(rect, done) {
      const w = Math.max(1, Math.round(Number(rect.w) || 0))
      const h = Math.max(1, Math.round(Number(rect.h) || 0))
      const x = Math.max(0, Math.round(Number(rect.x) || 0))
      const y = Math.max(0, Math.round(Number(rect.y) || 0))
      // The rect is in frame pixels, but the Canvas backing (and therefore
      // toDataURL) is sized in the picker window's DPR-scaled item size.
      // Sizing the item in frame pixels inflates the export by the window DPR
      // and leaves the drawn crop pinned to the top-left. Size the item in
      // logical pixels so the backing equals the requested crop exactly.
      const dpr = Math.max(0.01, Number(regionSelection.reportedDpr) || 1)
      exportCanvas.pendingJob = { x: x, y: y, w: w, h: h, done: done }
      exportCanvas.width = w / dpr
      exportCanvas.height = h / dpr
      exportCanvas.canvasSize = Qt.size(w, h)
      exportCanvas.requestPaint()
    }

    onPaint: {
      const job = exportCanvas.pendingJob
      if (job === null) return
      exportCanvas.pendingJob = null
      let data = ""
      const ctx = exportCanvas.getContext("2d")
      const image = regionSelection.frameImage
      if (ctx !== null && image !== null && image.status === Image.Ready) {
        try {
          ctx.setTransform(1, 0, 0, 1, 0, 0)
          ctx.clearRect(0, 0, job.w, job.h)
          ctx.drawImage(image, job.x, job.y, job.w, job.h, 0, 0, job.w, job.h)
          data = String(exportCanvas.toDataURL("image/png"))
        } catch (e) {
          data = ""
        }
      }
      Qt.callLater(() => {
        if (typeof job.done === "function") job.done(data)
      })
    }
  }

  Timer {
    id: exportTimer

    interval: 5000
    repeat: false
    onTriggered: {
      if (!picker._exporting) return
      picker._exporting = false
      picker._exportToken++
      exportCanvas.pendingJob = null
      picker.failed("region crop export timed out")
    }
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
    visible: picker._slide > 0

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
            cursorShape: delegate.available ? Qt.ArrowCursor : Qt.ForbiddenCursor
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
      if (!activeFocus) regionSelection.shiftDown = false
    }

    Keys.onPressed: event => {
      if (event.key === Qt.Key_Escape) {
        picker.cancelled()
        event.accepted = true
        return
      }
      if (event.key === Qt.Key_Shift && picker.regionActive) {
        regionSelection.shiftDown = true
        event.accepted = true
        return
      }
      if (picker.regionActive && regionSelection.dragMode !== "") {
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
      if (event.key === Qt.Key_Shift && regionSelection.shiftDown) {
        regionSelection.shiftDown = false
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
