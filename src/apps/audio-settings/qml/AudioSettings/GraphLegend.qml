// The canvas's legend.
//
// The canvas's whole language is a mark and a gesture, and neither can say
// what it is: a dashed mark is an open port and a solid one already carries a
// link, the edge a wire runs from is a position nobody has explained, a hue
// names a kind only to someone who already knows the four, and "drag from here
// to there" is not written on a drag. So the tab says it, in the tab, and only
// while it is asked for: the panel lies over the canvas rather than beside it,
// because it is read once and the canvas is what the user came for.
//
// Every kind color here is READ from `MixerModel.kindColorKey`, which is the
// one place that pairing is written down, so a legend that disagreed with the
// cards would have to be wrong twice. The two port keys are the same pair the
// card's own marks are drawn in (`GraphNode`'s `Handle`).
//
// It hangs off the button that opens it and stays closed until that click. Its
// right edge is the chrome row's right edge, which is the info button's - the
// button is the last thing in that row - because a bubble that does not point
// at its trigger is a panel that has to be hunted for. Anchoring to the ROW
// rather than to the button is an anchors rule, not a preference: this item is
// the row's sibling, and an anchor can only name a parent or a sibling.

import QtQuick
import Vibranium.Common.Ui 1.0
import "MixerModel.js" as Model

// Its ground is the shell's own tooltip ground (`IconButton`'s bubble), so it
// reads as the same kind of object as every other hint in the tree.
//
// It swallows its own presses. A press on a sentence must not pan the canvas
// under it, and the pan surface is the canvas's, not the tab's - so the panel
// has to take the press rather than passing it down.
Rectangle {
  id: root

  // Whether the tab's info button has the panel open.
  property bool open: false
  // The chrome row the panel hangs under, and whose right edge it shares. Null
  // leaves the panel unanchored, which is what a construction probe gets.
  property Item anchorItem: null

  // A port mark as the legend draws it: the same two glyphs with the same two
  // palette keys as the cards' marks, at label size. A picture of the mark and
  // not the mark itself - the canvas's marks are sized against a press
  // tolerance and gain a halo under the pointer, neither of which a legend row
  // needs.
  //
  // Declared INSIDE the root: an inline component is a member of the object it
  // is declared in, and a `component` at the top level of a file is a syntax
  // error rather than a file-scoped type.
  component LegendPort: Item {
    id: legendPort

    property bool input: true
    property bool linked: false

    readonly property int size: 16
    readonly property string sideKey: Model.portColorKey(legendPort.input)

    width: legendPort.size + 6
    height: width

    Icon {
      anchors.centerIn: parent
      name: Model.portGlyph(legendPort.linked)
      colorKey: legendPort.sideKey
      size: legendPort.size
    }
  }

  // A kind's color as the card's own top stripe draws it: three units of the
  // kind's palette key, from the mixer's classifier rather than from a literal.
  component LegendChip: Rectangle {
    property string kind: ""

    width: 3
    height: 12
    radius: 1.5
    color: Ui.solid(Model.kindColorKey(kind))
  }

  // The dash a monitor leg is drawn with, at label size: three marks and the
  // gaps between them, which is the pattern and not a second description of it.
  component LegendDash: Row {
    spacing: 3
    height: 16

    Repeater {
      model: 3

      Rectangle {
        y: 7
        width: 6
        height: 2
        radius: 1
        color: Ui.tint("foreground_1", 0.6)
      }
    }
  }

  // One legend sentence: body text rather than a row's muted subtitle, because
  // it is read at rest and has to be legible without being the subject.
  component LegendText: Title {
    level: 5
    wrapMode: Text.WordWrap
    elide: Text.ElideNone
    color: Ui.tint("foreground_1", 0.8)
  }

  anchors.top: root.anchorItem ? root.anchorItem.bottom : undefined
  anchors.right: root.anchorItem ? root.anchorItem.right : undefined
  anchors.topMargin: 6
  width: Math.min(320, Math.max(0, (root.parent ? root.parent.width : 0) - 2 * Ui.m))
  height: helpBody.implicitHeight + 2 * Ui.m
  visible: root.open
  radius: RoundingPolicy.radius
  color: Ui.solid("background_0")
  border.width: 1
  border.color: Ui.solid("background_3")
  z: 1

  MouseArea { anchors.fill: parent }

  Column {
    id: helpBody

    anchors.left: parent.left
    anchors.right: parent.right
    anchors.top: parent.top
    anchors.margins: Ui.m
    spacing: Ui.s

    Title {
      level: 2
      text: "PORTS"
    }

    Row {
      spacing: Ui.s

      LegendPort { input: true }
      LegendText { text: "input port, drag to link" }
    }

    Row {
      spacing: Ui.s

      LegendPort { input: false }
      LegendText { text: "output port, drag to link" }
    }

    LegendText {
      width: helpBody.width
      text: "Dashed marks are open ports."
    }

    Row {
      spacing: Ui.s

      LegendPort {
        input: true
        linked: true
      }
      LegendText { text: "a solid ring means a link is attached" }
    }

    Title {
      level: 2
      text: "COLORS"
    }

    Row {
      spacing: Ui.s

      LegendChip { kind: "playbackStream" }
      LegendText { text: "playback" }
      Item {
        width: Ui.s
        height: 1
      }
      LegendChip { kind: "captureStream" }
      LegendText { text: "capture" }
    }

    Row {
      spacing: Ui.s

      LegendChip { kind: "outputDevice" }
      LegendText { text: "output" }
      Item {
        width: Ui.s
        height: 1
      }
      LegendChip { kind: "inputDevice" }
      LegendText { text: "input" }
    }

    Row {
      spacing: Ui.s

      LegendDash {}
      LegendText { text: "monitor route" }
    }

    Title {
      level: 2
      text: "GESTURES"
    }

    LegendText {
      width: helpBody.width
      text: "Drag a line's end to reroute it."
    }

    LegendText {
      width: helpBody.width
      text: "Drag a card to move it."
    }

    LegendText {
      width: helpBody.width
      text: "Right-click a mark to disconnect it."
    }

    LegendText {
      width: helpBody.width
      text: "Wheel zooms, middle-drag pans."
    }
  }
}
