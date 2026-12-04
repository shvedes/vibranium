pragma ComponentBehavior: Bound

// qmllint disable signal-handler-parameters
import QtQuick
import qs.common
import qs.features.bar
import qs.features.notifications as Notif

// Notification bell. The daemon owns the history and DND; this module only
// reads them and forwards the three pointer actions:
//
//   left   open the history island
//   right  clear the session history
//   middle toggle do-not-disturb
//
// The dot is the only state the glyph carries, and it is about what has LEFT
// the screen: history rows are written at admission, so `historyCount` is also
// nonzero while a card is still up. `settledHistoryCount` counts records whose
// notification has closed, which is why the dot waits for the card to close
// instead of appearing beside it.
BarModule {
  id: root

  readonly property bool dnd: Notif.Notifications.dnd
  readonly property int historyCount: Notif.Notifications.historyCount
  readonly property int settledCount: Notif.Notifications.settledHistoryCount
  readonly property bool hasSettled: root.settledCount > 0

  // One icon slot, always: the bell is a state indicator with no label to
  // reveal, so the hit target stays constant across every state.
  readonly property real slotWidth: root.iconSlot
  implicitWidth: root.slotWidth

  fillButtons: Qt.LeftButton | Qt.RightButton | Qt.MiddleButton
  onClicked: mouse => {
    if (mouse.button === Qt.LeftButton) root.openIsland()
    else if (mouse.button === Qt.RightButton) {
      // The island's Clear control is inert while DND hides the history, and
      // the bar shortcut must not clear rows the user cannot see either.
      if (Notif.Notifications.historyClearable) Notif.Notifications.clearHistory()
    } else if (mouse.button === Qt.MiddleButton) Notif.Notifications.toggleDnd()
  }

  Item {
    id: bellBox

    anchors.centerIn: parent
    width: root.iconSlot
    height: root.iconSlot

    CrossfadeIcon {
      id: bell

      anchors.centerIn: parent
      colorKey: "foreground_0"
      // DND swaps the bell for the crossed glyph: the cross is red, the body
      // dim. Each layer keeps its own tone through the fade, so the outgoing
      // bell does not dim before it has finished leaving.
      name: root.dnd ? "bell-off" : "bell"
      colorFor: glyph => glyph === "bell-off" ? "foreground_1" : "foreground_0"
      accentFor: glyph => glyph === "bell-off" ? "red" : ""
      durationMs: Ui.fastMs
    }

    // The unread mark. Its inset puts it on the bell's upper-right shoulder
    // rather than on the slot's corner: the glyph paints inside the optical
    // canvas, so the canvas inset is the glyph's own edge.
    Rectangle {
      id: dot

      visible: root.hasSettled
      width: 6
      height: 6
      radius: width / 2
      color: Ui.solid("red")
      // A ring of the bar's own ground separates the dot from the bell's
      // stroke without adding a second shape.
      border.width: 1
      border.color: Ui.solid("background_0")
      anchors.right: bell.right
      anchors.top: bell.top
      anchors.rightMargin: Math.max(2, Math.round((root.iconSlot - root.iconCanvas) / 2) + 1)
      anchors.topMargin: Math.max(2, Math.round((root.iconSlot - root.iconCanvas) / 2) + 1)
    }
  }

  // Generic facts only, one glyph-led row each, in the same shape every
  // module's tooltip uses. The history row counts the session's automatic
  // trail; manually dismissed or activated notifications are not kept.
  barTipActive: root.hovered && !root.islandOpen
  barTipLines: [
    {
      icon: root.dnd ? "bell-off" : "bell",
      accentKey: root.dnd ? "red" : "",
      text: root.dnd ? "Do not disturb: on" : "Do not disturb: off"
    },
    {
      icon: "list",
      text: root.historyCount === 0
        ? "No history"
        : root.historyCount + (root.historyCount === 1
          ? " notification in history" : " notifications in history")
    }
  ]

  Component {
    id: islandComp

    NotificationsIsland {}
  }

  islandComponent: islandComp
}
