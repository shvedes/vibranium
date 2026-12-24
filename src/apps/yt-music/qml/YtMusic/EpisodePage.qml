pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Context 1.0

// Episode page (kind:"episode"): the playable track header
// with its show link, date/views meta, playback progress, the
// Episodes-for-later toggle (episodeSave, confirmed-state), and
// the full show notes.
Item {
  id: root

  property YtMusicController controller: null

  readonly property var flickItem: flick
  readonly property var info: root.controller !== null
    ? root.controller.episodeInfo : ({})
  readonly property var track: root.info.track ?? null
  readonly property string title: track !== null
    ? String(track.title ?? "") : ""

  property bool _busy: false
  property var _savedOverride: ({})
  readonly property bool savedForLater: {
    const id = String(root.info.podcastId ?? root.track?.episodeId ?? "")
    if (id !== "" && root._savedOverride.id === id)
      return root._savedOverride.saved === true
    return root.info.savedForLater === true
  }
  readonly property string dateText: {
    const bits = []
    if (String(root.info.date ?? "") !== "") bits.push(String(root.info.date))
    if (String(root.info.views ?? "") !== "") bits.push(String(root.info.views))
    return bits.join(" • ")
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

        Rectangle {
          width: 176
          height: 176
          radius: RoundingPolicy.radius
          color: Ui.solid("background_2")
          clip: true

          Image {
            id: episodeArt

            anchors.fill: parent
            asynchronous: true
            cache: true
            fillMode: Image.PreserveAspectCrop
            readonly property string artUrl: root.controller !== null
                && root.track !== null
              ? String(root.track.artworkUrl ?? "") : ""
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
            objectName: "episodeArtFallback"

            anchors.centerIn: parent
            visible: episodeArt.status !== Image.Ready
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
            wrapMode: Text.Wrap
            maximumLineCount: 2
          }
          Row {
            visible: String(root.info.podcast ?? "") !== ""
            spacing: 6

            Icon {
              anchors.verticalCenter: parent.verticalCenter
              name: "mic-on"
              size: 14
              colorKey: "foreground_1"
              opacity: 0.7
            }
            Text {
              id: podcastLink

              anchors.verticalCenter: parent.verticalCenter
              text: String(root.info.podcast ?? "")
              color: podcastHover.hovered
                ? Ui.solid("accent") : Ui.tint("foreground_0", 0.85)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontS
              font.underline: podcastHover.hovered
              elide: Text.ElideRight
              maximumLineCount: 1

              HoverHandler {
                id: podcastHover
                enabled: String(root.info.podcastId ?? "") !== ""
                  && !VbContext.contextMenu.hoverBlocked
                cursorShape: Qt.PointingHandCursor
              }
              MouseArea {
                anchors.fill: parent
                enabled: String(root.info.podcastId ?? "") !== ""
                cursorShape: Qt.PointingHandCursor
                onClicked: if (root.controller !== null)
                  root.controller.openItem({
                    kind: "podcast",
                    id: String(root.info.podcastId ?? ""),
                    title: String(root.info.podcast ?? "") })
              }
            }
          }
          Row {
            visible: root.dateText !== ""
            spacing: 6

            Icon {
              anchors.verticalCenter: parent.verticalCenter
              name: "calendar"
              size: 14
              colorKey: "foreground_1"
              opacity: 0.7
            }
            Text {
              anchors.verticalCenter: parent.verticalCenter
              text: root.dateText
              color: Ui.tint("foreground_1", 0.55)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontS
              elide: Text.ElideRight
              maximumLineCount: 1
            }
          }
          ProgressBar {
            objectName: "episodeProgressBar"

            visible: Number(root.info.progress ?? 0) > 0
            width: Math.min(320, parent.width)
            height: 4
            value: Number(root.info.progress ?? 0)
          }
          Row {
            spacing: Ui.s

            Button {
              objectName: "episodePlayButton"
              readonly property string trackId: String(root.track?.id ?? "")
              readonly property bool alreadyUsed: root.controller !== null
                && root.controller.playActionUsed("episode", trackId)
              focusRing: false
              width: implicitWidth
              variant: "primary"
              accentColor: Ui.solid(alreadyUsed ? "foreground_1" : "accent")
              label: alreadyUsed ? "Playing" : "Play"
              icon: "play"
              enabled: root.controller !== null && root.track !== null
              actionable: root.controller !== null
                && root.controller.canPlay && trackId !== ""
                && !root.controller.collectionLoading && !alreadyUsed
              onClicked: if (root.controller !== null && root.track !== null)
                root.controller.playTracks([root.track], 0, { kind: "episode", id: trackId })
            }
            Button {
              objectName: "episodeSaveButton"
              focusRing: false
              width: implicitWidth
              variant: root.savedForLater ? "primary" : "outline"
              label: root.savedForLater
                ? "Saved for later" : "Save for later"
              icon: root._busy ? "update" : "clock"
              iconSpinning: root._busy
              enabled: root.controller !== null && root.track !== null
              disabledTip: root.controller !== null
                && !root.controller.accountWrites
                ? root.controller.signInRequiredReason : ""
              tipSide: "bottom"
              actionable: root.controller !== null
                && root.controller.accountWrites
                && !root._busy && root.track !== null
              onClicked: {
                if (root.controller === null || root.track === null) return
                const was = root.savedForLater
                const key = String(root.info.podcastId
                  ?? root.track.episodeId ?? "")
                root._busy = true
                root.controller.saveEpisode(root.track.id, !was,
                  function(result, error) {
                    void result
                    root._busy = false
                    if (error === null || error === undefined)
                      root._savedOverride = { id: key, saved: !was }
                  })
              }
            }
          }
        }
      }

      Text {
        visible: String(root.info.description ?? "") !== ""
        width: parent.width
        text: "Notes"
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: 24
        font.bold: true
      }
      Text {
        visible: String(root.info.description ?? "") !== ""
        width: parent.width
        text: String(root.info.description ?? "")
        color: Ui.tint("foreground_1", 0.75)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontM
        wrapMode: Text.Wrap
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
