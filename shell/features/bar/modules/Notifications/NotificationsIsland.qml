pragma ComponentBehavior: Bound

// qmllint disable signal-handler-parameters
import QtQuick
import qs.common
import qs.features.notifications as Notif

// Notification island: the session history, newest first, plus the header's
// do-not-disturb toggle and Clear action. DND hides the history list and shows
// the held state instead.
//
// A row is a history record, not a live Notification: the daemon copies every
// field the card draws into a plain snapshot, so the list keeps rendering after
// the client's object is destroyed. A record whose notification is still open
// is listed too - the history is written at admission - and the row takes the
// same left/right clicks as the card: left activates, right dismisses. Manual
// handling removes the record, so the list is the session's automatic trail.
//
// NOTE: anchorItem / anchorWindow / barPosition live on the shared host, never
// here - redeclaring them shadows the host wiring and silently breaks
// positioning.
Item {
  id: root

  property int islandContentWidth: 440
  property int islandContentHeight: Math.ceil(body.implicitHeight) + 2 * Ui.outerPad
  property bool islandSelfAnimating: false
  property var islandHost: null

  readonly property var rows: Notif.Notifications.history
  readonly property int historyCount: Notif.Notifications.historyCount
  readonly property int shownCount: Notif.Notifications.pile.length
  readonly property bool dnd: Notif.Notifications.dnd

  // Five rows, then the list scrolls. Bounded so a long session cannot turn
  // the island into a screen-height column; the history itself stays whole.
  readonly property real rowHeight: 58
  readonly property real listCap: 5 * root.rowHeight
  readonly property real rowPad: 6
  // Right gutter for the overlaid scrollbar, so the row's right edge never
  // sits under it (the SystemUpdates/ColorPicker pattern).
  readonly property real scrollGutter: 8

  readonly property string subtitleText: {
    if (root.dnd) {
      if (root.historyCount === 0) return "Do not disturb"
      return "Do not disturb - " + (root.historyCount === 1
        ? "1 notification hidden" : root.historyCount + " notifications hidden")
    }
    if (root.historyCount === 0) {
      // Clear can empty the history while a card is still on screen. The
      // header must not claim the session has nothing in it then; the pile
      // count is the other half of the answer.
      if (root.shownCount > 0) {
        return "No history - " + (root.shownCount === 1
          ? "1 notification on screen" : root.shownCount + " notifications on screen")
      }
      return "No notifications in this session"
    }
    const total = root.historyCount === 1
      ? "1 notification" : root.historyCount + " notifications"
    if (root.shownCount === 0) return total
    return total + " - " + root.shownCount + " on screen"
  }

  function appIconFor(row) {
    const icon = String(row.appIcon ?? "")
    const name = String(row.appName ?? "")
    const tone = String(row.iconColor ?? "")
    // A sender may name only its app rather than its icon: resolve the app
    // name in the platform theme instead of drawing the generic bell. Same
    // two-step lookup the live card uses (NotificationCard.appIconUrl).
    if (icon !== "") return AppIcons.url(icon, name, tone)
    if (name !== "") return AppIcons.url(name, "", tone)
    return ""
  }

  // The same left click the card takes: a lone action is the sender's default
  // activation, otherwise the click focuses the sender. Either way the user
  // handled the notification, so its history row goes away. A closed record
  // has no live action to invoke, so it falls through to focusing its app.
  function activateRow(rec, live) {
    const id = Number(rec.id)
    const actions = rec.actions
    if (live && actions && actions.length === 1) {
      if (Notif.Notifications.invokeAction(id, String(actions[0].identifier))) {
        Notif.Notifications.markHandled(id)
        return
      }
    }
    WindowFocus.activateSender(rec)
    Notif.Notifications.markHandled(id)
  }

  // Incubated on show, destroyed after the close fade. The card sizes from
  // body.implicitHeight through islandContentHeight above.
  Column {
    id: body

    width: parent.width
    spacing: Ui.m

    // Header: the section's name with the session count underneath, and the
    // two global controls on the right - DND as a filled icon button, then
    // Clear. The Clear action is inert with nothing to clear or while DND
    // hides the list, so it never acts on rows the user cannot see.
    Row {
      width: parent.width
      spacing: Ui.s

      Column {
        width: Math.max(0, parent.width - dndButton.width - clearAll.width
          - 2 * parent.spacing)
        spacing: 2

        Title {
          level: 1
          width: parent.width
          text: "Notifications"
          elide: Text.ElideRight
        }

        Title {
          level: 4
          width: parent.width
          text: root.subtitleText
          elide: Text.ElideRight
        }
      }

      IconButton {
        id: dndButton

        anchors.verticalCenter: parent.verticalCenter
        slotSize: 28
        iconSize: 16
        flat: true
        name: root.dnd ? "bell-off" : "bell"
        colorKey: root.dnd ? "foreground_0" : "foreground_1"
        accentKey: root.dnd ? "red" : ""
        // Filled only while DND is on; the off state keeps the normal hover
        // and press washes so an idle button still reads as clickable.
        color: root.dnd
          ? Ui.tint("foreground_1", dndButton.pressed ? 0.3
            : dndButton.hovered ? 0.24 : 0.18)
          : (dndButton.pressed ? Ui.tint("foreground_1", 0.18)
            : dndButton.hovered ? Ui.tint("foreground_1", 0.12) : "transparent")
        tipText: root.dnd ? "Do not disturb: on" : "Do not disturb: off"
        onClicked: Notif.Notifications.toggleDnd()
      }

      Button {
        id: clearAll

        anchors.verticalCenter: parent.verticalCenter
        variant: "outline"
        borderKey: "foreground_1"
        icon: Icons.url("clear", "foreground_0")
        label: "Clear"
        height: 28
        implicitHeight: 28
        actionable: Notif.Notifications.historyClearable
        onClicked: Notif.Notifications.clearHistory()
      }
    }

    // --- history ---

    Item {
      visible: !root.dnd && root.rows.length > 0
      width: parent.width
      height: Math.min(historyList.contentHeight, root.listCap)

      List {
        id: historyList

        width: parent.width - root.scrollGutter
        height: Math.min(historyList.contentHeight, root.listCap)
        clip: true
        // A history row is a record, so its id is the stable identity while
        // rows above it are forgotten. Without this a surviving row would
        // inherit the deleted row's measured height.
        rowIdentity: index => String(root.rows[index]?.id ?? index)
        identityRevision: Notif.Notifications.historyRevision
        selectionHighlight: false
        // No keyboard cursor: the rows take pointer clicks, not a selection.
        interactive: historyList.contentHeight > historyList.height
        stableModel: root.rows
        spacing: 0
        delegate: rowDelegate
      }

      ScrollBar {
        flickable: historyList
        anchors.right: parent.right
        anchors.rightMargin: 1
        anchors.top: historyList.top
        anchors.bottom: historyList.bottom
        thickness: 3
        radius: RoundingPolicy.radius
      }
    }

    // Empty state: the same bell (or crossed bell under DND) the bar shows,
    // at the empty state's own weight. The subtitle already names the state;
    // the line here says what the history is waiting for.
    EmptyState {
      width: parent.width
      visible: root.dnd || root.rows.length === 0
      spacing: Ui.s
      iconName: root.dnd ? "bell-off" : "bell"
      iconColorKey: "foreground_1"
      iconAccentKey: root.dnd ? "red" : ""
      iconSize: 42
      iconOpacity: 0.45
      italic: false
      textColor: Ui.tint("foreground_1", 0.5)
      text: root.dnd
        ? (root.historyCount > 0
          ? "Notifications are silenced. History is hidden while this is on."
          : "Notifications are silenced. New arrivals are held for later.")
        : root.shownCount > 0
          ? "Notifications on screen are not in the history."
          : "New notifications will appear here."
    }
  }

  Component {
    id: rowDelegate

    Item {
      id: row

      required property var modelData
      required property int index

      width: ListView.view ? ListView.view.width : root.islandContentWidth
      height: root.rowHeight

      readonly property var rec: row.modelData ? row.modelData : ({})
      readonly property string iconUrl: root.appIconFor(row.rec)
      // A record whose notification is still open: its right click dismisses
      // the card and its left click can invoke a live default action. A closed
      // record only loses its row on a right click and focuses its app on a
      // left click.
      readonly property bool live: Number(row.rec.closedReason) === 0

      Rectangle {
        anchors.fill: parent
        radius: RoundingPolicy.radius
        color: rowHover.hovered ? Ui.tint("foreground_1", 0.06) : "transparent"
      }

      Row {
        anchors.fill: parent
        anchors.leftMargin: root.rowPad
        anchors.rightMargin: Ui.m
        spacing: Ui.s

        // App identity, with the shipped bell as the fallback when the sender
        // named no icon and no app.
        Item {
          anchors.verticalCenter: parent.verticalCenter
          width: 24
          height: 24

          Image {
            anchors.centerIn: parent
            width: 24
            height: 24
            source: row.iconUrl
            visible: row.iconUrl !== ""
            asynchronous: true
            retainWhileLoading: true
            cache: true
            fillMode: Image.PreserveAspectFit
            sourceSize.width: 48
            sourceSize.height: 48
          }

          Icon {
            anchors.centerIn: parent
            visible: !row.iconUrl
            name: "bell"
            colorKey: "foreground_1"
            size: 18
            opacity: 0.8
          }
        }

        Column {
          anchors.verticalCenter: parent.verticalCenter
          width: Math.max(0, parent.width - 24 - parent.spacing)
          spacing: 1

          Row {
            width: parent.width
            spacing: Ui.s

            Title {
              id: summaryText

              width: Math.max(0, parent.width - clockText.implicitWidth - parent.spacing)
              level: 3
              text: String(row.rec.summary ?? "")
              elide: Text.ElideRight
            }

            Title {
              id: clockText

              anchors.verticalCenter: parent.verticalCenter
              level: 5
              text: String(row.rec.clock ?? "")
              color: Ui.tint("foreground_1", 0.5)
            }
          }

          Title {
            level: 4
            width: parent.width
            text: {
              const body = String(row.rec.body ?? "")
              const preview = String(row.rec.preview ?? "")
              const app = String(row.rec.appName ?? "")
              if (body !== "") return body
              if (preview !== "") return "Attachment"
              return app !== "" ? app : "No additional information"
            }
            elide: Text.ElideRight
          }
        }
      }

      // The card's own click map, on the row: left activates, right dismisses.
      // The action strip lives on the card, not here - a closed record has no
      // live notification to invoke. A live record's lone default action is
      // still reached by the left click, exactly as on the card body.
      MouseArea {
        anchors.fill: parent
        acceptedButtons: Qt.LeftButton | Qt.RightButton
        onClicked: mouse => {
          if (mouse.button === Qt.RightButton) {
            Notif.Notifications.dismissHistory(Number(row.rec.id))
            return
          }
          root.activateRow(row.rec, row.live)
        }
      }

      HoverHandler {
        id: rowHover
        cursorShape: Qt.PointingHandCursor
      }
    }
  }
}
