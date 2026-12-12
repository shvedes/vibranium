pragma ComponentBehavior: Bound

import QtQuick
import qs.common

// The visible half of a dropdown: a heading, a full-width control carrying the
// current value, an optional leading glyph, an optional inline status, and the
// expanding chevron.
//
// The list itself is the shared `Dropdown`, which the surface owns and every
// field on it shares. A field requests the list with `open()`; the surface
// supplies the entries and the selection, so the field carries no model of its
// own. `expanded` follows the list's own state: it is true only while the
// shared list is anchored to this field's control.
//
// Only the control is interactive. The heading is text, and its explanation
// glyph opens a tooltip; hovering or clicking the heading therefore cannot
// open, close or highlight the collapsed control.
//
// Public configuration:
//   label, help, value, detail, detailError, available, leadingIcon,
//   leadingIconAccent, dropdown, helpObjectName
// Entry model, selection and list labels belong to the shared `Dropdown`.
//
// The field is usable from the keyboard once focused: Return, Enter, Space and
// Down open the list, and Escape and Tab close it through the list's own keys.
// Focus returns to this control when the list closes.
Item {
  id: root

  property string label: ""
  // Explanation shown by the heading's info glyph. Empty removes the glyph.
  property string help: ""
  // Control-only presentation for tight rows (bulk rename rules, inline
  // sorters): no heading and a 30px trigger. The dropdown, chevron and popup
  // remain the shared ones; only the optional field heading is dropped.
  property bool compact: false
  property string value: ""
  // Secondary text on the value's own line: a printer's state and default
  // marker live here instead of in a second row under the control.
  property string detail: ""
  property bool detailError: false
  property bool available: true
  // Optional glyph inside the control. The printer row uses the queue icon;
  // a default queue paints it in the accent color.
  property string leadingIcon: ""
  property bool leadingIconAccent: false
  // The shared list this field opens. Null makes the field a read-only
  // display: useful while a host is still resolving its options.
  property var dropdown: null
  // A control fixed to the bottom of its surface always unfolds its list
  // upward. The glyph describes where the panel appears: it points up while
  // closed, then turns down at the trigger once the list is open.
  property bool opensUp: false
  property string helpObjectName: "dropdownFieldHelp"

  readonly property alias controlItem: control
  // The disclosure glyph, exposed so a probe can prove its direction follows
  // the list instead of reading a click handler.
  readonly property alias chevronItem: chevron
  readonly property alias helpItem: labelRow.helpItem
  // The trigger's hit area, exposed so a probe can prove it ends at the
  // control instead of covering the heading above it.
  readonly property alias hitArea: area
  readonly property bool expanded: root.dropdown !== null
    && root.dropdown.open === true
    && root.dropdown.anchorItem === root.controlItem

  // The user asked for the list. A host that shares one list across several
  // fields uses this to name the field before `open()` runs, so the list's
  // bound entries and heading describe the right option.
  signal activated()

  implicitHeight: root.compact ? control.height
    : labelRow.implicitHeight + Ui.s + control.height
  height: implicitHeight
  opacity: root.available ? 1 : 0.5

  function open() {
    root.activated()
    if (!root.available || root.dropdown === null) return false
    if (root.dropdown.entryCount === 0) return false
    root.dropdown.show(root.controlItem)
    return true
  }

  FieldLabel {
    id: labelRow

    width: parent.width
    text: root.label
    help: root.help
    helpObjectName: root.helpObjectName
    // The expanded list owns the pointer: the heading's explanation
    // bubble stays suppressed until the list dismisses.
    helpSuppressed: root.expanded
    visible: !root.compact
    muted: !root.available
  }

    Rectangle {
    id: control
    anchors.left: parent.left
    anchors.right: parent.right
    anchors.top: root.compact ? parent.top : labelRow.bottom
    anchors.topMargin: root.compact ? 0 : Ui.s
    height: root.compact ? 30 : 36
    radius: RoundingPolicy.radius
    color: Ui.tint("foreground_0",
      area.containsMouse && root.available && root.enabled ? 0.07 : 0.035)
    border.width: 1
    border.color: Ui.tint("foreground_1",
      area.containsMouse && root.available && root.enabled ? 0.18 : 0.10)
    // The control takes focus only when the pointer or the host asks for it;
    // a form with a shared list does not want its first field focused on
    // construction.
    activeFocusOnTab: root.available

    Behavior on color {
      enabled: MotionPolicy.enabled
      ColorAnimation { duration: Ui.fastMs }
    }

    Keys.onPressed: event => {
      if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter
          || event.key === Qt.Key_Space || event.key === Qt.Key_Down) {
        event.accepted = true
        root.open()
      }
    }

    Icon {
      id: leadingIcon

      anchors.left: parent.left
      anchors.leftMargin: Ui.m
      anchors.verticalCenter: parent.verticalCenter
      visible: root.leadingIcon !== ""
      name: root.leadingIcon
      size: 16
      colorKey: root.leadingIconAccent ? "accent" : "foreground_1"
      opacity: root.available ? 1 : 0.5
    }

    Text {
      id: valueText

      objectName: "dropdownFieldValue"
      anchors.left: leadingIcon.visible ? leadingIcon.right : parent.left
      anchors.leftMargin: leadingIcon.visible ? Ui.s : Ui.m
      anchors.verticalCenter: parent.verticalCenter
      // The available span comes from the control's own width and the fixed
      // glyph slots, never from another item's anchored geometry: reading
      // `chevron.left` here produced a width of 0 on this Qt build because the
      // anchored x landed after the binding and did not re-trigger it. A name
      // takes only the width it needs, up to half the row, so a short printer
      // name does not strand its status in a narrow half-width column.
      readonly property real _available: Math.max(0, parent.width
        - (leadingIcon.visible ? Ui.m + 16 + Ui.s : Ui.m)
        - Ui.m - chevron.width - Ui.s)
      width: valueDetail.visible
        ? Math.min(implicitWidth, _available * 0.5) : _available
      text: root.value !== "" ? root.value : "Not available"
      color: root.available ? Ui.solid("foreground_0")
        : Ui.tint("foreground_1", 0.45)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontS
      elide: Text.ElideMiddle
      textFormat: Text.PlainText
    }

    Text {
      id: valueDetail

      objectName: "dropdownFieldDetail"
      anchors.left: valueText.right
      anchors.leftMargin: visible ? Ui.s : 0
      anchors.right: chevron.left
      anchors.rightMargin: Ui.s
      anchors.verticalCenter: parent.verticalCenter
      visible: root.detail !== ""
      text: root.detail
      color: root.detailError ? Ui.solid("red") : Ui.tint("foreground_1", 0.5)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontXs
      elide: Text.ElideRight
      textFormat: Text.PlainText
    }

    Icon {
      id: chevron

      anchors.right: parent.right
      anchors.rightMargin: Ui.m
      anchors.verticalCenter: parent.verticalCenter
      // Closed reads as disclosure, not navigation: a downward chevron that
      // turns upward while the list is open. A field whose list only ever
      // unfolds above does the reverse: up while closed, down once open. The
      // shared motion policy owns the turn.
      name: "chevron-right"
      size: 12
      colorKey: "foreground_1"
      opacity: root.available ? 0.5 : 0.25
      // 90 deg is down, 270 deg is up; the shared motion policy owns the turn.
      rotation: root.expanded === root.opensUp ? 90 : 270

      Behavior on rotation {
        enabled: MotionPolicy.enabled
        NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
      }
    }
  }

  // The hit area is the control, not the field: the heading and the space
  // above the control belong to reading, not to opening the list.
  MouseArea {
    id: area

    anchors.fill: control
    // Hover follows effective enablement: a field under a modal overlay is
    // inert, and its highlight must not survive from before the overlay
    // opened. Clearing hoverEnabled clears containsMouse, and re-enabling
    // leaves it clear until the pointer moves again.
    hoverEnabled: root.enabled
    acceptedButtons: root.available ? Qt.LeftButton : Qt.NoButton
    cursorShape: root.available ? Qt.PointingHandCursor : Qt.ForbiddenCursor
    onClicked: {
      control.forceActiveFocus()
      root.open()
    }
  }
}
