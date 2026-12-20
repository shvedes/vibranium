pragma ComponentBehavior: Bound

import QtQuick
import QtMultimedia as MM
import Vibranium.Common.Ui 1.0
import "../Core/text/Duration.js" as Duration
import "../Core/text/FileUri.js" as FileUri

// A preview is not a player: it has no playlist, takes no keyboard and only
// builds a decoder while a local video row is selected. Preview audio never
// exists at all - a hover preview must never take over the session's sound,
// so there is no mute switch to remember. The picture itself toggles
// playback; the seek lane is chrome that appears under the pointer and never
// doubles as a play/pause target.
Item {
  id: root

  property var entry: null

  // Probe/accessibility names for the transport chrome. The defaults are
  // the File Manager probe names; the picker passes its own.
  // Neutral defaults: callers that probe by objectName pass their own
  // (File Manager and File Picker both do).
  property string surfaceObjectName: ""
  property string transportObjectName: ""
  property string seekObjectName: ""
  property string durationObjectName: ""

  // The decoder's audio output. Preview audio has no controls of its own; this
  // is a read-only view of the always-muted output the player owns.
  readonly property alias audioOutput: player.audioOutput

  readonly property string filePath: root.entry !== null && root.entry.isDir !== true
    ? String(root.entry.path ?? "") : ""
  readonly property bool failed: player.error !== MM.MediaPlayer.NoError
    || player.mediaStatus === MM.MediaPlayer.InvalidMedia
  readonly property bool hasVideo: player.hasVideo && !root.failed
  readonly property bool playing: player.playbackState === MM.MediaPlayer.PlayingState
  readonly property real durationMs: Number(player.duration) > 0 ? Number(player.duration) : 0
  readonly property real positionMs:
    Math.max(0, Math.min(root.durationMs, Number(player.position) || 0))

  visible: root.filePath !== "" && !root.failed
  clip: true

  property bool _wantPlay: false
  // The player loops internally, so the position wrap is the only loop edge
  // the decoder reports. This is that edge's previous sample, not a clock.
  property real _lastPosition: 0

  HoverHandler { id: previewHover }

  function _clock(milliseconds) {
    const ms = Number(milliseconds)
    return Duration.formatTrackClock(Number.isFinite(ms) ? Math.max(0, ms) / 1000 : 0)
  }

  // Reusing one player is not enough: a stopped player can still hold the old
  // frame while the new file opens. Clear both so every selection starts at
  // position zero and the poster is visible until the first decoded frame.
  function _reload() {
    root._wantPlay = false
    player.stop()
    player.source = ""
    output.clearOutput()
    output.opacity = 1
    root._lastPosition = 0
    if (root.filePath === "") return
    root._wantPlay = true
    player.source = FileUri.toUri(root.filePath)
    player.position = 0
    player.play()
  }

  // The picture is the transport: a click pauses and resumes this preview.
  // The seek lane sits above it and owns its own gestures, so scrubbing never
  // reaches this handler.
  function _togglePlayback() {
    if (!root.hasVideo || root.failed) return
    if (root.playing) {
      root._wantPlay = false
      player.pause()
    } else {
      root._wantPlay = true
      player.play()
    }
  }

  // A wrap from the tail back to the head is a real decoder event. Fading the
  // decoded frame in from there softens the cut without delaying playback:
  // the decoder keeps running while the opacity tween plays.
  function _looped() {
    if (!MotionPolicy.enabled) {
      output.opacity = 1
      return
    }
    loopFade.restart()
  }

  onFilePathChanged: Qt.callLater(root._reload)
  Component.onCompleted: Qt.callLater(root._reload)
  Component.onDestruction: {
    player.stop()
    player.source = ""
  }

  MM.MediaPlayer {
    id: player
    // Preview audio is deliberately absent rather than muted: the session
    // has no toggle to remember and a preview can never unmute the app.
    audioOutput: MM.AudioOutput {
      muted: true
      volume: 0
    }
    videoOutput: output
    // QMediaPlayer accepts -1 for an endless preview. The loop is deliberate:
    // stationary last frames read as a broken preview.
    loops: -1

    onMediaStatusChanged: {
      if (!root._wantPlay) return
      if ((player.mediaStatus === MM.MediaPlayer.LoadedMedia
          || player.mediaStatus === MM.MediaPlayer.BufferedMedia)
          && !player.playing)
        player.play()
    }
    onPositionChanged: {
      const current = Math.max(0, Number(player.position) || 0)
      const previous = root._lastPosition
      root._lastPosition = current
      if (!root._wantPlay || root.durationMs <= 0) return
      // A same-tick jump back to the head after the second half is the loop.
      // A user seek to the start is indistinguishable and gets the same
      // subtle fade, which is the intended idiom for both.
      if (previous > root.durationMs * 0.5 && current < 250)
        root._looped()
    }
    onErrorChanged: {
      if (player.error !== MM.MediaPlayer.NoError)
        root._wantPlay = false
    }
  }

  NumberAnimation {
    id: loopFade
    target: output
    property: "opacity"
    from: 0.35
    to: 1
    duration: MotionPolicy.duration(Ui.fastMs)
    easing.type: Easing.OutCubic
  }

  MM.VideoOutput {
    id: output
    anchors.fill: parent
    visible: root.hasVideo
    fillMode: MM.VideoOutput.PreserveAspectFit
    endOfStreamPolicy: MM.VideoOutput.KeepLastFrame
  }

  MouseArea {
    objectName: root.surfaceObjectName
    anchors.fill: parent
    enabled: root.hasVideo
    hoverEnabled: false
    acceptedButtons: Qt.LeftButton
    cursorShape: Qt.PointingHandCursor
    onClicked: root._togglePlayback()
  }

  // The lane is pointer-owned, but the pointer leaving the picture for the
  // lane itself must not dismiss it mid-scrub. One shared progress drives the
  // slide and the fade, and the Behavior retargets from wherever an interrupted
  // tween is, so rapid hover in/out never jumps a frame. A press or a hover on
  // the lane holds it open until the interaction ends.
  readonly property bool transportShown: root.hasVideo
    && (previewHover.hovered || transportHover.hovered || seekBar.pressed)
  property real transportPresence: root.transportShown ? 1 : 0
  Behavior on transportPresence {
    enabled: MotionPolicy.enabled
    NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
  }

  HoverHandler { id: transportHover }

  Rectangle {
    id: transport
    objectName: root.transportObjectName
    anchors.left: parent.left
    anchors.right: parent.right
    height: 28
    // Rising from the bottom edge, the lane is clipped by the preview frame
    // until its fully-arrived position; the picture itself never moves.
    y: parent.height - height * root.transportPresence
    opacity: root.transportPresence
    visible: root.transportPresence > 0.001
    color: Ui.tint("background_0", 0.86)

    Row {
      anchors.fill: parent
      anchors.leftMargin: 6
      anchors.rightMargin: 6
      spacing: 6

      Text {
        id: elapsedLabel
        anchors.verticalCenter: parent.verticalCenter
        text: root._clock(root.positionMs)
        color: Ui.tint("foreground_0", 0.82)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontXs
        textFormat: Text.PlainText
      }

      // The Media Viewer's plain track, a step thinner: a solid lane with no
      // thumb. The preview lane only exists while the pointer is over the
      // video, so the picture is left clean otherwise.
      Slider {
        id: seekBar
        objectName: root.seekObjectName
        anchors.verticalCenter: parent.verticalCenter
        width: Math.max(0, parent.width - elapsedLabel.width
          - durationLabel.width - parent.spacing * 2)
        height: 16
        leftPadding: 0
        rightPadding: 0
        topPadding: 0
        bottomPadding: 0
        from: 0
        to: Math.max(1, root.durationMs)
        enabled: player.seekable && root.durationMs > 0
        opacity: enabled ? 1 : 0.4
        onMoved: player.position = value

        // The decoder owns the position while the pointer is away; the drag
        // owns it during a press. RestoreNone leaves the dragged value in
        // place until the press ends, then the binding resumes.
        Binding {
          target: seekBar
          property: "value"
          value: root.positionMs
          when: !seekBar.pressed
          restoreMode: Binding.RestoreNone
        }

        background: Rectangle {
          anchors.verticalCenter: parent.verticalCenter
          width: seekBar.width
          height: 7
          radius: RoundingPolicy.radius
          color: Ui.solid("background_2")

          Rectangle {
            width: parent.width * (seekBar.enabled ? seekBar.visualPosition : 0)
            height: parent.height
            radius: parent.radius
            color: Ui.solid("accent")
          }
        }

        // No circular thumb: the track itself is the readout.
        handle: null
      }

      Text {
        id: durationLabel
        objectName: root.durationObjectName
        anchors.verticalCenter: parent.verticalCenter
        text: root._clock(root.durationMs)
        color: Ui.tint("foreground_0", 0.62)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontXs
        textFormat: Text.PlainText
      }
    }
  }
}
