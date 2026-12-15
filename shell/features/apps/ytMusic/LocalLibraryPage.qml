pragma ComponentBehavior: Bound

import QtQuick
import qs.common
import qs.common.music

Item {
  id: root

  required property YtMusicController controller

  readonly property var flickItem: flick

  // Alt+F): land the caret in the local search field.
  function focusLocalSearch() {
    searchField.grabFocus()
  }

  // One dynamic landing page (home view): Continue listening,
  // Recently played, Albums, Artists and Songs shelves straight
  // from the backend - no filter chips. Drilling into an album,
  // artist, folder or search replaces the shelves; Back returns.
  readonly property var sections: root.controller.localPage?.sections ?? []

  Component.onCompleted: {
    if (!root.controller.localLoading)
      root.controller.loadLocalLibrary()
  }

  function search(text) {
    const query = text.trim()
    root.controller.showLocalLibrary(query === "" ? "home" : "search",
      query === "" ? {} : { query })
  }

  Column {
    id: controls

    anchors.left: parent.left
    anchors.right: parent.right
    anchors.top: parent.top
    anchors.margins: 24
    spacing: Ui.s

    Row {
      spacing: Ui.s

      IconButton {
        anchors.verticalCenter: parent.verticalCenter
        name: "chevron-left"
        slotSize: 28
        iconSize: 16
        flat: true
        takesFocus: false
        visible: root.controller.localCanGoBack
        tipText: "Back"
        tipSide: "bottom"
        onClicked: root.controller.backLocalLibrary()
      }
      Button {
        anchors.verticalCenter: parent.verticalCenter
        label: "Up"
        visible: String(root.controller.localInfo.path ?? "") !== ""
        onClicked: root.controller.showLocalLibrary("folder",
          { path: root.controller.localInfo.parent ?? "" })
      }
      InputField {
        id: searchField

        anchors.verticalCenter: parent.verticalCenter
        width: Math.min(320, controls.width / 2)
        placeholder: "Search local music"
        value: root.controller.localQuery.query ?? ""
        onAccepted: text => root.search(text)
      }
      IconButton {
        anchors.verticalCenter: parent.verticalCenter
        name: "update"
        iconSpinning: root.controller.localSummary.scanning === true
        slotSize: 28
        iconSize: 15
        flat: true
        takesFocus: false
        enabled: root.controller.backendReady
        actionable: !root.controller.localSummary.scanning
        tipText: "Rescan local music"
        tipSide: "bottom"
        onClicked: root.controller.rescanLocalLibrary()
      }
    }

    Text {
      width: parent.width
      text: {
        const summary = root.controller.localSummary
        const bytes = Number(summary.bytes ?? 0)
        return (summary.tracks ?? 0) + " songs · " + (summary.albums ?? 0)
          + " albums · " + (bytes / (1024 * 1024)).toFixed(1) + " MiB"
          + (summary.scanning ? " · Scanning…" : "")
      }
      color: Ui.tint("foreground_1", 0.6)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontM
      elide: Text.ElideRight
    }
  }

  Flickable {
    id: flick

    anchors.left: parent.left
    anchors.right: parent.right
    anchors.top: controls.bottom
    anchors.bottom: parent.bottom
    anchors.margins: 24
    clip: true
    interactive: false
    boundsBehavior: Flickable.StopAtBounds
    contentHeight: shelves.implicitHeight

    Column {
      id: shelves

      width: flick.width
      spacing: Ui.m

      Text {
        text: root.controller.localPage?.title ?? "Local"
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontL
        font.bold: true
      }
      Repeater {
        model: root.sections

        delegate: Column {
          id: shelf

          required property var modelData

          readonly property var items: shelf.modelData.items ?? []
          readonly property var tracks: shelf.items.filter(item => item.kind === "track")
          readonly property var cards: shelf.items.filter(item => item.kind !== "track")

          width: shelves.width
          spacing: Ui.s

          SectionHeading {
            title: shelf.modelData.title ?? ""
            visible: title !== root.controller.localPage?.title
          }

          Flow {
            width: parent.width
            spacing: root.controller.cardGap
            visible: shelf.cards.length > 0

            Repeater {
              model: shelf.cards

              delegate: MediaCard {
                controller: root.controller
                cardWidth: root.controller.cardWidthForWidth(parent.width)
                siblings: shelf.cards
              }
            }
          }
          BrowseTrackList {
            width: parent.width
            controller: root.controller
            tracks: shelf.tracks
          }
        }
      }

      Button {
        label: "Load more"
        visible: root.controller.localInfo.nextOffset !== undefined
        enabled: !root.controller.localLoading
        onClicked: root.controller.loadLocalLibrary(root.controller.localInfo.nextOffset)
      }
    }
  }

  WheelBoost { scrollTarget: flick }

  ScrollBar {
    flickable: flick
    anchors.right: parent.right
    anchors.top: flick.top
    anchors.bottom: flick.bottom
    anchors.rightMargin: 8
    thickness: 3
  }

  EmptyState {
    anchors.centerIn: flick
    visible: root.sections.length === 0 && !root.controller.localLoading
    iconName: "music-track"
    text: root.controller.localQuery.view === "search" ? "No matching songs" : "No local music"
  }
}
