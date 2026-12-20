pragma ComponentBehavior: Bound

// qmllint disable signal-handler-parameters
import QtQuick
import qs.common
import Vibranium.Common.Ui 1.0

// A live window selector that shares the host's layer surface.
Item {
  id: picker

  property var windows: []
  property bool keyboardSelection: true
  property bool cancelOnEmpty: true
  readonly property real backdropDim: 0.35

  signal chosen(real x, real y, real w, real h, string address)
  signal cancelled()

  readonly property real unfocusedDim: 0.30

  function _containsPoint(w, px, py) {
    return px >= w.x && px < w.x + w.w && py >= w.y && py < w.y + w.h
  }

  // Use stack order when the pointer enters several windows at once.
  function _windowIndexAt(px, py) {
    const list = picker.windows
    for (let i = list.length - 1; i >= 0; i--) {
      if (picker._containsPoint(list[i], px, py)) return i
    }
    return -1
  }

  function _hoverIndexAt(px, py, previousX, previousY) {
    if (previousX >= 0 && previousY >= 0) {
      const list = picker.windows
      for (let i = list.length - 1; i >= 0; i--) {
        const w = list[i]
        if (picker._containsPoint(w, px, py) && !picker._containsPoint(w, previousX, previousY))
          return i
      }
      if (picker.selected !== null && picker._containsPoint(picker.selected, px, py))
        return picker.selectedIndex
    }
    return picker._windowIndexAt(px, py)
  }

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
    } else if (picker.cancelOnEmpty && picker._hadWindows) {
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
    picker.chosen(w.x, w.y, w.w, w.h, String(w.address))
  }

  function _chooseAt(px, py) {
    if (picker.selected !== null && picker._containsPoint(picker.selected, px, py)) {
      picker._choose(picker.selected)
      return
    }
    const list = picker.windows
    const i = picker._windowIndexAt(px, py)
    picker._choose(i >= 0 ? list[i] : null)
  }

  function chooseSelected() {
    picker._choose(picker.selected)
  }

  // Selection-switch crossfade. `_fadeFrom` is the rect the hole is coming
  // from; `_fade` runs 0 -> 1 while the canvas trades erase strength between
  // it and the live selected rect, so one window dims exactly as the other
  // clears instead of swapping in a frame.
  property var _fadeFrom: null
  property real _fade: 1
  property string _lastAddress: ""

  onSelectedAddressChanged: picker._beginSelectionFade()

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

  function moveForKey(key) {
    switch (key) {
    case Qt.Key_Up:
    case Qt.Key_I:
      picker._moveSpatial(0, -1)
      return true
    case Qt.Key_Down:
    case Qt.Key_K:
      picker._moveSpatial(0, 1)
      return true
    case Qt.Key_Left:
    case Qt.Key_J:
      picker._moveSpatial(-1, 0)
      return true
    case Qt.Key_Right:
    case Qt.Key_L:
      picker._moveSpatial(1, 0)
      return true
    }
    return false
  }

  NumberAnimation {
    id: selectionFade

    target: picker
    property: "_fade"
    from: 0
    to: 1
    duration: MotionPolicy.duration(Ui.fastMs)
    easing.type: Easing.OutCubic
  }

  // The cutout and outline share the same overlap clip.
  Canvas {
    id: holeVeil

    anchors.fill: parent

    property real cutRadius: RoundingPolicy.radius
    property real cutFade: picker._fade
    property var cutFrom: picker._fadeFrom
    property var windowRects: picker.windows
    property color outlineColor: Ui.solid("accent")
    // The target can move or resize without changing selection. A single
    // geometry signature keeps the canvas on that edge without four parallel
    // properties whose only job was to request the same repaint.
    property string cutGeometry: {
      const s = picker.selected
      return s === null ? "" : s.x + "," + s.y + "," + s.w + "," + s.h
    }

    onCutFadeChanged: requestPaint()
    onCutGeometryChanged: requestPaint()
    onCutRadiusChanged: requestPaint()
    onWindowRectsChanged: requestPaint()
    onOutlineColorChanged: requestPaint()
    onVisibleChanged: { if (visible) requestPaint() }
    onWidthChanged: requestPaint()
    onHeightChanged: requestPaint()

    onPaint: {
      const ctx = getContext("2d")
      ctx.clearRect(0, 0, width, height)
      ctx.globalCompositeOperation = "source-over"
      ctx.globalAlpha = 1
      ctx.fillStyle = Qt.rgba(0, 0, 0, picker.backdropDim)
      ctx.fillRect(0, 0, width, height)

      ctx.fillStyle = Qt.rgba(0, 0, 0, picker.unfocusedDim)
      ctx.beginPath()
      for (const rect of holeVeil.windowRects)
        holeVeil._roundedRect(ctx, rect.x, rect.y, rect.w, rect.h, cutRadius)
      ctx.fill()

      // -out erases the rounded window shapes; what is left is the veil with
      // window-shaped holes. The erase must be fully opaque at its target or
      // it only thins the veil instead of clearing it, so the fade lives in
      // globalAlpha and reaches 1 for whichever hole is current.
      const fade = Math.max(0, Math.min(1, cutFade))
      ctx.globalCompositeOperation = "destination-out"
      ctx.fillStyle = "#000000"
      const from = cutFrom
      const selected = picker.selected
      if (fade < 1 && from !== null) holeVeil._clearWindow(ctx, from, 1 - fade)
      if (fade > 0 && selected !== null) holeVeil._clearWindow(ctx, selected, fade)
      ctx.globalAlpha = 1
      ctx.globalCompositeOperation = "source-over"
      if (selected !== null) holeVeil._outlineWindow(ctx, selected)
    }

    function _clipForegroundWindows(ctx, target) {
      const index = picker._indexOfAddress(String(target.address))
      if (index < 0) return
      // The window list runs back to front. Only windows above the target
      // can cover its pixels.
      for (let i = index + 1; i < holeVeil.windowRects.length; i++) {
        const other = holeVeil.windowRects[i]
        if (other.x >= target.x + target.w || target.x >= other.x + other.w
          || other.y >= target.y + target.h || target.y >= other.y + other.h) continue

        // The opposite winding subtracts the rounded window from the clip.
        ctx.beginPath()
        ctx.moveTo(0, 0)
        ctx.lineTo(0, holeVeil.height)
        ctx.lineTo(holeVeil.width, holeVeil.height)
        ctx.lineTo(holeVeil.width, 0)
        ctx.closePath()
        holeVeil._roundedRect(ctx, other.x, other.y, other.w, other.h, holeVeil.cutRadius)
        ctx.clip()
      }
    }

    function _clearWindow(ctx, target, alpha) {
      ctx.save()
      holeVeil._clipForegroundWindows(ctx, target)
      ctx.globalAlpha = alpha
      ctx.beginPath()
      holeVeil._roundedRect(ctx, target.x, target.y, target.w, target.h, holeVeil.cutRadius)
      ctx.fill()
      ctx.restore()
    }

    function _outlineWindow(ctx, target) {
      if (target.w <= 2 || target.h <= 2) return
      ctx.save()
      holeVeil._clipForegroundWindows(ctx, target)
      ctx.strokeStyle = holeVeil.outlineColor
      ctx.lineWidth = 2
      ctx.beginPath()
      // Inset a pixel so the full stroke stays inside the window bounds.
      holeVeil._roundedRect(ctx, target.x + 1, target.y + 1, target.w - 2, target.h - 2,
        holeVeil.cutRadius - 1)
      ctx.stroke()
      ctx.restore()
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

  // Keep the previous pointer position so entering a window can select it
  // even where its bounds overlap the current selection.
  MouseArea {
    id: pointer

    property real previousX: -1
    property real previousY: -1

    anchors.fill: parent
    hoverEnabled: true
    acceptedButtons: Qt.LeftButton | Qt.RightButton
    cursorShape: Qt.PointingHandCursor

    onPositionChanged: mouse => {
      const i = picker._hoverIndexAt(mouse.x, mouse.y, pointer.previousX, pointer.previousY)
      pointer.previousX = mouse.x
      pointer.previousY = mouse.y
      if (i >= 0) picker._selectIndex(i)
    }
    onExited: {
      pointer.previousX = -1
      pointer.previousY = -1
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
    visible: picker.keyboardSelection
    focus: visible && picker.visible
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
      }
      event.accepted = picker.moveForKey(event.key)
    }

    Keys.onEscapePressed: event => {
      picker.cancelled()
      event.accepted = true
    }

    Keys.onReturnPressed: event => {
      picker.chooseSelected()
      event.accepted = true
    }

    Keys.onEnterPressed: event => {
      picker.chooseSelected()
      event.accepted = true
    }

    Keys.onSpacePressed: event => {
      picker.chooseSelected()
      event.accepted = true
    }
  }
}
