pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Music 1.0

// Podcast show page (kind:"podcast"): header with artwork,
// author, description and the subscribe (library save) toggle,
// then the episode list (track rows with date/podcast sub-line and
// progress bars) loading more through the reply continuation.
Item {
  id: root

  property YtMusicController controller: null

  readonly property var flickItem: flick
  readonly property var info: root.controller !== null
    ? root.controller.podcastInfo : ({})
  readonly property var episodes: root.controller !== null
    ? root.controller.podcastEpisodes : []
  readonly property string title: root.controller !== null
    ? String(root.controller.podcastReply.title
        ?? root.controller.podcastItem?.title ?? "")
    : ""

  // Confirmed-state subscribe override (libraryChanged reloads the
  // segment; this flips the button from the write's own reply).
  property var _savedOverride: ({})
  readonly property bool saved: {
    const id = String(root.controller?.podcastItem?.id ?? "")
    if (id !== "" && root._savedOverride.id === id)
      return root._savedOverride.saved === true
    return root.info.inLibrary === true
  }

  Flickable {
    id: flick

    anchors.fill: parent
    clip: true
    interactive: false
    boundsBehavior: Flickable.StopAtBounds
    contentHeight: pageColumn.implicitHeight + 32

    Column {
      id: pageColumn

      x: 24
      y: 16
      width: parent.width - 48
      spacing: Ui.m

      Row {
        width: parent.width
        spacing: 20
        visible: !root.controller?.podcastLoading
          || root.episodes.length > 0

        Rectangle {
          width: 176
          height: 176
          radius: RoundingPolicy.radius
          color: Ui.solid("background_2")
          clip: true

          Image {
            id: podcastArt

            anchors.fill: parent
            asynchronous: true
            cache: true
            fillMode: Image.PreserveAspectCrop
            readonly property string artUrl: root.controller !== null
              ? String(root.info.artworkUrl ?? "") : ""
            property string _wantedArtUrl: ""

            function _syncArtDemand() {
              if (root.controller === null) return
              if (artUrl === _wantedArtUrl) return
              if (_wantedArtUrl !== "")
                root.controller.releaseArtworkDemand(_wantedArtUrl, 256)
              _wantedArtUrl = artUrl
              if (artUrl !== "") root.controller.ensureArtwork(artUrl, 256)
            }

            onArtUrlChanged: _syncArtDemand()
            Component.onCompleted: _syncArtDemand()
            Component.onDestruction: {
              if (_wantedArtUrl !== "" && root.controller !== null)
                root.controller.releaseArtworkDemand(_wantedArtUrl, 256)
            }
            onStatusChanged: if (status === Image.Error
                && root.controller !== null)
              root.controller.invalidateArtwork(artUrl, 256)
            source: root.controller !== null
              ? root.controller.artworkSourceForUrl(artUrl, 256) : ""
          }
          Icon {
            objectName: "podcastArtFallback"

            anchors.centerIn: parent
            visible: podcastArt.status !== Image.Ready
            name: "mic-on"
            size: 40
            colorKey: "foreground_1"
            opacity: 0.5
          }
        }

        Column {
          anchors.verticalCenter: parent.verticalCenter
          width: parent.width - 176 - 20
          spacing: 6

          Text {
            width: parent.width
            text: root.title
            color: Ui.solid("foreground_0")
            font.family: Ui.fontFamily
            font.pixelSize: 34
            font.bold: true
            elide: Text.ElideRight
            maximumLineCount: 2
          }
          Row {
            visible: String(root.info.author ?? "") !== ""
            spacing: 6

            Icon {
              anchors.verticalCenter: parent.verticalCenter
              name: "user-artist"
              size: 14
              colorKey: "foreground_1"
              opacity: 0.7
            }
            Text {
              anchors.verticalCenter: parent.verticalCenter
              text: String(root.info.author ?? "")
              color: Ui.tint("foreground_1", 0.7)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontS
              elide: Text.ElideRight
              maximumLineCount: 1
            }
          }
          Text {
            visible: String(root.info.description ?? "") !== ""
            width: parent.width
            text: String(root.info.description ?? "")
            color: Ui.tint("foreground_1", 0.55)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
            wrapMode: Text.Wrap
            maximumLineCount: 4
          }
          Row {
            spacing: Ui.s

            Button {
              objectName: "podcastPlayButton"
              readonly property string podcastId: String(root.controller?.podcastItem?.podcastId
                ?? root.controller?.podcastItem?.id ?? "")
              readonly property bool alreadyUsed: root.controller !== null
                && root.controller.playActionUsed("podcast", podcastId)
              focusRing: false
              width: implicitWidth
              variant: "primary"
              accentColor: Ui.solid(alreadyUsed ? "foreground_1" : "accent")
              label: alreadyUsed ? "Playing" : "Play"
              icon: "play"
              enabled: root.controller !== null
              actionable: root.controller !== null
                && root.controller.canPlay
                && !root.controller.collectionLoading && !alreadyUsed
                && root.episodes.length > 0
              onClicked: if (root.controller !== null)
                root.controller.playPageCollection("podcast", podcastId)
            }
            Button {
              objectName: "podcastSubscribeButton"
              focusRing: false
              width: implicitWidth
              visible: String(root.info.libraryTarget ?? "") !== ""
              variant: root.saved ? "primary" : "outline"
              label: root.saved ? "Subscribed" : "Subscribe"
              icon: root.controller !== null
                  && root.controller.librarySaveBusy
                ? "update"
                : root.saved ? "user-round-check" : "user-round-plus"
              iconSpinning: root.controller !== null
                && root.controller.librarySaveBusy
              enabled: root.controller !== null
              disabledTip: root.controller !== null
                && !root.controller.accountWrites
                ? root.controller.signInRequiredReason : ""
              tipSide: "bottom"
              actionable: root.controller !== null
                && root.controller.accountWrites
                && !root.controller.librarySaveBusy
              onClicked: {
                if (root.controller === null) return
                const was = root.saved
                const pid = String(root.info.libraryTarget ?? "")
                const showId = String(root.controller.podcastItem?.id ?? "")
                root.controller.librarySave(pid, !was,
                  function(result, error) {
                    void result
                    if (error === null || error === undefined)
                      root._savedOverride = { id: showId, saved: !was }
                  })
              }
            }
          }
        }
      }

      Text {
        visible: root.episodes.length > 0
        text: "Episodes"
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: 24
        font.bold: true
      }

      Column {
        width: parent.width
        spacing: 0

        Repeater {
          model: root.episodes

          delegate: Item {
            id: epSlot

            required property var modelData
            required property int index

            readonly property bool hiddenItem: root.controller !== null
              && root.controller.isItemHidden(epSlot.modelData)

            width: parent ? parent.width : 0
            height: epSlot.hiddenItem ? 0
              : (String(epSlot.modelData.itemType ?? "") === "episode"
                  || String(epSlot.modelData.videoType ?? "") === "episode"
                  ? 84 : epRow.implicitHeight)
            visible: !epSlot.hiddenItem
            clip: true
            opacity: epSlot.hiddenItem ? 0 : 1

            TrackRow {
              id: epRow

              anchors.fill: parent
              controller: root.controller
              siblings: root.controller !== null
                ? root.controller.visibleItems(root.episodes) : root.episodes
              modelData: epSlot.modelData
              index: epSlot.index
              detailsMode: true
              // The show's own page: episode line 2 is the date only.
              onShowPage: true
            }
          }
        }
      }

      Button {
        focusRing: false
        width: implicitWidth
        label: root.controller !== null && root.controller.podcastAppending
          ? "Loading…" : "Load more"
        visible: root.controller !== null
          && root.controller.podcastContinuation !== ""
          && !root.controller.podcastLoading
        onClicked: if (root.controller !== null)
          root.controller.loadMorePodcast()
      }

      EmptyState {
        anchors.horizontalCenter: parent.horizontalCenter
        visible: root.controller !== null
          && !root.controller.podcastLoading
          && root.episodes.length === 0
        iconName: "mic-on"
        text: "No episodes yet"
      }
    }
  }

  WheelBoost {
    speed: 0.7
    scrollTarget: flick
  }

  ScrollBar {
    flickable: flick
    anchors.right: parent.right
    anchors.rightMargin: 1
    anchors.top: parent.top
    anchors.topMargin: 8
    anchors.bottom: parent.bottom
    anchors.bottomMargin: 8
    thickness: 3
  }
}
