pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import qs.common
import "../../../common/image/AnnotationCatalog.js" as Catalog
import "../../../common/image/PhotoAdjust.js" as PhotoAdjust
import "../../../common/math/Color.js" as Color

// The viewer's editing dock. It fills the window height behind the two bars;
// topInset/bottomInset reserve their bands while they are visible, so the same
// panel expands into the full window when the bars auto-hide instead of
// leaving a clipped-looking strip at either end. The Reset-all/Done footer
// stays put, and the controls above it scroll when the window is short. Every
// value arrives as a property and every user action leaves as a signal, so the
// window keeps sole ownership of the edit state.
Rectangle {
  id: root

  // False while the dock is closed. A hidden panel must not hold the keyboard
  // through the ink code field: leaving Edit has to release it like closing
  // the picker does.
  property bool active: true
  onActiveChanged: {
    if (root.active) return
    root._closePicker()
    root._tipAnchor = null
    root._tipText = ""
  }
  // A switch is still decoding or waiting for its metadata. The panel is on
  // screen but nothing in it can act on the outgoing document.
  property bool loading: false
  onLoadingChanged: {
    if (!root.loading) return
    root._closePicker()
    root._tipAnchor = null
    root._tipText = ""
  }
  // A save or copy is reading this document across several event turns: the
  // canvas paints, then ImageMagick applies the grade. Letting a slider, an
  // undo, or the picker move underneath that pipeline would write a document
  // the user never saw. Park every mutating control for the job's duration.
  onBusyChanged: {
    if (!root.busy) return
    root._closePicker()
    root._tipAnchor = null
    root._tipText = ""
  }

  // The live grade, in the same record the window and the export matrix use.
  // The slider rows are built from PhotoAdjust.SLIDERS, so range, step, label
  // and readout cannot drift from the math that applies them.
  property var adjust: ({ brightness: 0, contrast: 0, saturation: 0 })
  property real topInset: 0
  property real bottomInset: 0
  property string tool: "brush"
  property string ink: "#ff5555"
  // The color owned by the ninth tile. It changes only through the picker, so
  // choosing one of the eight presets leaves this preview and its saved slot
  // untouched.
  property string customColor: "#ff5555"
  property real penWidth: 3
  property int fontSize: 28

  property bool canUndo: false
  property bool canRedo: false
  property bool dirty: false
  property bool hasStrokes: false
  property bool hasInk: false
  property bool busy: false
  property bool copyBusy: false
  // The window owns the transform and the crop frame; these are its live
  // answers, used only to label and enable the controls here.
  property bool viewModified: false
  property bool cropActive: false
  onCropActiveChanged: {
    if (!root.cropActive) return
    root._closePicker()
    root._tipAnchor = null
    root._tipText = ""
  }

  readonly property var toolList: Catalog.viewerTools()
  readonly property var swatches: Catalog.palette()
  readonly property var toolMeta: Catalog.TOOL_META
  readonly property var adjustSliders: PhotoAdjust.SLIDERS
  readonly property bool textMode: root.tool === "text"

  // The custom-ink selector. `_pickerOpen` and the HSV triple are working
  // state owned by the panel, not the window: the window only hears the color
  // the picker settles on, through `customInkSelected`, while the palette
  // tiles keep using `inkSelected`. The two paths are what keep the ninth tile
  // stable when a preset is clicked.
  property bool _pickerOpen: false
  // Read by the window's R shortcut. The shortcut is focus-independent, so it
  // can still fire after the picker closes; it stands down only while this
  // card actually owns the letter in a focused code field.
  readonly property bool pickerOpen: root._pickerOpen
  readonly property bool codeFocused: inkCode.focused
  // True while the user owns the code field: their text is the one in it, and
  // the canonical spelling does not overwrite it under the caret.
  property bool _codeEditing: false
  // Hue is normalised 0..1, the same scale Qt's color type publishes through
  // `hsvHue` and `Qt.hsva` takes. The hue strip maps it across its own width.
  property real _pickHue: 0
  property real _pickSat: 1
  property real _pickVal: 1
  // Whether the live ink is the color the picker last chose. The selector
  // wears the accent ring in that case, so the custom color never looks like
  // an unselected palette.
  readonly property bool customSelectedInk:
    String(root.ink).toLowerCase() === String(root.customColor).toLowerCase()

  function _hex2(component) {
    const n = Math.max(0, Math.min(255, Math.round(Number(component) * 255)))
    return (n < 16 ? "0" : "") + n.toString(16)
  }

  // The picker's HSV triple as the #rrggbb string the ink properties carry.
  function _inkFromHsv() {
    const c = Qt.hsva(root._pickHue, root._pickSat, root._pickVal, 1)
    return "#" + root._hex2(c.r) + root._hex2(c.g) + root._hex2(c.b)
  }

  function _commitInk() {
    root.customInkSelected(root._inkFromHsv())
  }

  // The code field speaks every format Color.parse understands (hex, rgb,
  // rgba, hsl, hsv, with or without alpha), the same parser and formatter the
  // bar's ColorPicker island uses. The ink itself stays #rrggbb.
  function _codeText() {
    // The picker edits the custom slot, so it reads that slot even while a
    // preset is the active ink. Once it closes, the field goes back to the
    // active ink and is hidden anyway.
    return String(root._pickerOpen ? root.customColor : root.ink).toUpperCase()
  }

  function _applyCode(text) {
    const c = Color.parse(String(text ?? ""))
    if (c === null) return false
    root.customInkSelected(Color.hex6(c))
    const hsv = Color.rgbToHsv(c.r, c.g, c.b)
    if (hsv.s > 0 && hsv.v > 0) root._pickHue = hsv.h / 360
    root._pickSat = Math.max(0.001, hsv.s)
    root._pickVal = hsv.v
    return true
  }

  function _settleCode() {
    root._codeEditing = false
    inkCode.text = root._codeText()
    // Release unconditionally: the wrapper is not the focus owner (its inner
    // TextField is), and a stale `focused` read here used to leave the hidden
    // field holding the keyboard after the card closed.
    inkCode.releaseFocus()
    root.keyboardReleased()
  }

  function _closePicker() {
    if (!root._pickerOpen) return
    root._pickerOpen = false
    root._settleCode()
  }

  onInkChanged: {
    if (!root._codeEditing) inkCode.text = root._codeText()
  }

  // Touching the HSV fields is a color pick, not code entry. Settle a focused
  // code field first, so R and the tool letters stay live even while the
  // picker itself is still open.
  function _releaseCodeBeforePick() {
    if (inkCode.focused) root._settleCode()
  }

  function _pickAt(x, y, w, h) {
    if (!(w > 0) || !(h > 0)) return
    root._releaseCodeBeforePick()
    root._pickSat = Math.max(0, Math.min(1, x / w))
    root._pickVal = 1 - Math.max(0, Math.min(1, y / h))
    root._commitInk()
  }

  function _pickHueAt(x, w) {
    if (!(w > 0)) return
    root._releaseCodeBeforePick()
    root._pickHue = Math.max(0, Math.min(1, x / w))
    root._commitInk()
  }

  // The tile's position in panel coordinates, summed by hand. `mapToItem()`
  // cannot be used in this binding: it is a C++ helper, so the QML binding
  // engine does not see the x/y reads inside it and the point is captured
  // once, before the rows lay out (the old picker opened at the panel's
  // top-left). Reading x/y on every ancestor makes the anchor reactive to
  // layout and the bar insets; the Flickable's contentY is part of the sum
  // too, or scrolling the controls leaves the card where the tile used to be.
  function _tilePoint() {
    let x = 0
    let y = 0
    let node = pickerTile
    while (node && node !== root) {
      x += node.x
      y += node.y
      if (node === flick) y -= flick.contentY
      node = node.parent
    }
    return Qt.point(x, y)
  }

  // Seed the working triple from the live ink. A grey has no hue (Qt answers
  // -1), so the last chosen hue survives instead of snapping to red.
  function _openPicker() {
    const c = inkProbe.color
    if (c.hsvHue >= 0) root._pickHue = c.hsvHue
    root._pickSat = Math.max(0.001, c.hsvSaturation)
    root._pickVal = c.hsvValue
    root._pickerOpen = true
    inkCode.text = root._codeText()
  }

  signal adjustMoved(string key, real value)
  signal toolSelected(string tool)
  signal inkSelected(string color)
  signal customInkSelected(string color)
  signal penWidthMoved(real width)
  signal fontSizeMoved(int size)
  signal undoRequested()
  signal redoRequested()
  signal clearRequested()
  signal rotateRequested(int direction)
  signal resetRequested()
  signal cropRequested()
  signal saveRequested()
  signal saveAsRequested()
  signal copyRequested()
  // The picker's code field owns the keyboard while it is focused. Closing
  // the card must hand focus back, or the viewer's single-letter shortcuts
  // (R, B, H, ...) stop working until the window is reactivated.
  signal keyboardReleased()
  signal resetAllRequested()
  signal doneRequested()

  implicitWidth: 320
  width: 320
  clip: true
  color: Ui.solid("background_1")

  // A dock edge rather than a card outline. The panel is flush with the
  // window's right edge and runs from the toolbar to the status bar.
  Rectangle {
    anchors.left: parent.left
    anchors.top: parent.top
    anchors.bottom: parent.bottom
    width: 1
    color: Ui.tint("foreground_0", 0.14)
  }

  function _showTip(anchor, text) {
    root._tipAnchor = anchor
    root._tipText = String(text)
  }

  function _hideTip(anchor) {
    if (root._tipAnchor !== anchor) return
    root._tipAnchor = null
    root._tipText = ""
  }

  property Item _tipAnchor: null
  property string _tipText: ""

  // ---- scrolling controls ----
  Flickable {
    id: flick

    anchors.left: parent.left
    anchors.right: parent.right
    anchors.top: parent.top
    anchors.topMargin: root.topInset + 12
    anchors.bottom: footer.top
    contentWidth: width
    contentHeight: body.height + 24
    clip: true
    boundsBehavior: Flickable.StopAtBounds
    // Scrolling moves the tile the popover is pinned to, so the popover
    // closes instead of hanging beside a color it no longer names.
    onMovementStarted: root._closePicker()

    Column {
      id: body

      x: 14
      width: flick.width - 28
      spacing: 10

      // ---- adjust ----
      Column {
        width: parent.width
        spacing: 10
        opacity: root.cropActive || root.busy ? Ui.disabledOpacity : 1
        enabled: !root.cropActive && !root.busy
        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }

        SectionTitle {
          text: "ADJUST"
        }

        Repeater {
          model: root.adjustSliders

          delegate: SliderRow {
            required property var modelData

            width: parent.width
            label: modelData.label
            value: Number(root.adjust[modelData.key]) || 0
            from: modelData.min
            to: modelData.max
            step: modelData.step
            resetValue: 0
            bipolar: true
            valueText: PhotoAdjust.valueText(root.adjust, modelData.key)
            onMoved: function(v) { root.adjustMoved(modelData.key, v) }
          }
        }
      }

      // ---- markup ----
      Column {
        width: parent.width
        spacing: 10
        opacity: root.cropActive || root.busy ? Ui.disabledOpacity : 1
        enabled: !root.cropActive && !root.busy
        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }

        SectionTitle {
          text: "MARKUP"
        }

        Grid {
          // Five equal cells stretch across the pane; the ten tools take
          // two rows rather than leaving the second row short on the right.
          anchors.horizontalCenter: parent.horizontalCenter
          width: Math.floor((parent.width - 20) / 5) * 5 + 20
          columns: 5
          spacing: 5

          Repeater {
            model: root.toolList

            delegate: ToolButton {
              required property string modelData

              readonly property var meta: root.toolMeta[modelData]

              icon: meta !== undefined ? meta.icon : ""
              label: meta !== undefined ? meta.label : modelData
              tip: meta !== undefined ? meta.tip : modelData
              active: root.tool === modelData
              enabled: modelData !== "eraser" || root.hasInk
              onClicked: root.toolSelected(modelData)
            }
          }
        }

        SliderRow {
          width: parent.width
          visible: root.textMode
          label: "Text size"
          value: root.fontSize
          from: 10
          to: 120
          step: 1
          resetValue: 28
          displayDecimals: 0
          displaySuffix: " px"
          onMoved: function(v) { root.fontSizeMoved(Math.round(v)) }
        }

        SliderRow {
          width: parent.width
          visible: !root.textMode
          // A brush width needs no title of its own: the track and its pixel
          // readout are the control.
          label: ""
          value: root.penWidth
          from: 1
          to: 32
          step: 1
          resetValue: 3
          displayDecimals: 0
          displaySuffix: " px"
          onMoved: function(v) { root.penWidthMoved(v) }
        }

      Row {
        // Nine 26px tiles plus eight 6px gaps, centered as one palette. The
        // custom tile is the ninth and participates in the same row. The
        // explicit width keeps the centering on the palette itself instead of
        // on a zero-width Row whose children would hang off to the right.
        anchors.horizontalCenter: parent.horizontalCenter
        width: implicitWidth
        spacing: 6

        Repeater {
          model: root.swatches

          delegate: Rectangle {
            id: swatch

            required property string modelData

            readonly property bool active: root.ink.toLowerCase() === swatch.modelData.toLowerCase()

            width: 26
            height: 26
            radius: 5
            color: swatchMa.containsMouse
              ? Qt.lighter(swatch.modelData, 1.12) : swatch.modelData
            scale: swatchMa.containsMouse ? 1.05 : 1
            border.width: active ? 2 : 1
            border.color: active ? Ui.solid("accent") : Ui.tint("foreground_0", 0.30)

            Behavior on color {
              enabled: MotionPolicy.enabled
              ColorAnimation { duration: Ui.fastMs }
            }
            Behavior on scale {
              enabled: MotionPolicy.enabled
              NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
            }

            MouseArea {
              id: swatchMa

              anchors.fill: parent
              anchors.margins: -2
              cursorShape: Qt.PointingHandCursor
              hoverEnabled: true
              onClicked: root.inkSelected(swatch.modelData)
            }

            Accessible.role: Accessible.Button
            Accessible.name: Catalog.colorName(swatch.modelData)
          }
        }

        // The ninth tile is the palette's escape hatch: it opens the HSV
        // picker for any ink the eight entries cannot spell. It sits last so
        // the palette keeps its stable positions, and it keeps the last custom
        // color instead of following whichever preset is active.
        Rectangle {
          id: pickerTile

          readonly property bool active: root.customSelectedInk

          width: 26
          height: 26
          radius: 5
          // The tile wears the last custom ink and the pipette flips to
          // whichever of black/white reads on it, so the affordance always
          // previews the color the picker will open on. Hover lifts and scales
          // it on the same clock as the eight preset swatches.
          color: pickerMa.containsMouse
            ? Qt.lighter(root.customColor, 1.12) : root.customColor
          scale: pickerMa.containsMouse ? 1.05 : 1
          border.width: active ? 2 : 1
          border.color: active ? Ui.solid("accent") : Ui.tint("foreground_0", 0.30)

          Behavior on color {
            enabled: MotionPolicy.enabled
            ColorAnimation { duration: Ui.fastMs }
          }
          Behavior on scale {
            enabled: MotionPolicy.enabled
            NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
          }

          Icon {
            anchors.centerIn: parent
            name: "pipette"
            size: 14
            colorKey: Color.contrastText(root.customColor)
          }

          MouseArea {
            id: pickerMa

            anchors.fill: parent
            anchors.margins: -2
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: {
              if (root._pickerOpen) root._closePicker()
              else root._openPicker()
            }
          }

          Accessible.role: Accessible.Button
          Accessible.name: "Custom ink color"
        }
      }

      Row {
        width: parent.width
        spacing: 6

        SmallAction {
          icon: "undo-2"
          label: "Undo"
          enabled: root.canUndo
          onClicked: root.undoRequested()
        }
        SmallAction {
          icon: "redo-2"
          label: "Redo"
          enabled: root.canRedo
          onClicked: root.redoRequested()
        }
        SmallAction {
          icon: "clear"
          label: "Clear"
          enabled: root.hasStrokes && !root.busy
          danger: true
          onClicked: root.clearRequested()
        }
      }
      }

      // ---- crop ----
      SectionTitle {
        text: "CROP"
      }

      // The one crop action owns a section of its own. While the frame is up
      // it remains live while the Adjust and Markup controls above it are
      // dimmed and inert.
      ActionButton {
        width: parent.width
        icon: "crop"
        label: root.cropActive ? "Apply crop" : "Crop"
        primary: root.cropActive
        enabled: root.active && !root.busy
        onClicked: root.cropRequested()
      }

      Column {
        width: parent.width
        spacing: 10
        opacity: root.cropActive || root.busy ? Ui.disabledOpacity : 1
        enabled: !root.cropActive && !root.busy
        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }

        SectionTitle {
          text: "ORIENTATION"
        }

        Row {
          width: parent.width
          spacing: 6

          ActionButton {
            width: (parent.width - 12) / 3
            icon: "rotate-ccw"
            label: "Left"
            onClicked: root.rotateRequested(-1)
          }
          ActionButton {
            width: (parent.width - 12) / 3
            icon: "rotate-cw"
            label: "Right"
            onClicked: root.rotateRequested(1)
          }
          ActionButton {
            width: (parent.width - 12) / 3
            icon: "scan"
            label: "Reset"
            enabled: root.viewModified && !root.busy && !root.cropActive
            onClicked: root.resetRequested()
          }
        }
      }

      SectionTitle {
        text: "FILE"
      }

      Row {
        width: parent.width
        spacing: 6

        ActionButton {
          width: (parent.width - 12) / 3
          icon: "save"
          label: "Save"
          primary: true
          // The crop frame is a draft, not part of the exported document yet.
          // Applying it (or cancelling) is the only way out of that mode, so
          // the file verbs cannot write a version without the crop on screen.
          enabled: !root.busy && !root.cropActive && root.dirty
          onClicked: root.saveRequested()
        }
        ActionButton {
          width: (parent.width - 12) / 3
          icon: "save-all"
          label: "Save as"
          enabled: !root.busy && !root.cropActive && root.dirty
          onClicked: root.saveAsRequested()
        }
        ActionButton {
          width: (parent.width - 12) / 3
          icon: "copy"
          label: root.copyBusy ? "Copying…" : "Copy"
          busy: root.copyBusy
          // Copy exports the edited document; with no edit there is nothing
          // newer than the file the context menu's Copy already offers.
          enabled: !root.busy && !root.copyBusy && !root.cropActive && root.dirty
          onClicked: root.copyRequested()
        }
      }
    }
  }

  ScrollBar {
    id: panelScroll

    anchors.right: parent.right
    anchors.rightMargin: 3
    anchors.top: flick.top
    anchors.bottom: flick.bottom
    flickable: flick
    visible: flick.contentHeight > flick.height
  }

  // ---- fixed footer: the two session actions stay reachable at any height ----
  Item {
    id: footer

    anchors.left: parent.left
    anchors.right: parent.right
    anchors.bottom: parent.bottom
    anchors.bottomMargin: root.bottomInset
    height: 58

    Rectangle {
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.top: parent.top
      height: 1
      color: Ui.tint("foreground_0", 0.10)
    }

    RowLayout {
      anchors.fill: parent
      anchors.leftMargin: 14
      anchors.rightMargin: 14
      anchors.topMargin: 11
      anchors.bottomMargin: 11
      spacing: 8

      Btn {
        Layout.fillWidth: true
        label: "Reset all"
        enabled: root.dirty && !root.busy
        onClicked: root.resetAllRequested()
      }
      Btn {
        Layout.fillWidth: true
        label: root.copyBusy ? "Copying…" : root.busy ? "Saving…" : "Done"
        primary: true
        enabled: !root.busy
        onClicked: root.doneRequested()
      }
    }
  }

  // ---- custom ink picker ----
  //
  // A panel-level popover, not a child of the swatch row: the Flickable clips
  // its body to the visible band, and a picker opened near the bottom of a
  // short window would be cut in half. It is positioned from the tile's own
  // place in panel coordinates, so scrolling cannot leave it behind.
  Rectangle {
    id: inkProbe

    visible: false
    width: 1
    height: 1
    color: root.customColor
  }

  // Dimming plate between the panel and the picker. It covers the whole
  // sidebar, so opening the picker visibly parks the editing controls; the
  // MouseArea above it takes hover as well as clicks, which is what keeps a
  // dimmed control from lighting up under the pointer.
  Rectangle {
    anchors.fill: parent
    visible: opacity > 0
    opacity: root._pickerOpen ? 1 : 0
    color: Ui.tint("background_0", 0.62)
    z: 109
    Behavior on opacity {
      enabled: MotionPolicy.enabled
      NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
    }
  }

  MouseArea {
    anchors.fill: parent
    visible: root._pickerOpen
    z: 110
    hoverEnabled: true
    acceptedButtons: Qt.AllButtons
    onWheel: function(wheel) { wheel.accepted = true }
    onClicked: root._closePicker()
  }

  // The loading veil sits above every control, including the picker. It is a
  // hit target as well as a tint, so a click during a decode cannot reach a
  // tool and start marking the wrong document.
  Rectangle {
    anchors.fill: parent
    visible: opacity > 0
    opacity: root.loading ? 1 : 0
    color: Ui.tint("background_0", 0.58)
    z: 200
    Behavior on opacity {
      enabled: MotionPolicy.enabled
      NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
    }

    MouseArea {
      anchors.fill: parent
      hoverEnabled: true
      acceptedButtons: Qt.AllButtons
      onWheel: function(wheel) { wheel.accepted = true }
      onClicked: function(mouse) { mouse.accepted = true }
    }
  }

  Rectangle {
    id: colorPicker

    readonly property var tilePoint: root._tilePoint()

    visible: root._pickerOpen
    z: 111
    width: 224
    height: pickerColumn.implicitHeight + 24
    x: Math.max(8, Math.min(root.width - width - 8,
      Math.round(tilePoint.x + pickerTile.width / 2 - width / 2)))
    // Always below its button, as asked. In a very short panel the card is
    // pulled up only enough to stay inside the panel; it never jumps above
    // the tile.
    y: Math.max(8, Math.min(tilePoint.y + pickerTile.height + 8,
      Math.max(8, root.height - height - 8)))
    radius: RoundingPolicy.radius
    color: Ui.solid("background_1")
    border.width: 1
    border.color: Ui.tint("foreground_0", 0.26)

    Column {
      id: pickerColumn

      x: 12
      y: 12
      width: parent.width - 24
      spacing: 10

      // Saturation across, value down. Three stacked fills, the same
      // construction every HSV field uses: the hue as a base, white fading in
      // from the left, black fading in from the bottom.
      Item {
        id: svField

        width: parent.width
        height: 120
        clip: true

        Rectangle {
          anchors.fill: parent
          radius: 4
          color: Qt.hsva(root._pickHue, 1, 1, 1)
        }

        Rectangle {
          anchors.fill: parent
          radius: 4
          gradient: Gradient {
            orientation: Gradient.Horizontal
            GradientStop { position: 0.0; color: "#ffffffff" }
            GradientStop { position: 1.0; color: "#00ffffff" }
          }
        }

        Rectangle {
          anchors.fill: parent
          radius: 4
          gradient: Gradient {
            GradientStop { position: 0.0; color: "#00000000" }
            GradientStop { position: 1.0; color: "#ff000000" }
          }
        }

        // A two-ring marker stays visible over both the white and the black
        // end of the field, where a single ring would disappear.
        Rectangle {
          id: svMarker

          width: 14
          height: 14
          radius: 7
          // Clamped inside the field so the ring is never half-clipped at an
          // edge, where the chosen color is exactly what it has to show.
          x: Math.max(0, Math.min(svField.width - width,
            root._pickSat * svField.width - width / 2))
          y: Math.max(0, Math.min(svField.height - height,
            (1 - root._pickVal) * svField.height - height / 2))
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
        }
      }

      Item {
        id: hueField

        width: parent.width
        height: 16

        Rectangle {
          anchors.verticalCenter: parent.verticalCenter
          width: parent.width
          height: 12
          radius: 6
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
          width: 8
          height: 16
          radius: 4
          anchors.verticalCenter: parent.verticalCenter
          x: root._pickHue * (hueField.width - width)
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
        }
      }

      Row {
        width: parent.width
        height: inkCode.height
        spacing: 8

        Rectangle {
          anchors.verticalCenter: parent.verticalCenter
          width: 24
          height: 24
          radius: 5
          color: root.customColor
          border.width: 1
          border.color: Ui.tint("foreground_0", 0.35)
        }

        // The code is editable and speaks every format Color.parse knows
        // (hex, rgb/rgba, hsl/hsla, hsv/hsva): the same parser and the same
        // field component the bar's ColorPicker island uses. The field owns
        // the caret while focused; the canonical hex is written back on
        // Enter, focus loss, or Escape.
        InputField {
          id: inkCode

          width: parent.width - 24 - parent.spacing
          height: Ui.buttonHeight
          clearable: false
          placeholder: "Type a color code"
          fontSize: Ui.fontM
          text: root._codeText()
          onEdited: function(text) {
            root._codeEditing = true
            root._applyCode(text)
          }
          onAccepted: root._settleCode()
          onEscaped: root._settleCode()
          onFocusedChanged: {
            if (!focused && root._codeEditing) root._settleCode()
          }
        }
      }
    }
  }

  // One tooltip layer above the scrolling body. Hovering a tool names it;
  // color tiles lift their own color instead of opening a bubble. The shared
  // ToolTip keeps the bubble in panel coordinates, so the Flickable's clip
  // cannot cut it, and fades it instead of toggling it in one frame.
  ToolTip {
    id: toolTip

    host: root
    anchorItem: root._tipAnchor
    label: root._tipText
    open: root._tipAnchor !== null && root._tipText !== ""
  }

  // ---- local controls ----

  component SectionTitle: Text {
    color: Ui.tint("foreground_0", 0.58)
    font.pixelSize: Ui.fontM
    font.family: Ui.fontFamily
    font.weight: Font.DemiBold
    font.letterSpacing: 1.1
  }

  component Btn: Rectangle {
    id: btn

    property string label: ""
    property bool primary: false

    signal clicked()

    implicitWidth: Math.max(72, lbl.implicitWidth + 24)
    implicitHeight: 34
    radius: RoundingPolicy.radius
    opacity: btn.enabled ? 1 : Ui.disabledOpacity
    Behavior on opacity {
      enabled: MotionPolicy.enabled
      NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
    }
    color: !btn.enabled ? Ui.tint("foreground_0", 0.05)
      : btn.primary
        ? (ma.pressed ? Qt.darker(Ui.solid("accent"), 1.08)
          : (ma.containsMouse ? Qt.lighter(Ui.solid("accent"), 1.08) : Ui.solid("accent")))
        : (ma.pressed ? Ui.tint("foreground_0", 0.16)
          : (ma.containsMouse ? Ui.tint("foreground_0", 0.10) : "transparent"))
    border.width: 1
    border.color: btn.primary ? Ui.tint("accent", 0.85)
      : (btn.enabled ? Ui.tint("foreground_0", 0.20) : Ui.tint("foreground_0", 0.10))

    Behavior on color {
      enabled: MotionPolicy.enabled
      ColorAnimation { duration: Ui.fastMs }
    }

    Text {
      id: lbl

      anchors.centerIn: parent
      text: btn.label
      color: btn.primary ? Ui.solid("background_0") : Ui.solid("foreground_0")
      font.pixelSize: Ui.fontM
      font.family: Ui.fontFamily
      font.weight: btn.primary ? Font.DemiBold : Font.Normal
    }

    MouseArea {
      id: ma

      anchors.fill: parent
      enabled: btn.enabled
      hoverEnabled: btn.enabled
      cursorShape: btn.enabled ? Qt.PointingHandCursor : Qt.ArrowCursor
      onClicked: btn.clicked()
    }

    Accessible.role: Accessible.Button
    Accessible.name: btn.label
  }

  component ToolButton: Rectangle {
    id: tb

    property string icon: ""
    property string label: ""
    property string tip: ""
    property bool active: false

    signal clicked()

    width: Math.floor((parent.width - 4 * 5) / 5)
    height: 36
    radius: RoundingPolicy.radius
    opacity: tb.enabled ? 1 : Ui.disabledOpacity
    color: !tb.enabled ? "transparent"
      : tb.active ? Ui.tint("accent", 0.20)
        : (ma.containsMouse ? Ui.tint("foreground_0", 0.10) : "transparent")
    border.width: tb.active ? 1 : 0
    border.color: tb.enabled ? Ui.tint("accent", 0.7) : Ui.tint("foreground_0", 0.12)

    Behavior on opacity {
      enabled: MotionPolicy.enabled
      NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
    }
    Behavior on color {
      enabled: MotionPolicy.enabled
      ColorAnimation { duration: Ui.fastMs }
    }

    Icon {
      anchors.centerIn: parent
      name: tb.icon
      size: 18
      colorKey: tb.active ? "accent" : "foreground_0"
    }

    MouseArea {
      id: ma

      anchors.fill: parent
      enabled: tb.enabled
      hoverEnabled: tb.enabled
      cursorShape: tb.enabled ? Qt.PointingHandCursor : Qt.ArrowCursor
      onEntered: if (tb.enabled) root._showTip(tb, tb.tip)
      onExited: root._hideTip(tb)
      onClicked: tb.clicked()
    }

    Accessible.role: Accessible.Button
    // The spoken name is the tool, not its shortcut hint. The tooltip keeps
    // the key for sighted users; a screen reader should hear "Brush", not
    // "Brush (B)".
    Accessible.name: tb.label !== "" ? tb.label : tb.tip
  }

  component SmallAction: Rectangle {
    id: sa

    property string icon: ""
    property string label: ""
    property bool danger: false

    signal clicked()

    width: (parent.width - 12) / 3
    height: 28
    radius: RoundingPolicy.radius
    opacity: sa.enabled ? 1 : Ui.disabledOpacity
    Behavior on opacity {
      enabled: MotionPolicy.enabled
      NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
    }
    color: !sa.enabled ? "transparent"
      : (ma.pressed ? Ui.tint("foreground_0", 0.14)
        : (ma.containsMouse ? Ui.tint("foreground_0", 0.07) : "transparent"))
    border.width: 1
    border.color: sa.enabled ? Ui.tint("foreground_0", 0.16) : Ui.tint("foreground_0", 0.09)

    Behavior on color {
      enabled: MotionPolicy.enabled
      ColorAnimation { duration: Ui.fastMs }
    }

    Row {
      anchors.centerIn: parent
      spacing: 5

      Icon {
        name: sa.icon
        size: 13
        colorKey: sa.danger ? "red" : "foreground_0"
      }

      Text {
        text: sa.label
        color: sa.danger ? Ui.solid("red") : Ui.tint("foreground_0", 0.82)
        font.pixelSize: Ui.fontS
        font.family: Ui.fontFamily
      }
    }

    MouseArea {
      id: ma

      anchors.fill: parent
      enabled: sa.enabled
      hoverEnabled: sa.enabled
      cursorShape: sa.enabled ? Qt.PointingHandCursor : Qt.ArrowCursor
      // Consume the secondary press too: letting it fall through reached
      // the picture below and could trigger a viewer action the button was
      // never asked to perform.
      acceptedButtons: Qt.LeftButton | Qt.RightButton
      onClicked: function(mouse) {
        if (mouse.button === Qt.LeftButton) sa.clicked()
      }
    }

    Accessible.role: Accessible.Button
    Accessible.name: sa.label
  }

  component ActionButton: Rectangle {
    id: ab

    property string icon: ""
    property string label: ""
    property bool primary: false
    property bool busy: false
    property real busyPulse: 0

    signal clicked()

    implicitWidth: Math.max(110, al.implicitWidth + 48)
    implicitHeight: 32
    radius: RoundingPolicy.radius
    opacity: ab.busy ? 1 : ab.enabled ? 1 : Ui.disabledOpacity
    Behavior on opacity {
      enabled: MotionPolicy.enabled
      NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
    }
    color: ab.busy ? Ui.tint("accent", 0.10)
      : !ab.enabled ? Ui.tint("foreground_0", 0.05)
      : ab.primary
        ? (ma.pressed ? Ui.tint("accent", 0.34)
          : (ma.containsMouse ? Ui.tint("accent", 0.28) : Ui.tint("accent", 0.18)))
        : (ma.pressed ? Ui.tint("foreground_0", 0.14)
          : (ma.containsMouse ? Ui.tint("foreground_0", 0.10) : "transparent"))
    border.width: 1
    border.color: ab.enabled
      ? (ab.primary ? Ui.tint("accent", 0.75) : Ui.tint("foreground_0", 0.18))
      : Ui.tint("foreground_0", 0.10)

    Behavior on color {
      enabled: MotionPolicy.enabled
      ColorAnimation { duration: Ui.fastMs }
    }

    // The Copy action's progress is an indeterminate accent wash. It is a
    // sibling below the label, so the icon and text stay readable while it
    // runs; reduced motion keeps a steady tint instead of pulsing.
    Rectangle {
      anchors.fill: parent
      radius: parent.radius
      color: Ui.tint("accent", 0.25)
      opacity: ab.busy
        ? (MotionPolicy.enabled ? 0.22 + 0.42 * ab.busyPulse : 0.34) : 0
      visible: opacity > 0
    }
    SequentialAnimation {
      running: ab.busy && MotionPolicy.enabled
      loops: Animation.Infinite
      NumberAnimation {
        target: ab
        property: "busyPulse"
        from: 0
        to: 1
        duration: MotionPolicy.scaled(620)
        easing.type: Easing.InOutSine
      }
      NumberAnimation {
        target: ab
        property: "busyPulse"
        from: 1
        to: 0
        duration: MotionPolicy.scaled(620)
        easing.type: Easing.InOutSine
      }
    }

    Row {
      anchors.centerIn: parent
      spacing: 7

      Icon {
        name: ab.icon
        size: 16
        colorKey: ab.primary ? "accent" : "foreground_0"
      }

      Text {
        id: al

        text: ab.label
        color: ab.primary ? Ui.solid("accent") : Ui.solid("foreground_0")
        font.pixelSize: Ui.fontM
        font.family: Ui.fontFamily
        font.weight: ab.primary ? Font.DemiBold : Font.Normal
      }
    }

    MouseArea {
      id: ma

      anchors.fill: parent
      enabled: ab.enabled
      hoverEnabled: ab.enabled
      cursorShape: ab.enabled ? Qt.PointingHandCursor : Qt.ArrowCursor
      // Apply crop is the button this matters for: a right click must not
      // fall through to the picture's own secondary action and leave the
      // crop session. It is swallowed, not treated as a left click.
      acceptedButtons: Qt.LeftButton | Qt.RightButton
      onClicked: function(mouse) {
        if (mouse.button === Qt.LeftButton) ab.clicked()
      }
    }

    Accessible.role: Accessible.Button
    Accessible.name: ab.label
  }
}
