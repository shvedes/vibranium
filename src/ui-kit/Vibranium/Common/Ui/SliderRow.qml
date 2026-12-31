pragma ComponentBehavior: Bound

import QtQuick
import "../Core/math/Range.js" as Range
import Vibranium.Common.Ui 1.0

// A labelled slider row in the bar volume's idiom: name and readout on one
// line, a 6px rounded track below, and no handle. The whole track is the
// target, so a press glides to the point and a drag follows the pointer. The
// fill is the value; `bipolar` grows it from the neutral tick instead of from
// the left edge, which is what makes a -100%..100% adjustment read as a signed
// amount rather than a progress bar.
//
// Every pointer action writes through `moved`, never by assigning `value`,
// so the owner keeps its binding and one instance serves every setting.
// Middle and right click reset the control; double click resets a jumping
// lane, while the wheel keeps its usual meaning. A no-jump or commit lane
// writes at the pointer on every release, so a double-click reset there
// would only flash another value before the release writes the pointer back:
// a second click at the same spot stays at that spot.
Item {
  id: root

  property string label: ""
  property real value: 0
  property real from: 0
  property real to: 1
  property real step: 0.01
  property real resetValue: 0
  property bool bipolar: false
  property bool interactive: true
  // Muted shows an empty fill whatever `value` holds; the readout still
  // names the value, because the owner of the text (a "Muted" label beside
  // the lane) is the consumer, not this row.
  property bool muted: false
  // Press behaviour. True (the default) is the jump this row always had: a
  // press writes through `moved` at once and past the travel threshold the
  // drag writes per move. False is the volume lane's rule: a press writes
  // nothing, a drag past the threshold writes per move, and the release
  // always writes at the pointer — a click commits on release, not on press.
  property bool jumpOnPress: true
  // Seek-lane commit: a drag only previews (fill and readout follow the
  // pointer) and `moved` emits once, on release, at the pointer — the
  // NowPlaying scrub rule, where per-move writes would replay after the
  // release. A plain click commits on release too. Keyboard and wheel stay
  // discrete commits and emit at once. This takes precedence over
  // `jumpOnPress` for the pointer: in commit mode a press never emits and
  // never previews, exactly as `_seeking` only arms past the threshold.
  property bool commitOnRelease: false
  // Transport lanes (seek, volume) opt out: the focus ring reads as a bug
  // on a scrub lane. Default true keeps every other consumer's ring.
  property bool showFocusRing: true
  // Busy (loading ahead of the buffer): the fill fades out and a
  // moving barber pole at 45% takes its place over the elapsed
  // span — the seek lane's stall indicator. Fades follow motion
  // policy; the pole's drift never stops while busy.
  property bool busy: false
  // Track bed color: the default background_2, or an elevated
  // surface for a seek lane (the YouTube-style raised groove).
  property color trackColor: Ui.solid("background_2")
  // Buffered-ahead extent as a fraction of the range (-1 = none):
  // the span between the fill's end and this fraction paints in
  // bufferedColor, ahead of the elapsed part (seek lanes).
  property real bufferedRatio: -1
  property color bufferedColor: Ui.tint("foreground_1", 0.0625)
  // Wheel increment, separate from `step` (the keyboard/drag grid): -1
  // (the default) wheels by `step`, as every lane always has. A volume
  // lane wheels by 5 while its drags stay on the 1 grid.
  property real wheelStep: -1
  // Unity mark position as a fraction of the range: consumers with a cap
  // past unity pass the fraction at which unity sits (1 / maximum for a
  // 0..maximum volume lane). -1 (the default) and any value outside 0..1
  // paint no tick.
  property real unityAt: -1
  // A one-tile-high variant for dense bars: the readout sits above the track
  // at the start instead of on a second line, and the whole row is 22px. The
  // slider vocabulary (track, fill, moved) is unchanged.
  property bool compact: false
  // A track-only 22px lane for grids that own their readout in a separate
  // row. The track fills the lane like a swatch and the pointer target covers
  // it edge to edge.
  property bool trackOnly: false
  // Pointer hit height in px, centred on the track. -1 (the default) keeps
  // each mode's own target exactly as it always was. A lane whose track is
  // thinner than a usable pointer target (the 6px volume lanes, whose old
  // MouseAreas reached 22px and 18px in total) sets its old total here:
  // only the track MouseArea grows, symmetrically about the track, and no
  // layout geometry anywhere changes.
  property real hitHeight: -1
  // Readout override. Empty falls back to displayScale + displaySuffix.
  property string valueText: ""
  property real displayScale: 1
  property string displaySuffix: ""
  property int displayDecimals: 0
  property bool signedDisplay: false

  signal moved(real value)

  // The label is also the reset affordance. Hovering the name itself
  // crossfades it into the underlined "Reset" action; the track and the
  // readout never summon it, so dragging or adjusting the value does not turn
  // the title into a button under the pointer. The track's own pointer area is
  // untouched, so dragging still starts where it always did. A titleless row
  // has no text to turn into "Reset", so it must not reserve a blank hit
  // target that still shows the action on hover; the track's own double-click
  // and middle-click reset remain available.
  readonly property bool hasResetLabel: root.label !== ""
  readonly property bool resetHovered: root.hasResetLabel && labelHover.hovered
    && root.interactive && !root.atReset
  property real _resetMix: root.resetHovered ? 1 : 0
  Behavior on _resetMix {
    enabled: MotionPolicy.enabled
    Glide {}
  }
  // Past the small travel threshold the row belongs to the pointer and the
  // fill tracks it directly. This is the volume lane's rule.
  property bool _dragging: false
  property real _pressX: 0
  // Commit-mode preview: the pointer's fraction while a commit drag is in
  // flight, -1 whenever there is no preview to show. Only the drag writes
  // it, and only in `commitOnRelease` mode.
  property real _previewRatio: -1

  // The public fraction is the value's own, read-only like `resetRatio` and
  // `atReset`: nothing outside this file writes it. The fill reads
  // `_shownRatio` instead, which is the same fraction with the mute and the
  // commit preview folded in and the glide carried on it — a Behavior
  // cannot ride a read-only property (it fails to load), so the animated
  // copy stays privately writable, the ProgressBar ratio/shownRatio split.
  readonly property real ratio: root.to > root.from
    ? Range.clamp01((root.value - root.from) / (root.to - root.from)) : 0
  // Muted folds to the segment the fill must empty: zero, or the neutral
  // point for a bipolar row, whose fill then has no width to paint.
  property real _shownRatio: root.muted
    ? (root.bipolar ? root.resetRatio : 0)
    : (root._previewRatio >= 0 ? root._previewRatio : root.ratio)
  Behavior on _shownRatio {
    enabled: !root._dragging && MotionPolicy.enabled
    Glide { ms: Ui.normalMs }
  }
  // What the readout names: the rounded preview while a commit drag
  // previews, the committed value otherwise.
  readonly property real _shownValue: root._previewRatio >= 0
    ? root._rounded(root.from + root._previewRatio * (root.to - root.from))
    : root.value
  readonly property real resetRatio: root.to > root.from
    ? Range.clamp01((root.resetValue - root.from) / (root.to - root.from)) : 0
  readonly property bool atReset: Math.abs(root.value - root.resetValue) < root.step / 2
  function _readout() {
    const scaled = root._shownValue * root.displayScale
    const text = scaled.toFixed(root.displayDecimals).replace(/^-(0(?:\.0+)?)$/, "$1")
    const plus = root.signedDisplay && Number(text) > 0 ? "+" : ""
    return plus + text + root.displaySuffix
  }

  readonly property string readout: root.valueText !== ""
    ? root.valueText : root._readout()
  // The preview-aware value behind the readout, for consumers
  // formatting their own readout (e.g. "Off" at zero): the
  // pointer's rounded value during a commit drag, the committed
  // value otherwise.
  readonly property real shownValue: root._shownValue
  readonly property var trackItem: track
  readonly property var fillItem: fill
  readonly property var poleItem: pole
  readonly property var bufferedItem: bufferedSeg

  implicitHeight: (root.compact || root.trackOnly) ? 22 : 42
  implicitWidth: 220
  activeFocusOnTab: root.interactive
  opacity: root.interactive ? 1 : Ui.disabledOpacity

  Item {
    id: labelHost

    anchors.left: parent.left
    anchors.top: parent.top
    visible: root.label !== "" && !root.compact
    width: Math.max(name.implicitWidth,
      root.hasResetLabel ? resetLabel.implicitWidth : 0)
    height: Math.max(name.implicitHeight, resetLabel.implicitHeight)

    Text {
      id: name

      anchors.left: parent.left
      anchors.top: parent.top
      text: root.label
      color: Ui.tint("foreground_0", 0.82)
      font.pixelSize: Ui.fontM
      font.family: Ui.fontFamily
      opacity: 1 - root._resetMix
    }

    Text {
      id: resetLabel

      anchors.left: parent.left
      anchors.top: parent.top
      text: "Reset"
      visible: root.hasResetLabel
      color: Ui.solid("accent")
      font.pixelSize: Ui.fontM
      font.family: Ui.fontFamily
      font.weight: Font.DemiBold
      font.underline: true
      opacity: root._resetMix
    }

    MouseArea {
      anchors.fill: parent
      anchors.topMargin: -3
      anchors.bottomMargin: -3
      enabled: root.hasResetLabel && root.interactive && !root.atReset
      cursorShape: Qt.ArrowCursor
      onClicked: root.reset()
    }

    // Hover is scoped to the title, not the whole 42px row: the track below
    // and the readout beside it are adjustment surfaces, not a Reset button.
    HoverHandler {
      id: labelHover
    }
  }

  Text {
    id: readout
    objectName: "sliderReadout"

    visible: !root.trackOnly
    anchors.right: parent.right
    anchors.top: parent.top
    width: root.compact ? parent.width : implicitWidth
    text: root.readout
    horizontalAlignment: root.compact ? Text.AlignLeft : Text.AlignRight
    color: root.atReset ? Ui.tint("foreground_0", 0.55) : Ui.solid("accent")
    font.pixelSize: root.compact ? Ui.fontS : Ui.fontM
    font.family: Ui.fontFamily
    font.weight: Font.DemiBold
  }

  // The track and fill use the bar's volume track vocabulary: a background_2
  // bed, accent fill and the rounding policy. There is no thumb on purpose;
  // the fill edge is the value and the whole row is the target.
  Rectangle {
    id: track
    objectName: "sliderTrack"

    anchors.left: parent.left
    anchors.right: parent.right
    anchors.top: parent.top
    anchors.topMargin: root.trackOnly ? 0 : (root.compact ? 16 : 26)
    height: root.trackOnly ? root.height : (root.compact ? 4 : 8)
    radius: RoundingPolicy.radius
    color: root.trackColor
  }

  // Buffered-ahead span: from the fill's end to bufferedRatio.
  Rectangle {
    id: bufferedSeg
    objectName: "sliderBuffered"

    visible: root.bufferedRatio > Math.max(0, fill.b)
    x: track.x + track.width * fill.b
    y: track.y
    // A real buffer can be a couple of seconds on a long track
    // (sub-pixel at seek widths): keep a readable minimum tick
    // whenever anything is buffered ahead.
    width: {
      const span = track.width * (Math.min(1, root.bufferedRatio) - fill.b)
      const remain = track.width * (1 - fill.b)
      return root.bufferedRatio > fill.b
        ? Math.min(remain, Math.max(3, span)) : 0
    }
    height: track.height
    radius: RoundingPolicy.radius
    color: root.bufferedColor
  }

  Rectangle {
    id: fill

    readonly property real a: Math.min(root.bipolar ? root.resetRatio : 0, root._shownRatio)
    readonly property real b: Math.max(root.bipolar ? root.resetRatio : 0, root._shownRatio)

    x: track.x + track.width * a
    y: track.y
    width: Math.max(0, track.width * (b - a))
    height: track.height
    radius: RoundingPolicy.radius
    color: Ui.solid("accent")
    opacity: root.busy ? 0 : 1
    Behavior on opacity {
      enabled: MotionPolicy.enabled
      NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
    }
  }

  // Barber pole over the elapsed span while busy: diagonal
  // stripes drifting one pattern period per 500ms, clipped to
  // the fill span, faded to 45% (policy-snapped when motion is
  // off; the drift itself always runs while busy).
  Item {
    id: pole

    x: fill.x
    y: track.y
    width: fill.width
    height: track.height
    clip: true
    opacity: root.busy ? 0.45 : 0
    Behavior on opacity {
      enabled: MotionPolicy.enabled
      NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
    }

    Item {
      id: poleStripes

      // Stripes run well past the lane on both sides, so the
      // clipped span shows continuous diagonal bands edge to
      // edge — never stripe ends inside the lane.
      y: -track.height * 1.5
      height: track.height * 4

      Repeater {
        model: root.busy ? Math.ceil(track.width / 16) + 4 : 0

        delegate: Rectangle {
          required property int index

          x: index * 16
          width: 10
          height: parent.height
          rotation: 45
          color: Ui.solid("accent")
        }
      }

      NumberAnimation on x {
        running: root.busy
        loops: Animation.Infinite
        from: -16
        to: 0
        duration: 500
        easing.type: Easing.Linear
      }
    }
  }

  // Neutral tick for a signed control: a 2px mark finds the resting point
  // without competing with the fill. It is the adjustment equivalent of the
  // volume slider's unity mark.
  Rectangle {
    visible: root.bipolar
    x: Math.round(track.x + track.width * root.resetRatio - width / 2)
    y: track.y - 2
    width: 2
    height: track.height + 4
    radius: 1
    color: Ui.tint("foreground_0", 0.55)
  }

  // Unity tick: the volume lane's 3px red mark where unity sits on a track
  // that runs past it, straddling the exact point by half its width.
  Rectangle {
    visible: root.unityAt >= 0 && root.unityAt <= 1
    x: track.x + track.width * root.unityAt - width / 2
    y: track.y
    width: 3
    height: track.height
    color: Ui.solid("red")
  }

  // Focus is Qt's, the ring is the shell's: a press or a Tab stop lands the
  // row in `activeFocus`, and the lane is the only chrome that can show it.
  // Drawn inside the track, so no geometry moves — Button's ring, on the
  // track's own radius, in Button's non-danger key.
  Rectangle {
    x: track.x
    y: track.y
    width: track.width
    height: track.height
    radius: track.radius
    color: "transparent"
    border.width: root.showFocusRing && root.activeFocus ? 1 : 0
    border.color: Ui.tint("accent", 0.9)
  }

  function _rounded(v) {
    const s = root.step > 0 ? root.step : 0.01
    const n = Math.round(v / s) * s
    return Range.clamp(n, Math.min(root.from, root.to), Math.max(root.from, root.to))
  }

  function _setValue(v) {
    if (!root.interactive) return
    const next = root._rounded(v)
    if (next === root.value) return
    root.moved(next)
  }

  function _ratioAt(x) {
    return track.width <= 0 ? 0 : Range.clamp01((x - track.x) / track.width)
  }

  function _setAt(x) {
    if (!root.interactive || track.width <= 0) return
    root._setValue(root.from + root._ratioAt(x) * (root.to - root.from))
  }

  function reset() {
    if (!root.interactive) return
    root.moved(root.resetValue)
  }

  function _stepBy(delta) {
    root._setValue(root.value + delta)
  }

  // The `hitHeight` split about the track: the top pad rounds, the bottom
  // pad takes the remainder, so the expanded target is exactly `hitHeight`
  // tall for any track parity.
  readonly property real _hitPadTop: root.hitHeight >= 0
    ? Math.round((root.hitHeight - track.height) / 2) : 0
  readonly property real _hitPadBottom: root.hitHeight >= 0
    ? (root.hitHeight - track.height) - root._hitPadTop : 0

  MouseArea {
    id: ma

    anchors.left: parent.left
    anchors.right: parent.right
    anchors.top: track.top
    anchors.bottom: parent.bottom
    anchors.topMargin: root.hitHeight >= 0 ? -root._hitPadTop
      : (root.trackOnly
        ? -Math.round((root.height - track.height) / 2)
        : (root.compact ? -4 : -10))
    // With `hitHeight` the bottom edge is the track's bottom plus the
    // bottom pad, expressed against the parent's bottom anchor; without it
    // the mode margins above are the target, unchanged.
    anchors.bottomMargin: root.hitHeight >= 0
      ? root.height - (track.y + track.height + root._hitPadBottom)
      : (root.trackOnly
        ? -Math.round((root.height - track.height) / 2) : -2)
    hoverEnabled: true
    enabled: root.interactive
    acceptedButtons: Qt.LeftButton | Qt.MiddleButton | Qt.RightButton
    cursorShape: root.interactive ? Qt.PointingHandCursor : Qt.ArrowCursor

    onPressed: function(mouse) {
      if (mouse.button !== Qt.LeftButton) return
      root.forceActiveFocus()
      root._dragging = false
      root._previewRatio = -1
      root._pressX = mouse.x
      // The press jump is the default this row always had. A volume lane
      // (`jumpOnPress: false`) and a commit lane both press silently: the
      // former writes on the drag and the release, the latter only on the
      // release.
      if (root.jumpOnPress && !root.commitOnRelease) root._setAt(mouse.x)
    }
    onPositionChanged: function(mouse) {
      if (!(mouse.buttons & Qt.LeftButton)) return
      if (!root._dragging && Math.abs(mouse.x - root._pressX) > 6)
        root._dragging = true
      if (root._dragging) {
        if (root.commitOnRelease)
          root._previewRatio = root._ratioAt(mouse.x)
        else
          root._setAt(mouse.x)
      }
    }
    onReleased: function(mouse) {
      if (mouse.button === Qt.LeftButton) {
        // Commit mode writes once, here, at the pointer — a drag and a
        // plain click alike. Without it, a no-jump lane still writes on
        // release so a click commits there instead of on the press it
        // never had, while a jumping lane only re-writes a drag's final
        // point, as it always did.
        if (root.commitOnRelease || root._dragging || !root.jumpOnPress)
          root._setAt(mouse.x)
        root._previewRatio = -1
      }
      root._dragging = false
    }
    // An interrupted drag must never leave `_dragging` on, or the fill
    // glide stays dead; a cancelled commit preview simply reverts to the
    // committed value, writing nothing.
    onCanceled: function() {
      root._dragging = false
      root._previewRatio = -1
    }
    // Middle and right click reset through the normal `moved` path, so the
    // owner writes the neutral value like any other change.
    onClicked: function(mouse) {
      if (mouse.button !== Qt.LeftButton) root.reset()
    }
    onDoubleClicked: function(mouse) {
      // A lane that writes at the pointer on release must not reset here:
      // the reset would flash another value and the release would put the
      // pointer's value straight back. Only a jumping lane has a reset
      // detent to show.
      if (mouse.button === Qt.LeftButton && root.jumpOnPress && !root.commitOnRelease)
        root.reset()
    }
  }

  WheelHandler {
    enabled: root.interactive
    acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
    onWheel: function(event) {
      if (event.angleDelta.y === 0) return
      const s = root.wheelStep >= 0 ? root.wheelStep : root.step
      root._stepBy(event.angleDelta.y > 0 ? s : -s)
    }
  }

  Keys.onPressed: function(event) {
    if (!root.interactive) return
    const page = root.step * 10
    if (event.key === Qt.Key_Left || event.key === Qt.Key_Down) {
      event.accepted = true
      root._stepBy(-root.step)
      return
    }
    if (event.key === Qt.Key_Right || event.key === Qt.Key_Up) {
      event.accepted = true
      root._stepBy(root.step)
      return
    }
    if (event.key === Qt.Key_PageDown) {
      event.accepted = true
      root._stepBy(-page)
      return
    }
    if (event.key === Qt.Key_PageUp) {
      event.accepted = true
      root._stepBy(page)
      return
    }
    if (event.key === Qt.Key_Home) {
      event.accepted = true
      root._setValue(Math.min(root.from, root.to))
      return
    }
    if (event.key === Qt.Key_End) {
      event.accepted = true
      root._setValue(Math.max(root.from, root.to))
    }
  }

  Accessible.role: Accessible.Slider
  Accessible.name: root.label
  Accessible.description: root.readout
  Accessible.onIncreaseAction: root._stepBy(root.step)
  Accessible.onDecreaseAction: root._stepBy(-root.step)
}
