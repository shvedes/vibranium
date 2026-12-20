pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import "../Core/math/Color.js" as Color

// The HSV color editor shared by every surface that lets a user pick an ink:
// the media viewer's annotation dock, the Canvas style inspector and Paint.
// It owns only the picker body - saturation/value field, hue strip, preview
// and code field - so a host keeps its own popover chrome, placement and
// dismissal gesture.
//
// `color` is the canonical value. An external write reseeds the HSV controls
// unless it is the value this picker just emitted, which keeps a hue from
// snapping back to red while a grey is dragged. `picked` fires continuously
// (a host may preview live); `committed` fires when a drag or a code entry
// settles.
Item {
  id: root
  objectName: root.objectNamePrefix + "ColorPicker"

  property string color: "#ffffff"
  property int fieldHeight: 108
  // Probe object names are built from this prefix, so a host that pins its
  // picker chrome can keep stable names without duplicating the body.
  property string objectNamePrefix: "colorPicker"

  // The color last emitted or seeded, as lowercase #rrggbb. Comparing against
  // it is what distinguishes our own echo from a real external change.
  property string _live: "#ffffff"
  property real _hue: 0
  property real _sat: 1
  property real _val: 1
  property bool _codeEditing: false

  readonly property bool codeFocused: code.focused
  readonly property var _preview: Color.parse(root._live) ?? { r: 1, g: 1, b: 1, a: 1 }

  signal picked(string color)
  signal committed(string color)
  // The code field used to own the keyboard and no longer does. Hosts hand
  // focus back to their window here so single-letter shortcuts stay live.
  signal keyboardReleased()
  // Escape in the picker. The host may close its card; a host that keeps the
  // card open can ignore it.
  signal dismissed()

  implicitWidth: 224
  implicitHeight: column.implicitHeight

  // Seed the controls from a color without emitting: opening a picker on the
  // active ink is a read, not an edit.
  function seed(value) {
    const c = Color.parse(String(value === undefined || value === null ? "" : value))
    if (c === null) return false
    root._applyParsed(c)
    return true
  }

  function _hex(c) {
    return Color.hex6(c)
  }

  function _applyParsed(c) {
    const hex = root._hex(c)
    if (hex === "") return
    root._live = hex
    const hsv = Color.rgbToHsv(c.r, c.g, c.b)
    if (hsv.s > 0 && hsv.v > 0) root._hue = hsv.h / 360
    root._sat = Math.max(0.001, hsv.s)
    root._val = hsv.v
    if (!code.focused) root._code = hex.toUpperCase()
  }

  function _emitPicked() {
    const c = Qt.hsva(root._hue, root._sat, root._val, 1)
    const hex = Color.hex6({ r: c.r, g: c.g, b: c.b, a: 1 })
    if (hex === "" || hex === root._live) return
    root._live = hex
    if (!code.focused) root._code = hex.toUpperCase()
    root.picked(hex)
  }

  function _commit() {
    root.committed(root._live)
  }

  function _pickAt(x, y, w, h) {
    if (!(w > 0) || !(h > 0)) return
    if (code.focused) root.settle()
    root._sat = Math.max(0, Math.min(1, x / w))
    root._val = 1 - Math.max(0, Math.min(1, y / h))
    root._emitPicked()
  }

  function _pickHueAt(x, w) {
    if (!(w > 0)) return
    if (code.focused) root.settle()
    root._hue = Math.max(0, Math.min(1, x / w))
    root._emitPicked()
  }

  function _applyCode(text) {
    const c = Color.parse(String(text ?? ""))
    if (c === null) return false
    root._applyParsed(c)
    root.picked(root._live)
    return true
  }

  // Canonicalize the field and give the keyboard back. Safe to call when the
  // field was never focused.
  function settle() {
    if (root._codeEditing || code.focused) {
      root._code = root._live.toUpperCase()
      code.releaseFocus()
      root.keyboardReleased()
    }
    root._codeEditing = false
  }

  property string _code: "#FFFFFF"

  Component.onCompleted: root.seed(root.color)

  onColorChanged: {
    const c = Color.parse(String(root.color ?? ""))
    if (c === null) return
    if (root._hex(c) === root._live) return
    root._applyParsed(c)
  }

  Column {
    id: column

    width: parent.width
    spacing: 9

    // Saturation across, value down. Three stacked fills: the hue as a base,
    // white fading in from the left and black fading in from the bottom.
    Item {
      id: svField

      objectName: root.objectNamePrefix + "SvField"
      width: parent.width
      height: root.fieldHeight
      clip: true

      Rectangle {
        anchors.fill: parent
        radius: RoundingPolicy.radius
        color: Qt.hsva(root._hue, 1, 1, 1)
      }

      Rectangle {
        anchors.fill: parent
        radius: RoundingPolicy.radius
        gradient: Gradient {
          orientation: Gradient.Horizontal
          GradientStop { position: 0.0; color: "#ffffffff" }
          GradientStop { position: 1.0; color: "#00ffffff" }
        }
      }

      Rectangle {
        anchors.fill: parent
        radius: RoundingPolicy.radius
        gradient: Gradient {
          GradientStop { position: 0.0; color: "#00000000" }
          GradientStop { position: 1.0; color: "#ff000000" }
        }
      }

      // A two-ring marker stays visible over both the white and the black
      // end of the field, where a single ring would disappear.
      Rectangle {
        width: 14
        height: 14
        radius: 7
        x: Math.max(0, Math.min(svField.width - width,
          root._sat * svField.width - width / 2))
        y: Math.max(0, Math.min(svField.height - height,
          (1 - root._val) * svField.height - height / 2))
        color: "transparent"
        border.width: 2
        border.color: "#ffffff"

        Rectangle {
          anchors.fill: parent
          anchors.margins: 1
          radius: 6
          color: "transparent"
          border.width: 1
          border.color: "#66000000"
        }
      }

      MouseArea {
        anchors.fill: parent
        acceptedButtons: Qt.LeftButton
        cursorShape: Qt.CrossCursor
        onPressed: function(mouse) {
          root._pickAt(mouse.x, mouse.y, svField.width, svField.height)
        }
        onPositionChanged: function(mouse) {
          if (mouse.buttons & Qt.LeftButton)
            root._pickAt(mouse.x, mouse.y, svField.width, svField.height)
        }
        onReleased: root._commit()
      }
    }

    Item {
      id: hueField

      width: parent.width
      height: 16

      Rectangle {
        objectName: root.objectNamePrefix + "HueSpectrum"
        anchors.verticalCenter: parent.verticalCenter
        width: parent.width
        height: 12
        radius: RoundingPolicy.radius
        gradient: Gradient {
          orientation: Gradient.Horizontal
          GradientStop { position: 0.000; color: "#ff0000" }
          GradientStop { position: 0.167; color: "#ffff00" }
          GradientStop { position: 0.333; color: "#00ff00" }
          GradientStop { position: 0.500; color: "#00ffff" }
          GradientStop { position: 0.667; color: "#0000ff" }
          GradientStop { position: 0.833; color: "#ff00ff" }
          GradientStop { position: 1.000; color: "#ff0000" }
        }
      }

      Rectangle {
        objectName: root.objectNamePrefix + "HueAnchor"
        width: 8
        height: 16
        radius: RoundingPolicy.radius
        anchors.verticalCenter: parent.verticalCenter
        x: root._hue * (hueField.width - width)
        color: Ui.solid("foreground_0")
        border.width: 1
        border.color: Ui.solid("background_0")
      }

      MouseArea {
        anchors.fill: parent
        acceptedButtons: Qt.LeftButton
        cursorShape: Qt.PointingHandCursor
        onPressed: function(mouse) { root._pickHueAt(mouse.x, hueField.width) }
        onPositionChanged: function(mouse) {
          if (mouse.buttons & Qt.LeftButton) root._pickHueAt(mouse.x, hueField.width)
        }
        onReleased: root._commit()
      }
    }

    Row {
      width: parent.width
      spacing: 8

      Rectangle {
        objectName: root.objectNamePrefix + "ColorPreview"
        anchors.verticalCenter: parent.verticalCenter
        width: 24
        height: 24
        radius: RoundingPolicy.radius
        color: root._live
        border.width: 1
        border.color: Ui.tint("foreground_0", 0.35)
      }

      InputField {
        id: code

        width: parent.width - 24 - parent.spacing
        height: Ui.buttonHeight
        clearable: false
        placeholder: "#RRGGBB"
        fontSize: Ui.fontM
        value: root._code
        onEdited: function(text) {
          root._codeEditing = true
          root._applyCode(text)
        }
        onAccepted: {
          root.settle()
          root.committed(root._live)
        }
        onEscaped: {
          root.settle()
          root.dismissed()
        }
        onFocusedChanged: {
          if (!focused && root._codeEditing) {
            root._code = root._live.toUpperCase()
            root._codeEditing = false
            root.keyboardReleased()
          }
        }
      }
    }
  }
}
