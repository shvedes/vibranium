pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Effects
import QtQuick.Layouts
import QtMultimedia as MM
import Vibranium.Common.Ui 1.0
import "../Vibranium/Common/Core/math/Range.js" as Range
import "../Vibranium/Common/Core/text/Duration.js" as Duration
import "../Vibranium/Common/Core/text/Format.js" as Format
import "../Vibranium/Common/Core/theme/DeviceIcons.js" as DeviceIcons

// The video transport: the hover-revealed bottom bar, its seek/trim lanes,
// the timeline hover previews and the volume tooltip. Playback state, trim
// bounds, persisted preferences and backend probes stay owned by
// VideoPlayback; this item receives them as explicit inputs and reports every
// user action as a signal. `barHeight`, `hovered` and `busy` are the live
// facts the parent reads back for the auto-hide policy, the picture inset and
// the dock's bottom margin.
//
// Popovers are parented to `overlayParent` (the window's content item when a
// dock is hosted there) so they stay above the raised dock; their geometry is
// still anchored to this bar's own coordinate space through `_controlsPoint`.
Item {
  id: root

  required property var previewQueue
  required property string previewPath
  required property Item overlayParent

  property real reveal: 1
  property bool shown: true
  property real trimReveal: 0
  property bool trimOpen: false
  property bool chromeAllowed: true
  property bool hasVideo: false
  property bool hasAudio: false
  property bool ready: false
  property bool playing: false
  property bool transportPlaying: false
  property bool canSeek: false
  property bool canSaveTrim: false
  property bool trimPickerBusy: false
  property bool canStepPrevious: false
  property bool canStepNext: false
  property bool fullscreen: false
  property bool showRemaining: false
  property bool viewModified: false
  property bool waitingForFrame: false
  property bool audioMuted: false
  property real volume: 1
  property real maxVolume: 2
  property real volumeStep: 0.05
  property string volumeBand: ""
  property var speeds: [1]
  property real playbackRate: 1
  property int trimStart: 0
  property int trimEnd: -1
  property int rangeEnd: 0
  property var trimJob: null
  property real duration: 1
  property real position: 0
  property real bufferProgress: 0
  property size frameSize: Qt.size(16, 9)
  property point playbackOrigin: Qt.point(0, 0)
  property bool probeHover: false
  property real probeHoverMs: 0
  property bool probePreviewVisible: false

  readonly property real barHeight: controls.height
  readonly property bool hovered: bottomHover.hovered || controlsHover.hovered
  readonly property bool busy: seek.busy || volumeBar.pressed
    || trimBar.dragging !== ""
  readonly property bool seekPressed: seek.pressed
  readonly property string trimDragging: trimBar.dragging

  signal togglePlaybackRequested()
  signal previousRequested()
  signal nextRequested()
  signal fullscreenRequested()
  signal toggleTrimRequested()
  signal rotateVideoRequested(int direction)
  signal cycleSpeedRequested(int direction)
  signal toggleTimeDisplayRequested()
  signal setVolumeRequested(real value)
  signal toggleMuteRequested()
  signal seekRequested(real position)
  signal seekByRequested(real ms)
  signal scrubChanged(bool pressed)
  signal trimStartRequested(real value)
  signal trimEndRequested(real value)
  signal saveTrimRequested()
  signal resetTrimRequested()
  signal timelineWarm(real ms)
  signal timelinePreviewRequested()
  signal trimDragChanged()
  signal resumeTimelineRequested()

  function _resumeTimelineIfIdle() {
    root.resumeTimelineRequested()
  }

  // The seek lane keeps its settle/scrub clocks alive across a source swap;
  // the parent calls this once on source changes to retire queued seeks.
  function reset() {
    seek.reset()
  }

  function clock(ms) {
    return Duration.formatClock(ms / 1000)
  }

  function trimClock(ms) {
    return root.clock(ms) + "." + String(ms % 1000).padStart(3, "0")
  }

  // The hover/timeline previews ask the queue for the second that contains
  // the pointer. At the very end that second is the duration, where a decoder
  // produces no frame; keep the request on the last millisecond so the last
  // window still has a tile to show.
  function previewTime(ms) {
    const last = Math.max(0, root.duration - 1)
    return Math.min(last, Math.max(0, Math.round(Number(ms) || 0)))
  }

  // A popover anchor in the player's own coordinates. `mapToItem` is a C++
  // helper, so a binding that calls it does not see the x/y reads inside and
  // keeps its first point when the lane moves. Summing the live offsets makes
  // the anchor follow a resize and the controls' own layout.
  function _controlsPoint(item, x, y) {
    let px = x
    let py = y
    let node = item
    while (node !== null && node !== undefined && node !== controls) {
      px += node.x
      py += node.y
      node = node.parent
    }
    return Qt.point(controls.x + px, controls.y + py)
  }

  // The hover target that brings the bar back is the bar's own footprint, not
  // a fixed strip at the window edge: a shorter target leaves the lower half
  // of the hidden controls a dead zone, so the pointer must drift below where
  // the UI appears before it shows.
  Item {
    anchors.left: parent.left
    anchors.right: parent.right
    anchors.bottom: parent.bottom
    height: root.chromeAllowed ? Math.max(28, controls.height) : 0
    HoverHandler { id: bottomHover }
  }

  Rectangle {
    id: controls

    anchors.left: parent.left
    anchors.right: parent.right
    y: root.height - height * root.reveal
    height: controlLayout.implicitHeight
      + controlLayout.anchors.topMargin + controlLayout.anchors.bottomMargin
      + trimHost.height
    visible: root.reveal > 0
    enabled: root.shown
    color: Ui.solid("background_0")

    HoverHandler { id: controlsHover }

    // The same hairline edge the status bar wears: the bar closes the window
    // instead of floating over the picture as a second surface.
    Rectangle {
      width: parent.width
      height: 1
      color: Ui.tint("foreground_0", 0.14)
    }

    ColumnLayout {
      id: controlLayout
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.top: parent.top
      anchors.leftMargin: 14
      anchors.rightMargin: 14
      anchors.topMargin: 8
      anchors.bottomMargin: 10
      spacing: 6

      Item {
        id: seekSlot
        readonly property real reveal: 1 - root.trimReveal
        Layout.fillWidth: true
        Layout.preferredHeight: seek.implicitHeight

        MediaPlayerVideoSeekBar {
          id: seek
          anchors.fill: parent
          position: root.position
          duration: root.duration
          bufferProgress: root.bufferProgress
          trimReveal: root.trimReveal
          trimStart: root.trimStart
          trimEnd: root.rangeEnd
          waitingForFrame: root.hasVideo && !root.playing && root.waitingForFrame
          controlsReveal: root.reveal
          opacity: root.canSeek ? 1 : Ui.disabledOpacity
          interactive: root.canSeek && !root.trimOpen
          onSeekRequested: position => root.seekRequested(position)
          onTimelineWarm: ms => root.timelineWarm(ms)
          onPressedChanged: {
            root.scrubChanged(pressed)
            if (!pressed) Qt.callLater(root._resumeTimelineIfIdle)
          }

          WheelHandler {
            enabled: seek.interactive
            acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
            onWheel: function(event) {
              const delta = event.angleDelta.y || event.angleDelta.x
              if (delta !== 0) root.seekByRequested(5000 * delta / 120)
            }
          }
        }

        MediaPlayerVideoTrimBar {
          id: trimBar
          anchors.fill: parent
          visible: root.trimReveal > 0
          opacity: root.trimReveal * (root.canSeek ? 1 : Ui.disabledOpacity)
          duration: Math.max(1, root.duration)
          startValue: root.trimStart
          endValue: root.rangeEnd
          position: root.position
          interactive: root.canSeek && root.trimOpen
          onStartRequested: value => root.trimStartRequested(value)
          onEndRequested: value => root.trimEndRequested(value)
          onSeekRequested: value => root.seekRequested(value)
          onSeekByRequested: ms => root.seekByRequested(ms)
          onDraggingChanged: if (dragging !== "play") Qt.callLater(root._resumeTimelineIfIdle)
        }
      }

      RowLayout {
        Layout.fillWidth: true
        spacing: 8

        // The file step sits in the transport lane, not the top bar: media
        // playback groups prev/play/next as one gesture, the way the Now
        // Playing island does.
        IconButton {
          name: "skip-back"
          Accessible.name: "Previous file"
          slotSize: 32
          flat: true
          takesFocus: false
          enabled: root.canStepPrevious
          onClicked: root.previousRequested()
        }

        IconButton {
          // Play/pause is the only transport control with no hint: its two
          // glyphs are the whole instruction. Accessible.name still names it
          // for assistive technology.
          Accessible.name: root.transportPlaying ? "Pause" : "Play"
          slotSize: 32
          flat: true
          takesFocus: false
          // Do not gate the button on hasAudio/hasVideo having landed. A
          // source can be playable while those flags are still false, and a
          // disabled play button then looks like the player refused the file.
          enabled: root.ready
          onClicked: root.togglePlaybackRequested()

          CrossfadeIcon {
            anchors.centerIn: parent
            name: root.transportPlaying ? "pause" : "play"
            size: 18
            slideX: 3
            durationMs: Ui.fastMs
            animate: MotionPolicy.enabled
          }
        }

        IconButton {
          name: "skip-forward"
          Accessible.name: "Next file"
          slotSize: 32
          flat: true
          takesFocus: false
          enabled: root.canStepNext
          onClicked: root.nextRequested()
        }

        VideoLabel {
          id: timeReadout
          text: {
            const total = Number.isFinite(root.duration) && root.duration > 0
              ? root.duration : 0
            const current = Math.max(0, Math.min(total,
              seek.busy ? seek.shownRatio * total : root.position))
            return (root.showRemaining ? "-" + root.clock(total - current)
              : root.clock(current)) + " / " + root.clock(total)
          }
          font.features: ({ "tnum": 1 })
          Accessible.role: Accessible.Button
          Accessible.name: root.showRemaining
            ? "Show elapsed playback time" : "Show remaining playback time"

          HoverHandler { cursorShape: Qt.ArrowCursor }
          TapHandler {
            acceptedButtons: Qt.LeftButton
            onTapped: root.toggleTimeDisplayRequested()
          }
        }

        Item { Layout.fillWidth: true }

        // Speed is a cycling selector, not a toggle: the label fades from one
        // rate to the next like the play/pause glyph does, and the button
        // carries no focus ring for the same reason the transport does not -
        // a bordered pill beside flat icons reads as a different kind of
        // control.
        Button {
          id: speedButton
          label: ""
          variant: "ghost"
          focusRing: false
          tabStop: false
          takesFocus: false
          enabled: root.ready
          // A fixed slot keeps the right-hand controls still while the rate
          // label moves between "1×" and "1.25×"; the label is centred in it.
          implicitWidth: 56
          onClicked: root.cycleSpeedRequested(1)

          // The rate flip is the shared text slidefade, held to a pure
          // crossfade: the glyph is one line in a row, so vertical travel
          // would read as the row itself moving.
          SlideSwap {
            id: speedLabel
            anchors.centerIn: parent
            text: root.playbackRate + "×"
            color: Math.abs(root.playbackRate - 1) > 0.001
              ? Ui.solid("accent") : Ui.solid("foreground_0")
            fontSize: Ui.fontS
            slide: 0
            duration: Ui.fastMs
            horizontalAlignment: Text.AlignHCenter
          }

          // Right-click walks the list the other way; the same cycle, just
          // reversed, so there is no second order to learn.
          TapHandler {
            acceptedButtons: Qt.RightButton
            onTapped: root.cycleSpeedRequested(-1)
          }
        }

        IconButton {
          name: "crop"
          Accessible.name: root.trimOpen ? "Close trimmer" : "Trim video"
          slotSize: 32
          flat: true
          takesFocus: false
          bright: root.trimOpen
          colorKey: root.trimOpen ? "accent" : "foreground_0"
          enabled: root.trimOpen || (root.canSeek && root.hasVideo)
          onClicked: root.toggleTrimRequested()
        }

        IconButton {
          name: "rotate-cw"
          Accessible.name: "Rotate video clockwise; right-click rotates counter-clockwise"
          slotSize: 32
          flat: true
          takesFocus: false
          visible: root.hasVideo
          enabled: root.hasVideo && !root.trimOpen
          colorKey: root.viewModified ? "accent" : "foreground_0"
          onClicked: root.rotateVideoRequested(1)

          TapHandler {
            enabled: !root.trimOpen
            acceptedButtons: Qt.RightButton
            onTapped: root.rotateVideoRequested(-1)
          }
        }

        RowLayout {
          id: volumeControls
          spacing: 4

          HoverHandler { id: volumeHover }

          IconButton {
            id: volumeIcon

            // The boosted variant tags only its two wave arcs as indicators,
            // so the body keeps the foreground ink and the arcs carry the
            // warning band. Mute still owns the whole glyph in red.
            name: root.volumeBand !== "" && !DeviceIcons.silentFor(root.volume, root.audioMuted)
              ? "volume-max-band"
              : DeviceIcons.volumeIconFor(Math.min(1, root.volume), root.audioMuted)
            dimTiers: DeviceIcons.volumeDimTiersFor(Math.min(1, root.volume), root.audioMuted)
            accentKey: DeviceIcons.silentFor(root.volume, root.audioMuted) ? "red" : root.volumeBand
            Accessible.name: root.audioMuted ? "Unmute" : "Mute"
            slotSize: 28
            flat: true
            takesFocus: false
            enabled: root.hasAudio
            onClicked: root.toggleMuteRequested()
          }

          MediaPlayerVideoVolumeSlider {
            id: volumeBar
            Layout.preferredWidth: 120
            Layout.alignment: Qt.AlignVCenter
            enabled: root.hasAudio
            mutedFill: root.audioMuted
            value: root.volume
            to: root.maxVolume
            stepSize: root.volumeStep
            onMoved: value => root.setVolumeRequested(value)
          }
        }

        // Fullscreen closes the utility side of the lane. It follows the
        // live compositor state, so Alt+F11 and window rules keep the glyph
        // honest even when the button was never pressed.
        IconButton {
          name: root.fullscreen ? "minimize" : "maximize"
          Accessible.name: root.fullscreen ? "Leave fullscreen" : "Fullscreen"
          slotSize: 32
          flat: true
          takesFocus: false
          onClicked: root.fullscreenRequested()
        }
      }
    }

    Item {
      id: trimHost
      anchors.left: controlLayout.left
      anchors.right: controlLayout.right
      anchors.top: controlLayout.bottom
      height: root.trimReveal * trimContent.implicitHeight
      visible: root.trimReveal > 0
      opacity: root.trimReveal
      clip: true
      enabled: root.trimOpen

      ColumnLayout {
        id: trimContent
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: parent.top
        spacing: 6

        Rectangle {
          Layout.fillWidth: true
          Layout.topMargin: 2
          Layout.preferredHeight: 1
          color: Ui.tint("foreground_0", 0.14)
        }

        RowLayout {
          Layout.fillWidth: true
          spacing: 6

          VideoLabel {
            text: root.trimClock(root.trimStart) + " – " + root.trimClock(root.rangeEnd)
            font.features: ({ "tnum": 1 })
          }
          Item { Layout.fillWidth: true }

          // Reset is the icon-only counterpart of Save: filled, quiet and
          // directly in front of the export it undoes. No tooltip: the
          // glyph is the whole instruction. With the picker open it takes
          // the same disabled ground as the Save action beside it.
          IconButton {
            id: trimReset
            name: "undo-2"
            colorKey: trimReset.enabled ? "background_0" : "foreground_0"
            slotSize: 28
            flat: true
            takesFocus: false
            Accessible.name: "Reset trim"
            enabled: root.trimJob === null && !root.trimPickerBusy
              && (root.trimStart > 0 || root.trimEnd >= 0)
            color: !trimReset.enabled ? Ui.tint("foreground_0", 0.05)
              : trimReset.pressed ? Qt.darker(Ui.solid("accent"), 1.15)
              : trimReset.hovered ? Qt.lighter(Ui.solid("accent"), 1.08)
              : Ui.solid("accent")
            onClicked: root.resetTrimRequested()
          }

          Button {
            id: trimSave
            label: root.trimJob === null ? "Save clip" : "Saving clip…"
            icon: "save"
            // A disabled primary would keep its accent wash. Switching to
            // the outline variant gives the export the neutral disabled
            // surface the welcome Open actions use while the picker is open.
            variant: trimSave.enabled ? "primary" : "outline"
            color: trimSave.enabled
              ? (trimSave.pressed ? Qt.darker(Ui.solid("accent"), 1.2)
                : trimSave.hovered ? Qt.lighter(Ui.solid("accent"), 1.08)
                : Ui.solid("accent"))
              : Ui.tint("foreground_0", 0.05)
            labelColor: Ui.solid("foreground_0")
            tabStop: false
            takesFocus: false
            enabled: root.canSaveTrim && !root.trimPickerBusy
            onClicked: root.saveTrimRequested()
          }
        }
      }
    }
  }

  Item {
    id: transportOverlays
    // Keep popovers over the raised dock, with placement and clipping
    // following the player while its viewport moves.
    parent: root.overlayParent
    x: root.playbackOrigin.x
    y: root.playbackOrigin.y
    width: root.width
    height: root.height
    clip: true
    // Above the bottom bar and the dock: hover previews sit right over
    // the video at the seek lane, never underneath the chrome.
    z: 30
  }

  // Follow the moving seek lane while keeping the frame above the pointer.
  TimelinePreview {
    id: seekPreview
    parent: transportOverlays
    anchorX: root._controlsPoint(seek, seek.hoverX, 0).x
    anchorY: root._controlsPoint(seek, 0, 0).y
    visible: root.hasVideo && ((seek.hovered && seek.pointerMoved
      && seek.interactive && !seek.busy && root.shown && seekSlot.reveal > 0.9)
      || root.probePreviewVisible)
    z: 20
    milliseconds: root.probePreviewVisible ? root.previewTime(root.probeHoverMs)
      : root.previewTime(seek.hoverRatio * root.duration)
    requested: seekPreview.visible
    debounceMs: 25
    warmOverview: true
  }

  // Dragging a trim anchor previews the exact frame under the hand. The box
  // is anchored to the anchor's own x, which is where the pointer is while
  // the anchor is held.
  TimelinePreview {
    id: trimPreview
    parent: transportOverlays
    anchorX: root._controlsPoint(trimBar, trimBar.activeX, 0).x
    anchorY: root._controlsPoint(trimBar, 0, 0).y
    readonly property bool held: root.trimOpen && trimBar.dragging !== ""
    visible: held && root.hasVideo && root.shown
    z: 20
    milliseconds: root.previewTime(trimBar.dragging === "start" ? root.trimStart
      : trimBar.dragging === "end" ? root.rangeEnd : root.position)
    requested: trimPreview.held
    debounceMs: 0
  }

  ToolTip {
    anchorItem: volumeIcon
    side: "top"
    open: root.shown && root.hasAudio && volumeHover.hovered
    text: root.audioMuted ? "Muted · " + Format.percent(root.volume)
      : Format.percent(root.volume)
  }

  // One frame-box for both timeline lanes. The seek lane follows the pointer;
  // the trim lane follows the held anchor. Only the anchor, the second and the
  // debounce differ between them, so the chrome lives here once.
  component TimelinePreview: Item {
    id: preview

    property real anchorX: 0
    property real anchorY: 0
    property int milliseconds: 0
    property bool requested: false
    property int debounceMs: 0
    property bool warmOverview: false

    onRequestedChanged: {
      if (preview.requested && preview.warmOverview)
        root.timelinePreviewRequested()
    }

    readonly property real aspect: root.frameSize.height > 0 && root.frameSize.width > 0
      ? root.frameSize.width / root.frameSize.height : 16 / 9

    width: Math.min(168, 112 * aspect)
    height: width / aspect
    x: Range.clamp(Math.round(anchorX - width / 2), 0, Math.max(0, root.width - width))
    // Just above the bottom bar (3px gap), never over it: the seek
    // lane's own y sits inside the bar, so anchor to the bar's top
    // edge instead, following its live reveal geometry.
    y: Math.max(0, Math.min(anchorY - height, controls.y - 3 - height))

    // The shell's soft halo, declared before the frame so it paints
    // behind it (SoftShadow's own contract).
    SoftShadow {
      host: previewFrame
    }

    VideoPreview {
      id: previewFrame

      anchors.fill: parent
      queue: root.previewQueue
      path: root.previewPath
      milliseconds: preview.milliseconds
      requested: preview.requested
      debounceMs: preview.debounceMs
      visible: status === Image.Ready
      // Rounded corners to match the border/shadow below, masked the
      // same way the welcome cards mask theirs.
      layer.enabled: visible && RoundingPolicy.radius > 0
      layer.smooth: true
      layer.effect: MultiEffect {
        maskEnabled: true
        maskSource: previewMask
        maskThresholdMin: 0.5
        maskSpreadAtMin: 0.5
      }
    }

    Rectangle {
      id: previewMask

      anchors.fill: previewFrame
      radius: RoundingPolicy.radius
      color: "#000000"
      visible: false
      layer.enabled: previewFrame.layer.enabled
      layer.smooth: true
    }

    Rectangle {
      anchors.fill: previewFrame
      visible: previewFrame.visible
      radius: RoundingPolicy.radius
      color: "transparent"
      border.width: 1
      border.color: Ui.tint("foreground_0", 0.22)
    }
  }

  component VideoLabel: Text {
    color: Ui.solid("foreground_0")
    font.family: Ui.fontFamily
    font.pixelSize: Ui.fontM
  }
}
