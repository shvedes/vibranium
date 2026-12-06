pragma ComponentBehavior: Bound

import QtQuick
import qs.common
import "CanvasTheme.js" as Theme
import "CanvasModel.js" as Model
import "../../../common/math/Color.js" as Color

// Right-hand style inspector. It reads the host's projected style (the
// primary selection's values, or the defaults for the next shape) and writes
// every change back through the host, so a property is never edited in two
// places at once.
Item {
  id: root
  objectName: "canvasStylePanel"

  property var host: null
  property int styleRevision: 0
  property Item tipHost: null
  property Item _tipAnchor: null
  property string _tipLabel: ""

  // The free color picker. The palette tiles keep their named document
  // colors; this writes an ordinary #rrggbb value into the same field, so
  // every renderer reads one color path.
  property bool customOpen: false
  property string customColor: "#ff5555"
  property real customHue: 0
  property real customSat: 1
  property real customVal: 1

  readonly property Item _tipHost: root.tipHost !== null ? root.tipHost : root.parent

  readonly property bool hasSelection: root.host !== null && root.host.selection.length > 0
  readonly property var primary: root.host !== null ? root.host.primaryShape() : null
  readonly property string kind: root.primary !== null ? root.primary.type : (root.host !== null ? root.host.tool : "select")
  readonly property var style: {
    void root.styleRevision
    return root.host !== null ? root.host.styleSnapshot() : ({})
  }
  // The opacity section wears the live document color. The tile is drawn over
  // a checkerboard with the same alpha the slider is writing, so dragging the
  // bar shows the resulting transparency immediately.
  readonly property real currentOpacity: {
    const v = root.style.opacity
    if (v === undefined || v === null || isNaN(Number(v))) return 1
    return Math.max(0, Math.min(1, Number(v)))
  }
  readonly property string currentInk: {
    const name = root.style.color === undefined ? "black" : root.style.color
    if (Theme.isHex(name)) return String(name)
    return Theme.swatch(Theme.palette(root.host !== null ? root.host.dark : false), name).solid
  }
  readonly property color currentColor: {
    const c = Color.parse(root.currentInk)
    return c === null ? "transparent" : Qt.rgba(c.r, c.g, c.b, root.currentOpacity)
  }

  // The selected colour tile wears the alpha preview: a checkerboard under the
  // live colour, so dragging opacity reveals the board in the tile itself
  // instead of in a second swatch beside the strip. The tile is a 2x2 SVG and
  // Image.Tile repeats it, so the whole palette shares one decoded texture.
  function _checkerUrl() {
    void root.styleRevision
    const base = String(Ui.solid("background_2"))
    const ink = String(Ui.solid("foreground_1"))
    if (base === "" || ink === "") return ""
    const svg = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 2 2">'
      + '<rect width="2" height="2" fill="' + base + '"/>'
      + '<path fill="' + ink + '" fill-opacity="0.25"'
      + ' d="M0 0h1v1H0zM1 1h1v1H1z"/></svg>'
    return "data:image/svg+xml;utf8," + encodeURIComponent(svg)
  }

  function resetOpacity() {
    if (root.host !== null && root.currentOpacity < 0.999) root.host.applyStyle("opacity", 1)
  }

  function _setOpacityAt(x, w) {
    if (!(w > 0) || root.host === null) return
    const stepped = Math.round(Math.max(0, Math.min(1, x / w)) * 100) / 100
    if (Math.abs(root.currentOpacity - stepped) < 0.0001) return
    root.host.applyStyle("opacity", stepped)
  }
  readonly property string previewDrawFamily: root.host !== null ? root.host.drawFamily : "sans-serif"
  // Label placement only describes a label that exists. A plain shape still
  // has an align/valign default, but showing the controls before any text is
  // added reads as a misplaced section; the same applies to an empty note or
  // arrow.
  readonly property bool hasLabel: {
    void root.styleRevision
    return root.primary !== null && String(root.primary.text || "") !== ""
  }

  // Actions the current selection can actually use. A disabled slot still
  // occupies its place, so the grid does not reflow as the selection changes.
  function actionEnabled(id) {
    void root.styleRevision
    const host = root.host
    if (host === null) return false
    // These commands operate on a selection. While a creation tool is armed,
    // the next canvas press creates instead of selecting, so the commands are
    // not applicable and stay visibly disabled even if the old selection is
    // still around.
    if (host.tool !== "select") return false
    const count = host.selection.length
    if (count === 0) return false
    const s = host.primaryShape()
    const kind = s !== null ? s.type : ""
    if (id === "group" || id.indexOf("align-") === 0) return count >= 2
    if (id.indexOf("distribute-") === 0) return count >= 3
    if (id === "ungroup") {
      for (let i = 0; i < host.selection.length; i++) {
        const shape = Model.shapeById(host.doc, host.selection[i])
        if (shape !== null && shape.type === "group") return true
      }
      return false
    }
    if (id === "crop") return count === 1 && kind === "image"
    if (id === "edit") return count === 1 && (kind === "text" || kind === "note"
      || kind === "geo" || kind === "arrow" || kind === "frame")
    return true
  }

  function _hex2(value) {
    const n = Math.max(0, Math.min(255, Math.round(Number(value) * 255)))
    return (n < 16 ? "0" : "") + n.toString(16)
  }

  function _customFromHsv() {
    const c = Qt.hsva(root.customHue, root.customSat, root.customVal, 1)
    return "#" + root._hex2(c.r) + root._hex2(c.g) + root._hex2(c.b)
  }

  function _seedCustom() {
    let c = Color.parse(root.style.color)
    if (c === null && root.host !== null) {
      const sw = Theme.swatch(Theme.palette(root.host.dark), root.style.color)
      c = Color.parse(sw.solid)
    }
    if (c === null) c = Color.parse(root.customColor)
    if (c === null) c = Color.parse("#ff5555")
    root.customColor = Color.hex6(c)
    const hsv = Color.rgbToHsv(c.r, c.g, c.b)
    if (hsv.s > 0 && hsv.v > 0) root.customHue = hsv.h / 360
    root.customSat = Math.max(0.001, hsv.s)
    root.customVal = hsv.v
  }

  function openCustom() {
    root._seedCustom()
    root.customOpen = true
  }

  function closeCustom() {
    root.customOpen = false
    if (root.host !== null && typeof root.host.restoreFocus === "function") root.host.restoreFocus()
  }

  function _applyCustom() {
    if (root.host === null) return
    if (String(root.style.color).toLowerCase() === root.customColor.toLowerCase()) return
    root.host.applyStyle("color", root.customColor)
  }

  function _pickAt(x, y, w, h) {
    if (!(w > 0) || !(h > 0)) return
    root.customSat = Math.max(0, Math.min(1, x / w))
    root.customVal = 1 - Math.max(0, Math.min(1, y / h))
    root.customColor = root._customFromHsv()
  }

  function _pickHueAt(x, w) {
    if (!(w > 0)) return
    root.customHue = Math.max(0, Math.min(1, x / w))
    root.customColor = root._customFromHsv()
  }

  function _acceptCode(text) {
    const c = Color.parse(String(text || ""))
    if (c === null) return false
    root.customColor = Color.hex6(c)
    const hsv = Color.rgbToHsv(c.r, c.g, c.b)
    if (hsv.s > 0 && hsv.v > 0) root.customHue = hsv.h / 360
    root.customSat = Math.max(0.001, hsv.s)
    root.customVal = hsv.v
    root._applyCustom()
    return true
  }

  // Conditional style families share one reveal primitive. The swap is a
  // single frame, as it was before the tween: the section occupies its space
  // while shown and disappears entirely when it is not.
  component RevealSection: Item {
    id: reveal

    property bool shown: false
    default property alias content: revealContent.data

    width: parent ? parent.width : 0
    implicitHeight: shown ? revealContent.implicitHeight : 0
    height: implicitHeight
    opacity: shown ? 1 : 0
    visible: shown
    enabled: shown
    clip: true

    Column {
      id: revealContent
      width: reveal.width
      spacing: 4
    }
  }

  // Opacity belongs to the colour row, not to a section of its own: the strip
  // edits the same ink the swatches above it choose.
  component OpacityControl: Column {
    id: opacityControl

    width: parent ? parent.width : 0
    spacing: 6

    // The reset target is a sibling of the Row, not a child of it: a
    // fill-anchored MouseArea inside a positioner stops the Row from laying
    // out, which collapsed this heading to zero height and painted it under
    // the strip.
    Item {
      id: opacityHeaderBox
      width: parent.width
      height: opacityHeader.implicitHeight

      Row {
        id: opacityHeader
        width: parent.width
        spacing: 6

        // The title becomes the reset affordance only while there is
        // something to reset; at full opacity it stays an ordinary heading.
        Text {
          id: opacityTitle
          objectName: "canvasOpacityTitle"
          text: opacityHeaderMouse.containsMouse && root.currentOpacity < 0.999
            ? "Reset" : "Opacity"
          color: opacityHeaderMouse.containsMouse && root.currentOpacity < 0.999
            ? Ui.solid("accent") : Ui.tint("foreground_1", 0.75)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontM
          font.bold: true
        }

        Text {
          objectName: "canvasOpacityPercent"
          text: Math.round(root.currentOpacity * 100) + "%"
          color: Ui.solid("accent")
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontS
          font.bold: true
        }
      }

      MouseArea {
        id: opacityHeaderMouse
        anchors.fill: parent
        hoverEnabled: true
        acceptedButtons: Qt.LeftButton
        cursorShape: root.currentOpacity < 0.999
          ? Qt.PointingHandCursor : Qt.ArrowCursor
        objectName: "canvasOpacityHeaderMouse"
        onClicked: root.resetOpacity()
      }
    }

    Item {
      id: opacityBar
      objectName: "canvasOpacityBar"

      width: parent.width
      height: 16

      Rectangle {
        anchors.fill: parent
        radius: RoundingPolicy.radius
        color: Ui.solid("background_2")
      }

      Rectangle {
        objectName: "canvasOpacityBarFill"
        width: Math.max(0, opacityBar.width * root.currentOpacity)
        height: opacityBar.height
        radius: RoundingPolicy.radius
        color: Ui.solid("foreground_0")
      }

      // The fill edge is the value; this hairline keeps the position
      // readable even when the colour itself is nearly transparent.
      Rectangle {
        visible: root.currentOpacity > 0.001 && root.currentOpacity < 0.999
        x: Math.max(0, Math.min(opacityBar.width - width,
          opacityBar.width * root.currentOpacity - width / 2))
        width: 2
        height: opacityBar.height
        color: Ui.solid("foreground_0")
        opacity: 0.75
      }

      MouseArea {
        anchors.fill: parent
        cursorShape: Qt.PointingHandCursor
        onPressed: mouse => root._setOpacityAt(mouse.x, opacityBar.width)
        onPositionChanged: mouse => {
          if (pressed) root._setOpacityAt(mouse.x, opacityBar.width)
        }
      }
    }
  }

  // Wide enough for the longest chip label (Pattern) and the seven color
  // columns without clipping the last one.
  width: 276
  implicitWidth: width

  Rectangle {
    anchors.fill: parent
    color: Ui.solid("background_1")
    border.width: 1
    // Opaque blend: the border does not sit on top of the fill, so a
    // translucent edge would expose the canvas under the inspector.
    border.color: Ui.mix("background_1", "foreground_1", 0.08)
  }

  Flickable {
    id: scroll

    anchors.fill: parent
    anchors.margins: 12
    contentWidth: width
    contentHeight: body.implicitHeight
    clip: true
    boundsBehavior: Flickable.StopAtBounds

    Column {
      id: body

      width: scroll.width
      spacing: 12

      Row {
        width: parent.width
        spacing: 6

        Text {
          id: styleTitle
          objectName: "canvasStyleTitle"
          text: "Style"
          color: Ui.solid("foreground_0")
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontL
          font.bold: true
        }

        // The same section rule the media viewer puts after a shelf title:
        // the heading ends where the hairline begins and the line runs to the
        // end of the row, leaving the selection count its own slot.
        Divider {
          objectName: "canvasStyleTitleRule"
          width: Math.max(0, parent.width - styleTitle.implicitWidth
            - selectionLabel.width - 2 * parent.spacing)
          anchors.verticalCenter: parent.verticalCenter
          color: Ui.tint("foreground_0", 0.14)
        }

        Text {
          id: selectionLabel
          anchors.verticalCenter: parent.verticalCenter
          text: root.hasSelection ? root.host.selection.length + " selected" : ""
          color: Ui.tint("foreground_1", 0.7)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontXs
          elide: Text.ElideRight
          // Let the count take only the width it needs so the rule reaches
          // nearly to the pane edge; an empty count gives its space back
          // entirely. The cap keeps a multi-digit count from eating the row.
          width: root.hasSelection ? Math.min(100, implicitWidth) : 0
          horizontalAlignment: Text.AlignRight
        }
      }

      Text {
        text: "Color"
        color: Ui.tint("foreground_1", 0.75)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontM
        font.bold: true
      }

      Grid {
        id: colorGrid
        objectName: "canvasColorGrid"
        width: parent.width
        columns: 7
        spacing: 6

        Repeater {
          model: Theme.colors

          delegate: Rectangle {
            id: swatch
            objectName: "canvasColorTile_" + swatch.modelData

            required property string modelData
            readonly property bool selected: root.style.color === swatch.modelData
            width: (colorGrid.width - 6 * (colorGrid.columns - 1)) / colorGrid.columns
            height: width
            radius: RoundingPolicy.radius
            // The selected tile shows its ink through the live alpha; the
            // checker underneath is what makes that alpha legible.
            color: swatch.selected ? "transparent"
              : Theme.swatch(Theme.palette(root.host !== null ? root.host.dark : false), swatch.modelData).solid
            border.width: swatch.selected ? 2 : 1
            border.color: swatch.selected
              ? Ui.solid("accent") : Ui.tint("foreground_1", 0.3)

            Behavior on border.color { ColorAnim {} }

            Image {
              objectName: "canvasColorChecker_" + swatch.modelData
              anchors.fill: parent
              anchors.margins: swatch.border.width
              visible: swatch.selected
              source: swatch.selected ? root._checkerUrl() : ""
              fillMode: Image.Tile
              smooth: false
              sourceSize: Qt.size(Math.max(4, Math.round(width / 3)),
                Math.max(4, Math.round(height / 3)))
            }

            Rectangle {
              objectName: "canvasColorAlphaFill_" + swatch.modelData
              anchors.fill: parent
              anchors.margins: swatch.border.width
              visible: swatch.selected
              z: 1
              radius: Math.max(0, swatch.radius - swatch.border.width)
              color: root.currentColor
            }

            MouseArea {
              anchors.fill: parent
              cursorShape: Qt.PointingHandCursor
              onClicked: root.host.applyStyle("color", swatch.modelData)
            }
          }
        }

        Rectangle {
          id: customTile
          objectName: "canvasCustomColorTile"

          readonly property real cell: (colorGrid.width - 6 * (colorGrid.columns - 1)) / colorGrid.columns
          readonly property bool selected: Theme.isHex(root.style.color)
          // The ink the tile wears, and the ground the pipette is drawn on:
          // the live custom color, or the active #rrggbb selection.
          readonly property string ink: Theme.isHex(root.style.color) ? root.style.color : root.customColor
          width: cell
          height: cell
          radius: RoundingPolicy.radius
          color: customTile.selected ? "transparent" : customTile.ink
          border.width: customTile.selected ? 2 : 1
          border.color: customTile.selected
            ? Ui.solid("accent") : Ui.tint("foreground_1", 0.3)

          Behavior on border.color { ColorAnim {} }

          Image {
            objectName: "canvasCustomColorChecker"
            anchors.fill: parent
            anchors.margins: customTile.border.width
            visible: customTile.selected
            source: customTile.selected ? root._checkerUrl() : ""
            fillMode: Image.Tile
            smooth: false
            sourceSize: Qt.size(Math.max(4, Math.round(width / 3)),
              Math.max(4, Math.round(height / 3)))
          }

          Rectangle {
            objectName: "canvasCustomColorFill"
            anchors.fill: parent
            anchors.margins: customTile.border.width
            visible: customTile.selected
            z: 1
            radius: Math.max(0, customTile.radius - customTile.border.width)
            color: root.currentColor
          }

          Icon {
            anchors.centerIn: parent
            z: 2
            name: "pipette"
            size: 15
            // Same pick the media viewer's palette tile makes: the glyph
            // flips to black/white based on the ground it sits on.
            colorKey: Color.contrastText(Color.parse(customTile.ink))
          }

          MouseArea {
            anchors.fill: parent
            cursorShape: Qt.PointingHandCursor
            onClicked: root.customOpen ? root.closeCustom() : root.openCustom()
          }
        }
      }

      OpacityControl {}

      Text {
        text: "Fill"
        color: Ui.tint("foreground_1", 0.75)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontM
        font.bold: true
      }

      Grid {
        objectName: "canvasFillGrid"
        width: parent.width
        // Four fills share the row; every chip is an equal quarter of the pane.
        columns: 4
        spacing: 4

        Repeater {
          model: Theme.fills

          delegate: Rectangle {
            id: fillChip

            required property var modelData
            width: (parent.width - 12) / 4
            height: 26
            // Fill is a swatch, not a pill: the chip follows the square preview.
            // Every slot keeps its resting hairline; only the active one trades
            // it for accent, so an unselected fill is still a visible target.
            radius: 0
            color: root.style.fill === fillChip.modelData.id ? Ui.tint("accent", 0.16) : "transparent"
            border.width: 1
            border.color: root.style.fill === fillChip.modelData.id
              ? Ui.tint("accent", 0.55) : Ui.tint("foreground_1", 0.16)

            Behavior on color { ColorAnim {} }
            Behavior on border.color { ColorAnim {} }

            Canvas {
              id: fillPreview
              objectName: "canvasFillPreview_" + fillChip.modelData.id

              anchors.centerIn: parent
              width: 36
              height: 18
              property string styleId: fillChip.modelData.id
              // Neutral previews keep the palette readable; only the active
              // option wears the accent, never the current document colour.
              property string ink: fillChip.modelData.id === root.style.fill
                ? Ui.solid("accent") : Ui.solid("foreground_0")

              onInkChanged: requestPaint()
              onStyleIdChanged: requestPaint()
              onPaint: {
                const ctx = getContext("2d")
                if (ctx === null) return
                ctx.clearRect(0, 0, width, height)
                // The preview is a plain swatch, not a miniature button: a
                // square, hairline rectangle reads as the fill itself.
                const x = 2, y = 3, w = 32, h = 12
                function outline() {
                  ctx.beginPath()
                  ctx.rect(x, y, w, h)
                }
                ctx.strokeStyle = ink
                ctx.fillStyle = ink
                // Filled options carry a bolder edge; empty and hatch previews
                // stay hairline so they read as strokes, not buttons.
                const filled = styleId === "solid"
                ctx.lineWidth = filled ? 2 : 1
                if (styleId === "semi") {
                  outline()
                  ctx.globalAlpha = 0.28
                  ctx.fill()
                  ctx.globalAlpha = 1
                } else if (styleId === "solid") {
                  outline()
                  ctx.fill()
                } else if (styleId === "pattern") {
                  outline()
                  ctx.save()
                  ctx.clip()
                  ctx.globalAlpha = 0.55
                  for (let i = -h; i < w + h; i += 5) {
                    ctx.beginPath()
                    ctx.moveTo(x + i, y + h)
                    ctx.lineTo(x + i + h, y)
                    ctx.stroke()
                  }
                  ctx.restore()
                }
                outline()
                ctx.stroke()
              }
            }

            MouseArea {
              anchors.fill: parent
              hoverEnabled: true
              cursorShape: Qt.PointingHandCursor
              onClicked: root.host.applyStyle("fill", fillChip.modelData.id)
              onEntered: {
                root._tipLabel = fillChip.modelData.label + " fill"
                root._tipAnchor = fillChip
              }
              onExited: {
                if (root._tipAnchor === fillChip) root._tipAnchor = null
              }
            }
          }
        }
      }

      Text {
        text: "Dash"
        color: Ui.tint("foreground_1", 0.75)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontM
        font.bold: true
      }

      Grid {
        objectName: "canvasDashGrid"
        width: parent.width
        // Three styles share the pane: with four columns the last slot was an
        // empty quarter and the row stopped short of the right edge.
        columns: 3
        spacing: 4

        Repeater {
          model: Theme.dashes

          delegate: Rectangle {
            id: dashChip

            required property var modelData
            width: (parent.width - 8) / 3
            height: 26
            radius: RoundingPolicy.radius
            color: root.style.dash === dashChip.modelData.id ? Ui.tint("accent", 0.16) : "transparent"
            border.width: 1
            border.color: root.style.dash === dashChip.modelData.id ? Ui.tint("accent", 0.55) : Ui.tint("foreground_1", 0.16)

            Behavior on color { ColorAnim {} }
            Behavior on border.color { ColorAnim {} }

            Canvas {
              id: dashPreview
              objectName: "canvasDashPreview_" + dashChip.modelData.id

              anchors.centerIn: parent
              width: 36
              height: 18
              property string styleId: dashChip.modelData.id
              property string ink: dashChip.modelData.id === root.style.dash
                ? Ui.solid("accent") : Ui.solid("foreground_0")

              onInkChanged: requestPaint()
              onStyleIdChanged: requestPaint()
              onPaint: {
                const ctx = getContext("2d")
                if (ctx === null) return
                ctx.clearRect(0, 0, width, height)
                ctx.strokeStyle = ink
                ctx.fillStyle = ink
                ctx.lineWidth = 1.8
                ctx.lineCap = "round"
                if (styleId === "dotted") {
                  // Real points, not a zero-length dash: the old preview used
                  // a visible dash length and read as a small dashed line.
                  ctx.setLineDash([])
                  for (let x = 5; x <= 31; x += 5.2) {
                    ctx.beginPath()
                    ctx.arc(x, 9, 1.35, 0, Math.PI * 2)
                    ctx.fill()
                  }
                } else {
                  if (styleId === "dashed") ctx.setLineDash([6, 4])
                  else ctx.setLineDash([])
                  ctx.beginPath()
                  ctx.moveTo(4, 9)
                  ctx.lineTo(32, 9)
                  ctx.stroke()
                }
              }
            }

            MouseArea {
              anchors.fill: parent
              hoverEnabled: true
              cursorShape: Qt.PointingHandCursor
              onClicked: root.host.applyStyle("dash", dashChip.modelData.id)
              onEntered: {
                root._tipLabel = dashChip.modelData.label + " dash"
                root._tipAnchor = dashChip
              }
              onExited: {
                if (root._tipAnchor === dashChip) root._tipAnchor = null
              }
            }
          }
        }
      }

      Text {
        text: "Size"
        color: Ui.tint("foreground_1", 0.75)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontM
        font.bold: true
      }

      Row {
        width: parent.width
        spacing: 4

        Repeater {
          model: Theme.sizes

          delegate: Rectangle {
            id: sizeChip

            required property var modelData
            width: (parent.width - 12) / 4
            height: 26
            radius: RoundingPolicy.radius
            color: root.style.size === sizeChip.modelData.id ? Ui.tint("accent", 0.16) : "transparent"
            border.width: 1
            border.color: root.style.size === sizeChip.modelData.id ? Ui.tint("accent", 0.55) : Ui.tint("foreground_1", 0.16)

            Behavior on color { ColorAnim {} }
            Behavior on border.color { ColorAnim {} }

            Text {
              anchors.centerIn: parent
              text: sizeChip.modelData.label
              color: root.style.size === sizeChip.modelData.id
                ? Ui.solid("accent") : Ui.solid("foreground_0")
              Behavior on color { ColorAnim {} }
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontXs
            }

            MouseArea {
              anchors.fill: parent
              cursorShape: Qt.PointingHandCursor
              onClicked: root.host.applyStyle("size", sizeChip.modelData.id)
            }
          }
        }
      }

      Text {
        text: "Font"
        color: Ui.tint("foreground_1", 0.75)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontM
        font.bold: true
      }

      Grid {
        width: parent.width
        columns: 4
        spacing: 4

        Repeater {
          model: Theme.fonts

          delegate: Rectangle {
            id: fontChip

            required property var modelData
            width: (parent.width - 12) / 4
            height: 26
            radius: RoundingPolicy.radius
            color: root.style.font === fontChip.modelData.id ? Ui.tint("accent", 0.16) : "transparent"
            border.width: 1
            border.color: root.style.font === fontChip.modelData.id ? Ui.tint("accent", 0.55) : Ui.tint("foreground_1", 0.16)

            Behavior on color { ColorAnim {} }
            Behavior on border.color { ColorAnim {} }

            Text {
              anchors.centerIn: parent
              text: "Aa"
              color: root.style.font === fontChip.modelData.id
                ? Ui.solid("accent") : Ui.solid("foreground_0")
              Behavior on color { ColorAnim {} }
              font.family: Theme.fontFamily(fontChip.modelData.id, root.previewDrawFamily)
              font.pixelSize: 16
            }

            MouseArea {
              anchors.fill: parent
              hoverEnabled: true
              cursorShape: Qt.PointingHandCursor
              onClicked: root.host.applyStyle("font", fontChip.modelData.id)
              onEntered: {
                root._tipLabel = fontChip.modelData.label + " font"
                root._tipAnchor = fontChip
              }
              onExited: {
                if (root._tipAnchor === fontChip) root._tipAnchor = null
              }
            }
          }
        }
      }

      RevealSection {
        objectName: "canvasRevealTextStyle"
        shown: root.hasSelection && (root.kind === "text" || root.kind === "note")

        Text {
          text: "Text style"
          color: Ui.tint("foreground_1", 0.75)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontM
          font.bold: true
        }

        Row {
          width: parent.width
          spacing: 4

          Repeater {
            model: [
              { id: "bold", glyph: "B", bold: true, italic: false, underline: false, tip: "Bold (**text**)" },
              { id: "italic", glyph: "I", bold: false, italic: true, underline: false, tip: "Italic (*text*)" },
              { id: "underline", glyph: "U", bold: false, italic: false, underline: true, tip: "Underline (__text__)" }
            ]

          delegate: Rectangle {
            id: richChip
            objectName: "canvasRichStyleChip"
            required property var modelData
            width: (parent.width - 8) / 3
            height: 30
            radius: RoundingPolicy.radius
            color: richMouse.containsMouse ? Ui.tint("foreground_1", 0.08) : "transparent"

            Behavior on color { ColorAnim {} }

            Text {
              anchors.centerIn: parent
              text: richChip.modelData.glyph
              color: Ui.solid("foreground_0")
              font.family: Ui.fontFamily
              font.pixelSize: 14
              font.bold: richChip.modelData.bold
              font.italic: richChip.modelData.italic
              font.underline: richChip.modelData.underline
            }

            MouseArea {
              id: richMouse
              anchors.fill: parent
              hoverEnabled: true
              cursorShape: Qt.PointingHandCursor
              onClicked: root.host.applyRichStyle(richChip.modelData.id)
            }
          }
        }
      }
      }

      RevealSection {
        objectName: "canvasRevealTextAlign"
        shown: root.kind === "text"

        Text {
          text: "Text align"
        color: Ui.tint("foreground_1", 0.75)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontM
        font.bold: true
      }

      Row {
        visible: root.kind === "text"
        width: parent.width
        spacing: 4

        Repeater {
          model: [{ id: "start", label: "Left" }, { id: "middle", label: "Center" }, { id: "end", label: "Right" }]

          delegate: Rectangle {
            id: alignChip
            objectName: "canvasTextAlignChip"

            required property var modelData
            width: (parent.width - 8) / 3
            height: 30
            radius: RoundingPolicy.radius
            color: root.style.textAlign === alignChip.modelData.id ? Ui.tint("accent", 0.16) : "transparent"
            border.width: 1
            border.color: root.style.textAlign === alignChip.modelData.id ? Ui.tint("accent", 0.55) : Ui.tint("foreground_1", 0.16)

            Behavior on color { ColorAnim {} }
            Behavior on border.color { ColorAnim {} }

            Text {
              anchors.centerIn: parent
              text: alignChip.modelData.label
              color: root.style.textAlign === alignChip.modelData.id
                ? Ui.solid("accent") : Ui.solid("foreground_0")
              Behavior on color { ColorAnim {} }
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontXs
            }

              MouseArea {
                anchors.fill: parent
                cursorShape: Qt.PointingHandCursor
                onClicked: root.host.applyStyle("textAlign", alignChip.modelData.id)
              }
            }
          }
        }
      }

      RevealSection {
        objectName: "canvasRevealLabel"
        shown: root.hasSelection && root.hasLabel
          && (root.kind === "geo" || root.kind === "note" || root.kind === "arrow")

        Text {
          text: "Label placement"
        color: Ui.tint("foreground_1", 0.75)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontM
        font.bold: true
      }

        Row {
          width: parent.width
          spacing: 4

        Repeater {
          model: [{ id: "start", label: "Start" }, { id: "middle", label: "Mid" }, { id: "end", label: "End" }]

          delegate: Rectangle {
            id: hChip

            required property var modelData
            objectName: "canvasLabelAlignChip"
            width: (parent.width - 8) / 3
            height: 26
            radius: RoundingPolicy.radius
            color: root.style.align === hChip.modelData.id ? Ui.tint("accent", 0.16) : "transparent"
            border.width: 1
            border.color: root.style.align === hChip.modelData.id ? Ui.tint("accent", 0.55) : Ui.tint("foreground_1", 0.16)

            Behavior on color { ColorAnim {} }
            Behavior on border.color { ColorAnim {} }

            Text {
              anchors.centerIn: parent
              text: hChip.modelData.label
              color: root.style.align === hChip.modelData.id
                ? Ui.solid("accent") : Ui.solid("foreground_0")
              Behavior on color { ColorAnim {} }
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontXs
            }

            MouseArea {
              anchors.fill: parent
              cursorShape: Qt.PointingHandCursor
              onClicked: root.host.applyStyle("align", hChip.modelData.id)
            }
          }
        }
      }

        Row {
          width: parent.width
          spacing: 4

        Repeater {
          model: [{ id: "start", label: "Top" }, { id: "middle", label: "Middle" }, { id: "end", label: "Bottom" }]

          delegate: Rectangle {
            id: vChip

            required property var modelData
            objectName: "canvasLabelValignChip"
            width: (parent.width - 8) / 3
            height: 26
            radius: RoundingPolicy.radius
            color: root.style.valign === vChip.modelData.id ? Ui.tint("accent", 0.16) : "transparent"
            border.width: 1
            border.color: root.style.valign === vChip.modelData.id ? Ui.tint("accent", 0.55) : Ui.tint("foreground_1", 0.16)

            Behavior on color { ColorAnim {} }
            Behavior on border.color { ColorAnim {} }

            Text {
              anchors.centerIn: parent
              text: vChip.modelData.label
              color: root.style.valign === vChip.modelData.id
                ? Ui.solid("accent") : Ui.solid("foreground_0")
              Behavior on color { ColorAnim {} }
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontXs
            }

            MouseArea {
              anchors.fill: parent
              cursorShape: Qt.PointingHandCursor
              onClicked: root.host.applyStyle("valign", vChip.modelData.id)
            }
          }
        }
      }
      }

      RevealSection {
        objectName: "canvasRevealArrow"
        shown: root.kind === "arrow"

        Text {
          text: "Arrow"
        color: Ui.tint("foreground_1", 0.75)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontM
        font.bold: true
      }

      Row {
        width: parent.width
        visible: root.kind === "arrow"
        spacing: 4

        Repeater {
          model: [{ id: "arc", label: "Curve" }, { id: "elbow", label: "Elbow" }]

          delegate: Rectangle {
            id: kindChip

            required property var modelData
            objectName: "canvasArrowKindChip"
            width: (parent.width - 4) / 2
            height: 26
            radius: RoundingPolicy.radius
            color: root.style.kind === kindChip.modelData.id ? Ui.tint("accent", 0.16) : "transparent"
            border.width: 1
            border.color: root.style.kind === kindChip.modelData.id ? Ui.tint("accent", 0.55) : Ui.tint("foreground_1", 0.16)

            Behavior on color { ColorAnim {} }
            Behavior on border.color { ColorAnim {} }

            Text {
              anchors.centerIn: parent
              text: kindChip.modelData.label
              color: root.style.kind === kindChip.modelData.id
                ? Ui.solid("accent") : Ui.solid("foreground_0")
              Behavior on color { ColorAnim {} }
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontXs
            }

            MouseArea {
              anchors.fill: parent
              cursorShape: Qt.PointingHandCursor
              onClicked: root.host.applyStyle("kind", kindChip.modelData.id)
            }
          }
        }
      }

        Text {
          text: "Arrowheads"
          color: Ui.tint("foreground_1", 0.75)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontM
          font.bold: true
        }

        Grid {
          width: parent.width
          columns: 4
        spacing: 4

        Repeater {
          model: Theme.arrowheads

          delegate: Rectangle {
            id: headChip

            required property var modelData
            width: (parent.width - 12) / 4
            height: 24
            radius: RoundingPolicy.radius
            color: root.style.headEnd === headChip.modelData.id ? Ui.tint("accent", 0.16) : "transparent"
            border.width: 1
            border.color: root.style.headEnd === headChip.modelData.id ? Ui.tint("accent", 0.55) : Ui.tint("foreground_1", 0.16)

            Behavior on color { ColorAnim {} }
            Behavior on border.color { ColorAnim {} }

            Text {
              anchors.centerIn: parent
              text: headChip.modelData.label
              color: root.style.headEnd === headChip.modelData.id
                ? Ui.solid("accent") : Ui.solid("foreground_0")
              Behavior on color { ColorAnim {} }
              font.family: Ui.fontFamily
              font.pixelSize: 9
            }

            MouseArea {
              anchors.fill: parent
              cursorShape: Qt.PointingHandCursor
              onClicked: root.host.applyStyle("headEnd", headChip.modelData.id)
            }
          }
        }
      }
      }

      RevealSection {
        objectName: "canvasRevealLine"
        shown: root.kind === "line"

        Text {
          text: "Line"
        color: Ui.tint("foreground_1", 0.75)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontM
        font.bold: true
      }

        Row {
          width: parent.width
          spacing: 4

        Repeater {
          model: [{ id: "line", label: "Straight" }, { id: "cubic", label: "Curved" }]

          delegate: Rectangle {
            id: splineChip

            required property var modelData
            objectName: "canvasLineSplineChip"
            width: (parent.width - 4) / 2
            height: 26
            radius: RoundingPolicy.radius
            color: root.style.spline === splineChip.modelData.id ? Ui.tint("accent", 0.16) : "transparent"
            border.width: 1
            border.color: root.style.spline === splineChip.modelData.id ? Ui.tint("accent", 0.55) : Ui.tint("foreground_1", 0.16)

            Behavior on color { ColorAnim {} }
            Behavior on border.color { ColorAnim {} }

            Text {
              anchors.centerIn: parent
              text: splineChip.modelData.label
              color: root.style.spline === splineChip.modelData.id
                ? Ui.solid("accent") : Ui.solid("foreground_0")
              Behavior on color { ColorAnim {} }
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontXs
            }

            MouseArea {
              anchors.fill: parent
              cursorShape: Qt.PointingHandCursor
              onClicked: root.host.applyStyle("spline", splineChip.modelData.id)
            }
          }
        }
      }

      }

      Rectangle {
        width: parent.width
        height: 1
        color: Ui.tint("foreground_1", 0.12)
      }

      Text {
        text: "Actions"
        color: Ui.tint("foreground_1", 0.75)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontM
        font.bold: true
      }

      Grid {
        objectName: "canvasActionsGrid"
        width: parent.width
        columns: 5
        spacing: 4

        Repeater {
          // Kept in commands-by-kind order: selection, structure, stack,
          // raster transforms, object alignment, distribution, text editing.
          // Save and Export live in the main menu; the side panel only holds
          // commands that act on the canvas selection.
          model: [
            { id: "duplicate", icon: "copy", label: "Duplicate" },
            { id: "delete", icon: "remove", label: "Delete" },
            { id: "group", icon: "group", label: "Group" },
            { id: "ungroup", icon: "ungroup", label: "Ungroup" },
            { id: "lock", icon: "lock", label: "Lock" },
            { id: "front", icon: "upload", label: "Bring to front" },
            { id: "back", icon: "download", label: "Send to back" },
            { id: "crop", icon: "crop", label: "Crop image" },
            { id: "flipX", icon: "rotate-ccw", label: "Flip horizontal" },
            { id: "flipY", icon: "rotate-cw", label: "Flip vertical" },
            { id: "align-left", icon: "align-left", label: "Align left" },
            { id: "align-center", icon: "align-center-horizontal", label: "Align center" },
            { id: "align-right", icon: "align-right", label: "Align right" },
            { id: "align-top", icon: "align-start-vertical", label: "Align top" },
            { id: "align-middle", icon: "align-center-vertical", label: "Align middle" },
            { id: "align-bottom", icon: "align-end-vertical", label: "Align bottom" },
            { id: "distribute-x", icon: "maximize", label: "Distribute horizontally" },
            { id: "distribute-y", icon: "maximize", label: "Distribute vertically" },
            { id: "edit", icon: "text", label: "Edit text" }
          ]

          delegate: Item {
            id: actionSlot
            objectName: "canvasAction_" + actionSlot.modelData.id

            required property var modelData
            width: (parent.width - 16) / 5
            height: 30
            enabled: root.actionEnabled(actionSlot.modelData.id)

            Rectangle {
              anchors.fill: parent
              radius: RoundingPolicy.radius
              color: actionMouse.containsMouse && actionSlot.enabled
                ? Ui.tint("accent", 0.12) : "transparent"

              Behavior on color { ColorAnim {} }
            }

            Icon {
              anchors.centerIn: parent
              name: actionSlot.modelData.icon
              size: 15
              // Hover lifts the ground only; the glyph stays in ink. Accent
              // is reserved for a control that is actually active, and a
              // command that cannot run now keeps a faded glyph.
              colorKey: "foreground_0"
              opacity: actionSlot.enabled ? 1 : Ui.disabledOpacity
            }

            MouseArea {
              id: actionMouse
              anchors.fill: parent
              enabled: actionSlot.enabled
              hoverEnabled: true
              cursorShape: actionSlot.enabled ? Qt.PointingHandCursor : Qt.ArrowCursor
              onClicked: root.host.applyAction(actionSlot.modelData.id)
              onEntered: {
                if (!actionSlot.enabled) return
                root._tipLabel = actionSlot.modelData.label
                root._tipAnchor = actionSlot
              }
              onExited: {
                if (root._tipAnchor === actionSlot) root._tipAnchor = null
              }
            }
          }
        }
      }

      Item { width: 1; height: 4 }
    }
  }

  // The picker dims the inspector behind it, the same relationship the media
  // viewer's dock has with its adjustment overlay.
  Rectangle {
    id: pickerDim

    anchors.fill: parent
    anchors.margins: 1
    visible: root.customOpen || pickerDim.opacity > 0.001
    opacity: root.customOpen ? 1 : 0
    z: 197
    radius: RoundingPolicy.radius
    color: Ui.tint("background_0", 0.66)
    Behavior on opacity {
      enabled: MotionPolicy.enabled
      NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
    }
  }

  MouseArea {
    anchors.fill: parent
    visible: root.customOpen || pickerDim.opacity > 0.001
    z: 198
    onClicked: root.closeCustom()
    onWheel: wheel => wheel.accepted = true
  }

  SoftShadow { host: customPopup; z: 199; opacity: customPopup.opacity }

  Card {
    id: customPopup
    objectName: "canvasColorPopup"

    visible: root.customOpen || customPopup.opacity > 0.001
    opacity: root.customOpen ? 1 : 0
    z: 200
    Behavior on opacity {
      enabled: MotionPolicy.enabled
      NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
    }
    x: 8
    y: Math.max(8, Math.min(root.height - height - 8, 88))
    width: root.width - 16
    height: customColumn.implicitHeight + 2 * Ui.outerPad

    WheelHandler { onWheel: wheel => wheel.accepted = true }

    Column {
      id: customColumn

      anchors.fill: customPopup.contentArea
      spacing: 9

      Item {
        id: svField

        width: parent.width
        height: 104
        clip: true

        Rectangle {
          anchors.fill: parent
          radius: RoundingPolicy.radius
          color: Qt.hsva(root.customHue, 1, 1, 1)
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

        Rectangle {
          width: 14
          height: 14
          radius: 7
          x: Math.max(0, Math.min(svField.width - width, root.customSat * svField.width - width / 2))
          y: Math.max(0, Math.min(svField.height - height, (1 - root.customVal) * svField.height - height / 2))
          color: "transparent"
          border.width: 2
          border.color: "#ffffff"
        }

        MouseArea {
          anchors.fill: parent
          cursorShape: Qt.CrossCursor
          onPressed: mouse => root._pickAt(mouse.x, mouse.y, svField.width, svField.height)
          onPositionChanged: mouse => {
            if (pressed) root._pickAt(mouse.x, mouse.y, svField.width, svField.height)
          }
          onReleased: root._applyCustom()
        }
      }

      Item {
        id: hueField

        width: parent.width
        height: 16

        Rectangle {
          objectName: "canvasHueSpectrum"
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
          objectName: "canvasHueAnchor"
          width: 8
          height: 16
          radius: RoundingPolicy.radius
          anchors.verticalCenter: parent.verticalCenter
          x: root.customHue * (hueField.width - width)
          color: Ui.solid("foreground_0")
          border.width: 1
          border.color: Ui.solid("background_0")
        }

        MouseArea {
          anchors.fill: parent
          cursorShape: Qt.PointingHandCursor
          onPressed: mouse => root._pickHueAt(mouse.x, hueField.width)
          onPositionChanged: mouse => {
            if (pressed) root._pickHueAt(mouse.x, hueField.width)
          }
          onReleased: root._applyCustom()
        }
      }

      Row {
        width: parent.width
        spacing: 8

        Rectangle {
          objectName: "canvasColorPreview"
          anchors.verticalCenter: parent.verticalCenter
          width: 24
          height: 24
          radius: RoundingPolicy.radius
          color: root.customColor
          border.width: 1
          border.color: Ui.tint("foreground_1", 0.35)
        }

        InputField {
          width: parent.width - 32
          height: Ui.buttonHeight
          clearable: false
          placeholder: "#RRGGBB"
          fontSize: Ui.fontM
          value: root.customColor.toUpperCase()
          onAccepted: text => root._acceptCode(text)
          onEscaped: root.closeCustom()
        }
      }

    }
  }

  ToolTip {
    anchorItem: root._tipAnchor
    host: root._tipHost
    label: root._tipLabel
    open: root._tipAnchor !== null && root.visible
    above: true
    maxWidth: 220
  }
}
