pragma ComponentBehavior: Bound

// qmllint disable uncreatable-type signal-handler-parameters
import QtQuick
import Quickshell.Wayland
import qs.common
import qs.services as Services

// Native window selector: a fullscreen dim layer over one output and a
// window-shaped hole under the selected window. Click a window (or press
// Enter/Space) to pick it; Tab / Shift+Tab, the arrows and J/I/K/L move the
// selection; moving the pointer over a window selects it; Esc / q /
// right-click backs out. Window rects come from the service's live projection
// (Screenshots.windowChoices, fed by Hyprland's native IPC and filtered to
// mapped windows on this output's active workspace).
//
// The hole is the actual compositor pixels of the selected window - the
// preview of what will be captured - while every other window is dimmed
// harder than the backdrop. The selected window carries an accent outline
// and the rest a muted one, both using the compositor's own border size.
//
// The selector opens with the topmost window selected and always keeps one
// selected while a window exists. The keyboard, a click, or pointer movement
// changes the selection; the picker does not touch the compositor's real
// focus.
//
// Emitted rect is window-logical output-local, exactly the shape the
// region path already cuts with; the caller clamps it onto frame pixels.
LayerSurface {
  id: picker

  signal chosen(real x, real y, real w, real h)
  signal cancelled()

  // Selection outline thickness: the compositor's border size, with a
  // hairline floor so a border_size of 0 still leaves a marker. The capture
  // rect's own border expansion belongs to the service projection.
  readonly property int borderWidth: {
    const n = Number(HyprlandSettings.value("hypr.general.border_size"))
    return Math.max(1, isFinite(n) ? Math.round(n) : 0)
  }

  // Two dim levels: a light backdrop for the desktop, and one extra layer on
  // every window that is not the target. The gap between them is the contrast
  // the selector reads by, so neither has to be aggressive on its own.
  readonly property real backdropDim: 0.35
  readonly property real unfocusedDim: 0.30

  // The service's live projection is the only reader of the toplevel model.
  // The capture picker gates its window mode on the same projection, so the
  // selector can never list a set the mode was not enabled for.
  readonly property var windows: Services.Screenshots.windowChoices(picker.screen).rects

  // Index of the window under a point, topmost last, or -1. Used for clicks
  // and pointer-driven selection.
  function _windowIndexAt(px, py) {
    const list = picker.windows
    for (let i = list.length - 1; i >= 0; i--) {
      const w = list[i]
      if (px >= w.x && px < w.x + w.w && py >= w.y && py < w.y + w.h) return i
    }
    return -1
  }

  // Which window the keyboard would pick right now, and its rect. The veil
  // below leaves this rect uncovered, so the selected window is shown at
  // full brightness by the compositor itself.
  //
  // The address is the selection identity: the projection is rebuilt while
  // the selector is open, and a stored index would silently point at a
  // neighbour when a window closes or reorders. An address that no longer
  // resolves falls back to the topmost window, never to a neighbour by index.
  property string selectedAddress: ""
  readonly property int selectedIndex: picker._indexOfAddress(picker.selectedAddress)
  readonly property var selected: picker.selectedIndex >= 0
    ? picker.windows[picker.selectedIndex] : null

  function _indexOfAddress(address) {
    if (address === "") return -1
    const list = picker.windows
    for (let i = 0; i < list.length; i++) {
      if (String(list[i].address) === address) return i
    }
    return -1
  }

  function _selectIndex(i) {
    const list = picker.windows
    if (list.length === 0) {
      picker.selectedAddress = ""
      return
    }
    const at = i >= 0 && i < list.length ? i : list.length - 1
    picker.selectedAddress = String(list[at].address)
  }

  function _ensureSelection() {
    if (picker.selectedIndex >= 0 || picker.windows.length === 0) return
    picker._selectIndex(picker.windows.length - 1)
  }

  // A selector with no windows cannot do anything. Once it has held a set,
  // an empty projection is a cancel rather than a dim layer with no target;
  // the first empty read is the projection still loading, not that state.
  property bool _hadWindows: false

  onWindowsChanged: {
    if (picker.windows.length > 0) {
      picker._hadWindows = true
      picker._ensureSelection()
    } else if (picker._hadWindows) {
      picker.cancelled()
    }
  }

  Component.onCompleted: picker._ensureSelection()

  readonly property real holeX: picker.selected !== null ? picker.selected.x : 0
  readonly property real holeY: picker.selected !== null ? picker.selected.y : 0
  readonly property real holeW: picker.selected !== null ? picker.selected.w : 0
  readonly property real holeH: picker.selected !== null ? picker.selected.h : 0

  function _choose(w) {
    if (w === null || w === undefined) return
    picker.chosen(w.x, w.y, w.w, w.h)
  }

  function _chooseAt(px, py) {
    const list = picker.windows
    const i = picker._windowIndexAt(px, py)
    picker._choose(i >= 0 ? list[i] : null)
  }

  function _chooseSelected() {
    picker._choose(picker.selected)
  }

  function dismiss() {
    picker.visible = false
    picker.cancelled()
  }

  // Selection-switch crossfade. `_fadeFrom` is the rect the hole is coming
  // from; `_fade` runs 0 -> 1 while the canvas trades erase strength between
  // it and the live selected rect, so one window dims exactly as the other
  // clears instead of swapping in a frame.
  property var _fadeFrom: null
  property real _fade: 1
  property string _lastAddress: ""

  onSelectedIndexChanged: picker._beginSelectionFade()

  function _beginSelectionFade() {
    // Resolve the previous address against the current model so the fade
    // starts from where that window is now, not from a stale rect or from
    // whatever window inherited its old index.
    const old = picker._indexOfAddress(picker._lastAddress)
    picker._fadeFrom = old >= 0 ? picker.windows[old] : null
    picker._lastAddress = picker.selectedAddress
    picker._fade = 0
    selectionFade.restart()
  }

  // Tab / Shift+Tab. A missing selection enters from the end the step is
  // moving away from, and the walk wraps.
  function _moveStep(delta) {
    const list = picker.windows
    if (list.length === 0) return
    let i = picker.selectedIndex
    if (i < 0 || i >= list.length) i = delta > 0 ? -1 : 0
    picker._selectIndex((i + delta + list.length) % list.length)
  }

  // Arrow keys and IJKL: the nearest window whose centre lies in the pressed
  // half plane, biased toward the same row (left/right) or column (up/down).
  // J/L are left/right and I/K up/down, matching the compositor's focus
  // cluster. With nothing selected, enter at the edge the key points from.
  function _center(w) {
    return { x: w.x + w.w / 2, y: w.y + w.h / 2 }
  }

  function _moveSpatial(dx, dy) {
    const list = picker.windows
    if (list.length === 0) return
    if (picker.selectedIndex < 0 || picker.selectedIndex >= list.length) {
      let edge = 0
      for (let i = 1; i < list.length; i++) {
        const a = picker._center(list[i])
        const b = picker._center(list[edge])
        if (dx < 0 ? a.x < b.x : dx > 0 ? a.x > b.x
          : dy < 0 ? a.y < b.y : a.y > b.y) edge = i
      }
      picker._selectIndex(edge)
      return
    }
    const cur = picker._center(list[picker.selectedIndex])
    let best = -1
    let bestScore = Infinity
    for (let i = 0; i < list.length; i++) {
      if (i === picker.selectedIndex) continue
      const p = picker._center(list[i])
      const vx = p.x - cur.x
      const vy = p.y - cur.y
      const along = dx !== 0 ? vx * dx : vy * dy
      if (along <= 0) continue
      const across = dx !== 0 ? Math.abs(vy) : Math.abs(vx)
      const score = along + across * 2
      if (score < bestScore) {
        bestScore = score
        best = i
      }
    }
    if (best >= 0) picker._selectIndex(best)
  }

  color: "transparent"
  surface: AnnotationActions.windowLayerNamespace
  WlrLayershell.keyboardFocus: picker.visible ? WlrKeyboardFocus.Exclusive : WlrKeyboardFocus.None

  NumberAnimation {
    id: selectionFade

    target: picker
    property: "_fade"
    from: 0
    to: 1
    duration: MotionPolicy.duration(Ui.fastMs)
    easing.type: Easing.OutCubic
  }

  // Dim everything except the selected window's rect. The hole is cut out of
  // the veil rather than covered by a copy, so what shows through is the
  // compositor's own pixels; it carries the same corner radius as the window
  // border, read from Hyprland's decoration rounding. The backdrop is light
  // on purpose: the winnowing is done by the per-window dim below, so the
  // selected window reads against its neighbours rather than the desktop.
  //
  // Always mapped so a selection switch can crossfade. The old hole's erase
  // alpha is (1 - fade) and the new hole's is fade, which dims one window
  // while clearing the other inside the same paint.
  Canvas {
    id: holeVeil

    anchors.fill: parent

    property real cutX: picker.holeX
    property real cutY: picker.holeY
    property real cutW: picker.holeW
    property real cutH: picker.holeH
    property real cutRadius: RoundingPolicy.radius
    property real cutFade: picker._fade
    property var cutFrom: picker._fadeFrom

    // One repaint per change tick: the hole rect, its fade and its source
    // rect all move together when the selection switches, so a single
    // requestPaint() on the fade edge picks up the whole new state. Width and
    // height still repaint on resize because nothing else drives them.
    onCutFadeChanged: requestPaint()
    onWidthChanged: requestPaint()
    onHeightChanged: requestPaint()

    onPaint: {
      const ctx = getContext("2d")
      ctx.clearRect(0, 0, width, height)
      ctx.globalCompositeOperation = "source-over"
      ctx.globalAlpha = 1
      ctx.fillStyle = Qt.rgba(0, 0, 0, picker.backdropDim)
      ctx.fillRect(0, 0, width, height)

      // -out erases the rounded window shapes; what is left is the veil with
      // window-shaped holes. The erase must be fully opaque at its target or
      // it only thins the veil instead of clearing it, so the fade lives in
      // globalAlpha and reaches 1 for whichever hole is current.
      const fade = Math.max(0, Math.min(1, cutFade))
      ctx.globalCompositeOperation = "destination-out"
      ctx.fillStyle = "#000000"
      const from = cutFrom
      if (fade < 1 && from !== null) {
        ctx.globalAlpha = 1 - fade
        ctx.beginPath()
        holeVeil._roundedRect(ctx, from.x, from.y, from.w, from.h, cutRadius)
        ctx.fill()
      }
      if (fade > 0 && picker.selected !== null) {
        ctx.globalAlpha = fade
        ctx.beginPath()
        holeVeil._roundedRect(ctx, cutX, cutY, cutW, cutH, cutRadius)
        ctx.fill()
      }
      ctx.globalAlpha = 1
      ctx.globalCompositeOperation = "source-over"
    }

    function _roundedRect(ctx, x, y, w, h, radius) {
      const r = Math.max(0, Math.min(radius, w / 2, h / 2))
      ctx.moveTo(x + r, y)
      ctx.lineTo(x + w - r, y)
      ctx.arcTo(x + w, y, x + w, y + r, r)
      ctx.lineTo(x + w, y + h - r)
      ctx.arcTo(x + w, y + h, x + w - r, y + h, r)
      ctx.lineTo(x + r, y + h)
      ctx.arcTo(x, y + h, x, y + h - r, r)
      ctx.lineTo(x, y + r)
      ctx.arcTo(x, y, x + r, y, r)
      ctx.closePath()
    }
  }

  Repeater {
    model: picker.windows

    delegate: Rectangle {
      id: cell

      required property var modelData
      required property int index

      readonly property bool selected: picker.selectedIndex === cell.index

      x: cell.modelData.x
      y: cell.modelData.y
      width: cell.modelData.w
      height: cell.modelData.h

      // The selected cell is a hole in the veil, so its pixels are the
      // compositor's own and must not be tinted. Every other window gets an
      // extra layer of dim on top of the backdrop, and the border marks the
      // target in accent while the others take the muted foreground.
      color: cell.selected ? "transparent" : Qt.rgba(0, 0, 0, picker.unfocusedDim)
      border.color: cell.selected ? Ui.solid("accent") : Ui.tint("foreground_1", 0.12)
      border.width: picker.borderWidth
      Behavior on color { ColorAnim {} }
      Behavior on border.color { ColorAnim {} }
      radius: Math.min(RoundingPolicy.radius, Math.min(cell.width, cell.height) / 2)
    }
  }

  // One fullscreen input catcher; hit-testing reads the same rect list the
  // cells are drawn from, so click and outline can never disagree. Moving the
  // pointer selects the window under it; a click chooses it. Selection follows
  // movement rather than entry, so a stationary pointer cannot undo a
  // keyboard move.
  MouseArea {
    anchors.fill: parent
    hoverEnabled: true
    acceptedButtons: Qt.LeftButton | Qt.RightButton
    cursorShape: Qt.PointingHandCursor

    onPositionChanged: mouse => {
      const i = picker._windowIndexAt(mouse.x, mouse.y)
      if (i >= 0) picker._selectIndex(i)
    }

    onClicked: mouse => {
      if (mouse.button === Qt.RightButton) {
        picker.cancelled()
        return
      }
      picker._chooseAt(mouse.x, mouse.y)
    }
  }

  FocusScope {
    anchors.fill: parent
    focus: picker.visible
    onVisibleChanged: { if (visible) forceActiveFocus() }

    Keys.onPressed: event => {
      // `q` is the keyboard-first exit alongside Escape, matching the
      // capture mode picker.
      if (event.key === Qt.Key_Q) {
        picker.cancelled()
        event.accepted = true
        return
      }
      switch (event.key) {
      case Qt.Key_Tab:
        picker._moveStep((event.modifiers & Qt.ShiftModifier) !== 0 ? -1 : 1)
        event.accepted = true
        return
      case Qt.Key_Backtab:
        picker._moveStep(-1)
        event.accepted = true
        return
      // IJKL mirrors the compositor's focus cluster; the arrows are the
      // secondary mapping for the same four directions.
      case Qt.Key_Up:
      case Qt.Key_I:
        picker._moveSpatial(0, -1)
        event.accepted = true
        return
      case Qt.Key_Down:
      case Qt.Key_K:
        picker._moveSpatial(0, 1)
        event.accepted = true
        return
      case Qt.Key_Left:
      case Qt.Key_J:
        picker._moveSpatial(-1, 0)
        event.accepted = true
        return
      case Qt.Key_Right:
      case Qt.Key_L:
        picker._moveSpatial(1, 0)
        event.accepted = true
        return
      }
    }

    Keys.onEscapePressed: event => {
      picker.cancelled()
      event.accepted = true
    }

    Keys.onReturnPressed: event => {
      picker._chooseSelected()
      event.accepted = true
    }

    Keys.onEnterPressed: event => {
      picker._chooseSelected()
      event.accepted = true
    }

    Keys.onSpacePressed: event => {
      picker._chooseSelected()
      event.accepted = true
    }
  }
}
