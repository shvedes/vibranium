pragma ComponentBehavior: Bound

// qmllint disable signal-handler-parameters
import QtQuick
import Vibranium.Common.Ui 1.0

// Tinted notice box for inline cautions and validation errors: an opaque
// palette blend, matching border, centered wrapped message. Height collapses
// to zero when there is no message so the box slots into Columns without
// layout jumps.
//
// The fill is a mix of the host surface with the accent, never an alpha tint:
// the elevation halo paints behind the box, and a translucent surface would
// let that shadow show through on light themes. surfaceKey names the palette
// step the box sits on, so the blend matches its host.
//
// tone "warning": yellow cautionary fill (settings warnings)
// tone "danger": red fill (editor validation errors)
// tone "success": green settled-state fill (completed actions)
// tone "info": blue informational fill (descriptive copy)
//
// alignment is declarative per instance (default AlignHCenter, so
// every existing consumer renders exactly as before): set it to
// Text.AlignLeft for body-copy boxes whose wrapped paragraphs
// should read left-aligned instead of centred announcements.
//
// markup=true switches to StyledText for declarative copy carrying the
// whitelisted inline tags (<b>/<i>/<u>, \n breaks via MenuLib.styledMarkup);
// plain by default so runtime strings never parse as markup.
Item {
  id: root

  property string message: ""
  property string tone: "warning"
  property bool markup: false
  property string surfaceKey: "background_0"
  // Declarative label alignment; centered by default.
  property int alignment: Text.AlignHCenter

  readonly property bool danger: root.tone === "danger"
  readonly property bool success: root.tone === "success"
  readonly property bool info: root.tone === "info"
  readonly property string tintKey: root.danger ? "red"
    : root.success ? "green" : root.info ? "blue" : "yellow"
  readonly property real fillMix: 0.12
  readonly property real borderMix: 0.5

  implicitWidth: 200
  height: visible ? label.height + 20 : 0
  visible: root.message !== ""

  // Same elevation as a nested dropdown, declared before the box so the
  // halo paints behind its surface and border.
  SoftShadow { host: box }

  Rectangle {
    id: box

    anchors.fill: parent
    radius: RoundingPolicy.radius
    // Opaque by construction: the same blend the old alpha tint produced,
    // but a surface the shadow cannot read through. Ui.mix always returns a
    // six-digit color and falls back to the surface while the palette lands.
    color: Ui.mix(root.surfaceKey, root.tintKey, root.fillMix)
    border.width: 1
    border.color: Ui.mix(root.surfaceKey, root.tintKey, root.borderMix)

    Text {
      id: label

      anchors.left: parent.left
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      anchors.margins: 10
      horizontalAlignment: root.alignment
      wrapMode: Text.WordWrap
      text: root.message
      color: Ui.tint(root.tintKey, 1)
      font.pixelSize: Ui.fontS
      font.family: Ui.fontFamily
      textFormat: root.markup ? Text.StyledText : Text.PlainText
    }
  }
}
