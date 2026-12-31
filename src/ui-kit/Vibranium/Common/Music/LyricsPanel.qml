pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// Current-track lyrics surface, toggled from the playback bar and
// hosted above the page area. Presentation is the shared LyricsPane
// (the mpd-player/media-player/player-view treatment: current cue
// centred and scaled in accent, quiet cues scaled down, glide
// follow) driven externally —
// the controller owns acquisition, seeds the NowPlaying cache, and
// the pane never fetches itself. Loading/none/error and the
// no-track case read as one muted status line over the hidden
// pane. Save writes the sidecar through the controller; a code
// "exists" refusal arms the explicit overwrite choice.
Item {
  id: root

  objectName: "ytMusicLyricsPanel"
  property var adapter: null
  // Compatibility name for hosts written against a concrete
  // controller property; new hosts bind `adapter`.
  property alias controller: root.adapter

  // Embedded hosts (MPD Player's lyrics view) anchor the panel in
  // place instead of the slide-from-behind-the-bar overlay slot,
  // but presentation ownership is the same: the panel presents and
  // slides from `lyricsVisible` in both modes, and the host must
  // not bind `visible`. `textScaleOverride` > 0 pins the pane
  // scale instead of the height-derived one.
  property bool embedded: false
  property real textScaleOverride: 0

  // Slide-from-behind-the-bar presentation: _present keeps the
  // panel in the tree while _slide travels 0 (below, hidden behind
  // the bar/banner stacking) to 1 (in place); closing slides back
  // down and only then unpresents — on the slide animation's own
  // completion edge, never a guessed delay. The window no longer
  // binds `visible` — this panel owns it from the controller's
  // flag, so the content stays painted for the whole slide-out
  // over whatever the host shows underneath.
  property bool _present: false
  property real _slide: 0
  property real _slideTarget: 0
  visible: root._present

  NumberAnimation {
    id: slideAnim

    target: root
    property: "_slide"
    duration: MotionPolicy.duration(Ui.normalMs)
    easing.type: Easing.OutCubic
    onFinished: {
      if (root._slideTarget === 0
          && (root.adapter === null || !root.adapter.lyricsVisible))
        root._present = false
    }
  }

  function _setSlide(to) {
    root._slideTarget = to
    if (!MotionPolicy.enabled) {
      slideAnim.stop()
      root._slide = to
      if (to === 0
          && (root.adapter === null || !root.adapter.lyricsVisible))
        root._present = false
      return
    }
    slideAnim.to = to
    slideAnim.start()
  }

  readonly property real slideOffset: slideShift.y
  readonly property bool panelPresent: root._present

  // The controller outlives the window (app-level), the panel does
  // not: sync the initial presentation from its flag whenever this
  // panel is (re)created or bound, not only on later changes —
  // otherwise a window reopen with lyrics left open shows the bar
  // button activated over a hidden panel (and the first click
  // toggles "closed" again). Cold boot needs no restore: the
  // controller's flag defaults false and is never persisted.
  function _syncFromController() {
    if (root.adapter !== null && root.adapter.lyricsVisible) {
      root._present = true
      root._slide = 1
      root._slideTarget = 1
    }
  }

  onControllerChanged: root._syncFromController()
  Component.onCompleted: root._syncFromController()

  property Connections lyricsWatch: Connections {
    target: root.adapter

    function onLyricsVisibleChanged() {
      if (root.adapter === null) return
      if (root.adapter.lyricsVisible) {
        root._present = true
        root._setSlide(1)
      } else {
        root._setSlide(0)
      }
    }
  }

  readonly property bool hasTrack: root.adapter !== null
    && (root.adapter.currentTrack ?? root.adapter.currentSong) !== null
    && (root.adapter.currentTrack ?? root.adapter.currentSong) !== undefined
  readonly property string lyricsStatus: root.adapter !== null
    ? root.adapter.lyricsStatus : "idle"
  readonly property bool lyricsReady: root.adapter !== null
    && root.adapter.lyricsReady

  // The shared pane, forwarded for probes without reaching inside.
  readonly property var lyricsPaneItem: pane
  readonly property string paneStatus: pane.status
  readonly property int paneCurrentIndex: pane.currentIndex
  readonly property int paneLineCount: pane.lines.length
  readonly property bool paneSynced: pane.synced

  // Keyed on the CONTROLLER's settled state, never the pane's: the
  // pane can sit on "none" transiently (a cache read that missed
  // while the key settled, an early load), and claiming "no lyrics"
  // from that was the first-open bug. The none text appears only
  // for a genuinely settled-none (or ready-but-unrenderable sheet,
  // which lyricsUnavailable already names); everything unsettled
  // reads as loading and lands on ready in the same open session.
  function _statusText() {
    if (!root.hasTrack) return "No track playing"
    if (root.adapter === null) return "Loading lyrics…"
    if (root.adapter.lyricsStatus === "error") return "Lyrics unavailable"
    if (root.adapter.lyricsUnavailable) return "No lyrics found for this track"
    return "Loading lyrics…"
  }

  readonly property string statusText: root._statusText()
  readonly property real paneTextScale: pane.textScale

  Item {
    id: slideHost

    anchors.fill: parent
    // Transform, not y: anchors.fill owns y, the translate rides
    // under it (and carries input mapping with the visuals).
    transform: Translate {
      id: slideShift
      y: (1 - root._slide) * root.height
    }

  Rectangle {
    id: backdrop

    anchors.fill: parent
    color: Ui.solid("background_1")
  }
  Rectangle {
    anchors.left: parent.left
    anchors.right: parent.right
    anchors.bottom: parent.bottom
    height: 1
    color: Ui.tint("foreground_1", 0.08)
  }

  // No header chrome: the panel toggles solely through the
  // player-bar lyrics button and shows lyrics only, full-window
  // (track info already lives in the player panel).
  // The shared pane, driven the mpd-player way: backend-external
  // acquisition (controller.lyricsPaneState + the seeded NP cache),
  // the interpolated position feed for cue follow, snapshot
  // seekability, and line clicks routed back through the one seek
  // intent. textScale scales proportionally with the pane height
  // (height/340, floor 1.6 = mpd-player's fixed value at the
  // default window size, cap 4.5): the old /460 derivation with a
  // 3.2 cap left big windows nearly unchanged. contextLines stays
  // at the pane default (the full transcript, as in mpd-player
  // and the player view) — windowing would fight the pane's
  // reader pinning for no gain here.
  Item {
    id: lyricsArea

    anchors.left: parent.left
    anchors.right: parent.right
    anchors.bottom: parent.bottom
    anchors.leftMargin: 24
    anchors.rightMargin: 24
    anchors.top: parent.top
    anchors.topMargin: Ui.l
    anchors.bottomMargin: 24

    LyricsPane {
      id: pane

      anchors.fill: parent
      // Hidden until the pane itself reports a ready sheet; the
      // status line below carries loading/none/error/no-track.
      opacity: pane.status === "ready" ? 1 : 0
      Behavior on opacity {
        enabled: MotionPolicy.enabled
        NumberAnimation {
          duration: Ui.fastMs
          easing.type: Easing.OutCubic
        }
      }
      player: root.adapter !== null ? root.adapter.playerAdapter : null
      position: root.adapter !== null ? root.adapter.position : 0
      playing: root.adapter !== null && root.adapter.isPlaying
      active: root.visible === true
      seekable: root.adapter !== null && root.adapter.seekable === true
      textScale: root.textScaleOverride > 0 ? root.textScaleOverride
        : Math.max(1.6, Math.min(4.5, lyricsArea.height / 340))
      externalLyrics: true
      externalState: root.adapter !== null ? root.adapter.lyricsPaneState : "idle"
      onSeekRequested: function(seconds) {
        if (root.adapter !== null
            && typeof root.adapter.seekTo === "function")
          root.adapter.seekTo(seconds)
      }
    }

    // Let the live pane paint the glide directly. A capture that hides
    // the source can hold an older frame while the cues move underneath.
    // The fade leaves the centre clear and does not intercept gestures.
    Rectangle {
      anchors.fill: parent
      visible: pane.ready
      gradient: Gradient {
        GradientStop { position: 0; color: backdrop.color }
        GradientStop { position: 0.32; color: Ui.alpha(backdrop.color, 0) }
        GradientStop { position: 0.68; color: Ui.alpha(backdrop.color, 0) }
        GradientStop { position: 1; color: backdrop.color }
      }
    }
  }

  Text {
    anchors.centerIn: lyricsArea
    width: Math.min(420, lyricsArea.width - 48)
    horizontalAlignment: Text.AlignHCenter
    // Shown whenever the pane has no ready sheet to present —
    // including a backend-ready sheet with no renderable lines,
    // which the pane itself reports as "none".
    visible: pane.status !== "ready"
    text: root._statusText()
    color: Ui.tint("foreground_1", 0.55)
    font.family: Ui.fontFamily
    font.pixelSize: Ui.fontL
    wrapMode: Text.WordWrap
  }
  }
}
