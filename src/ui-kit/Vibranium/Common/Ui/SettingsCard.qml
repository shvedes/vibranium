pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// Centred settings card over a dimming scrim: the one modal shell
// every settings surface shares. Consumers fill `content` (the
// scrolling body) and `footer`; this type owns the geometry, the
// reveal and the dismiss edges.
//
// One progress value drives every visual: `reveal` (0 closed,
// 1 open) is the scrim's opacity, the card's opacity, its
// 0.97 -> 1 scale and its 8 -> 0 settle, so an interrupted open
// can never leave the scrim and the card telling different
// stories. The Behavior rides MotionPolicy: with motion off the
// reveal snaps and the card is instantly usable. Escape and a
// scrim click both emit closeRequested; the owner decides what
// closing means (unmounting a view, returning to a page).
Item {
  id: root

  property bool opened: false
  property real reveal: 0
  property string titleText: "Settings"
  // Optional rich title body. When set, it replaces the plain title text so a
  // surface can style parts of its header (for example a coloured filesystem
  // name) without cloning the card chrome.
  property Component titleComponent: null
  property string scrimObjectName: "settingsScrim"
  property string cardObjectName: "settingsCard"
  property string scrollObjectName: "settingsScroll"
  // Footer content height; both current consumers lay out a 28px
  // button plus breathing room, and the card's height follows it.
  property int footerHeight: 28
  // Widest the centred card may grow (the file manager's 560px);
  // a surface whose rows carry wider controls (segmented choices,
  // a path field) raises it instead of squeezing its rows.
  property int maxCardWidth: 560
  // Gap between body rows; 1 keeps the file manager's dense list,
  // a longer consumer page can ask for a little more air.
  property int bodySpacing: 1

  signal closeRequested()

  default property alias content: bodyColumn.data
  // The footer's contents, built by the consumer as a component
  // so they lay out inside the footer's fixed slot.
  property Component footerComponent: null

  // The same action the Escape key runs. The window-level key
  // handler can route here when the card does not hold focus (a
  // field inside it does), so there is one close path.
  function handleEscape() {
    if (!root.opened && root.reveal <= 0.001) return false
    root.closeRequested()
    return true
  }

  function resetScroll() {
    scroll.contentY = 0
  }

  onOpenedChanged: {
    root.reveal = root.opened ? 1 : 0
    if (root.opened) {
      // Take the keyboard so Escape closes the card even when the
      // host window's focus item does not route keys. A host that
      // focuses its own content on open (the file manager) simply
      // wins the race with its later grab; its handler then routes
      // Escape here through closeRequested.
      Qt.callLater(function() {
        if (root.opened) root.forceActiveFocus()
      })
    }
  }
  Component.onCompleted: root.reveal = root.opened ? 1 : 0

  Behavior on reveal {
    enabled: MotionPolicy.enabled
    NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
  }

  visible: root.reveal > 0.001

  Keys.onEscapePressed: event => {
    if (root.handleEscape()) event.accepted = true
  }

  Rectangle {
    id: scrim

    objectName: root.scrimObjectName
    visible: root.reveal > 0.001
    opacity: root.reveal
    anchors.fill: parent
    color: "#7A000000"

    MouseArea {
      anchors.fill: parent
      // The scrim is modal for hover as well as clicks: accepting
      // hover here stops the page underneath from reacting to the
      // pointer (row highlights, rail expansion) while the card
      // is up. The HoverHandler below claims the same ground for
      // passive hover handlers, which a plain MouseArea would
      // otherwise let through to the page.
      hoverEnabled: true
      onClicked: root.closeRequested()
      onWheel: wheel => wheel.accepted = true
    }

    HoverHandler {
      cursorShape: Qt.ArrowCursor
    }
  }

  Rectangle {
    id: card

    objectName: root.cardObjectName
    visible: root.reveal > 0.001
    opacity: root.reveal
    scale: 0.97 + 0.03 * root.reveal
    transformOrigin: Item.Center
    transform: Translate { y: 8 * (1 - root.reveal) }
    anchors.centerIn: parent
    width: Math.max(300, Math.min(root.maxCardWidth, root.width - 80))
    height: Math.min(header.height + bodyColumn.implicitHeight
        + root.footerHeight + (Ui.l + Ui.m) * 2,
      Math.max(1, root.height - Ui.l * 2))
    radius: RoundingPolicy.radius
    color: Ui.solid("background_1")
    border.width: 1
    border.color: Ui.tint("foreground_1", 0.18)

    // Clicks (and hover) on the card frame never fall through to
    // the surface behind the scrim; content declared after this
    // net still receives its own clicks and hover.
    MouseArea {
      anchors.fill: parent
      hoverEnabled: true
    }

    Item {
      id: header

      anchors.top: parent.top
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.topMargin: Ui.l
      anchors.leftMargin: Ui.l
      anchors.rightMargin: Ui.l
      height: 28

      Title {
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
        visible: root.titleComponent === null
        level: 1
        text: root.titleText
      }

      Loader {
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
        active: root.titleComponent !== null
        sourceComponent: root.titleComponent
      }
    }

    Flickable {
      id: scroll

      objectName: root.scrollObjectName
      anchors.top: header.bottom
      anchors.bottom: footerItem.top
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.leftMargin: Ui.l
      anchors.rightMargin: Ui.l
      anchors.topMargin: Ui.m
      anchors.bottomMargin: Ui.m
      contentWidth: width
      contentHeight: bodyColumn.implicitHeight
      boundsBehavior: Flickable.StopAtBounds
      flickableDirection: Flickable.VerticalFlick
      interactive: contentHeight > height
      clip: true

      Column {
        id: bodyColumn

        width: scroll.width - Ui.s
        spacing: root.bodySpacing
      }
    }

    ScrollBar {
      flickable: scroll
      restingOpacity: 0.35
      anchors.top: scroll.top
      anchors.bottom: scroll.bottom
      anchors.right: scroll.right
    }

    Item {
      id: footerItem

      anchors.left: parent.left
      anchors.right: parent.right
      anchors.bottom: parent.bottom
      anchors.margins: Ui.l
      height: root.footerHeight

      Loader {
        anchors.fill: parent
        sourceComponent: root.footerComponent
      }
    }
  }
}
