pragma ComponentBehavior: Bound

import QtQuick
import qs.common
import "CanvasTheme.js" as Theme
import "CanvasModel.js" as Model

// The left tool rail. The buttons are local because the rail carries selected
// state that the shared IconButton does not model, but hints and popup chrome
// come from qs.common so the rail reads like the rest of the shell.
Item {
  id: root

  property string tool: "select"
  property string geo: "rectangle"
  // The shape currently under the selection, when it is a geo. The rail's
  // shape button draws this instead of the last tool default; an empty value
  // means there is no selected geo and `geo` remains the preview.
  property string activeGeo: ""
  property real zoom: 1
  property bool sticky: false
  property bool geoOpen: false
  // The window content, for tooltips that must escape this rail's bounds.
  property Item tipHost: null
  // One bubble lives at rail level rather than inside a delegate, so a later
  // tool button cannot paint over it.
  property Item _tipAnchor: null
  property string _tipLabel: ""

  readonly property Item _tipHost: root.tipHost !== null ? root.tipHost : root.parent

  signal toolPicked(string id)
  signal geoPicked(string id)
  signal stickyToggled()

  readonly property bool paletteOpen: geoPalette.opacity > 0.001
  onToolChanged: if (root.tool !== "geo") root.geoOpen = false

  // The tool button's only extra behavior beyond picking a tool is the shape
  // palette. Keeping it in a function lets the palette rule be exercised
  // without a real pointer event.
  function activateTool(id) {
    if (id === "geo")
      root.geoOpen = root.tool === "geo" ? !root.geoOpen : false
    root.toolPicked(id)
  }

  readonly property var tools: [
    { id: "select", icon: "cursor", label: "Select" },
    { id: "hand", icon: "hand", label: "Hand" },
    { id: "draw", icon: "pencil", label: "Draw" },
    { id: "eraser", icon: "eraser", label: "Eraser" },
    { id: "arrow", icon: "arrow", label: "Arrow" },
    { id: "text", icon: "text", label: "Text" },
    { id: "note", icon: "sticky-note", label: "Note" },
    { id: "image", icon: "image", label: "Image" },
    { id: "line", icon: "line", label: "Line" },
    { id: "highlight", icon: "highlighter", label: "Highlighter" },
    { id: "laser", icon: "laser", label: "Laser" },
    { id: "frame", icon: "frame", label: "Frame" },
    { id: "geo", icon: "squircle", label: "Shape" }
  ]

  width: 52
  implicitWidth: width

  Rectangle {
    anchors.fill: parent
    color: Ui.solid("background_1")
    border.width: 1
    // Opaque blend: a translucent border replaces the fill underneath it and
    // would let the canvas show through this edge while the rail overlays it.
    border.color: Ui.mix("background_1", "foreground_1", 0.08)
  }

  // The rail is an overlay in focus mode. Swallow presses and wheel events on
  // its empty areas so they do not reach the canvas surface behind it; the
  // tool buttons and the scrollable rail above this shield keep their input.
  MouseArea {
    objectName: "canvasToolbarShield"

    anchors.fill: parent
    acceptedButtons: Qt.AllButtons
    onWheel: wheel => wheel.accepted = true
  }

  Flickable {
    id: railScroll
    objectName: "canvasToolRail"

    anchors.top: parent.top
    anchors.topMargin: Ui.s
    anchors.bottom: stickySlot.top
    anchors.bottomMargin: 4
    width: parent.width
    contentWidth: width
    contentHeight: rail.implicitHeight
    clip: true
    boundsBehavior: Flickable.StopAtBounds

    Column {
      id: rail

      width: railScroll.width
      spacing: 2

      Repeater {
        model: root.tools

        delegate: Item {
          id: toolSlot

          required property var modelData
          width: 40
          height: 38
          anchors.horizontalCenter: parent.horizontalCenter

          Rectangle {
            anchors.fill: parent
            radius: RoundingPolicy.radius
            color: root.tool === toolSlot.modelData.id ? Ui.tint("accent", 0.16)
              : mouse.containsMouse ? Ui.tint("foreground_1", 0.08) : "transparent"
            // A constant hairline whose ink fades in and out: the armed slot
            // gains its edge on the same clock as its fill instead of popping.
            border.width: 1
            border.color: root.tool === toolSlot.modelData.id
              ? Ui.tint("accent", 0.45) : "transparent"

            Behavior on color { ColorAnim {} }
            Behavior on border.color { ColorAnim {} }
          }

          Icon {
            visible: toolSlot.modelData.id !== "geo"
            anchors.centerIn: parent
            name: toolSlot.modelData.icon
            size: 18
            colorKey: root.tool === toolSlot.modelData.id ? "accent" : "foreground_0"
          }

          // The shape key is a live silhouette of the selected geo, or of
          // the armed shape when nothing is selected. It uses the same
          // geoPath as the palette and the document, so the glyph is the
          // object the click will make rather than a generic squircle.
          Canvas {
            id: toolGeoPreview
            visible: toolSlot.modelData.id === "geo"
            anchors.centerIn: parent
            width: 18
            height: 18

            function repaint() { requestPaint() }
            onPaint: {
              const ctx = getContext("2d")
              if (ctx === null) return
              ctx.clearRect(0, 0, width, height)
              const scale = Math.min(width, height) / 100
              ctx.strokeStyle = Ui.solid(root.tool === "geo" ? "accent" : "foreground_0")
              ctx.lineWidth = 1.5 / Math.max(0.001, scale)
              ctx.lineJoin = "round"
              ctx.lineCap = "round"
              ctx.save()
              ctx.translate(width / 2, height / 2)
              ctx.scale(scale, scale)
              ctx.translate(-50, -50)
              ctx.beginPath()
              Model.geoPath(ctx, { geo: root.activeGeo !== "" ? root.activeGeo : root.geo, w: 100, h: 100 })
              ctx.stroke()
              ctx.restore()
            }

            Connections {
              target: root
              function onActiveGeoChanged() { toolGeoPreview.repaint() }
              function onGeoChanged() { toolGeoPreview.repaint() }
              function onToolChanged() { toolGeoPreview.repaint() }
            }
          }

          MouseArea {
            id: mouse
            anchors.fill: parent
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: root.activateTool(toolSlot.modelData.id)
            onEntered: {
              root._tipLabel = toolSlot.modelData.label
              root._tipAnchor = toolSlot
            }
            onExited: {
              if (root._tipAnchor === toolSlot) root._tipAnchor = null
            }
          }
        }
      }
    }
  }

  ToolTip {
    anchorItem: root._tipAnchor
    host: root._tipHost
    label: root._tipLabel
    open: root._tipAnchor !== null
    above: true
    maxWidth: 200
  }

  // The sticky-tool marker and the shape palette live at the bottom of the
  // rail rather than in the window chrome: both are tool state.
  // The zoom readout sits beneath the sticky-tool key, so the key moves up
  // just enough to make room for it at the foot of the rail.
  Item {
    id: zoomSlot
    objectName: "canvasZoomReadout"

    anchors.bottom: parent.bottom
    anchors.bottomMargin: Ui.s
    anchors.horizontalCenter: parent.horizontalCenter
    width: 44
    height: 20

    Text {
      objectName: "canvasZoomText"
      anchors.centerIn: parent
      text: Math.round(root.zoom * 100) + "%"
      color: Ui.tint("foreground_1", 0.72)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontXs
    }
  }

  Item {
    id: stickySlot

    anchors.bottom: zoomSlot.top
    anchors.bottomMargin: 4
    anchors.horizontalCenter: parent.horizontalCenter
    width: 40
    height: 30

    Rectangle {
      anchors.fill: parent
      radius: RoundingPolicy.radius
      color: root.sticky ? Ui.tint("accent", 0.16)
        : stickyMouse.containsMouse ? Ui.tint("foreground_1", 0.08) : "transparent"

      Behavior on color { ColorAnim {} }

      Text {
        anchors.centerIn: parent
        text: "Q"
        color: root.sticky ? Ui.solid("accent") : Ui.tint("foreground_1", 0.7)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontXs
        font.bold: true

        Behavior on color { ColorAnim {} }
      }
    }

    MouseArea {
      id: stickyMouse

      anchors.fill: parent
      cursorShape: Qt.PointingHandCursor
      onClicked: root.stickyToggled()
      hoverEnabled: true
      onEntered: {
        root._tipLabel = "Sticky tool (Q)"
        root._tipAnchor = stickySlot
      }
      onExited: {
        if (root._tipAnchor === stickySlot) root._tipAnchor = null
      }
    }
  }

  SoftShadow { host: geoPalette; z: 59; opacity: geoPalette.opacity }

  Card {
    id: geoPalette
    objectName: "canvasShapePalette"

    visible: (root.geoOpen && root.tool === "geo") || geoPalette.opacity > 0.001
    opacity: root.geoOpen && root.tool === "geo" ? 1 : 0
    Behavior on opacity {
      enabled: MotionPolicy.enabled
      NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
    }
    anchors.left: parent.right
    anchors.leftMargin: 8
    anchors.verticalCenter: parent.verticalCenter
    width: 204
    height: geoColumn.implicitHeight + 2 * Ui.outerPad
    z: 60

    WheelHandler { onWheel: wheel => wheel.accepted = true }

    // The picker is ordered as a small catalog rather than one flat run of
    // twenty glyphs: primitives, regular polygons, directional arrows, marks
    // and decorations. The headings make the shape families visible without
    // spending a caption line on every cell.
    Column {
      id: geoColumn
      objectName: "canvasShapeGrid"

      anchors.left: geoPalette.contentArea.left
      anchors.right: geoPalette.contentArea.right
      anchors.top: geoPalette.contentArea.top
      spacing: 7

      Repeater {
        model: Theme.geoSections

        delegate: Column {
          id: geoSection
          objectName: "canvasGeoSection"

          required property var modelData
          width: geoColumn.width
          spacing: 3

          Text {
            text: geoSection.modelData.label
            color: Ui.tint("foreground_1", 0.6)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontXs
            font.bold: true
          }

          Grid {
            width: parent.width
            columns: 3
            spacing: 4

            Repeater {
              model: geoSection.modelData.geos

              delegate: Rectangle {
                id: geoCell

                required property string modelData
                width: (parent.width - 8) / 3
                height: 44
                radius: RoundingPolicy.radius
                color: root.geo === geoCell.modelData ? Ui.tint("accent", 0.16)
                  : geoMouse.containsMouse ? Ui.tint("foreground_1", 0.08) : "transparent"
                // Same constant hairline contract as the tool rail: the selected
                // cell's edge fades in with its fill.
                border.width: 1
                border.color: root.geo === geoCell.modelData
                  ? Ui.tint("accent", 0.45) : "transparent"

                Behavior on color { ColorAnim {} }
                Behavior on border.color { ColorAnim {} }

                Canvas {
                  id: geoPreview

                  // One fixed square for every preview: the glyph can never
                  // inherit a different stroke width from a wider cell.
                  anchors.centerIn: parent
                  width: 30
                  height: 30

                  onPaint: {
                    const ctx = getContext("2d")
                    ctx.clearRect(0, 0, width, height)
                    const scale = Math.min(width, height) / 100
                    ctx.strokeStyle = Ui.solid(root.geo === geoCell.modelData
                      ? "accent" : "foreground_0")
                    // Undo the canvas scale on the pen: a constant 2 screen
                    // pixels in every cell.
                    ctx.lineWidth = 2 / Math.max(0.001, scale)
                    ctx.lineJoin = "round"
                    ctx.lineCap = "round"
                    ctx.save()
                    ctx.translate(width / 2, height / 2)
                    ctx.scale(scale, scale)
                    ctx.translate(-50, -50)
                    ctx.beginPath()
                    Model.geoPath(ctx, { geo: geoCell.modelData, w: 100, h: 100 })
                    ctx.stroke()
                    ctx.restore()
                  }

                  Connections {
                    target: root
                    function onGeoChanged() { geoPreview.requestPaint() }
                  }
                }

                MouseArea {
                  id: geoMouse

                  anchors.fill: parent
                  hoverEnabled: true
                  cursorShape: Qt.PointingHandCursor
                  onClicked: {
                    root.geo = geoCell.modelData
                    root.geoPicked(geoCell.modelData)
                    root.geoOpen = false
                  }
                }
              }
            }
          }
        }
      }
    }
  }
}
