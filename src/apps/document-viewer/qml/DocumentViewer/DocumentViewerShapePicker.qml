pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Controls as Ctl
import Vibranium.Common.Ui 1.0
import "DocumentViewerShapes.js" as Shapes

// Shape selector with the same sections and previews as the Canvas shape
// palette. The active shape is drawn in the compact trigger; the popup
// catalog opens above it.
Item {
  id: root

  property string shapeType: "rectangle"
  signal picked(string shape)

  readonly property real _maxPopupHeight: {
    const wh = Window.window !== null && Window.window !== undefined
      ? Number(Window.window.height) : 840
    return Math.max(240, wh - 120)
  }

  width: trigger.width
  height: trigger.height

  Rectangle {
    id: trigger

    width: 54
    height: 26
    radius: RoundingPolicy.radius
    color: triggerHover.hovered || shapePopup.opened
      ? Ui.tint("foreground_1", 0.12) : Ui.tint("foreground_1", 0.05)
    border.width: 1
    border.color: Ui.tint("foreground_1", 0.18)

    Canvas {
      id: triggerPreview

      anchors.centerIn: parent
      width: 22
      height: 18

      property string geo: root.shapeType

      onGeoChanged: requestPaint()
      onPaint: {
        const ctx = getContext("2d")
        ctx.clearRect(0, 0, width, height)
        ctx.strokeStyle = Ui.solid("foreground_0")
        ctx.lineWidth = 1.7
        ctx.lineJoin = "round"
        ctx.lineCap = "round"
        ctx.save()
        ctx.translate(1, 1)
        ctx.beginPath()
        Shapes.geoPath(ctx, { geo: geo, w: width - 2, h: height - 2 })
        ctx.stroke()
        ctx.restore()
      }
    }

    MouseArea {
      anchors.fill: parent
      cursorShape: Qt.PointingHandCursor
      onClicked: {
        if (shapePopup.opened) shapePopup.close()
        else shapePopup.open()
      }
    }

    HoverHandler { id: triggerHover }
    ToolTip {
      anchorItem: trigger
      text: "Shape: " + Shapes.labelFor(root.shapeType)
      open: triggerHover.hovered && !shapePopup.opened
      side: "top"
      maxWidth: 200
    }
  }

  Ctl.Popup {
    id: shapePopup

    parent: root
    x: 0
    y: -height - 6
    padding: 0
    modal: false
    focus: true
    closePolicy: Ctl.Popup.CloseOnEscape | Ctl.Popup.CloseOnPressOutside
    background: null

    contentItem: Card {
      id: paletteCard

      objectName: "documentViewerShapePalette"
      implicitWidth: 218
      implicitHeight: Math.min(shapeColumn.implicitHeight + 2 * Ui.outerPad,
        root._maxPopupHeight)

      Flickable {
        id: shapeFlick

        anchors.fill: parent.contentArea
        contentWidth: width
        contentHeight: shapeColumn.implicitHeight
        clip: true
        boundsBehavior: Flickable.StopAtBounds
        interactive: contentHeight > height

        Column {
          id: shapeColumn

          width: shapeFlick.width
          spacing: 7

        Repeater {
          model: Shapes.sections

          delegate: Column {
            id: shapeSection

            required property var modelData
            width: shapeColumn.width
            spacing: 3

            Text {
              text: shapeSection.modelData.label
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
                model: shapeSection.modelData.geos

                delegate: Rectangle {
                  id: shapeCell

                  required property string modelData
                  readonly property bool chosen: root.shapeType === shapeCell.modelData

                  width: (parent.width - 8) / 3
                  height: 40
                  radius: RoundingPolicy.radius
                  color: chosen ? Ui.tint("accent", 0.16)
                    : cellHover.hovered ? Ui.tint("foreground_1", 0.08) : "transparent"
                  border.width: 1
                  border.color: chosen ? Ui.tint("accent", 0.45) : "transparent"

                  Canvas {
                    id: cellPreview

                    anchors.centerIn: parent
                    width: 28
                    height: 28

                    onPaint: {
                      const ctx = getContext("2d")
                      ctx.clearRect(0, 0, width, height)
                      const scale = Math.min(width, height) / 100
                      ctx.strokeStyle = Ui.solid(shapeCell.chosen ? "accent" : "foreground_0")
                      ctx.lineWidth = 2 / Math.max(0.001, scale)
                      ctx.lineJoin = "round"
                      ctx.lineCap = "round"
                      ctx.save()
                      ctx.translate(width / 2, height / 2)
                      ctx.scale(scale, scale)
                      ctx.translate(-50, -50)
                      ctx.beginPath()
                      Shapes.geoPath(ctx, { geo: shapeCell.modelData, w: 100, h: 100 })
                      ctx.stroke()
                      ctx.restore()
                    }
                  }

                  Connections {
                    target: shapeCell
                    function onChosenChanged() { cellPreview.requestPaint() }
                  }

                  MouseArea {
                    anchors.fill: parent
                    cursorShape: Qt.PointingHandCursor
                    onClicked: {
                      root.picked(shapeCell.modelData)
                      shapePopup.close()
                    }
                  }

                  HoverHandler { id: cellHover }
                  ToolTip {
                    anchorItem: shapeCell
                    text: Shapes.labelFor(shapeCell.modelData)
                    open: cellHover.hovered
                    side: "top"
                    maxWidth: 160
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
}
