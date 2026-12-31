pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// The Media Player's fitted viewport: the video player loader, the photo
// stage, the welcome page, the drop highlight and the pan/zoom/drop input
// surfaces. All state and verbs stay with the holder; this item takes the
// holder and the window content item, routes every action back, and publishes
// its live children through aliases so shortcuts, chrome and docks bind to
// the same objects without anchoring across the component boundary.
Item {
  id: root

  required property var holder
  required property var content

  readonly property alias viewViewport: stageViewport
  readonly property alias viewVideo: videoPlayback
  readonly property alias viewStage: imageStageHost
  readonly property alias viewDrop: dropZone

  Item {
    id: stageViewport

    anchors.fill: parent
    anchors.leftMargin: root.holder.infoDockWidth
    anchors.rightMargin: root.holder.editDockWidth
    clip: true

    Rectangle {
      anchors.fill: parent
      color: Ui.solid("background_0")
    }

    Loader {
      id: videoPlayback

      anchors.fill: parent
      // The player lives in the same fitted viewport as a photo: the top
      // bar overlays the picture unless chrome is pinned, and pinning
      // reserves the band through `fitTop` on the same clock as the photo
      // stage. Reading the bar's live y here instead made the video shrink
      // every time an auto-hidden toolbar slid in over it.
      anchors.topMargin: root.holder.fitTop
      z: 1
      active: root.holder.isMedia && !root.holder._homeTransition && root.holder.win.visible
      // The player pulls in QtMultimedia and its whole transport tree;
      // compile it off-thread so the first video open does not block the
      // window on the type loader.
      asynchronous: true
      source: Qt.resolvedUrl("VideoPlayback.qml")

      onActiveChanged: {
        if (!active) {
          Qt.callLater(function() {
            if (!root.viewVideo.active) vbMediaPlayer?.reclaimMemory()
          })
        }
      }

      onLoaded: {
        item.source = Qt.binding(() => root.holder.currentFile)
        item.previewPath = Qt.binding(() => root.holder.currentPath)
        item.previewQueue = root.holder.videoPreviews
        item.backend = Qt.binding(() => root.holder.backend)
        item.adjustmentDockHost = root.content
        item.adjustmentTopInset = Qt.binding(() => root.holder.toolbarInset)
        item.playbackOrigin = Qt.binding(() => Qt.point(
          stageViewport.x + videoPlayback.x, stageViewport.y + videoPlayback.y))
        item.chromeAllowed = Qt.binding(() => root.holder.chromeAllowed)
        item.autoHideControls = Qt.binding(() => !root.holder.chromePinned)
        item.fullscreen = Qt.binding(() => root.holder.fullscreen)
        item.canStepPrevious = Qt.binding(() => root.holder.hasFile && !root.holder._homeTransition
          && root.holder._mediaNeighbour(-1))
        item.canStepNext = Qt.binding(() => root.holder.hasFile && !root.holder._homeTransition
          && root.holder._mediaNeighbour(1))
        item.trimPickerBusy = Qt.binding(() => root.holder.pickBusy
          && root.holder._pickerKind === "video-trim")
      }
    }

    Connections {
      target: videoPlayback.item
      function onTrimRequested(startMs, endMs) {
        root.holder.chooseVideoTrimTarget(startMs, endMs)
      }
      function onPreviousRequested() { root.holder.previousMedia() }
      function onNextRequested() { root.holder.nextMedia() }
      function onFullscreenRequested() { root.holder.toggleFullscreen() }
      function onPlaybackEnded() { root.holder._advanceAudioAfterEnd() }
    }

    Text {
      anchors.centerIn: parent
      z: 2
      visible: videoPlayback.status === Loader.Error
      text: "Media playback requires Qt Multimedia"
      color: Ui.solid("red")
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontM
    }

    // drag-over highlight. The warning state is live while the pointer
    // is still over the window, so an unsupported video or text file never
    // reaches the decoder and never produces a load-error line afterwards.
    Rectangle {
      anchors.fill: parent
      anchors.margins: 10
      visible: dropZone.containsDrag
      color: Ui.tint(dropZone.supported ? "accent" : "red", 0.10)
      border.color: Ui.solid(dropZone.supported ? "accent" : "red")
      border.width: 1
    }
    Column {
      anchors.horizontalCenter: parent.horizontalCenter
      anchors.bottom: parent.bottom
      anchors.bottomMargin: 90
      visible: dropZone.containsDrag
      spacing: 5

      Text {
        anchors.horizontalCenter: parent.horizontalCenter
        text: dropZone.supported ? "Drop to open" : "Unsupported file"
        color: dropZone.supported ? Ui.solid("foreground_0")
                                  : Ui.solid("red")
        font.pixelSize: Ui.fontL
        font.family: Ui.fontFamily
        font.weight: Font.DemiBold
      }
      Text {
        anchors.horizontalCenter: parent.horizontalCenter
        visible: !dropZone.supported
        text: "Choose an image, video or audio file"
        color: Ui.tint("foreground_0", 0.58)
        font.pixelSize: Ui.fontM
        font.family: Ui.fontFamily
      }
    }

    MediaPlayerImageStage {
      id: imageStageHost
      anchors.fill: parent
      holder: root.holder
      viewport: stageViewport
    }

    // Welcome, with the recent shelf. MediaPlayerWelcome owns the
    // scrollable page, its actions and the recent cards; the holder owns
    // the lists, the thumbnail queue, the open verbs and the page fade.
    MediaPlayerWelcome {
      holder: root.holder
    }

    Text {
      anchors.centerIn: parent
      // The frontend decoder's Error, unless the backend took over
      // this file (then a TileGrid failure is the error to show).
      visible: root.holder.hasFile && root.holder._loadFailed
      text: "failed to load: " + root.holder.currentFileName
      color: Ui.solid("red")
      font.pixelSize: 14
      font.family: Ui.fontFamily
    }

    // The middle button always pans. With a markup tool selected, the
    // drawing surface still owns the left button.
    MouseArea {
      readonly property bool moveTool: !root.holder.editMode || root.holder.editTool === "pan"

      anchors.fill: parent
      z: -1
      // With no file there is nothing to pan. Leaving this surface live
      // put it above the welcome column and swallowed every Open/Paste
      // press; the disabled area lets those buttons receive the click.
      visible: root.holder.hasFile && !root.holder.isMedia && !root.holder.cropActive
      enabled: root.holder.hasFile && !root.holder.isMedia && !root.holder.cropActive
      hoverEnabled: moveTool
      acceptedButtons: Qt.MiddleButton
        | (moveTool ? Qt.LeftButton | Qt.RightButton : Qt.NoButton)
      cursorShape: root.holder.editMode ? Qt.OpenHandCursor : Qt.ArrowCursor

      onClicked: function(mouse) {
        if (mouse.button !== Qt.RightButton) return
        // The menu is placed in `content`, while this surface lives inside
        // the viewport inset by the info dock. Passing the local x through
        // put every menu a dock-width left of the pointer.
        const p = mapToItem(root.content, mouse.x, mouse.y)
        root.holder.openMenuAt(p.x, p.y)
      }

      // Panning is a delta from the last pointer position, not an absolute
      // placement, so a press that lands off the image does not jump it and
      // the follow-on events are independent of a mid-drag window resize.
      // `mouse.button` is NoButton on a move, so the held buttons are read
      // from `mouse.buttons`; `mouse.button` only identifies the press.
      property real _lastX: 0
      property real _lastY: 0
      property real _pressX: 0
      property real _pressY: 0
      readonly property real _dragThreshold: 4
      property bool _panArmed: false
      property bool _panning: false

      onPressed: function(mouse) {
        if (mouse.button === Qt.LeftButton || mouse.button === Qt.MiddleButton) {
          root.holder.panResetAnim.stop()
          root.holder._zoomCommit()
          _lastX = mouse.x
          _lastY = mouse.y
          _pressX = mouse.x
          _pressY = mouse.y
          _panArmed = true
        }
      }
      onPositionChanged: function(mouse) {
        // Both a left and a middle drag move the image; a right-button
        // drag opens the context menu, not a move. Arming on the press and
        // starting only past a small threshold keeps a plain click - and
        // the jitter of a double-click - from disturbing the fit.
        if (!_panArmed) return
        if (!(mouse.buttons & (Qt.LeftButton | Qt.MiddleButton))) {
          _panArmed = false
          return
        }
        if (!_panning) {
          const travel = Math.abs(mouse.x - _pressX) + Math.abs(mouse.y - _pressY)
          if (travel < _dragThreshold) return
          _panning = true
          // A drag that starts in fit mode breaks the fit at the current
          // scale, so the image can be moved from the first press without a
          // separate zoom step and without a jump in size when the mode
          // changes.
          if (root.holder.fitToWindow) {
            root.holder.zoomFactor = root.holder.viewScale
            root.holder.fitToWindow = false
          }
        }
        root.holder.panX += mouse.x - _lastX
        root.holder.panY += mouse.y - _lastY
        _lastX = mouse.x
        _lastY = mouse.y
      }
      onReleased: function(mouse) {
        if (mouse.button === Qt.LeftButton || mouse.button === Qt.MiddleButton) {
          const moved = _panning
          _panArmed = false
          _panning = false
          if (moved) root.holder._settleFitMode()
        }
      }
      onCanceled: {
        _panArmed = false
        _panning = false
      }
      onWheel: function(wheel) {
        const delta = wheel.angleDelta.y
        if (root.holder.menuOpen || delta === 0) {
          wheel.accepted = false
          return
        }
        root.holder._zoomStep(delta > 0 ? 1 : -1, wheel.x, wheel.y)
      }
      onDoubleClicked: function(mouse) {
        if (mouse.button !== Qt.LeftButton) return
        if (root.holder.fitToWindow) root.holder.zoomActual()
        else root.holder.zoomFit()
      }
    }

    DropArea {
      id: dropZone

      anchors.fill: parent
      // Whether the payload under the pointer is something the viewer can
      // decode. Checked on entry so the overlay can warn before release.
      property bool supported: false

      function accept(drag) {
        if (!drag || !drag.hasUrls || drag.urls.length === 0) {
          dropZone.supported = false
          return
        }
        if (root.holder.isMediaUrl(drag.urls[0])) {
          dropZone.supported = true
          return
        }
        // A dropped folder opens as a folder session (stat async;
        // the drop itself re-checks through openPath).
        const p = root.holder.pathOf(String(drag.urls[0]))
        dropZone.supported = false
        if (!p.startsWith("/") || root.holder.backend === null
            || root.holder.backend === undefined) return
        root.holder.backend.statPath(p, function(result) {
          dropZone.supported = result?.isDir === true
        }, function() { dropZone.supported = false })
      }

      // A drop would call openFile, which discards the edit session.
      // Edits outlive the dock, so the guard has to read the document and
      // not only `editMode`: a closed panel with applied marks is still
      // work a stray drop must not throw away.
      enabled: !root.holder.editMode && !root.holder.hasEdits()
      onEntered: function(drag) { dropZone.accept(drag) }
      onExited: { dropZone.supported = false }
      onDropped: function(drop) {
        if (!drop.hasUrls || drop.urls.length === 0) return
        // openPath branches media-file vs folder via backend stat.
        root.holder.openPath(drop.urls[0])
      }
    }  }
}
