pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Effects
import QtQuick.Layouts
import QtMultimedia as MM
import Vibranium.Common.Ui 1.0
import Vibranium.Host 1.0
import "lib/LevelBand.js" as LevelBand
import "../Vibranium/Common/Ui/NowPlaying.js" as NP
import "lib/AnnotationCatalog.js" as Catalog
import "lib/PhotoAdjust.js" as PhotoAdjust
import "../Vibranium/Common/Core/math/Range.js" as Range
import "../Vibranium/Common/Core/text/Duration.js" as Duration
import "../Vibranium/Common/Core/text/Format.js" as Format
import "../Vibranium/Common/Core/text/StringUtils.js" as SU
import "../Vibranium/Common/Core/theme/DeviceIcons.js" as DeviceIcons
import "MediaPlayerMeta.js" as Meta

Item {
  id: root
  clip: true

  property url source
  property bool _tracedVideoFirstFrame: false
  property string previewPath: ""
  property string _warmIdentity: ""
  property bool _timelineHovered: false
  property bool _probeHover: false
  property real _probeHoverMs: 0
  property VideoPreviewQueue previewQueue: null
  // The native backend client (metadata/artwork probe, trim encodes,
  // MPRIS publication). Playback itself stays in Qt Multimedia here.
  property var backend: null
  property bool chromeAllowed: true
  property bool autoHideControls: false
  property bool adjustmentsOpen: false
  property bool trimOpen: false
  // The trim lane's Save action opens the shared picker. The lane keeps the
  // pending selection, but both export controls go quiet until it settles.
  property bool trimPickerBusy: false
  // The player is one surface with the window's chrome, but the transport is
  // the only place a media file's fullscreen belongs: the top bar keeps it for
  // photos, where there is no seek lane to hold it.
  property bool fullscreen: false
  // The seek lane only steps to the same media family. The window computes
  // these from the rows on either side; the top-bar chevrons remain the way
  // to cross into an image.
  property bool canStepPrevious: false
  property bool canStepNext: false
  // The window hosts the dock above the file strip and shares its animated
  // toolbar inset. The video frame and file strip both follow the dock width.
  property Item adjustmentDockHost: root
  property real adjustmentTopInset: 0
  property point playbackOrigin: Qt.point(0, 0)
  readonly property int adjustmentDockFullWidth: 260
  readonly property real adjustmentDockWidth: adjustDock.width
  property int trimStart: 0
  property int trimEnd: -1
  property var trimJob: null
  property var grade: PhotoAdjust.normalize(ShellState.section("mediaPlayerVideo")?.adjust)
  // The player's own level, remembered across files and shell restarts. One
  // is unity; the top of the range is the listener's boost, applied to the
  // app's PipeWire stream rather than to the mixer, so raising it never
  // changes another app's loudness.
  readonly property real maxVolume: 2
  property real volume: Range.clamp(
    ShellState.number("mediaPlayerVideo", "volume", 1), 0, root.maxVolume)
  readonly property real volumeStep: 0.05
  // The speaker body stays the foreground tone; the waves alone take the
  // severity band, which is what makes a boost readable without turning the
  // whole glyph into a warning badge.
  readonly property string volumeBand: LevelBand.band(root.volume, 101, 151)
  // A container with no picture is still a file the player can open: an audio
  // track in an mp4/mkv wrapper. Readiness is "a stream the player can drive",
  // not "a video track exists", or such a file sat on the loading card forever
  // and its transport stayed dead.
  readonly property bool hasMedia: player.hasVideo || player.hasAudio
  readonly property bool ready: root.hasMedia && player.error === MM.MediaPlayer.NoError
  readonly property bool playing: player.playing
  // The transport glyph follows the requested state, not the backend's
  // transient pause between stop and the next source reaching PlayingState.
  readonly property bool transportPlaying: player.playing || root._playOnLoad
  // Actual frame duration for the comma/period step. ffprobe fills this in
  // after the source opens; 30 fps is the fallback while it is in flight.
  property real videoFrameRate: 30
  readonly property bool audioOnly: root.ready && !player.hasVideo
  readonly property bool canSeek: root.ready && player.seekable && player.duration > 0
  readonly property bool canAdjust: root.hasVideo
  readonly property bool canGrade: root.hasVideo && GraphicsInfo.api !== GraphicsInfo.Software
  // What the Edit control must keep lit while the dock is closed: a grade that
  // is not neutral, or ink left on the current frame. The rule is the video
  // twin of the photo viewer's `hasEdits` icon accent.
  readonly property bool gradeApplied: PhotoAdjust.active(root.grade)
  readonly property bool markupApplied: videoMarkup.hasStrokes
  readonly property bool effectsApplied: root.hasVideo && (root.gradeApplied || root.markupApplied)
  readonly property bool markupEditingText: videoMarkup.textActive
  readonly property var markupTools: Catalog.viewerTools().filter(tool => tool !== "pan" && tool !== "blur")
  readonly property var markupPalette: Catalog.palette()
  property string markupTool: {
    const saved = ShellState.section("mediaPlayerVideoMarkup")?.tool
    return root.markupTools.includes(saved) ? saved : "brush"
  }
  property string markupInk: {
    const saved = String(ShellState.section("mediaPlayerVideoMarkup")?.ink ?? "").toLowerCase()
    // The painter takes a #rrggbb; a hand-edited or migrated value that is
    // not one falls back instead of reaching the canvas.
    return /^#[0-9a-f]{6}$/.test(saved) ? saved : "#ff5555"
  }
  property real markupWidth: 4
  property int markupFontSize: 28
  readonly property size frameSize: Qt.size(output.sourceRect.width, output.sourceRect.height)
  readonly property int rangeEnd: root.trimEnd < 0 ? player.duration : Math.min(root.trimEnd, player.duration)
  readonly property bool canSaveTrim: root.canSeek && root.hasVideo && root.rangeEnd > root.trimStart
    && (root.trimStart > 0 || root.rangeEnd < player.duration) && root.trimJob === null
  readonly property bool hasVideo: player.hasVideo
  // A reused player may still be paused when its source changes. This flag
  // makes every newly selected file start from the top, including a strip
  // selection or a step to the previous/next file.
  property bool _playOnLoad: false
  // The elapsed/total readout is a persisted preference: a click swaps it to
  // the remaining/total form and every later file reopens in that form.
  property bool showRemaining: ShellState.section("mediaPlayerVideo")?.timeRemaining === true
  // The fitted content's axis-aligned box turns with the picture. Fitting
  // that box, rather than the unrotated rectangle, is what keeps a 90° turn
  // fully inside the stage and lets the intermediate 45° frames stay whole
  // while the animation runs.
  readonly property real videoRotationRadians: root.videoRotationShown * Math.PI / 180
  readonly property real videoRotationCos: Math.abs(Math.cos(root.videoRotationRadians))
  readonly property real videoRotationSin: Math.abs(Math.sin(root.videoRotationRadians))
  // Scalars rather than a size object: the turn animates for 500ms, and the
  // fit is read on every frame of it. Allocating two Qt.size values per frame
  // bought nothing the two numbers do not already say.
  readonly property real videoRotationBoxWidth: output.contentRect.width * root.videoRotationCos
    + output.contentRect.height * root.videoRotationSin
  readonly property real videoRotationBoxHeight: output.contentRect.width * root.videoRotationSin
    + output.contentRect.height * root.videoRotationCos
  readonly property real videoRotationFit: {
    if (root.videoRotationBoxWidth <= 0 || root.videoRotationBoxHeight <= 0
        || frame.width <= 0 || frame.height <= 0) return 1
    return Math.min(1,
      frame.width / root.videoRotationBoxWidth,
      frame.height / root.videoRotationBoxHeight)
  }
  readonly property var speeds: [0.5, 0.75, 1, 1.25, 1.5, 2, 4]
  // The turn is an item transform rather than the native VideoOutput.orientation
  // flip: orientation can only snap between multiples of 90, while the photo
  // stage eases its rotation over 500ms. `_rotationTurn` is the unwrapped
  // counter the next turn starts from; `videoRotationShown` is the in-flight
  // angle the fit follows.
  property real videoRotationShown: 0
  property real _rotationTurn: 0
  property bool _rotationSnap: false
  // Embedded cover art is a QImage on QMediaMetaData, which Image cannot
  // consume as a URL. The extraction below writes one JPEG per audio source
  // and the stage displays that, falling back to the music glyph when the
  // container has no picture.
  property string artworkPath: ""
  property string artworkUrl: ""
  property string _artworkSource: ""
  // Every probe carries a request sequence. The next source can start the
  // same probe before an earlier result lands; the source path alone then
  // names both jobs. Only the latest sequence may publish.
  // One consolidated backend probe replaces the old artwork/lyrics/
  // frame-rate processes; a single sequence guards all three answers.
  property int _probeSeq: 0
  property int _trimSeq: 0
  property int _pulseSeq: 0
  // Embedded lyrics. Qt's MediaMetaData has no lyrics key, so the tag comes
  // from the backend probe; LRC timestamps are parsed with the same helpers
  // as Player View, and plain tags are shown as a document without their
  // metadata rows.
  property var lyricsLines: []
  property bool lyricsSynced: false
  property string _lyricsSource: ""
  // A cue that has not been built yet cannot be measured, so the view first
  // materializes it with a direct placement and then runs the exact centring
  // against its live height. The index guard keeps that handoff one-shot.
  property int _lyricsPendingIndex: -1
  readonly property bool hasLyrics: root.lyricsLines.length > 0
  readonly property int lyricsIndex: {
    if (!root.lyricsSynced || root.lyricsLines.length === 0) return -1
    const index = NP.lyricIndexAt(root.lyricsLines, player.position / 1000)
    // Before the first stamp, the opening cue is the line under the eye: it
    // should already be highlighted and centred as it approaches.
    return index >= 0 ? index : 0
  }
  // An untagged file still needs a name on the stage: the basename is the
  // only fact left when the container carries no title frame.
  readonly property string trackTitle: {
    const title = String(player.metaData.stringValue(MM.MediaMetaData.Title) ?? "").trim()
    return title !== "" ? title : SU.stem(SU.basename(root.previewPath))
  }
  readonly property string trackArtist: {
    const md = player.metaData
    return String(md.stringValue(MM.MediaMetaData.ContributingArtist)
      || md.stringValue(MM.MediaMetaData.LeadPerformer)
      || md.stringValue(MM.MediaMetaData.Author) || "").trim()
  }
  readonly property bool controlsShown: root.chromeAllowed && (!root.autoHideControls
    || bottomHover.hovered || controlsHover.hovered || seek.busy || volumeBar.pressed
    || trimBar.dragging !== "" || (root.hasVideo && (root.videoEnded
      || player.playbackState === MM.MediaPlayer.PausedState)))
  property real controlsReveal: root.controlsShown ? 1 : 0
  // The inset is animated rather than switched with `autoHideControls`: a
  // bare mode change moves the video a whole bar height in one frame, which
  // reads as a jump next to every other tween in the viewer.
  property real controlsReservation: !root.autoHideControls && root.chromeAllowed ? 1 : 0
  readonly property real controlsInset: controls.height * root.controlsReservation
  readonly property real transportHoverHeight: root.chromeAllowed ? Math.max(28, controls.height) : 0
  property real trimReveal: root.trimOpen ? 1 : 0

  // A natural end and an explicit paused seek to the final frame share the
  // same presentation.
  property bool videoEnded: false
  readonly property real lastFrameThreshold: Math.max(0, player.duration
    - 1000 / Math.max(1, root.videoFrameRate))

  // Video transform. `videoZoom` is a factor over the fitted picture and the
  // pan is the offset the hand has put under it. The wheel anchors on the
  // pointer, so zooming in keeps the spot you pointed at where it was.
  property real videoZoom: 1
  property real videoPanX: 0
  property real videoPanY: 0
  readonly property real videoZoomMaximum: 4
  readonly property bool videoZoomed: root.hasVideo && root.videoZoom > 1.0005
  readonly property bool videoPanning: videoDrag.active || middleVideoDrag.active
  // The transport's rotate control doubles as the view-modified lamp: a
  // turned, zoomed or panned picture is no longer in the default view.
  readonly property bool videoViewModified: root.hasVideo
    && (root.videoZoomed
      || Math.abs(root.videoPanX) > 0.5 || Math.abs(root.videoPanY) > 0.5
      || Math.abs(((root.videoRotationShown % 360) + 360) % 360) > 0.01)

  Behavior on controlsReveal {
    enabled: MotionPolicy.enabled
    // The reveal is a deliberate arrival, not a press response: the bar
    // arrives on the viewer's own beat instead of a short press pop. The inset
    // shares the clock so the picture does not slide out from under a bar that
    // is still arriving.
    Glide { ms: Ui.slowMs }
  }
  Behavior on controlsReservation {
    enabled: MotionPolicy.enabled
    Glide { ms: Ui.slowMs }
  }
  Behavior on trimReveal {
    enabled: MotionPolicy.enabled
    Glide { ms: Ui.normalMs }
  }
  Behavior on videoZoom {
    enabled: MotionPolicy.enabled && !root.videoPanning
    NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
  }
  Behavior on videoPanX {
    enabled: MotionPolicy.enabled && !root.videoPanning
    NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
  }
  Behavior on videoPanY {
    enabled: MotionPolicy.enabled && !root.videoPanning
    NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
  }
  // The photo stage's turn. Same 500ms OutExpo beat, with a snap gate for a
  // source change: opening another file resets the angle without unwinding
  // the previous turn on screen.
  Behavior on videoRotationShown {
    enabled: MotionPolicy.enabled && !root._rotationSnap
    NumberAnimation { duration: MotionPolicy.scaled(500); easing.type: Easing.OutExpo }
  }

  signal trimRequested(int startMs, int endMs)
  signal previousRequested()
  signal nextRequested()
  signal fullscreenRequested()
  signal playbackEnded()

  // The QAudioOutput volume stops at 1.0 by contract. Above unity the extra
  // gain lives on this process's own playback stream: one node, so the boost
  // follows the player and not the system's default sink. A missing node (or
  // no PipeWire at all) simply leaves the mix at full scale.
  //
  // Identity is the hard part. PipeWire's pulse layer does NOT put
  // application.process.id on the stream node - it is on the pulse CLIENT,
  // which Quickshell does not expose. Two quickshell processes' streams both
  // read `node.name = "quickshell"`, so a name match picks the wrong one.
  // What does join them is `object.serial`: pipewire-pulse reuses the pulse
  // sink-input index as the node's serial. `_resolvePulseIndex` asks libpulse
  // which sink-input belongs to this PID once, and the node is then selected
  // by that serial. The old name/PID heuristics stay as a fast path for a
  // backend that does expose them.
  property int pulseIndex: -1
  readonly property var gainNode: {
    // The shared node tracker publishes its set as a plain array, so this
    // view never opens a subscription of its own. Reading the aggregate
    // revision keeps the search reactive when the graph moves.
    const revision = AudioNodes.rev
    const nodes = AudioNodes.nodes ?? []
    const serial = root.pulseIndex >= 0 ? String(root.pulseIndex) : ""
    const pid = String(VbHost.processId)
    // Qt's PulseAudio sink names every stream it opens
    // `QtmPulseStream-<pid>-<pointer>` where that name survives.
    const marked = "QtmPulseStream-" + pid + "-"
    let owned = null
    for (let i = 0; i < nodes.length; i++) {
      const node = nodes[i]
      if (!node || node.isStream !== true || !node.audio) continue
      const properties = node.properties || ({})
      if (serial !== "" && String(properties["object.serial"] ?? "") === serial)
        return node
      const owner = String(properties["application.process.id"] ?? "")
      const name = String(node.name ?? "") + " " + String(properties["media.name"] ?? "")
      if (name.indexOf(marked) >= 0) return node
      if (owner === pid && node.isSink === true) return node
      if (owner === pid && node.isSink !== false && owned === null) owned = node
    }
    return owned
  }

  property int _pulseTries: 0
  property string _pulseSourcePath: ""

  // One libpulse query through VbHost: which sink-inputs are fed by clients
  // owned by this process? Retries cover the stream appearing a beat after
  // the player reports ready.
  function _resolvePulseIndex() {
    if (root.pulseIndex >= 0 || !root.ready) return
    if (root._pulseTries >= 8) return
    root._pulseTries++
    root._pulseSourcePath = root.previewPath
    VbHost.resolvePulseSinkInput(++root._pulseSeq)
  }

  function _pulseResolved(requestId, index) {
    if (requestId !== root._pulseSeq) return
    if (root._pulseSourcePath !== root.previewPath) {
      Qt.callLater(root._resolvePulseIndex)
      return
    }
    const resolved = Number(index)
    if (resolved >= 0) {
      root.pulseIndex = resolved
      return
    }
    if (root.ready && root._pulseTries < 8) pulseRetry.restart()
  }

  Connections {
    target: VbHost
    function onPulseSinkInputResolved(requestId, index) {
      root._pulseResolved(requestId, index)
    }
  }

  Timer {
    id: pulseRetry
    interval: 350
    onTriggered: root._resolvePulseIndex()
  }

  onReadyChanged: if (root.ready) root._resolvePulseIndex()
  onPulseIndexChanged: root.applyVolume()

  // The node-set observation is this view's own. It keeps the shared tracker
  // alive while the player is mounted, so `node.audio` is bound and the boost
  // below does not depend on another module being open somewhere in the shell.
  property var _audioSet: null
  readonly property var gainAudio: root.gainNode && root.gainNode.audio
    ? root.gainNode.audio : null

  // A stream node appears before its channel list does. Quickshell's volume
  // setter is a no-op while that list is still empty (it compares the target
  // list against an empty one and returns), so one write when the node is
  // discovered can be swallowed. `_volumeSettled` closes that window: until
  // the stream reports the saved level, a differing node volume is stale
  // backend state and the saved level is written again. After it settles, a
  // differing node volume is another surface's write - the mixer's Apps row -
  // and is adopted into the player instead of overwritten.
  property bool _volumeSettled: false

  // A channel list is the proof that the stream's volumes have arrived. While
  // it is empty, `audio.volume` is a default and a match would settle the
  // level against a value the stream never published. Quickshell publishes the
  // list as a sequence object, not a JS Array, so only its length is reliable.
  function _volumeChannelsAvailable(node) {
    if (!node || !node.audio) return false
    const channels = node.audio.channels
    return channels !== null && channels !== undefined && channels.length > 0
  }

  Connections {
    target: root.gainAudio
    // The channel list can arrive after this connection is made, and the
    // matching volume is then already published; settling on that event is
    // what makes the mixer's next change an external one rather than a stale
    // initial value.
    function onChannelsChanged() { root.applyVolume() }
    function onVolumesChanged() {
      const node = root.gainNode
      if (!node || !node.audio || !root._volumeChannelsAvailable(node)) return
      const level = Range.clamp(Number(root.volume), 0, root.maxVolume)
      const current = Number(node.audio.volume)
      if (!isFinite(current)) return
      if (Math.abs(current - level) <= 0.002) {
        root._volumeSettled = true
        return
      }
      if (!root._volumeSettled) {
        node.audio.volume = level
        return
      }
      root.volume = Range.clamp(Math.round(current * 1000) / 1000,
        0, root.maxVolume)
    }
  }

  function applyVolume() {
    const level = Range.clamp(Number(root.volume), 0, root.maxVolume)
    const node = root.gainNode
    if (node && node.audio) {
      // The node may already carry the target (an adoption from the mixer, or
      // a fresh node that read the same level). Treating that as settled is
      // what keeps a no-op write from marking a real stream as pending.
      if (root._volumeChannelsAvailable(node)
          && Math.abs(Number(node.audio.volume) - level) <= 0.002) {
        root._volumeSettled = true
        return
      }
      // Qt stays at unity and the stream carries the level. Only re-assert
      // unity when crossing back from the no-node fallback; writing it on
      // every step is what let QAudioOutput's own stream write race the node
      // write and land the stream back at 100%.
      root._volumeSettled = false
      if (audio.volume !== 1) audio.volume = 1
      node.audio.volume = level
    } else {
      root._volumeSettled = false
      audio.volume = Math.min(1, level)
    }
  }

  onVolumeChanged: {
    root.applyVolume()
    volumeSave.restart()
  }
  onGainNodeChanged: root.applyVolume()
  Component.onCompleted: {
    root._audioSet = AudioNodes.observeSet("mediaPlayer/video")
    root.applyVolume()
    // The eraser is only meaningful while ink exists. A preference saved
    // after erasing the last stroke would otherwise open on a disabled tool.
    if (root.markupTool === "eraser" && !videoMarkup.hasInk) {
      root.markupTool = "brush"
      root.saveMarkupPreferences()
    }
  }
  Component.onDestruction: {
    pulseRetry.stop()
    root._probeSeq++
    if (root._audioSet !== null) {
      AudioNodes.release(root._audioSet)
      root._audioSet = null
    }
    if (gradeSave.running) root.saveGrade()
    if (volumeSave.running) root.saveVolume()
    // Artwork files are backend-cache-owned; nothing to delete here.
    root.previewQueue?.cancelTimeline()
    root.previewQueue?.deferTimeline(false)
  }

  function togglePlayback() {
    // `_playOnLoad` is the request made while a source is still opening. If
    // the glyph shows Pause for that pending start, the same press has to
    // cancel it instead of issuing another play.
    if (player.playing || root._playOnLoad) {
      root._playOnLoad = false
      player.pause()
      return
    }
    // A play request is valid while the source is still loading. Gating it
    // on `ready` makes the button inert on files whose hasAudio / hasVideo
    // flags have not landed yet even though the backend would play.
    if (player.error !== MM.MediaPlayer.NoError
        || player.mediaStatus === MM.MediaPlayer.InvalidMedia) return
    const restart = root.videoEnded
    root.videoEnded = false
    if (restart && player.seekable) player.position = 0
    if (!root.ready) root._playOnLoad = true
    player.play()
  }

  function _startSelectedSource() {
    if (!root._playOnLoad || String(player.source) === ""
        || player.error !== MM.MediaPlayer.NoError) return
    player.play()
  }

  // MPV's comma/period step: one source frame. The player exposes no rate,
  // so the ffprobe value is used and a 30 fps default covers the instant
  // before it lands.
  // Paused seeks are the expensive case: the backend must decode from
  // the previous keyframe to the target before it can present a frame,
  // and every repeated key press used to queue another full seek behind
  // it. While a paused seek is in flight, later seeks only replace the
  // queued target (latest wins); the landed position edge applies it.
  // Relative steps base themselves on the queued target, so holding an
  // arrow or comma accumulates one seek, not a queue of them.
  property var _seekTarget: null
  property var _seekQueuedTarget: null
  property bool _seekInFlight: false

  // Changes every five seconds of playhead travel: often enough that a
  // session checkpoint is never far behind, rarely enough to cost nothing.
  readonly property int positionBucket: Math.floor(player.position / 5000)

  // The playhead as a read, not a binding: a session checkpoint samples it
  // without subscribing to every position tick.
  function currentPosition() {
    return root._seekBase()
  }

  function _seekBase() {
    if (root._seekQueuedTarget !== null) return root._seekQueuedTarget
    if (root._seekInFlight && root._seekTarget !== null) return root._seekTarget
    return player.position
  }

  function _settleSeek() {
    root._seekInFlight = false
    root._seekWatchdog.stop()
    const queued = root._seekQueuedTarget
    root._seekTarget = null
    root._seekQueuedTarget = null
    if (queued !== null && queued !== player.position) root.seekTo(queued)
  }

  function stepFrame(direction) {
    if (!root.ready || player.playing || !root.hasVideo) return
    const frameMs = 1000 / Math.max(1, root.videoFrameRate)
    // `seekTo` owns the finished state: a forward step on the last frame
    // lands at the end and must leave the finished scrim up.
    root.seekTo(root._seekBase() + (direction < 0 ? -frameMs : frameMs))
  }

  function seekTo(position) {
    if (!root.canSeek) return
    const target = Math.round(Range.clamp(position, 0, player.duration))
    const pausedAtEnd = root.hasVideo && !player.playing && target > root.lastFrameThreshold
    const stoppedAtEnd = player.mediaStatus === MM.MediaPlayer.EndOfMedia
      && player.playbackState === MM.MediaPlayer.StoppedState
    if (stoppedAtEnd && target >= player.duration) return
    if (!player.playing && root._seekInFlight) {
      root._seekQueuedTarget = target
      root._seekWatchdog.restart()
      root.videoEnded = pausedAtEnd
      return
    }
    if (root.hasVideo && (target !== player.position || stoppedAtEnd))
      root._prioritizeVideoDecode()
    player.position = target
    // Pause from EndOfMedia publishes the seek frame directly. Starting
    // playback first allows frames and audio from the old position through.
    if (stoppedAtEnd && root.hasVideo) player.pause()
    root.videoEnded = pausedAtEnd
    if (!player.playing && target !== player.position) {
      root._seekInFlight = true
      root._seekTarget = target
      root._seekQueuedTarget = null
      root._seekWatchdog.restart()
    }
  }

  // Fallback only: if the backend never reports the landed position
  // (error, ignored seek), release the coalescing so later seeks apply.
  Timer {
    id: _seekWatchdog
    interval: 2000
    repeat: false
    onTriggered: if (root._seekInFlight) root._settleSeek()
  }

  function seekBy(milliseconds) {
    root.seekTo(root._seekBase() + milliseconds)
  }

  // Scrubbing the seekbar pauses first and resumes on release (only if
  // it was playing): while the hand is down the picture shows stop
  // frames at the scrub position through the paused-seek path above,
  // instead of the backend playing on from every intermediate seek.
  property bool _scrubbing: false
  property bool _scrubWasPlaying: false

  function _beginScrub() {
    if (root._scrubbing) return
    root._scrubbing = true
    root._scrubWasPlaying = player.playing || root._playOnLoad
    if (player.playing) player.pause()
    root._playOnLoad = false
  }

  function _endScrub() {
    if (!root._scrubbing) return
    root._scrubbing = false
    const resume = root._scrubWasPlaying
    root._scrubWasPlaying = false
    if (resume && !player.playing && root.ready) player.play()
  }

  function _prioritizeVideoDecode() {
    root.previewQueue?.deferTimeline(true)
    decodePriority.restart()
  }

  function _resumeTimelineIfIdle() {
    if (!decodePriority.running && !seek?.pressed && trimBar?.dragging !== "play")
      root.previewQueue?.deferTimeline(false)
  }

  function setVolume(value) {
    root.volume = Range.clamp(Number(value), 0, root.maxVolume)
    if (root.volume > 0) audio.muted = false
  }

  function stepVolume(direction) {
    if (player.hasAudio) root.setVolume(root.volume + direction * root.volumeStep)
  }

  function clock(ms) {
    return Duration.formatClock(ms / 1000)
  }

  function toggleTimeDisplay() {
    root.showRemaining = !root.showRemaining
    ShellState.updateSection("mediaPlayerVideo", { timeRemaining: root.showRemaining })
  }

  // The hover/timeline previews ask the queue for the second that contains
  // the pointer. At the very end that second is the duration, where a decoder
  // produces no frame; keep the request on the last millisecond so the last
  // window still has a tile to show.
  // Hover timestamps stay millisecond-precise: the strip floors them
  // to its 1-second tile internally, and the settled exact layer frames
  // on the precise instant (see VideoPreview).
  function previewTime(ms) {
    const last = Math.max(0, player.duration - 1)
    return Math.min(last, Math.max(0, Math.round(Number(ms) || 0)))
  }

  function trimClock(ms) {
    return root.clock(ms) + "." + String(ms % 1000).padStart(3, "0")
  }

  // A popover anchor in the player's own coordinates. `mapToItem` is a C++
  // hel, so a binding that calls it does not see the x/y reads inside and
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

  function cycleSpeed(direction) {
    const step = direction < 0 ? -1 : 1
    const index = root.speeds.indexOf(player.playbackRate)
    const base = index < 0 ? root.speeds.indexOf(1) : index
    player.playbackRate = root.speeds[(base + step + root.speeds.length) % root.speeds.length]
  }

  function resetTrim() {
    root.trimStart = 0
    root.trimEnd = -1
  }

  // ---- video transform ----

  // The picture is letterboxed inside the frame, so the hand may only travel
  // as far as the fitted content actually extends. Using the frame's own
  // width would let a 2.39:1 film slide out of view vertically at 110%.
  function _panLimit(contentExtent, viewExtent) {
    return Math.max(0, (contentExtent * root.videoZoom - viewExtent) / 2)
  }

  // The displayed content box already includes the fit chosen for the current
  // turn, so pan and wheel limits stay honest after a quarter turn too.
  function _contentWidth() {
    return root.videoRotationBoxWidth * root.videoRotationFit
  }

  function _contentHeight() {
    return root.videoRotationBoxHeight * root.videoRotationFit
  }

  function _reclampPan() {
    // A frame resize can arrive before the VideoOutput sibling exists.
    if (!output || (root.videoPanX === 0 && root.videoPanY === 0)) return
    const lx = root._panLimit(root._contentWidth(), frame.width)
    const ly = root._panLimit(root._contentHeight(), frame.height)
    root.videoPanX = Range.clamp(root.videoPanX, -lx, lx)
    root.videoPanY = Range.clamp(root.videoPanY, -ly, ly)
  }

  // One wheel notch is a fixed ratio rather than a fixed scale step, so the
  // gesture feels the same at 120% and at 400%. The picture point under the
  // cursor is held still: the new pan is whatever puts that point back under
  // the pointer after the scale changes.
  function zoomVideoAt(px, py, direction) {
    if (!root.hasVideo) return
    const next = Range.clamp(root.videoZoom * Math.pow(1.18, direction),
      1, root.videoZoomMaximum)
    if (Math.abs(next - root.videoZoom) < 0.0001) return
    const cx = frame.width / 2
    const cy = frame.height / 2
    // Undo the turn and the fit before scaling, then re-apply both to the
    // new zoom. A rotated picture is not anchored by an axis-aligned offset:
    // the pointer has to stay on the same point in the picture's own plane.
    const a = root.videoRotationRadians
    const c = Math.cos(a)
    const s = Math.sin(a)
    const scale = root.videoZoom * root.videoRotationFit
    const dx = px - cx - root.videoPanX
    const dy = py - cy - root.videoPanY
    const localX = (dx * c + dy * s) / scale
    const localY = (-dx * s + dy * c) / scale
    root.videoZoom = next
    if (next <= 1.0001) {
      root.videoPanX = 0
      root.videoPanY = 0
      return
    }
    const nextScale = next * root.videoRotationFit
    const anchorX = (localX * c - localY * s) * nextScale
    const anchorY = (localX * s + localY * c) * nextScale
    const lx = Math.max(0, (root._contentWidth() * next - frame.width) / 2)
    const ly = Math.max(0, (root._contentHeight() * next - frame.height) / 2)
    root.videoPanX = Range.clamp(px - cx - anchorX, -lx, lx)
    root.videoPanY = Range.clamp(py - cy - anchorY, -ly, ly)
  }

  function resetVideoView() {
    root.videoZoom = 1
    root.videoPanX = 0
    root.videoPanY = 0
  }

  // Reset view returns the whole transform, including the turn the rotate
  // control reports through `videoViewModified`. Taking the nearest upright
  // angle keeps the reset from spinning the long way around.
  function resetVideoTransform() {
    const angle = root.videoRotationShown
    const normalized = ((angle % 360) + 360) % 360
    if (normalized !== 0) {
      const down = angle - normalized
      const up = down + 360
      root._rotationTurn = (angle - down <= up - angle) ? down : up
      root.videoRotationShown = root._rotationTurn
    }
    root.resetVideoView()
  }

  function rotateVideo(direction) {
    if (root.trimOpen || !root.hasVideo) return
    // Keep an unwrapped turn counter: 270° -> 0° must still animate forwards
    // through 360°, not snap back against the previous turn. The signed step
    // gives the rotate control its right-click counter-clockwise turn.
    const step = direction < 0 ? -90 : 90
    root._rotationTurn += step
    root.videoRotationShown = root._rotationTurn
    // The pan limits change with the fitted rectangle; starting from the
    // default view is the only orientation that is unambiguous after a turn.
    root.resetVideoView()
  }

  // One backend probe (single avformat open) answers frame rate, lyrics
  // tags and artwork presence; the artwork decode itself is a second
  // backend request only when the probe saw an attached picture. The
  // sequence + path guards keep a stale answer from painting over the
  // file the user just opened, exactly as the old per-process seqs did.
  // Artwork files are cache-owned by the backend now — never rm them here.
  function _refreshProbe() {
    const path = root.previewPath
    if (path === "" || root.backend === null || root.backend === undefined) return
    const seq = ++root._probeSeq
    root.backend.probe(path, function(result) {
      if (seq !== root._probeSeq || root.previewPath !== path) return
      const fps = Number(result?.frameRate ?? 0)
      if (fps >= 1 && fps <= 240) root.videoFrameRate = fps
      if (root.audioOnly) {
        root._lyricsSource = path
        root._applyLyrics(String(result?.lyrics ?? ""))
        if (result?.hasArtwork === true) root._refreshArtworkFile(path, seq)
        else {
          root.artworkPath = ""
          root.artworkUrl = ""
        }
      }
    }, function() {})
  }

  function _refreshArtworkFile(path, seq) {
    if (root.backend === null || root.backend === undefined) return
    root.backend.artwork(path, function(result) {
      if (seq !== root._probeSeq || root.previewPath !== path || !root.audioOnly) return
      const file = String(result?.path ?? "")
      root.artworkPath = file
      root.artworkUrl = file !== "" ? Paths.toFileUrl(file) : ""
    }, function() {
      if (seq !== root._probeSeq || root.previewPath !== path) return
      root.artworkPath = ""
      root.artworkUrl = ""
    })
  }

  function refreshArtwork() {
    if (!root.audioOnly || root.previewPath === "") return
    root._refreshProbe()
  }

  function _timelineIdentity() {
    if (root.previewPath === "") return ""
    return root.previewQueue ? root.previewQueue.identity(root.previewPath)
      : root.previewPath
  }

  // The seek bar's first pointer entry warms the strip around the pointer
  // (or the playhead when no position is given). Nothing timeline-related
  // starts before that or the first preview request.
  function _warmTimelinePreview(ms) {
    if (!root.hasVideo || !root.canSeek || root.previewPath === "") return
    const id = root._timelineIdentity()
    if (id === "" || id === root._warmIdentity) return
    root._warmIdentity = id
    const target = ms === undefined || ms === null
      ? Math.floor(player.position / 1000) * 1000
      : Math.max(0, Math.round(Number(ms) || 0))
    root.previewQueue?.requestStrip(root.previewPath, target)
  }

  // The coarse overview is background work: it starts only after the first
  // seek-hover request, never on load or on untouched playback.
  function _noteTimelinePreviewRequested() {
    if (root._timelineHovered) return
    root._timelineHovered = true
    if (!root.hasVideo || !root.canSeek || root.previewPath === "") return
    root.previewQueue?.requestOverview(root.previewPath, player.duration)
  }

  function probePreviewWarm(ms) {
    root._warmTimelinePreview(Math.max(0, Number(ms) || 0))
    return true
  }

  function probePreviewHover(ms) {
    root._probeHover = true
    root._probeHoverMs = Math.max(0, Number(ms) || 0)
    return true
  }

  function probePreviewScrub(ms) {
    root._probeHover = true
    root._probeHoverMs = Math.max(0, Number(ms) || 0)
    root.seekTo(root._probeHoverMs)
    return true
  }

  function probePreviewLeave() {
    root._probeHover = false
    return true
  }

  function probePlay() {
    if (!player.playing) root.togglePlayback()
    return player.playing || root._playOnLoad
  }

  // ffprobe names the ID3 USLT frame "lyrics-<lang>" (this library writes
  // "lyrics-eng"); some containers spell it "lyrics" or "USLT". Match the
  // family rather than one exact spelling, and let Qt stay out of it because
  // its MediaMetaData key set has no lyrics entry.
  function _applyLyrics(text) {
    const raw = String(text ?? "").trim()
    const timed = NP.parseLrc(raw)
    if (timed.length > 0) {
      root.lyricsLines = timed
      root.lyricsSynced = true
      Qt.callLater(root._followLyrics)
      return
    }
    // A tag that is only labelled plain text still gets the metadata rows
    // stripped; a row such as [Verse] is part of the words and stays.
    const plain = []
    for (const row of raw.split(/\r?\n/)) {
      const line = row.trim()
      if (line === "" || /^\[(?:ti|ar|al|by|offset|re|ve|length):/i.test(line)) continue
      plain.push({ t: 0, x: line })
    }
    root.lyricsSynced = false
    root.lyricsLines = plain
    lyricsScroll.stop()
    lyricsView.positionViewAtBeginning()
  }

  function _followLyrics() {
    if (!root.lyricsSynced || root.lyricsIndex < 0) return
    const row = lyricsView.itemAtIndex(root.lyricsIndex)
    if (row === null) {
      if (root._lyricsPendingIndex === root.lyricsIndex) return
      root._lyricsPendingIndex = root.lyricsIndex
      lyricsView.positionViewAtIndex(root.lyricsIndex, ListView.Center)
      Qt.callLater(root._followLyrics)
      return
    }
    root._lyricsPendingIndex = -1
    const target = row.y + row.height / 2 - lyricsView.height / 2
    lyricsScroll.stop()
    if (!MotionPolicy.enabled) {
      lyricsView.contentY = target
      return
    }
    lyricsScroll.to = target
    lyricsScroll.start()
  }

  function refreshLyrics() {
    if (!root.audioOnly || root.previewPath === "") {
      root._probeSeq++
      root._lyricsSource = ""
      root.lyricsLines = []
      root.lyricsSynced = false
      return
    }
    root.lyricsLines = []
    root.lyricsSynced = false
    root._refreshProbe()
  }

  // A video frame step needs the source rate. QMediaPlayer does not
  // publish it; the consolidated backend probe answers it, with a 30 fps
  // fallback while the probe is in flight.
  function refreshFrameRate() {
    if (!root.hasVideo || root.previewPath === "") {
      root.videoFrameRate = 30
      return
    }
    root._refreshProbe()
  }

  function saveTrim(sourcePath, targetPath, startMs, endMs) {
    if (root.trimJob !== null || !sourcePath.startsWith("/") || !targetPath.startsWith("/")
        || startMs < 0 || endMs <= startMs) return
    if (root.backend === null || root.backend === undefined) {
      Exec.notify("Could not save clip", "The export could not be started.")
      return
    }
    // The backend owns the encode (temp beside the destination,
    // no-clobber publish) and the job outlives this window: the backend
    // process stays alive until a retained encode lands.
    root._trimSeq++
    const jobKey = "trim-" + root._trimSeq
    root.trimJob = jobKey
    root.backend.encodeTrim(
      { jobKey: jobKey, srcPath: sourcePath, destPath: targetPath,
        startMs: startMs, endMs: endMs },
      function() {
        if (root.trimJob !== jobKey) return
        root.trimJob = null
        // A finished export closes the lane it came from, but only while
        // the viewer is still showing that source. Switching files
        // mid-export must not collapse the new file's trim UI.
        if (root.previewPath === sourcePath) {
          root.resetTrim()
          root.trimOpen = false
        }
        Exec.notify("Clip saved", targetPath)
      },
      function(error) {
        if (root.trimJob !== jobKey) return
        root.trimJob = null
        Exec.notify("Could not save clip",
          String(error?.message ?? "").trim() || "Check the destination.")
      })
  }

  function setGrade(key, value) {
    root.grade = Object.assign({}, root.grade, { [key]: PhotoAdjust.clamp(key, value) })
    gradeSave.restart()
  }

  function saveGrade() {
    ShellState.updateSection("mediaPlayerVideo", { adjust: root.grade })
  }

  // Middle-click on the Edit control. One reset for both effect classes the
  // icon accent reports: the color grade returns to neutral and the frame's
  // markup is discarded as one reset (the history is cleared too, matching the
  // photo viewer's Reset all). The result is persisted immediately because the
  // grade outlives the window and a pending debounce would write it back.
  function resetEffects() {
    if (!root.effectsApplied) return false
    gradeSave.stop()
    videoMarkup.reset()
    root.grade = PhotoAdjust.defaults()
    root.saveGrade()
    return true
  }

  function saveVolume() {
    ShellState.updateSection("mediaPlayerVideo", { volume: root.volume })
  }

  function saveMarkupPreferences() {
    ShellState.updateSection("mediaPlayerVideoMarkup", { tool: root.markupTool, ink: root.markupInk })
  }

  function undoMarkup() { return videoMarkup.undo() }
  function redoMarkup() { return videoMarkup.redo() }

  onAdjustmentsOpenChanged: {
    if (root.adjustmentsOpen) return
    if (videoMarkup.textActive) videoMarkup._finishText(true)
    videoMarkup.cancelInteraction()
  }

  onTrimOpenChanged: {
    if (!root.trimOpen) return
    if (videoMarkup.textActive) videoMarkup._finishText(true)
    videoMarkup.cancelInteraction()
    root._rotationTurn = Math.round(root.videoRotationShown / 360) * 360
    root.videoRotationShown = root._rotationTurn
    root.resetVideoView()
  }

  onSourceChanged: {
    decodePriority.stop()
    root._tracedVideoFirstFrame = false
    root._warmIdentity = ""
    root._timelineHovered = false
    root._probeHover = false
    root.previewQueue?.cancelTimeline()
    root.resetTrim()
    root.trimOpen = false
    videoMarkup.reset()
    // Arm the pending autoplay before stop publishes PausedState. Otherwise
    // the play/pause glyph sees one false edge and animates there and back.
    root._playOnLoad = String(root.source) !== ""
    root._rotationSnap = true
    root._rotationTurn = 0
    root.videoRotationShown = 0
    Qt.callLater(() => { root._rotationSnap = false })
    root.resetVideoView()
    root.videoEnded = false
    root.videoFrameRate = 30
    root.lyricsLines = []
    root.lyricsSynced = false
    root._lyricsSource = ""
    root._probeSeq++
    root.artworkPath = ""
    root.artworkUrl = ""
    root._artworkSource = ""
    // The player keeps one sink across files, but a re-open can recreate it;
    // re-resolving is cheap and keeps the serial from going stale. A query
    // still running for the old file is retired; its exit starts the new one.
    root.pulseIndex = -1
    root._pulseTries = 0
    root._pulseSeq++
    root._seekInFlight = false
    root._seekTarget = null
    root._seekQueuedTarget = null
    _seekWatchdog.stop()
    root._scrubbing = false
    root._scrubWasPlaying = false
    Qt.callLater(root._resolvePulseIndex)
    Qt.callLater(root.refreshArtwork)
    Qt.callLater(root.refreshLyrics)
    Qt.callLater(root.refreshFrameRate)
    // Install the source after retiring the old transport state. A binding
    // and a second autoplay request could previously run in either order.
    player.stop()
    output.clearOutput()
    player.source = root.source
    if (root._playOnLoad) root._prioritizeVideoDecode()
    else root.previewQueue?.deferTimeline(false)
    Qt.callLater(root._startSelectedSource)
  }
  onPreviewQueueChanged: {
    if (decodePriority.running) root.previewQueue?.deferTimeline(true)
  }
  onPreviewPathChanged: {
    root._warmIdentity = ""
    root._timelineHovered = false
    root.previewQueue?.cancelTimeline()
    if (root.audioOnly) {
      Qt.callLater(root.refreshArtwork)
      Qt.callLater(root.refreshLyrics)
    }
    if (root.hasVideo) Qt.callLater(root.refreshFrameRate)
  }
  onLyricsIndexChanged: {
    if (root.lyricsSynced) Qt.callLater(root._followLyrics)
  }
  Connections {
    target: videoMarkup
    // Erasing the last mark removes the eraser's only subject. Switching the
    // selected tool back to the brush here keeps the panel's lit tool and the
    // surface's active tool one fact; the old surface-level fallback changed
    // to the eraser the instant a new brush stroke created the first mark.
    function onHasInkChanged() {
      if (root.markupTool !== "eraser" || videoMarkup.hasInk) return
      root.markupTool = "brush"
      root.saveMarkupPreferences()
    }
  }
  onAudioOnlyChanged: {
    if (root.audioOnly) {
      decodePriority.stop()
      root._resumeTimelineIfIdle()
      Qt.callLater(root.refreshArtwork)
      Qt.callLater(root.refreshLyrics)
    } else {
      root._probeSeq++
      root.artworkPath = ""
      root._artworkSource = ""
      root.artworkUrl = ""
      root.lyricsLines = []
      root.lyricsSynced = false
      root._lyricsSource = ""
    }
  }

  Timer {
    id: decodePriority
    // Audio-only and failed sources may never produce a video frame.
    interval: 2700
    onTriggered: root._resumeTimelineIfIdle()
  }

  Connections {
    target: decodePriority.running ? output.videoSink : null
    function onVideoFrameChanged() {
      decodePriority.stop()
      Qt.callLater(root._resumeTimelineIfIdle)
    }
  }

  Connections {
    target: output.videoSink
    ignoreUnknownSignals: true
    function onVideoFrameChanged() {
      if (root._tracedVideoFirstFrame) return
      root._tracedVideoFirstFrame = true
      VbHost.trace("video-first-frame")
    }
  }

  Timer {
    id: gradeSave
    interval: 250
    onTriggered: root.saveGrade()
  }

  Timer {
    id: volumeSave
    interval: 300
    onTriggered: root.saveVolume()
  }

  MM.MediaPlayer {
    id: player
    audioOutput: MM.AudioOutput { id: audio }
    videoOutput: output
  }

  MprisPublisher {
    id: mpris
    backend: root.backend

    // Video playback is not a media session: only a file the viewer opened
    // as audio advertises this player on MPRIS. The extension check is the
    // stable answer; `audioOnly` alone can be briefly true while a video's
    // metadata is still arriving and would publish a bus name for it.
    active: root.ready && Meta.isAudio(root.previewPath)
      && String(root.source) !== ""
    positionMs: player.position
    stateSnapshot: ({
      source: String(root.source),
      // The MPRIS length is unsigned; a player still opening the file can
      // report -1, NaN or a non-finite value until the duration lands.
      duration: Number.isFinite(player.duration) && player.duration > 0
        ? Math.round(player.duration * 1000) : 0,
      title: root.trackTitle,
      artist: root.trackArtist,
      artwork: root.artworkUrl,
      status: player.playing ? "Playing"
        : player.playbackState === MM.MediaPlayer.PausedState ? "Paused" : "Stopped",
      volume: player.hasAudio && !audio.muted ? root.volume : 0,
      rate: player.playbackRate,
      minRate: root.speeds[0],
      maxRate: root.speeds[root.speeds.length - 1],
      previous: root.canStepPrevious,
      next: root.canStepNext,
      seekable: root.canSeek
    })
    onCommandReceived: function(action, value) {
      switch (action) {
        case "play": if (!player.playing && !root._playOnLoad) root.togglePlayback(); break
        case "pause": if (player.playing || root._playOnLoad) root.togglePlayback(); break
        case "toggle": root.togglePlayback(); break
        case "stop": root._playOnLoad = false; player.stop(); break
        case "previous": root.previousRequested(); break
        case "next": root.nextRequested(); break
        case "seek": root.seekTo(value); break
        case "volume": if (player.hasAudio) root.setVolume(value); break
        case "rate": player.playbackRate = value; break
      }
    }
  }

  Connections {
    target: player
    function onPositionChanged() {
      // Autoplay is confirmed only once the playhead actually moves:
      // a PlayingState edge at position 0 can still fall back to
      // Paused (preroll stall), and clearing the request there
      // stranded the file paused at 0 with no frame presented.
      if (root._playOnLoad && player.playing && player.position > 0)
        root._playOnLoad = false
      if (root._seekInFlight && root._seekTarget !== null
          && Math.abs(player.position - root._seekTarget)
            <= Math.max(1, Math.round(1000 / Math.max(1, root.videoFrameRate))))
        root._settleSeek()
      if (!player.playing) Qt.callLater(mpris.publish)
      // Any rewind out of the finished state clears the scrim, including a
      // seekbar commit and a keyboard seek, without resuming playback.
      if (root.videoEnded && player.position <= root.lastFrameThreshold)
        root.videoEnded = false
    }
    function onHasAudioChanged() { if (player.hasAudio) root._resolvePulseIndex() }
    function onHasVideoChanged() {
      if (!player.hasVideo) root.resetVideoView()
      else Qt.callLater(root.refreshFrameRate)
      // The video track landing is another retry trigger for an
      // armed autoplay whose earlier play the backend ignored.
      if (player.hasVideo && root._playOnLoad) root._startSelectedSource()
    }
    function onMediaStatusChanged() {
      if (player.mediaStatus === MM.MediaPlayer.EndOfMedia) {
        root._playOnLoad = false
        root.videoEnded = true
        root.playbackEnded()
        return
      }
      if (player.mediaStatus === MM.MediaPlayer.InvalidMedia) {
        // A transient InvalidMedia during a source swap (no error
        // attached) must not cancel a pending autoplay: the Loaded
        // edge that follows is the retry trigger. Genuine failures
        // carry an error and clear the request.
        if (player.error !== MM.MediaPlayer.NoError) root._playOnLoad = false
        return
      }
      // A switched-in source can report LoadedMedia or go straight to a
      // buffered state. Treat all three as ready; autoPlay alone was not
      // enough when that status edge was missed.
      if (root._playOnLoad && (player.mediaStatus === MM.MediaPlayer.LoadedMedia
          || player.mediaStatus === MM.MediaPlayer.BufferedMedia
          || player.mediaStatus === MM.MediaPlayer.BufferingMedia)) {
        // Keep the flag armed until the playhead actually moves (see
        // onPositionChanged). A play issued on BufferingMedia can be
        // ignored by the backend; if this cleared the flag the
        // following BufferedMedia edge would have nothing left to
        // retry with, which is the stuck-silent case.
        root._startSelectedSource()
      }
    }
    function onPlaybackStateChanged() {
      // Paused while an autoplay request is still armed (never
      // confirmed progressing): retry on this edge. The backend
      // ignored an earlier play, or fell back from a stalled start
      // at position 0. User pause paths clear _playOnLoad first
      // (togglePlayback, scrub), so this never fights the user.
      if (player.playbackState === MM.MediaPlayer.PausedState && root._playOnLoad)
        root._startSelectedSource()
    }
  }

  Item {
    id: frame
    anchors.fill: parent
    anchors.bottomMargin: root.controlsInset
    anchors.rightMargin: adjustDock.width
    clip: true

    onWidthChanged: root._reclampPan()
    onHeightChanged: root._reclampPan()

    // Clicking the picture is the player's own transport control; the wheel
    // is its zoom lane, anchored on the pointer. Both sit on the picture only,
    // so the bar and the adjustment dock keep their own gestures.
    TapHandler {
      enabled: root.hasVideo && !adjustDock.enabled
      acceptedButtons: Qt.LeftButton
      gesturePolicy: TapHandler.DragThreshold
      onTapped: root.togglePlayback()
    }

    // Once zoomed, the picture is a document: the hand moves it, and only a
    // click that never crossed the drag threshold is still a play/pause tap.
    VideoPanDrag {
      id: videoDrag
      enabled: root.videoZoomed && !adjustDock.enabled
      acceptedButtons: Qt.LeftButton
    }

    VideoPanDrag {
      id: middleVideoDrag
      enabled: root.videoZoomed
      acceptedButtons: Qt.MiddleButton
    }

    WheelHandler {
      id: videoWheel
      enabled: root.hasVideo
      acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
      onWheel: function(event) {
        const delta = event.angleDelta.y || event.angleDelta.x
        if (delta === 0) return
        const p = videoWheel.point.position
        root.zoomVideoAt(p.x, p.y, delta > 0 ? 1 : -1)
        event.accepted = true
      }
    }

    Loader {
      anchors.fill: parent
      // The blurred plate is a copy of the fitted frame, and it remains the
      // backdrop while the view is zoomed: the bars around a zoomed film keep
      // the same ground rather than exposing the bare window behind the layer.
      // VideoOutput's texture is sampled before its own turn, so the plate
      // carries the same rotation as the picture below. Its cover scale uses
      // the rotated box, which keeps every corner filled through the turn.
      active: root.canGrade && output.contentRect.width > 0
        && output.contentRect.height > 0
        && (output.contentRect.width < output.width - 1
          || output.contentRect.height < output.height - 1
          // A non-square picture turned 90 degrees leaves the same bare bars
          // even when it fills the frame unrotated. Without this term the
          // backdrop retired on the first turn and exposed the window behind
          // the picture.
          || (Math.abs(((root.videoRotationShown % 180) + 180) % 180) > 0.01
            && Math.abs(output.contentRect.width - output.contentRect.height) > 1))

      sourceComponent: Item {
        id: backdrop
        clip: true

        // Sample the fitted frame at low resolution. The foreground and
        // backdrop share one decoder, and only the backdrop texture is blurred.
        readonly property real sampleScale: Math.min(1, 256
          / Math.max(1, output.contentRect.width, output.contentRect.height))

        ShaderEffectSource {
          id: sample
          visible: false
          sourceItem: output
          sourceRect: output.contentRect
          width: Math.max(1, Math.round(sourceRect.width * backdrop.sampleScale))
          height: Math.max(1, Math.round(sourceRect.height * backdrop.sampleScale))
          textureSize: Qt.size(width, height)
        }

        MultiEffect {
          anchors.centerIn: parent
          source: sample
          width: sample.width
          height: sample.height
          rotation: root.videoRotationShown
          scale: Math.max(
            backdrop.width / Math.max(1,
              width * root.videoRotationCos + height * root.videoRotationSin),
            backdrop.height / Math.max(1,
              width * root.videoRotationSin + height * root.videoRotationCos))
          autoPaddingEnabled: false
          blurEnabled: true
          blurMax: 48
          blur: 1
        }

        Rectangle {
          anchors.fill: parent
          color: Ui.tint("background_0", 0.64)
        }
      }
    }

    // The video is scaled about its centre and offset by the pan. Explicit
    // x/y rather than anchors: an anchored item cannot be translated, and the
    // zoom is a render transform, so the source size stays the frame's size.
    MM.VideoOutput {
      id: output
      width: frame.width
      height: frame.height
      x: (frame.width - width) / 2 + root.videoPanX
      y: (frame.height - height) / 2 + root.videoPanY
      scale: root.videoZoom * root.videoRotationFit
      rotation: root.videoRotationShown
      transformOrigin: Item.Center
      fillMode: MM.VideoOutput.PreserveAspectFit
      // The turn is an item transform, not native orientation: Qt's
      // orientation property only accepts quarter turns and snaps between
      // them, while this has to share the photo stage's eased 500ms beat.
      // The fit above grows with the in-flight angle so no corner clips.
      endOfStreamPolicy: MM.VideoOutput.KeepLastFrame
      layer.enabled: root.canGrade && PhotoAdjust.active(root.grade)
      layer.effect: MultiEffect {
        autoPaddingEnabled: false
        brightness: root.grade.brightness
        contrast: root.grade.contrast
        saturation: root.grade.saturation
      }
    }

    Item {
      id: markupTransform
      x: output.x
      y: output.y
      width: output.width
      height: output.height
      scale: output.scale
      rotation: output.rotation
      opacity: 1 - root.trimReveal
      visible: root.hasVideo && opacity > 0 && (adjustDock.enabled || videoMarkup.hasStrokes)

      MediaPlayerAnnotations {
        id: videoMarkup
        docWidth: output.sourceRect.width
        docHeight: output.sourceRect.height
        centerX: output.contentRect.x + output.contentRect.width / 2
        centerY: output.contentRect.y + output.contentRect.height / 2
        viewScale: docWidth > 0 ? output.contentRect.width / docWidth : 1
        interactive: adjustDock.enabled && !root.trimOpen
        tool: root.markupTool
        ink: root.markupInk
        penWidth: root.markupWidth
        fontSize: root.markupFontSize
        onZoomStepped: function(direction, x, y) {
          const point = markupTransform.mapToItem(frame, x, y)
          root.zoomVideoAt(point.x, point.y, direction)
        }
      }
    }

    // The cover's own ghost fills the stage behind an audio track: the same
    // art, cropped and blurred low enough to stay a ground, then dimmed so the
    // centered title block keeps its contrast. A file without a picture never
    // builds the layer and keeps the plain canvas.
    Item {
      id: audioBackdrop

      anchors.fill: parent
      visible: root.audioOnly

      Image {
        id: audioBackdropImage

        anchors.fill: parent
        source: root.artworkUrl
        fillMode: Image.PreserveAspectCrop
        asynchronous: true
        cache: false
        sourceSize.width: 420
        sourceSize.height: 420
        opacity: status === Image.Ready ? 0.64 : 0
        layer.enabled: root.audioOnly && status === Image.Ready && GraphicsInfo.api !== GraphicsInfo.Software
        // The soft backdrop only needs a small render target, even on a large display.
        readonly property real textureScale: Math.min(1, 640 / Math.max(1, width, height))
        layer.textureSize: Qt.size(Math.max(1, Math.ceil(width * textureScale)),
          Math.max(1, Math.ceil(height * textureScale)))
        layer.smooth: true
        layer.effect: MultiEffect {
          blurEnabled: true
          blurMax: 48
          blur: 1
          saturation: 0.72
          brightness: -0.06
        }
      }

      Rectangle {
        anchors.fill: parent
        visible: audioBackdropImage.status === Image.Ready
        color: Ui.tint("background_0", 0.52)
      }
    }

    // An audio-only container has no frame to show. It still has a player, a
    // transport and a level, so the stage says what it is instead of claiming
    // to be loading forever. Embedded lyrics turn the stage into a two-column
    // player view: artwork and metadata stay left, the tag text reads right.
    Item {
      id: audioStage

      anchors.centerIn: parent
      visible: root.audioOnly
      readonly property bool hasLyrics: root.hasLyrics
      // This is a presentation surface, not the island card: every measure
      // follows the frame the viewer was given, so a fullscreen audio track
      // spends its canvas on the artwork and the words instead of leaving most
      // of it empty. The caps keep the column readable on very large outputs.
      readonly property real contentWidth: Math.max(0, Math.min(frame.width - 48, 2000))
      readonly property real contentHeight: Math.max(0, Math.min(frame.height - 48, 1000))
      // The left column is bounded by the height it can use AND by the width
      // the frame actually has: a tall, narrow window may leave a 946px-tall
      // stage only 512px wide, where a height-only 643px column would push the
      // artwork and the lyrics off the edge.
      readonly property real leftWidth: hasLyrics
        ? Math.min(680, contentWidth * 0.56, Math.max(300, contentHeight * 0.68)) : width
      readonly property real artSize: Math.max(0, Math.min(hasLyrics ? leftWidth : width - 24,
        contentHeight * 0.68, 620))
      readonly property real gap: hasLyrics ? Math.round(width * 0.04) : 0
      readonly property real titlePx: Range.clamp(Math.round(contentHeight * 0.044), 17, 44)
      readonly property real artistPx: Math.round(titlePx * 0.6)
      readonly property real lyricPx: Range.clamp(Math.round(contentHeight * 0.04), 17, 42)
      readonly property real lyricRowHeight: Math.round(lyricPx * 1.32)
      width: hasLyrics ? contentWidth
        : Math.min(contentWidth,
          Math.max(320, Math.min(contentHeight * 0.68, 620) + 32))
      height: hasLyrics ? contentHeight : audioMeta.implicitHeight

      Row {
        id: audioRow

        anchors.centerIn: parent
        width: parent.width
        height: parent.height
        spacing: audioStage.gap

        Column {
          id: audioMeta

          width: audioStage.leftWidth
          anchors.verticalCenter: parent.verticalCenter
          spacing: Math.max(8, Math.round(audioStage.titlePx * 0.34))

          Item {
            width: audioStage.artSize
            height: width
            anchors.horizontalCenter: parent.horizontalCenter

            Rectangle {
              anchors.fill: parent
              radius: RoundingPolicy.radius
              color: Ui.tint("foreground_0", 0.06)
            }

            Image {
              id: artwork

              anchors.fill: parent
              anchors.margins: 1
              source: root.artworkUrl
              visible: status === Image.Ready
              fillMode: Image.PreserveAspectCrop
              asynchronous: true
              cache: false
              sourceSize.width: 768
              sourceSize.height: 768
              mipmap: true
            }

            Icon {
              anchors.centerIn: parent
              visible: artwork.status !== Image.Ready
              name: "music"
              colorKey: "foreground_1"
              size: Math.round(audioStage.artSize * 0.22)
              opacity: 0.5
            }
          }

          Text {
            width: audioStage.artSize
            anchors.horizontalCenter: parent.horizontalCenter
            visible: root.trackTitle !== ""
            text: root.trackTitle
            color: Ui.tint("foreground_0", 0.82)
            font.family: Ui.fontFamily
            font.pixelSize: audioStage.titlePx
            horizontalAlignment: Text.AlignHCenter
            elide: Text.ElideRight
          }

          Text {
            width: audioStage.artSize
            anchors.horizontalCenter: parent.horizontalCenter
            visible: root.trackArtist !== ""
            text: root.trackArtist
            color: Ui.tint("foreground_0", 0.5)
            font.family: Ui.fontFamily
            font.pixelSize: audioStage.artistPx
            horizontalAlignment: Text.AlignHCenter
            elide: Text.ElideRight
          }
        }

        Item {
          id: lyricsColumn
          visible: audioStage.hasLyrics
          width: Math.max(0, audioStage.width - audioMeta.width - audioRow.spacing)
          height: audioStage.height
          readonly property real edgeBand: Math.min(0.4, (height - audioStage.artSize)
            / Math.max(1, height * 2) + 0.1)

          ListView {
            id: lyricsView

            anchors.fill: parent
            clip: true
            model: root.lyricsLines
            interactive: !root.lyricsSynced
            acceptedButtons: Qt.LeftButton
            boundsBehavior: Flickable.StopAtBounds
            spacing: Math.round(audioStage.lyricPx * 0.55)
            // Timed cues can reach the centre. Plain text has enough space
            // to bring its first and last lines clear of the blur bands.
            header: Item {
              width: lyricsView.width
              height: root.lyricsSynced
                ? Math.max(0, Math.round((lyricsView.height - audioStage.lyricRowHeight) / 2))
                : Math.round(lyricsView.height * lyricsColumn.edgeBand)
            }
            footer: Item {
              width: lyricsView.width
              height: root.lyricsSynced
                ? Math.max(0, Math.round((lyricsView.height - audioStage.lyricRowHeight) / 2))
                : Math.round(lyricsView.height * lyricsColumn.edgeBand)
            }
            onCountChanged: if (root.lyricsSynced) Qt.callLater(root._followLyrics)
            onHeightChanged: if (root.lyricsSynced) Qt.callLater(root._followLyrics)
            onWidthChanged: if (root.lyricsSynced) Qt.callLater(root._followLyrics)

            delegate: Text {
              required property var modelData
              required property int index

              readonly property bool current: root.lyricsSynced && index === root.lyricsIndex
              width: lyricsView.width
              text: modelData.x
              textFormat: Text.PlainText
              wrapMode: Text.Wrap
              horizontalAlignment: Text.AlignHCenter
              color: current ? Ui.solid("accent")
                : Ui.tint("foreground_1", root.lyricsSynced ? 0.4 : 0.72)
              font.family: Ui.fontFamily
              font.pixelSize: audioStage.lyricPx
              font.bold: true
              opacity: current && !root.playing ? 0.55 : 1
              Behavior on opacity {
                enabled: MotionPolicy.enabled
                NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
              }
              lineHeight: 1.32
              // Every row is shaped at the cue size and the quiet ones are
              // only scaled down, so a cue change never re-wraps or re-measures
              // the transcript: the travel runs on the scene graph.
              scale: root.lyricsSynced && !current ? Ui.fontXs / Ui.fontL : 1

              Behavior on scale {
                enabled: MotionPolicy.enabled
                NumberAnimation { duration: MotionPolicy.scaled(320); easing.type: Easing.InOutCubic }
              }
              Behavior on color {
                enabled: MotionPolicy.enabled
                ColorAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
              }
            }

            add: Transition {
              enabled: false
            }
            remove: Transition {
              enabled: false
            }

            NumberAnimation {
              id: lyricsScroll
              target: lyricsView
              property: "contentY"
              duration: Ui.normalMs
              easing.type: Easing.OutCubic
            }
          }

          LyricsEdgeEffect {
            anchors.fill: parent
            visible: lyricsColumn.visible && supported
            sourceItem: lyricsView
            blurTop: lyricsColumn.edgeBand
            blurBottom: 1 - lyricsColumn.edgeBand
          }
        }
      }
    }

    Text {
      anchors.centerIn: parent
      width: Math.max(0, parent.width - 32)
      horizontalAlignment: Text.AlignHCenter
      wrapMode: Text.Wrap
      visible: !root.ready
      color: Ui.solid("foreground_0")
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontM
      text: player.error !== MM.MediaPlayer.NoError ? player.errorString
        : player.mediaStatus === MM.MediaPlayer.InvalidMedia ? "Could not load media"
        : player.mediaStatus === MM.MediaPlayer.LoadedMedia ? "No playable track"
        : "Loading…"
    }

    Rectangle {
      anchors.fill: parent
      z: 10
      visible: opacity > 0
      color: "#000000"
      opacity: root.hasVideo && root.videoEnded ? 0.48 : 0
      Behavior on opacity {
        enabled: MotionPolicy.enabled
        Glide {}
      }
    }
  }

  Rectangle {
    id: adjustDock
    parent: root.adjustmentDockHost
    anchors.top: parent.top
    anchors.bottom: parent.bottom
    anchors.bottomMargin: controls.height * root.controlsReveal
    anchors.right: parent.right
    width: enabled ? root.adjustmentDockFullWidth : 0
    enabled: root.adjustmentsOpen && root.canAdjust && root.chromeAllowed
    visible: width > 0
    clip: true
    z: 5
    color: Ui.solid("background_1")
    Behavior on width {
      enabled: MotionPolicy.enabled
      Glide {}
    }

    Flickable {
      anchors.fill: parent
      anchors.topMargin: root.adjustmentTopInset
      contentWidth: root.adjustmentDockFullWidth
      contentHeight: adjustmentContent.implicitHeight + 32
      boundsBehavior: Flickable.StopAtBounds
      flickableDirection: Flickable.VerticalFlick
      clip: true

      Column {
        id: adjustmentContent
        width: root.adjustmentDockFullWidth - 2 * x
        x: 14
        y: 16
        spacing: 10

        Repeater {
          model: root.canGrade ? PhotoAdjust.SLIDERS : []
          delegate: SliderRow {
            required property var modelData
            width: adjustmentContent.width
            label: modelData.label
            from: modelData.min
            to: modelData.max
            step: modelData.step
            bipolar: true
            displayScale: 100
            displaySuffix: "%"
            signedDisplay: true
            value: root.grade[modelData.key]
            onMoved: value => root.setGrade(modelData.key, value)
          }
        }

        Rectangle {
          width: parent.width
          height: 1
          visible: root.canGrade
          color: Ui.tint("foreground_0", 0.15)
        }

        Grid {
          id: markupGrid

          width: parent.width
          columns: 4
          spacing: 6
          Repeater {
            model: root.markupTools
            delegate: IconButton {
              required property string modelData
              name: Catalog.TOOL_META[modelData].icon
              Accessible.name: Catalog.TOOL_META[modelData].label
              slotSize: 44
              iconSize: 23
              width: (markupGrid.width - (markupGrid.columns - 1) * markupGrid.spacing)
                / markupGrid.columns
              flat: true
              takesFocus: false
              bright: videoMarkup.tool === modelData
              enabled: modelData !== "eraser" || videoMarkup.hasInk
              onClicked: {
                if (videoMarkup.textActive) videoMarkup._finishText(true)
                root.markupTool = modelData
                root.saveMarkupPreferences()
              }
            }
          }
        }

        SliderRow {
          width: adjustmentContent.width
          Accessible.name: root.markupTool === "text" ? "Text size" : "Brush size"
          from: root.markupTool === "text" ? 10 : 1
          to: root.markupTool === "text" ? 120 : 36
          step: 1
          resetValue: root.markupTool === "text" ? 28 : 4
          value: root.markupTool === "text" ? root.markupFontSize : root.markupWidth
          displaySuffix: " px"
          onMoved: value => {
            if (root.markupTool === "text") root.markupFontSize = value
            else root.markupWidth = value
          }
        }

        Row {
          anchors.horizontalCenter: parent.horizontalCenter
          spacing: 5
          Repeater {
            model: root.markupPalette
            delegate: Rectangle {
              required property string modelData
              width: 24
              height: 24
              radius: RoundingPolicy.radius
              color: modelData
              border.width: root.markupInk === modelData ? 2 : 1
              border.color: root.markupInk === modelData
                ? Ui.solid("accent") : Ui.tint("foreground_0", 0.30)
              Accessible.role: Accessible.Button
              Accessible.name: Catalog.colorName(modelData)
              TapHandler {
                onTapped: {
                  root.markupInk = parent.modelData
                  root.saveMarkupPreferences()
                }
              }
            }
          }
        }

        Button {
          width: adjustmentContent.width
          label: "Clear"
          variant: "primary"
          accentColor: Ui.solid("red")
          icon: Icons.url("clear", "background_0")
          takesFocus: false
          enabled: videoMarkup.hasStrokes || videoMarkup.preview !== null || videoMarkup.textActive
          onClicked: videoMarkup.clear()
        }
      }
    }
  }

  // The hover target that brings the bar back is the bar's own footprint, not
  // a fixed strip at the window edge: a shorter target leaves the lower half
  // of the hidden controls a dead zone, so the pointer must drift below where
  // the UI appears before it shows.
  Item {
    anchors.left: parent.left
    anchors.right: parent.right
    anchors.bottom: parent.bottom
    height: root.transportHoverHeight
    HoverHandler { id: bottomHover }
  }

  Rectangle {
    id: controls
    anchors.left: parent.left
    anchors.right: parent.right
    y: root.height - height * root.controlsReveal
    height: controlLayout.implicitHeight
      + controlLayout.anchors.topMargin + controlLayout.anchors.bottomMargin
      + trimHost.height
    visible: root.controlsReveal > 0
    enabled: root.controlsShown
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

        SeekBar {
          id: seek
          anchors.fill: parent
          position: player.position
          duration: player.duration
          bufferProgress: player.bufferProgress
          trimReveal: root.trimReveal
          trimStart: root.trimStart
          trimEnd: root.rangeEnd
          waitingForFrame: root.hasVideo && !player.playing && decodePriority.running
          opacity: root.canSeek ? 1 : Ui.disabledOpacity
          interactive: root.canSeek && !root.trimOpen
          onSeekRequested: position => root.seekTo(position)
          onPressedChanged: {
            if (pressed) root._beginScrub()
            else {
              root._endScrub()
              Qt.callLater(root._resumeTimelineIfIdle)
            }
          }

          WheelHandler {
            enabled: seek.interactive
            acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
            onWheel: function(event) {
              const delta = event.angleDelta.y || event.angleDelta.x
              if (delta !== 0) root.seekBy(5000 * delta / 120)
            }
          }
        }

        TrimBar {
          id: trimBar
          anchors.fill: parent
          visible: root.trimReveal > 0
          opacity: root.trimReveal * (root.canSeek ? 1 : Ui.disabledOpacity)
          duration: Math.max(1, player.duration)
          startValue: root.trimStart
          endValue: root.rangeEnd
          position: player.position
          interactive: root.canSeek && root.trimOpen
          onStartRequested: value => root.trimStart = Math.round(value)
          onEndRequested: value => root.trimEnd = Math.round(value)
          onSeekRequested: value => root.seekTo(value)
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
          enabled: root.source.toString() !== "" && player.error === MM.MediaPlayer.NoError
            && player.mediaStatus !== MM.MediaPlayer.InvalidMedia
          onClicked: root.togglePlayback()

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
            const total = Number.isFinite(player.duration) && player.duration > 0
              ? player.duration : 0
            const current = Math.max(0, Math.min(total,
              seek.busy ? seek.shownRatio * total : player.position))
            return (root.showRemaining ? "-" + root.clock(total - current) : root.clock(current))
              + " / " + root.clock(total)
          }
          font.features: ({ "tnum": 1 })
          Accessible.role: Accessible.Button
          Accessible.name: root.showRemaining
            ? "Show elapsed playback time" : "Show remaining playback time"

          HoverHandler { cursorShape: Qt.PointingHandCursor }
          TapHandler {
            acceptedButtons: Qt.LeftButton
            onTapped: root.toggleTimeDisplay()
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
          onClicked: root.cycleSpeed(1)

          // The rate flip is the shared text slidefade, held to a pure
          // crossfade: the glyph is one line in a row, so vertical travel
          // would read as the row itself moving.
          SlideSwap {
            id: speedLabel
            anchors.centerIn: parent
            text: player.playbackRate + "×"
            color: Math.abs(player.playbackRate - 1) > 0.001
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
            onTapped: root.cycleSpeed(-1)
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
          onClicked: root.trimOpen = !root.trimOpen
        }

        IconButton {
          name: "rotate-cw"
          Accessible.name: "Rotate video clockwise; right-click rotates counter-clockwise"
          slotSize: 32
          flat: true
          takesFocus: false
          visible: root.hasVideo
          enabled: root.hasVideo && !root.trimOpen
          colorKey: root.videoViewModified ? "accent" : "foreground_0"
          onClicked: root.rotateVideo(1)

          TapHandler {
            enabled: !root.trimOpen
            acceptedButtons: Qt.RightButton
            onTapped: root.rotateVideo(-1)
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
            name: root.volumeBand !== "" && !DeviceIcons.silentFor(root.volume, audio.muted)
              ? "volume-max-band" : DeviceIcons.volumeIconFor(Math.min(1, root.volume), audio.muted)
            dimTiers: DeviceIcons.volumeDimTiersFor(Math.min(1, root.volume), audio.muted)
            accentKey: DeviceIcons.silentFor(root.volume, audio.muted) ? "red" : root.volumeBand
            Accessible.name: audio.muted ? "Unmute" : "Mute"
            slotSize: 28
            flat: true
            takesFocus: false
            enabled: player.hasAudio
            onClicked: audio.muted = !audio.muted
          }

          PlaybackVolumeSlider {
            id: volumeBar
            Layout.preferredWidth: 120
            Layout.alignment: Qt.AlignVCenter
            enabled: player.hasAudio
            mutedFill: audio.muted
            value: root.volume
            to: root.maxVolume
            stepSize: root.volumeStep
            onMoved: value => root.setVolume(value)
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
            onClicked: root.resetTrim()
          }

          Button {
            id: trimSave
            label: root.trimJob === null ? "Save clip" : "Saving clip…"
            icon: Icons.url("save", trimSave.enabled ? "background_0" : "foreground_0")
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
            onClicked: root.trimRequested(root.trimStart, root.rangeEnd)
          }
        }
      }
    }
  }

  Item {
    id: transportOverlays
    // Keep popovers over the raised dock, with placement and clipping
    // following the player while its viewport moves.
    parent: root.adjustmentDockHost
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
      && seek.interactive && !seek.busy && root.controlsShown && seekSlot.reveal > 0.9)
      || root._probeHover)
    z: 20
    milliseconds: root._probeHover ? root.previewTime(root._probeHoverMs)
      : root.previewTime(seek.hoverRatio * player.duration)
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
    visible: held && root.hasVideo && root.controlsShown
    z: 20
    milliseconds: root.previewTime(trimBar.dragging === "start" ? root.trimStart
      : trimBar.dragging === "end" ? root.rangeEnd : player.position)
    requested: trimPreview.held
    debounceMs: 0
  }

  ToolTip {
    anchorItem: volumeIcon
    side: "top"
    open: root.controlsShown && player.hasAudio && volumeHover.hovered
    text: audio.muted ? "Muted · " + Format.percent(root.volume) : Format.percent(root.volume)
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
        root._noteTimelinePreviewRequested()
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

  component VideoPanDrag: DragHandler {
    id: pan
    target: null
    cursorShape: Qt.ClosedHandCursor
    property real startPanX: 0
    property real startPanY: 0

    onActiveChanged: {
      if (!pan.active) return
      pan.startPanX = root.videoPanX
      pan.startPanY = root.videoPanY
    }
    onTranslationChanged: {
      if (!pan.active) return
      const lx = root._panLimit(root._contentWidth(), frame.width)
      const ly = root._panLimit(root._contentHeight(), frame.height)
      root.videoPanX = Range.clamp(pan.startPanX + pan.translation.x, -lx, lx)
      root.videoPanY = Range.clamp(pan.startPanY + pan.translation.y, -ly, ly)
    }
  }

  component VideoLabel: Text {
    color: Ui.solid("foreground_0")
    font.family: Ui.fontFamily
    font.pixelSize: Ui.fontM
  }

  // Compact track-only volume control, in the same idiom as SliderRow: a
  // press is a jump the fill glides after, and past the drag threshold the
  // pointer owns the value and the fill follows directly.
  component PlaybackVolumeSlider: Item {
    id: slider

    property real value: 0
    property real from: 0
    property real to: 1
    property real stepSize: 0.05
    property bool mutedFill: false
    property bool dragging: false
    property real pressX: 0
    property real ratio: slider.to > slider.from
      ? Range.clamp01((slider.value - slider.from) / (slider.to - slider.from)) : 0
    // The fill's own value. Mute is a level change too, so it travels with
    // the same tween as a click on the track instead of the bar vanishing.
    property real shownRatio: slider.mutedFill ? 0 : slider.ratio
    // The fill is a track-relative spectrum: unity is the midpoint, the
    // yellow band starts at 101%, and red starts at 151%. The gradient runs
    // across the whole width at full value but is clipped to the fill, so its
    // stop positions are expressed in fill-relative units.
    readonly property real fillRatio: Math.max(0.0001, slider.shownRatio)
    readonly property bool yellowBand: slider.shownRatio >= 0.505
    readonly property bool redBand: slider.shownRatio >= 0.755
    readonly property bool pressed: ma.pressed

    signal moved(real value)

    implicitWidth: 120
    implicitHeight: 20
    opacity: slider.enabled ? 1 : Ui.disabledOpacity

    Behavior on shownRatio {
      enabled: !slider.dragging && slider.enabled && MotionPolicy.enabled
      Glide { ms: Ui.fastMs }
    }

    function _rounded(v) {
      const step = slider.stepSize > 0 ? slider.stepSize : 0.05
      return Range.clamp(Math.round(v / step) * step,
        Math.min(slider.from, slider.to), Math.max(slider.from, slider.to))
    }

    function _setAt(x) {
      if (!slider.enabled || slider.width <= 0) return
      const r = Range.clamp01(x / slider.width)
      const next = slider._rounded(slider.from + r * (slider.to - slider.from))
      if (next !== slider.value) slider.moved(next)
    }

    Rectangle {
      id: track

      anchors.left: parent.left
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      height: 6
      radius: RoundingPolicy.radius
      color: Ui.solid("background_2")

      Rectangle {
        width: slider.shownRatio * parent.width
        height: parent.height
        radius: parent.radius
        gradient: Gradient {
          orientation: Gradient.Horizontal
          GradientStop { position: 0; color: Ui.solid("accent") }
          GradientStop { position: Math.min(1, 0.505 / slider.fillRatio); color: Ui.solid("accent") }
          GradientStop {
            position: slider.yellowBand ? Math.min(1, 0.505 / slider.fillRatio + 0.0001) : 1
            color: slider.yellowBand ? Ui.solid("yellow") : Ui.solid("accent")
          }
          GradientStop {
            position: slider.yellowBand ? Math.min(1, 0.755 / slider.fillRatio) : 1
            color: slider.yellowBand ? Ui.solid("yellow") : Ui.solid("accent")
          }
          GradientStop {
            position: slider.redBand ? Math.min(1, 0.755 / slider.fillRatio + 0.0001) : 1
            color: slider.redBand ? Ui.solid("red")
              : slider.yellowBand ? Ui.solid("yellow") : Ui.solid("accent")
          }
          GradientStop {
            position: 1
            color: slider.redBand ? Ui.solid("red")
              : slider.yellowBand ? Ui.solid("yellow") : Ui.solid("accent")
          }
        }
      }

      // Unity mark: above 100% the slider is a boost lane, and the tick is
      // what makes the extra range legible at a glance.
      Rectangle {
        visible: slider.to > 1
        x: parent.width * (1 - slider.from) / (slider.to - slider.from) - width / 2
        y: -2
        width: 2
        height: parent.height + 4
        radius: 1
        color: Ui.tint("foreground_0", 0.55)
      }

      // The red threshold is the same 151% that turns the icon's waves red.
      // Stating it on the track means the color change has a visible edge to
      // cross, not just a hue that appears somewhere in the upper range.
      Rectangle {
        visible: slider.to > 1.51
        x: parent.width * (1.51 - slider.from) / (slider.to - slider.from) - width / 2
        y: -2
        width: 2
        height: parent.height + 4
        radius: 1
        color: Ui.solid("red")
      }
    }

    MouseArea {
      id: ma

      anchors.fill: parent
      enabled: slider.enabled
      hoverEnabled: true
      acceptedButtons: Qt.LeftButton
      cursorShape: slider.enabled ? Qt.PointingHandCursor : Qt.ArrowCursor

      onPressed: function(mouse) {
        if (mouse.button !== Qt.LeftButton) return
        slider.dragging = false
        slider.pressX = mouse.x
        slider._setAt(mouse.x)
      }
      onPositionChanged: function(mouse) {
        if (!(mouse.buttons & Qt.LeftButton)) return
        if (!slider.dragging && Math.abs(mouse.x - slider.pressX) > 6)
          slider.dragging = true
        if (slider.dragging) slider._setAt(mouse.x)
      }
      onReleased: function(mouse) {
        if (mouse.button === Qt.LeftButton && slider.dragging) slider._setAt(mouse.x)
        slider.dragging = false
      }
      onCanceled: slider.dragging = false
    }

    WheelHandler {
      enabled: slider.enabled
      acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
      onWheel: function(event) {
        if (event.angleDelta.y === 0) return
        slider.moved(slider._rounded(slider.value
          + (event.angleDelta.y > 0 ? slider.stepSize : -slider.stepSize)))
      }
    }

    Accessible.role: Accessible.Slider
    Accessible.name: "Volume"
    Accessible.description: Format.percent(slider.value)
  }

  // The trim lane. A click anywhere on the track is a seek; the range only
  // changes when one of the two anchors is held. Scrolling over an anchor
  // nudges it by a small step, which is the keyboard-less fine adjustment.
  component TrimBar: Item {
    id: bar

    property real duration: 1
    property real startValue: 0
    property real endValue: 0
    property real position: 0
    property bool interactive: true
    readonly property real handleWidth: 9
    readonly property real startX: bar._ratio(bar.startValue) * bar.width
    readonly property real endX: bar._ratio(bar.endValue) * bar.width
    readonly property real playX: bar._ratio(bar.position) * bar.width
    // Where the held point is, for the preview box above the bar.
    readonly property real activeX: bar.dragging === "start" ? bar.startX
      : bar.dragging === "end" ? bar.endX
      : bar.dragging === "play" ? bar.playX : bar.startX
    property string dragging: ""
    property real hoverX: 0

    signal startRequested(real value)
    signal endRequested(real value)
    signal seekRequested(real value)

    implicitHeight: 24
    opacity: bar.interactive ? 1 : Ui.disabledOpacity
    Accessible.role: Accessible.Slider
    Accessible.name: "Trim range"

    function _ratio(value) {
      return Range.clamp01(bar.duration > 0 ? value / bar.duration : 0)
    }

    function _valueAt(x) {
      return Range.clamp01(x / Math.max(1, bar.width)) * bar.duration
    }

    // The anchors are the trim targets. Twelve pixels is a generous hand
    // target on a 9px handle without turning the whole track into one. The
    // playhead is a third, narrower grab: it scrubs, and only when no anchor
    // is closer, so a trim handle parked at the playhead keeps its own grab.
    function _anchorAt(x) {
      const ds = Math.abs(x - bar.startX)
      const de = Math.abs(x - bar.endX)
      if (ds <= 12 && ds <= de) return "start"
      if (de <= 12) return "end"
      if (Math.abs(x - bar.playX) <= 12) return "play"
      return ""
    }

    // Anchors, painted over the track's ends. The start anchor is green and
    // the finish anchor red, so which edge is which stays legible at a glance;
    // both corners follow the shell's global rounding setting.
    Rectangle {
      x: Range.clamp(bar.startX - width / 2, 0, bar.width - width)
      y: (bar.height - height) / 2
      width: bar.handleWidth
      height: 20
      radius: RoundingPolicy.radius
      color: Ui.solid("green")
    }

    Rectangle {
      x: Range.clamp(bar.endX - width / 2, 0, bar.width - width)
      y: (bar.height - height) / 2
      width: bar.handleWidth
      height: 20
      radius: RoundingPolicy.radius
      color: Ui.solid("red")
    }

    MouseArea {
      id: ma

      anchors.fill: parent
      enabled: bar.interactive
      hoverEnabled: true
      acceptedButtons: Qt.LeftButton
      cursorShape: bar.interactive ? Qt.PointingHandCursor : Qt.ArrowCursor

      onPressed: function(mouse) {
        if (mouse.button !== Qt.LeftButton) return
        bar.dragging = bar._anchorAt(mouse.x)
        // A press on the playhead takes the hand, and a press anywhere else
        // is the old click-to-seek. Both commit the same value; only the
        // drag that follows differs.
        if (bar.dragging !== "start" && bar.dragging !== "end")
          bar.seekRequested(bar._valueAt(mouse.x))
      }
      onPositionChanged: function(mouse) {
        bar.hoverX = mouse.x
        if (bar.dragging === "") return
        const value = bar._valueAt(mouse.x)
        if (bar.dragging === "play")
          bar.seekRequested(value)
        else if (bar.dragging === "start")
          bar.startRequested(Math.min(bar.endValue - 1, Math.max(0, value)))
        else
          bar.endRequested(Math.max(bar.startValue + 1,
            Math.min(bar.duration, value)))
      }
      onReleased: bar.dragging = ""
      onCanceled: bar.dragging = ""
    }

    WheelHandler {
      id: trimWheel
      enabled: bar.interactive
      acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
      onWheel: function(event) {
        const delta = event.angleDelta.y || event.angleDelta.x
        if (delta === 0) return
        const anchor = bar._anchorAt(trimWheel.point.position.x)
        const step = 100 * (delta > 0 ? 1 : -1)
        if (anchor === "start")
          bar.startRequested(Range.clamp(bar.startValue + step, 0, bar.endValue - 1))
        else if (anchor === "end")
          bar.endRequested(Range.clamp(bar.endValue + step,
            bar.startValue + 1, bar.duration))
        else
          root.seekBy(5000 * delta / 120)
        event.accepted = true
      }
    }
  }

  // The pointer owns the playhead during a drag. A paused seek flushes the
  // decoder, so let its frame land before sending the latest held position.
  // Release still commits the exact position immediately.
  component SeekBar: Item {
    id: bar

    property real position: 0
    property real duration: 1
    property real bufferProgress: 0
    property real trimReveal: 0
    property real trimStart: 0
    property real trimEnd: 0
    property bool interactive: true
    property bool waitingForFrame: false
    readonly property real progress: bar.duration > 0
      ? Range.clamp01(bar.position / bar.duration) : 0
    readonly property real shownRatio: bar.pressed || bar.settling ? bar.requestedRatio : bar.progress
    // Qt exposes a fill fraction, not a buffered time range. Treat the filled
    // part as extending from the playhead to the end; for a local file the
    // backend reports 1, which is exactly the YouTube-style filled remainder.
    readonly property real bufferedRatio: {
      const filled = Number.isFinite(bar.bufferProgress) ? Range.clamp01(bar.bufferProgress) : 0
      return Math.min(1, bar.shownRatio + (1 - bar.shownRatio) * filled)
    }
    property real requestedRatio: 0
    property int lastSeekPosition: -1
    property real hoverX: 0
    property bool settling: false
    readonly property bool pressed: ma.pressed
    readonly property bool hovered: ma.containsMouse && bar.interactive
    // A bar that slides up under a resting pointer is hovered before the
    // pointer moves, so a preview keyed on hover alone flashes a frame during
    // the reveal. The preview waits for a real motion event once the controls
    // are fully open.
    property bool pointerMoved: false
    readonly property bool busy: bar.pressed || bar.settling
    readonly property real hoverRatio: bar.ratioAt(bar.hoverX)

    signal seekRequested(real position)

    implicitHeight: 30
    opacity: bar.interactive ? 1 : Ui.disabledOpacity

    onInteractiveChanged: {
      if (bar.interactive) return
      bar.pointerMoved = false
      scrubTick.stop()
    }

    onWaitingForFrameChanged: {
      if (!bar.waitingForFrame && bar.pressed && bar.interactive && !scrubTick.running
          && Math.round(bar.requestedRatio * bar.duration) !== bar.lastSeekPosition)
        scrubTick.start()
    }

    Connections {
      target: root
      function onControlsRevealChanged() {
        if (root.controlsReveal < 0.999) bar.pointerMoved = false
      }
      function onSourceChanged() {
        scrubTick.stop()
        seekSettle.stop()
        bar.settling = false
      }
    }

    function ratioAt(x) {
      return Range.clamp01(bar.width > 0 ? x / bar.width : 0)
    }

    function _seekLatest() {
      const target = Math.round(bar.requestedRatio * bar.duration)
      if (target === bar.lastSeekPosition) return
      bar.lastSeekPosition = target
      bar.seekRequested(target)
    }

    function _commit(ratio) {
      scrubTick.stop()
      bar.requestedRatio = ratio
      bar.settling = Math.abs(bar.position - ratio * bar.duration) > 1
      if (bar.settling) seekSettle.restart()
      bar._seekLatest()
    }

    onProgressChanged: {
      if (!bar.settling || Math.abs(bar.position - bar.requestedRatio * bar.duration) > 1) return
      bar.settling = false
      seekSettle.stop()
    }
    onDurationChanged: {
      seekSettle.stop()
      bar.settling = false
    }

    Timer {
      id: seekSettle
      interval: 150
      onTriggered: bar.settling = false
    }

    Timer {
      id: scrubTick
      interval: 32
      onTriggered: if (bar.pressed && bar.interactive && !bar.waitingForFrame) bar._seekLatest()
    }

    Rectangle {
      id: track

      anchors.left: parent.left
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      height: 10
      radius: RoundingPolicy.radius
      color: Ui.solid("background_2")

      // The buffered remainder sits a step above the empty track, under the
      // played accent, so the lane reads like a video site's three tones.
      Rectangle {
        visible: bar.duration > 0 && bar.bufferedRatio > bar.shownRatio + 0.0005
        x: bar.shownRatio * parent.width
        width: Math.max(0, bar.bufferedRatio - bar.shownRatio) * parent.width
        height: parent.height
        radius: parent.radius
        color: Ui.solid("background_3")
      }

      Rectangle {
        readonly property real startRatio: bar.trimReveal * Range.clamp01(bar.trimStart / Math.max(1, bar.duration))
        readonly property real endRatio: (1 - bar.trimReveal) * bar.shownRatio
          + bar.trimReveal * Range.clamp01(bar.trimEnd / Math.max(1, bar.duration))
        x: startRatio * parent.width
        width: Math.max(0, endRatio - startRatio) * parent.width
        height: parent.height
        radius: parent.radius
        color: Ui.solid("accent")
      }

      // The playhead is the equalizer band's terminator turned upright: a
      // simple 2px line at the value edge, brighter than the fill, so the
      // exact second is legible without a thumb this bar never had.
      Rectangle {
        width: 2
        height: parent.height + 10
        y: (parent.height - height) / 2
        x: Range.clamp(bar.shownRatio * parent.width - width / 2, 0, parent.width - width)
        radius: 1
        color: Ui.solid("foreground_0")
      }
    }

    MouseArea {
      id: ma

      anchors.fill: parent
      enabled: bar.interactive
      hoverEnabled: true
      acceptedButtons: Qt.LeftButton
      cursorShape: bar.interactive ? Qt.PointingHandCursor : Qt.ArrowCursor

      // A bar that slides under a resting pointer has no move event to seed
      // the preview; the entry point is the pointer's own position.
      onEntered: bar.hoverX = ma.mouseX
      onContainsMouseChanged: {
        if (ma.containsMouse)
          root._warmTimelinePreview(root.previewTime(bar.ratioAt(ma.mouseX) * player.duration))
      }
      onExited: bar.pointerMoved = false
      onPressed: function(mouse) {
        bar.requestedRatio = bar.ratioAt(mouse.x)
        bar.settling = false
        seekSettle.stop()
        bar.lastSeekPosition = -1
        bar._seekLatest()
      }
      onPositionChanged: function(mouse) {
        bar.hoverX = mouse.x
        if (root.controlsReveal >= 0.999) bar.pointerMoved = true
        if (!(mouse.buttons & Qt.LeftButton)) return
        bar.requestedRatio = bar.ratioAt(mouse.x)
        if (!bar.waitingForFrame && !scrubTick.running) scrubTick.start()
      }
      onReleased: mouse => bar._commit(bar.ratioAt(mouse.x))
      onCanceled: scrubTick.stop()
    }

    Accessible.role: Accessible.Slider
    Accessible.name: "Playback position"
  }
}
