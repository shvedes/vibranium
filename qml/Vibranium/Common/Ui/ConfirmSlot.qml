pragma ComponentBehavior: Bound
import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Context 1.0

// Drop-in staged confirmation slot: hint -> armed -> confirmed.
//
// STAGE VOCABULARY is ConfirmStage's, and this slot takes those stages
// directly: stage 1 shows the hint with the button outlined, stage >= 2
// shows the armed copy with the button filled red - the stage at which
// the next advance executes. Panels pass confirmStage.stageFor(rowId)
// (0 for every row but the open one), so the slot never re-derives which
// row it belongs to. One deliberate non-ConfirmStage producer remains:
// the menu Entry maps its single-stage confirms (descriptor stages === 1,
// which arm immediately in Menu's own machine) to stage 2 so they render
// armed. That mapping is Menu-owned and stays as-is; Menu's state
// machine is kind-typed (rowConfirm(item, kind, ctx) - "delete" and
// "activate" advance differently) and is not ConfirmStage, so migrating
// it is out of scope here - see the confirmByPointer note below for the
// pointer consequence.
//
// POINTER: at stage >= 2 the red rectangle is a real mouse target and a
// click emits confirmed - the same execute path the keyboard confirm
// reaches, so pointer and keyboard cannot diverge. Hosts wire
// onConfirmed to that path (their advance-then-execute body). A host
// that cannot route a kind-less confirmed to its execute path sets
// confirmByPointer: false, which disables the target and leaves clicks
// falling through exactly as they did before the target existed; that
// is the menu Entry's case (its advance needs the confirm kind, which
// a bare signal cannot name). There is deliberately no cancelled
// signal: cancel is the host's close edge (Escape / closeDelete /
// stage-machine close), which the host already owns and performs -
// nothing here ever had a cancel input of its own to report.
//
// TEXT: hintText and armedText render as StyledText, so armedText's
// <b><u> markup is the host's. A host that splices dynamic text (a row
// label or name) into either must escape that segment itself
// (KeyHint.escape); confirmText is PlainText and needs no escape.
//
// PLACEMENT is owned here, not by each host. A confirm either hangs off a row
// line (owns its lead and its trailing gap) or is a view inside another
// DropdownSlot, in which case the host slot owns both. Hosts set `lead` and
// `embedded`; no host has to know how DropdownSlot splits topGap, gap and
// anchor margins. The lead is an ANCHOR margin so the row's own bottom
// padding is never counted twice - a topGap inside the slot's height was the
// original reason the button sat far above the bar's lower edge.
DropdownSlot {
  id: root

  property int stage: 0
  property string confirmText: "Delete"
  property string hintText: "Press Delete to remove"
  property string armedText: "<b><u>Press again to confirm</u></b>"

  // The armed rectangle takes pointer clicks (see POINTER above). Hosts
  // that route confirmed to their execute path leave this true; the
  // menu Entry sets it false until Menu's kind-typed advance can be
  // named from a pointer signal.
  property bool confirmByPointer: true

  // Space between the row (or the slot above) and the hint text.
  property real lead: Ui.m
  // True when a host DropdownSlot wraps this body: its trailing gap is the
  // one the bar and the neighbour push read, so this body adds none.
  property bool embedded: false

  anchors.topMargin: root.lead
  topGap: 0
  gap: root.embedded ? 0 : Ui.m

  signal confirmed()

  Column {
    x: Ui.m
    width: parent.width - 2 * Ui.m
    spacing: Ui.s

    Text {
      width: parent.width
      text: root.stage >= 2 ? root.armedText : root.hintText
      color: Ui.tint("foreground_1", 0.6)
      font.pixelSize: Ui.fontXs
      font.family: Ui.fontFamily
      textFormat: Text.StyledText
      wrapMode: Text.WordWrap
    }

    Rectangle {
      width: parent.width
      height: Ui.buttonHeight
      radius: RoundingPolicy.radius
      color: root.stage >= 2 ? VbContext.theme.color("red") : "transparent"
      border.width: 1
      border.color: root.stage >= 2 ? VbContext.theme.color("red") : Ui.tint("red", 0.45)
      Behavior on color { ColorAnim {} }
      Behavior on border.color { ColorAnim {} }

      Text {
        anchors.centerIn: parent
        text: root.confirmText
        color: root.stage >= 2 ? VbContext.theme.color("background_0") : VbContext.theme.color("red")
        font.pixelSize: Ui.fontS
        font.family: Ui.fontFamily
        font.bold: root.stage >= 2
        textFormat: Text.PlainText
        Behavior on color { ColorAnim {} }
      }

      // The pointer half of the confirm: live only while armed, so a
      // click at the hint stage does nothing here (the keyboard Delete
      // that arms the slot is a deliberate two-press act) and a click
      // at the armed stage is exactly the confirming press.
      MouseArea {
        anchors.fill: parent
        enabled: root.confirmByPointer && root.open && root.stage >= 2
        cursorShape: Qt.PointingHandCursor
        onClicked: root.confirmed()
      }
    }
  }
}
