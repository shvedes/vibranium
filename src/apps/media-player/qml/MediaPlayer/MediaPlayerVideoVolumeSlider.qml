pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import "../Vibranium/Common/Core/math/Range.js" as Range
import "../Vibranium/Common/Core/text/Format.js" as Format

// Compact track-only volume control, in the same idiom as SliderRow: a
// press is a jump the fill glides after, and past the drag threshold the
// pointer owns the value and the fill follows directly. Above unity the
// slider is a boost lane, with a unity tick and a red threshold mark.
Item {
  id: root

  property real value: 0
  property real from: 0
  property real to: 1
  property real stepSize: 0.05
  property bool mutedFill: false
  property bool dragging: false
  property real pressX: 0
  property real ratio: root.to > root.from
    ? Range.clamp01((root.value - root.from) / (root.to - root.from)) : 0
  // The fill's own value. Mute is a level change too, so it travels with
  // the same tween as a click on the track instead of the bar vanishing.
  property real shownRatio: root.mutedFill ? 0 : root.ratio
  // The fill is a track-relative spectrum: unity is the midpoint, the
  // yellow band starts at 101%, and red starts at 151%. The gradient runs
  // across the whole width at full value but is clipped to the fill, so its
  // stop positions are expressed in fill-relative units.
  readonly property real fillRatio: Math.max(0.0001, root.shownRatio)
  readonly property bool yellowBand: root.shownRatio >= 0.505
  readonly property bool redBand: root.shownRatio >= 0.755
  readonly property bool pressed: ma.pressed

  signal moved(real value)

  implicitWidth: 120
  implicitHeight: 20
  opacity: root.enabled ? 1 : Ui.disabledOpacity

  Behavior on shownRatio {
    enabled: !root.dragging && root.enabled && MotionPolicy.enabled
    Glide { ms: Ui.fastMs }
  }

  function _rounded(v) {
    const step = root.stepSize > 0 ? root.stepSize : 0.05
    return Range.clamp(Math.round(v / step) * step,
      Math.min(root.from, root.to), Math.max(root.from, root.to))
  }

  function _setAt(x) {
    if (!root.enabled || root.width <= 0) return
    const r = Range.clamp01(x / root.width)
    const next = root._rounded(root.from + r * (root.to - root.from))
    if (next !== root.value) root.moved(next)
  }

  Rectangle {
    id: track

    anchors.left: parent.left
    anchors.right: parent.right
    anchors.verticalCenter: parent.verticalCenter
    height: 6
    radius: RoundingPolicy.radius
    color: Ui.solid("background_2")

    Rectangle {
      width: root.shownRatio * parent.width
      height: parent.height
      radius: parent.radius
      gradient: Gradient {
        orientation: Gradient.Horizontal
        GradientStop { position: 0; color: Ui.solid("accent") }
        GradientStop { position: Math.min(1, 0.505 / root.fillRatio); color: Ui.solid("accent") }
        GradientStop {
          position: root.yellowBand ? Math.min(1, 0.505 / root.fillRatio + 0.0001) : 1
          color: root.yellowBand ? Ui.solid("yellow") : Ui.solid("accent")
        }
        GradientStop {
          position: root.yellowBand ? Math.min(1, 0.755 / root.fillRatio) : 1
          color: root.yellowBand ? Ui.solid("yellow") : Ui.solid("accent")
        }
        GradientStop {
          position: root.redBand ? Math.min(1, 0.755 / root.fillRatio + 0.0001) : 1
          color: root.redBand ? Ui.solid("red")
            : root.yellowBand ? Ui.solid("yellow") : Ui.solid("accent")
        }
        GradientStop {
          position: 1
          color: root.redBand ? Ui.solid("red")
            : root.yellowBand ? Ui.solid("yellow") : Ui.solid("accent")
        }
      }
    }

    // Unity mark: above 100% the slider is a boost lane, and the tick is
    // what makes the extra range legible at a glance.
    Rectangle {
      visible: root.to > 1
      x: parent.width * (1 - root.from) / (root.to - root.from) - width / 2
      y: -2
      width: 2
      height: parent.height + 4
      radius: 1
      color: Ui.tint("foreground_0", 0.55)
    }

    // The red threshold is the same 151% that turns the icon's waves red.
    // Stating it on the track means the color change has a visible edge to
    // cross, not just a hue that appears somewhere in the upper range.
    Rectangle {
      visible: root.to > 1.51
      x: parent.width * (1.51 - root.from) / (root.to - root.from) - width / 2
      y: -2
      width: 2
      height: parent.height + 4
      radius: 1
      color: Ui.solid("red")
    }
  }

  MouseArea {
    id: ma

    anchors.fill: parent
    enabled: root.enabled
    hoverEnabled: true
    acceptedButtons: Qt.LeftButton
    cursorShape: root.enabled ? Qt.PointingHandCursor : Qt.ArrowCursor

    onPressed: function(mouse) {
      if (mouse.button !== Qt.LeftButton) return
      root.dragging = false
      root.pressX = mouse.x
      root._setAt(mouse.x)
    }
    onPositionChanged: function(mouse) {
      if (!(mouse.buttons & Qt.LeftButton)) return
      if (!root.dragging && Math.abs(mouse.x - root.pressX) > 6)
        root.dragging = true
      if (root.dragging) root._setAt(mouse.x)
    }
    onReleased: function(mouse) {
      if (mouse.button === Qt.LeftButton && root.dragging) root._setAt(mouse.x)
      root.dragging = false
    }
    onCanceled: root.dragging = false
  }

  WheelHandler {
    enabled: root.enabled
    acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
    onWheel: function(event) {
      if (event.angleDelta.y === 0) return
      root.moved(root._rounded(root.value
        + (event.angleDelta.y > 0 ? root.stepSize : -root.stepSize)))
    }
  }

  Accessible.role: Accessible.Slider
  Accessible.name: "Volume"
  Accessible.description: Format.percent(root.value)
}
