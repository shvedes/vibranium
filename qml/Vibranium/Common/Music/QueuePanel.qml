pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Context 1.0
import Vibranium.Common.Music 1.0

// The queue page: entries from the controller's queueWindow
// reply, with play/remove/move-up/move-down per row and a clear
// action. The snapshot's queueRevision keeps it fresh while it
// is shown (see the controller).
Item {
  id: root

  property var adapter: null
  // Compatibility name for hosts written against a concrete
  // controller property; new hosts bind `adapter`.
  property alias controller: root.adapter
  // True only when the panel is fully opened (pinned), never for
  // the hover peek: peeked entries are a faded preview and must
  // not react to the pointer. The window binds this to its
  // effective shown state.
  property bool panelOpened: false

  Component.onCompleted: if (root.adapter !== null) root.adapter.loadQueue()

  // Probe/host-facing handles: the reorder engine, the list (for
  // current-entry scroll keeping), and its wheel boost (the one
  // glide writer the scroll keeper rides).
  readonly property var reorderColumnItem: queueReorder
  readonly property var listItem: queueList
  readonly property var wheelBoostItem: queueWheelBoost

  // Hide strip: a thin vertical band down the panel's left edge
  // with a centered chevron; clicking it closes the panel by
  // clearing the persisted toggle. The content starts right of
  // it (title/list margins include the strip width). Open-panel
  // chrome only: while closed/peeking the host's peek chevron
  // owns the resting strip (the translated panel's left edge
  // lands exactly there, chevrons on top of each other).
  Item {
    id: hideStrip
    objectName: "queueHideStrip"

    visible: root.panelOpened
    anchors.left: parent.left
    anchors.top: parent.top
    anchors.bottom: parent.bottom
    width: 24

    // Hover wash: solid over the strip, then a gradient tail
    // dissolving into the panel background to the right instead
    // of a hard vertical edge; opacity carries the fade.
    Rectangle {
      id: hideWash

      anchors.left: parent.left
      anchors.top: parent.top
      anchors.bottom: parent.bottom
      width: parent.width + 120
      opacity: hideHover.hovered ? 1 : 0
      Behavior on opacity {
        enabled: MotionPolicy.enabled
        NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
      }
      gradient: Gradient {
        orientation: Gradient.Horizontal
        GradientStop { position: 0
          ; color: Ui.tint("foreground_1", 0.035) }
        GradientStop { position: hideStrip.width / hideWash.width
          ; color: Ui.tint("foreground_1", 0.035) }
        GradientStop { position: 1
          ; color: Ui.alpha(Ui.tint("foreground_1", 0.035), 0) }
      }
    }
    Icon {
      anchors.centerIn: parent
      name: "chevron-right"
      size: 17
      colorKey: hideHover.hovered ? "accent" : "foreground_1"
      opacity: hideHover.hovered ? 1 : 0.7
    }
    HoverHandler {
      id: hideHover

      enabled: !VbContext.contextMenu.hoverBlocked
      cursorShape: Qt.ArrowCursor
    }
    MouseArea {
      anchors.fill: parent
      cursorShape: Qt.ArrowCursor
      onClicked: if (root.adapter !== null
          && typeof root.adapter.closeQueuePanel === "function")
        root.adapter.closeQueuePanel()
    }
    // Anchored by id, not parent: ToolTip reparents itself to
    // the window surface on completion, which would silently
    // re-anchor a `parent` binding to the whole window.
    ToolTip {
      anchorItem: hideStrip
      text: "Hide panel"
      side: "right"
      open: hideHover.hovered
    }
  }

  Text {
    id: titleText

    anchors.left: parent.left
    anchors.top: parent.top
    anchors.leftMargin: 40
    anchors.topMargin: 16
    text: root.adapter !== null
      ? "Queue (" + (root.adapter.queueLength >= 0
          ? root.adapter.queueLength : root.adapter.queueEntries.length) + ")"
      : "Queue"
    color: Ui.solid("foreground_0")
    font.family: Ui.fontFamily
    font.pixelSize: 22
    font.bold: true
  }

  Button {
    focusRing: false
    anchors.right: parent.right
    anchors.rightMargin: 16
    anchors.verticalCenter: titleText.verticalCenter
    width: implicitWidth
    variant: "ghost"
    danger: true
    icon: "clear"
    label: "Clear"
    enabled: root.adapter !== null
    actionable: root.adapter !== null
      && root.adapter.queueEntries.length > 0
    onClicked: if (root.adapter !== null) root.adapter.clearQueue()
  }

  WheelBoost {
    id: queueWheelBoost

    speed: 0.7
    scrollTarget: queueList
  }

  ListView {
    id: queueList

    // Shared reorder engine (mpd-player pattern): invisible, parented
    // to the list's content, rows = the queue model; the delegates
    // shift by its geometry and their grips drive its drag contract.
    ReorderableColumn {
      id: queueReorder

      parent: queueList.contentItem
      visible: false
      rows: root.adapter !== null ? root.adapter.queueEntries : []
      rowHeight: 52
      rowGap: 0
      flickable: queueList
      onMoved: function(from, to) {
        if (root.adapter === null) return
        const entries = root.adapter.queueEntries
        const moved = entries[from]
        if (moved === null || moved === undefined) return
        // Model slots -> global queue positions (identical unless
        // the resident window was trimmed from the front).
        const dest = entries[to]
        const toGlobal = dest !== null && dest !== undefined
          && dest.queueIndex !== undefined ? Number(dest.queueIndex) : to
        root.adapter.moveQueueEntry(String(moved.entryId ?? ""), toGlobal, to)
      }
    }

    anchors.left: parent.left
    anchors.right: parent.right
    anchors.bottom: parent.bottom
    // Near full-bleed rows (8px inset past the 24px hide strip):
    // the old 24px margins plus the row's own padding squeezed
    // titles to a stub and pushed the trailing lane (duration +
    // remove) out of the row background at panel widths. Header
    // buttons align with the row content lane (16px past the
    // strip), not the background edge.
    anchors.leftMargin: 32
    anchors.rightMargin: 8 + queueScrollBar.insetNeeded
    anchors.top: titleText.bottom
    anchors.topMargin: 12
    anchors.bottomMargin: 24
    clip: true
    interactive: false
    boundsBehavior: Flickable.StopAtBounds
    cacheBuffer: 600
    model: root.adapter !== null ? root.adapter.queueEntries : []
    footer: Item {
      width: parent ? parent.width : 0
      height: queueMoreButton.visible ? 48 : 0

      Button {
        focusRing: false
        id: queueMoreButton

        anchors.centerIn: parent
        width: implicitWidth
        label: "Load more"
        visible: root.adapter !== null && !root.adapter.queueLoading
          && root.adapter.queueHasMore
        onClicked: if (root.adapter !== null) root.adapter.loadMoreQueue()
      }
    }

    delegate: Item {
      id: queueRowWrap

      required property var modelData
      required property int index

      width: parent ? parent.width : 0
      height: queueRow.implicitHeight
      // The dragged row travels over its neighbours (the shared
      // reorder engine's declarative path does the same at z 10).
      z: queueReorder._from === queueRowWrap.index ? 10 : 0

      TrackRow {
        id: queueRow

        anchors.fill: parent
        adapter: root.adapter
        index: queueRowWrap.index
        modelData: queueRowWrap.modelData
        queueMode: true
        interactionsEnabled: root.panelOpened
        reorderColumn: queueReorder
      }
    }
  }

  ScrollBar {
    id: queueScrollBar

    flickable: queueList
    anchors.right: parent.right
    anchors.rightMargin: 1
    anchors.top: parent.top
    anchors.topMargin: 8
    anchors.bottom: parent.bottom
    anchors.bottomMargin: 8
    thickness: 3
  }

  EmptyState {
    anchors.centerIn: parent
    visible: root.adapter !== null && !root.adapter.queueLoading
      && root.adapter.queueEntries.length === 0
    iconName: "list-music"
    text: "The queue is empty"
  }
}
