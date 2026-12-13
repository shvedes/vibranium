pragma ComponentBehavior: Bound

// qmllint disable signal-handler-parameters
import QtQuick
import qs.common
import "NowPlaying.js" as NP

// Synced lyrics over a slot: the fullscreen Now Playing surface and the
// lockscreen card both render this pane. MPRIS carries no lyrics, so the text
// comes from LRCLIB (no key, LRC bodies), with `xesam:asText` as the fallback
// for a client that publishes its own. The ask starts with the track rather
// than with the pane, so the answer is ready before a surface shows it; the
// lines are centred and the cue under the playhead is the one held in the
// middle of the slot, driven by the caller's position feed, so this pane needs
// no clock of its own.
Item {
  id: root

  // The transcript travels inside the cover slot, so it is clipped to it
  // rather than sliding out over the meta column.
  clip: true

  required property var player
  property real position: 0
  property bool active: false
  // Held playback keeps the cue's accent but holds it down to a tint: the
  // transcript is still live, it just reads as paused rather than as a line
  // the clock is moving under.
  property bool playing: true

  signal dismissed
  // A clicked line names a time; the caller owns the position write, because
  // only it knows whether the transport takes one.
  signal seekRequested(real seconds)
  // False while the player cannot take an absolute write, so a click on a
  // line is inert and the transcript stays a document.
  property bool seekable: false
  // False on a presentation surface: a right-click should not dismiss and a
  // drag should not take the transcript away from the current cue.
  property bool dismissable: true
  property bool scrollable: true
  // An autonomous pane follows the clock alone: every input handler is off, so
  // no hover, tap or scroll can move the transcript or claim the reader's pin.
  property bool interactive: true

  readonly property string title: root.player ? NP.displayText(root.player.trackTitle) : ""
  readonly property string artist: root.player ? NP.displayText(root.player.trackArtist) : ""
  readonly property string album: root.player ? NP.displayText(root.player.trackAlbum) : ""
  readonly property real lengthSec: NP.playerLength(root.player)
  // One identity per recording, normalized in the shared library, so the same
  // track on another client is the same sheet and a regroup inside a track
  // does not re-ask the provider.
  readonly property string trackKey: root.player === null || root.player === undefined ? ""
    : NP.lyricsCacheKey(root.title, root.artist, root.album, root.lengthSec)

  property bool synced: false
  property var lines: []
  property int activeIndex: -1
  // The line the pane treats as the current one: the cue under the playhead,
  // or the first cue while the track is still before it, so the opening line
  // is already the big one as it approaches instead of jumping at its stamp.
  readonly property int currentIndex: root.activeIndex >= 0
    ? root.activeIndex
    : (root.synced && root.lines.length > 0 ? 0 : -1)
  // Not `state`: Item already has one, and this is a load state rather than a
  // QML state machine.
  property string status: "idle" // idle | loading | ready | none | error
  // For the pad that opens this pane: a track neither the provider nor the
  // metadata has words for dims the pad and refuses the click. An unfinished
  // or failed ask is not absence, so those stay openable.
  readonly property bool unavailable: root.status === "none"
  readonly property bool ready: root.status === "ready"
  property string _requestedKey: ""
  // Externally managed acquisition (MPD Player): when true, this pane never
  // issues its own provider request. The owner drives acquisition and
  // reports "pending" | "ready" | "none" | "error" via externalState;
  // results arrive through the shared NowPlaying lyrics cache (seeded by
  // the owner) and the player metadata's embedded text. Default false:
  // existing consumers keep the pane-owned LRCLIB fetch.
  property bool externalLyrics: false
  property string externalState: "idle"
  property var _request: null
  readonly property bool animOn: MotionPolicy.enabled
  // Whether a freshly applied sheet on a different track slides and fades in.
  // Presentation surfaces that stage their own track switch leave this off.
  property bool slidefadeSheets: false
  // Whether a cue change glides the transcript to its new centre. The island
  // has room for the travel; a caller can turn it off to place cues directly.
  property bool glide: true
  // Type multiplier for the cue column. The island's cover slot sets the
  // baseline; a wider surface without artwork can spend that space on larger
  // words.
  property real textScale: 1
  // Quiet cue size as a scale of the laid-out size. Every row is shaped at
  // `fontL`, so the geometry never changes and a quiet line is the same words
  // drawn smaller.
  readonly property real quietScale: Ui.fontXs / Ui.fontL
  // How many cues on each side of the current one stay on screen. -1 is the
  // island's full transcript; a caller can narrow it to a three-line window.
  property int contextLines: -1
  // Auto-scroll yields to the reader. Once the transcript has been scrolled
  // so the current line is no longer under the middle of the slot, the cue
  // changes keep moving the accent but stop moving the view, so a line can be
  // read and then clicked to jump to. Scrolling back onto the current line
  // hands the view to the clock again - see the contentY handler on the view.
  // The clock never takes the view back on its own: a transcript that pulls
  // itself to the cue after a pause cannot be read ahead in.
  property bool _pinnedByUser: false
  // A cue edge can arrive while the reader's flick is still travelling. The
  // view is left alone until the movement-end edge, and the return it asked
  // for is remembered here so it can glide once the view is still.
  property bool _returnPending: false
  // Live state of the reader's interaction. A placement must never be made
  // while either flag is up: that is the one-frame positionViewAtIndex jump.
  readonly property bool _scrolling: view.moving || view.flicking
  // True for the synchronous moment a placement changes contentY, so that
  // change is not mistaken for the reader scrolling.
  property bool _placing: false
  // A freshly applied sheet is a cut: its first placement must not glide in
  // from the scroll offset the previous track left behind.
  property bool _freshSheet: false
  // After the settle, hold the placement that seated the new sheet until the
  // cue itself moves. A late layout or position tick re-centred against a
  // partially created view and dragged a correctly centred sheet away.
  property bool _freshAnchor: false
  property int _freshAnchorIndex: -1
  // The key whose lines were last put on screen, for telling a track switch
  // from a first load or a reload of the same sheet.
  property string _shownKey: ""
  // Driven by the sheet-swap tweens below; the view travels and fades as one
  // item so the loading text over it keeps its own fade clock.
  property real _sheetX: 0
  property real _sheetOpacity: 1
  // The outgoing leg holds the load until it lands, so the loading text only
  // takes over once the previous sheet has left.
  property bool _exitingSheet: false

  // Asking starts with the track, not with the pane: the lyrics pad reads
  // `unavailable` so the answer has to be known before anyone opens the
  // transcript. Opening asks again, which is a cache hit once the track has
  // been answered.
  Component.onCompleted: root._load()
  Component.onDestruction: root._abort()
  onActiveChanged: {
    root._returnPending = false
    root._freshAnchor = false
    if (!root.active) return
    // A surface opens showing the clock, not whatever the previous showing
    // left the view scrolled to.
    root._pinnedByUser = false
    root._load()
  }
  onTrackKeyChanged: {
    // A switch stages the exit first: the previous sheet slides and fades out
    // before the ask starts, so the loading text follows the slidefade.
    if (root.slidefadeSheets && root.animOn && !root._exitingSheet
      && root.status === "ready" && root._shownKey !== ""
      && root._shownKey !== root.trackKey) {
      root._exitingSheet = true
      sheetSlide.stop()
      sheetFade.stop()
      sheetOutSlide.restart()
      sheetOutFade.restart()
      return
    }
    root._load()
  }
  // A transport restart moves the playhead backwards to the head of the same
  // recording. Any reader pin from the previous pass is stale at that edge, so
  // the transcript follows the cue back instead of holding the old scroll.
  property real _lastPosition: 0
  onPositionChanged: {
    if (root.position + 0.5 < root._lastPosition) {
      root._pinnedByUser = false
      root._returnPending = false
    }
    root._lastPosition = root.position
    root._track()
  }
  // Several inputs ask for the same follow in one turn - a height step, a new
  // cue, a fresh sheet - and the height one arrives on every frame of the host
  // card's resize. One queued follow per turn is enough; `_centre` re-aims a
  // scroll already in flight instead of restarting it, so a resize cannot
  // spend an animation construction on each of its frames.
  property bool _followPending: false

  function _queueFollow() {
    if (root._followPending) return
    root._followPending = true
    Qt.callLater(() => {
      root._followPending = false
      if (typeof root._follow === "function") root._follow()
    })
  }

  onActiveIndexChanged: {
    // A new cue releases the fresh anchor so playback follows normally. Read
    // the edge directly: the derived currentIndex can still lag inside this
    // handler, which would leave a stale anchor behind.
    root._freshAnchor = false
    root._queueFollow()
  }
  // The slot can resize under the transcript while the card grows or shrinks;
  // keep the cue in the middle without waiting for the next position tick.
  onHeightChanged: root._queueFollow()

  onExternalStateChanged: {
    if (root.externalLyrics) root._load()
  }

  function _load() {
    if (root._exitingSheet) return
    const key = root.trackKey
    if (root.externalLyrics && key !== "") {
      root._abort()
      if (root.externalState === "ready") {
        const cached = NP.lyricsCacheGet(key)
        root._apply(key, cached !== null ? cached.result : null)
      } else if (root.externalState === "none") {
        root._apply(key, null)
      } else if (root.externalState === "error") {
        const embedded = NP.parsePlainLyrics(root._embeddedText())
        if (embedded.length > 0) {
          root._apply(key, { synced: false, lines: embedded.map(x => ({ t: 0, x })) })
        } else {
          root.lines = []
          root.synced = false
          root.activeIndex = -1
          root.status = "error"
        }
      } else {
        root._requestedKey = key
        root.lines = []
        root.synced = false
        root.activeIndex = -1
        root.status = "loading"
      }
      return
    }
    if (key === "") {
      root._abort()
      root._requestedKey = ""
      root.lines = []
      root.synced = false
      root.activeIndex = -1
      root._pinnedByUser = false
      root._returnPending = false
      root.status = "idle"
      return
    }
    // An answered track, lyrics or not, is kept: the island is destroyed when
    // it closes, so the answer lives in the shared library rather than on this
    // pane, and a second surface (or a reopen) on the same track must not cost
    // a round trip to say "No lyrics".
    const cached = NP.lyricsCacheGet(key)
    if (cached !== null) {
      root._abort()
      root._apply(key, cached.result)
      return
    }
    if (root._requestedKey === key && root.status === "loading") return
    const url = root._searchUrl()
    root._requestedKey = key
    root.lines = []
    root.synced = false
    root.activeIndex = -1
    if (url === "") {
      root.status = "none"
      return
    }
    root.status = "loading"
    root._abort()
    root._request = root._get(url, 6000, (text, code) => {
      root._request = null
      root._receive(key, text, code)
    })
  }

  function _searchUrl() {
    if (root.title === "") return ""
    let url = "https://lrclib.net/api/search?track_name=" + encodeURIComponent(root.title)
    if (root.artist !== "") url += "&artist_name=" + encodeURIComponent(root.artist)
    if (root.album !== "") url += "&album_name=" + encodeURIComponent(root.album)
    return url
  }

  function _receive(key, text, code) {
    if (key !== root._requestedKey || key !== root.trackKey) return
    let parsed = null
    try {
      parsed = text !== "" ? JSON.parse(text) : null
    } catch (e) {
      parsed = null
    }
    const found = NP.lyricsFromSearch(parsed, root.lengthSec)
    if (found !== null) {
      root._apply(key, found)
      return
    }
    // No provider result: a client that ships its own text still has words,
    // they are just untimed.
    const embedded = NP.parsePlainLyrics(root._embeddedText())
    if (embedded.length > 0) {
      root._apply(key, { synced: false, lines: embedded.map(x => ({ t: 0, x })) })
      return
    }
    // A failed or unreadable answer is not an answer: the pane reports it and
    // leaves the track uncached, so reopening the pane asks again.
    const unreadable = text !== "" && parsed === null
    if (unreadable || (code !== "" && code !== "http_404")) {
      root.lines = []
      root.synced = false
      root.activeIndex = -1
      root.status = "error"
      return
    }
    root._apply(key, null)
  }

  function _apply(key, result) {
    if (key !== root.trackKey) return
    root._requestedKey = key
    NP.lyricsCachePut(key, result)
    const lines = result !== null && Array.isArray(result.lines) ? result.lines : []
    root.synced = lines.length > 0 && result.synced === true
    root.lines = lines
    root.status = lines.length > 0 ? "ready" : "none"
    root.activeIndex = -1
    // A freshly answered track is read from the top of its first cue, not
    // from wherever the last transcript was left.
    root._pinnedByUser = false
    root._returnPending = false
    root._freshSheet = true
    root._freshAnchor = false
    const switched = root._shownKey !== "" && root._shownKey !== key
    root._shownKey = key
    if (switched && root.slidefadeSheets && root.animOn) {
      sheetSlide.restart()
      sheetFade.restart()
    } else {
      sheetSlide.stop()
      sheetFade.stop()
      root._sheetX = 0
      root._sheetOpacity = 1
    }
    root._track()
    root._queueFollow()
  }

  function _track() {
    root.activeIndex = root.synced ? NP.lyricIndexAt(root.lines, root.position) : -1
  }

  // The cue that holds the middle of the slot. Untimed text has no cue to hold,
  // so it starts at the top and stays where the user scrolls it.
  function _follow() {
    // A closed pane has nothing to place; opening runs _load -> _apply, which
    // follows again with the view up.
    if (!root.active) return
    if (root._freshAnchor && root.currentIndex === root._freshAnchorIndex) return
    if (root.synced && root.currentIndex >= 0) {
      // A drag or flick owns the view until it actually stops. Placing a cue
      // under a moving view used to snap contentY in one frame; arm the return
      // on the real movement-end edge instead and leave the reader's scroll
      // alone until then.
      if (root._scrolling) {
        root._returnPending = true
        scrollTo.stop()
        return
      }
      // A scrolled transcript yields to its reader; a presentation surface
      // disables scrolling, so its pin never sets.
      if (root._pinnedByUser && root.glide) {
        scrollTo.stop()
        return
      }
      root._centre(root.currentIndex)
      return
    }
    scrollTo.stop()
    if (!root.synced && root.lines.length > 0) root._placeBeginning()
  }

  function _placeBeginning() {
    root._placing = true
    view.positionViewAtBeginning()
    root._placing = false
  }

  // Glide to a cue instead of dropping onto it. The row is read off the view
  // because the next cue is always the row just below the centred one, which
  // is laid out for real; a row the view has not created yet (a seek landing
  // several lines away) has only a guessed y, so that move is the view's own
  // placement and happens at once.
  function _centre(index) {
    const row = view.itemAtIndex(index)
    // A fresh sheet is a cut rather than a cue change: it is placed on its
    // line instead of gliding there from the offset the previous track left.
    // The flag stays up through the layout settle, so a placement made before
    // the delegates exist is corrected in place rather than gliding into view.
    // No motion policy, or a caller that disables gliding, is a cut too.
    if (root._freshSheet || !root.animOn || !root.glide) {
      scrollTo.stop()
      root._placing = true
      // A new model only schedules a layout, so the first placement used to
      // run against the previous sheet's geometry. Force it, then use the
      // same explicit target as the glide: ListView.Center measures against
      // the half-view header/footer and lands the cue off-centre, which the
      // settle pass then "corrected" by scrolling the fresh sheet away.
      view.forceLayout()
      const freshRow = view.itemAtIndex(index)
      const freshY = freshRow !== null ? freshRow.y : root._estimatedCueY(index)
      const freshH = freshRow !== null ? freshRow.height : 0
      const freshTarget = freshY + freshH / 2 - view.height / 2
      // Do not clamp the lower bound to zero: with the half-view header the
      // view's resting contentY is negative, and forcing zero drops the cue
      // to the bottom. ListView applies its own bounds to the assignment.
      view.contentY = freshTarget
      root._placing = false
      return
    }
    // `row.y` is already in content coordinates, so the resting offset is the
    // row's centre pulled to the middle of the viewport. Adding the live
    // contentY here would count the current scroll twice and overshoot.
    // A cue the view has not created yet has only an estimated y from the
    // laid-out sheet; even that return glides. The view's own placement is a
    // one-frame teleport and is never used to hand a scroll back to the cue.
    const restY = row !== null ? row.y : root._estimatedCueY(index)
    const rowH = row !== null ? row.height : 0
    const target = restY + rowH / 2 - view.height / 2
    // With the half-view header the top of the scroll range is negative;
    // clamping to zero instead drops the cue to the top of the slot.
    const minY = view.headerItem ? -view.headerItem.height : 0
    const maxY = Math.max(minY, view.contentHeight - view.height)
    const to = Math.max(minY, Math.min(maxY, target))
    // A resize step usually lands while a previous re-aim is still gliding.
    // Aim that run at the new target instead of rebuilding it: stop()+start()
    // on every height frame allocated a fresh animation clone each time.
    if (scrollTo.running) {
      scrollTo.to = to
      return
    }
    scrollTo.to = to
    scrollTo.start()
  }

  // Where an uncreated cue row sits, from live sheet geometry: the header, the
  // footer and the shared row height are all published by the view. Wrapped
  // lines make this an estimate that the next cue edge corrects, which is a
  // small follow-up glide rather than a jump.
  function _estimatedCueY(index) {
    const n = view.count
    if (!(n > 0)) return 0
    const header = view.headerItem
    const headerH = header ? header.height : 0
    const footerH = view.footerItem ? view.footerItem.height : 0
    // The half-view header sits at a NEGATIVE content y, so the first row is
    // at header.y + header.height, not at header.height. Using the height
    // alone put every estimated cue a whole header too low - the fresh sheet
    // opened centred, then a placement made before the delegate existed
    // scrolled it to the top.
    const firstY = header ? header.y + header.height : 0
    const rowH = Math.max(1,
      (view.contentHeight - headerH - footerH - (n - 1) * view.spacing) / n)
    return firstY + index * (rowH + view.spacing) + rowH / 2
  }

  NumberAnimation {
    id: scrollTo

    target: view
    property: "contentY"
    duration: Ui.normalMs
    easing.type: Easing.OutCubic
  }

  // A layout settle - the first delegates, a track's sheet, a weight change on
  // a wrapped line - moves contentY without the reader touching it. Those
  // moves are not a scroll and must not claim the view, or a freshly opened
  // pane would sit off centre until the timer handed it back. The timer also
  // re-arms on the real movement-end and bounds edges; its trigger is gated on
  // live moving state, so it cannot fire mid-flick and centre in one frame.
  // When it does fire it releases the fresh-sheet cut and glides any return a
  // cue edge armed while the reader was scrolling.
  Timer {
    id: settleGuard

    interval: 150
    repeat: false
    onTriggered: {
      if (root._scrolling) {
        // The stop edge re-arms this; never place under a moving view.
        return
      }
      if (root._returnPending) {
        root._returnPending = false
        root._pinnedByUser = false
        // A reader's return is a glide, not the fresh cut: release the flag
        // before placing so _centre takes the animation path.
        root._freshSheet = false
        root._centre(root.currentIndex)
        root._freshAnchor = true
        root._freshAnchorIndex = root.currentIndex
        return
      }
      if (root.synced) root._follow()
      // Keep any late correction an instant cut; cue changes after the settle
      // still glide because the flag is released only here. The anchor then
      // holds this placement until the cue moves or the reader takes over.
      root._freshAnchor = true
      root._freshAnchorIndex = root.currentIndex
      root._freshSheet = false
    }
  }

  function _embeddedText() {
    const md = root.player ? root.player.metadata : null
    if (!md || typeof md !== "object") return ""
    const v = md["xesam:asText"]
    return typeof v === "string" ? v : ""
  }

  function _abort() {
    if (root._request === null) return
    root._request.abort()
    root._request = null
  }

  // GET with the response as text, or "" and a short reason. Mirrors the
  // weather transport: a superseded handle never calls back, and a request is
  // never torn down mid-handshake.
  function _get(url, timeoutMs, onDone) {
    let xhr = null
    try {
      xhr = new XMLHttpRequest()
    } catch (e) {
      Qt.callLater(() => onDone("", "no_transport"))
      return { abort() {} }
    }
    const handle = { dead: false, abort() { handle.dead = true } }
    const finish = (text, code) => {
      if (handle.dead) return
      handle.dead = true
      onDone(text, code)
    }
    xhr.onreadystatechange = () => {
      if (xhr.readyState !== XMLHttpRequest.DONE) return
      if (xhr.status === 200) {
        finish(String(xhr.responseText || ""), "")
        return
      }
      finish("", "http_" + xhr.status)
    }
    try {
      xhr.timeout = timeoutMs
      xhr.open("GET", url)
      // LRCLIB rejects a request without an agent.
      try {
        xhr.setRequestHeader("User-Agent", "vibranium-shell/1.0")
      } catch (e) {}
      xhr.send()
    } catch (e) {
      finish("", "send_failed")
    }
    return handle
  }

  // No fill of its own: the slot's own surface (the cover or the plain box)
  // is what the words sit on, so the card does not gain a second background
  // when it swaps to lyrics.
  Item {
    id: slot

    width: parent.width
    height: parent.height
    // The swap is a slide, not a frame: the transcript rises from the bottom
    // edge of the slot on open and sinks back into it on dismiss, revealing
    // the cover behind it. The visible test reads the animated y, so the slot
    // stays alive for the length of the travel and is dropped at the end.
    y: root.active ? 0 : height
    visible: root.active || y < height - 0.5
    Behavior on y {
      enabled: root.animOn
      NumberAnimation {
        duration: Ui.normalMs
        easing.type: Easing.OutCubic
      }
    }

    ListView {
      id: view

      anchors.fill: parent
      anchors.margins: 10
      // The column is the full card width now and the words take it: only a
      // hair of padding is left on the left and right edges.
      anchors.leftMargin: 4
      anchors.rightMargin: 4
      // A sheet swap travels and fades the whole view; the placeholder over it
      // fades on its own clock.
      transform: Translate { x: root._sheetX }
      opacity: root._sheetOpacity
      clip: true
      interactive: root.scrollable && root.interactive
      spacing: 6
      model: root.lines
      boundsBehavior: Flickable.StopAtBounds
      // Both ends pad by half the slot, so the first and last cues can reach
      // the middle instead of stopping at an edge.
      header: Item {
        width: view.width
        height: Math.max(0, Math.round(view.height / 2) - 13)
      }
      footer: Item {
        width: view.width
        height: Math.max(0, Math.round(view.height / 2) - 13)
      }
      onCountChanged: root._queueFollow()
      onContentHeightChanged: settleGuard.restart()
      // A drag owns the view until the reader comes back to the current line:
      // the transcript must not yank itself away from the line about to be
      // clicked.
      onMovementStarted: {
        scrollTo.stop()
        // A new drag supersedes any return a previous flick had armed, and
        // hands the view back to the reader from the fresh placement.
        root._returnPending = false
        root._freshAnchor = false
        root._pinnedByUser = true
      }
      // The flick has actually stopped. StopAtBounds means reaching either end
      // ends the movement too, so this is the single "reader is still" edge:
      // arm the settle timer here rather than letting it fire during travel.
      onMovementEnded: settleGuard.restart()
      onAtYBeginningChanged: if (view.atYBeginning) settleGuard.restart()
      onAtYEndChanged: if (view.atYEnd) settleGuard.restart()
      // Every contentY change that is not ours is the reader's - a drag, a
      // flick, or the wheel. Pinned means "the current line is not under the
      // middle of the slot", measured in line heights rather than in screen
      // fractions: moving the transcript by even one row is deliberate, while
      // a fraction of a tall viewport leaves small scrolls unpinned and the
      // next cue change free to pull them back. Scrolling the cue under the
      // middle again - or clicking a line, or a new sheet - releases it.
      onContentYChanged: {
        if (!root.interactive) return
        if (root._placing || scrollTo.running || settleGuard.running
          || root._freshSheet) return
        if (view.contentHeight <= view.height) return
        const row = root.currentIndex >= 0 ? view.itemAtIndex(root.currentIndex) : null
        if (row === null) {
          root._pinnedByUser = true
          return
        }
        const off = Math.abs(view.contentY + view.height / 2 - (row.y + row.height / 2))
        root._pinnedByUser = off > Math.max(24, row.height)
      }

      delegate: Text {
        id: line

        required property var modelData
        required property int index

        readonly property bool inWindow: root.contextLines < 0
          || root.currentIndex < 0
          || Math.abs(index - root.currentIndex) <= root.contextLines
        // Pointer over a neighbour: a whisper brighter, so the transcript
        // reads as clickable without a hover competing with the accent.
        property bool lineHovered: false
        visible: inWindow
        width: view.width
        text: modelData.x
        // The cue under the playhead is the one the eye is on: full size and
        // in the accent, its neighbours drawn down and held faint so the
        // column reads as one line with context rather than as a list.
        color: index === root.currentIndex
          ? Ui.solid("accent")
          : Ui.tint("foreground_1", root.interactive && lineHovered ? 0.65 : 0.4)

        // The cue changing is a color handover as well as a scroll, so the
        // old line dims as the new one takes the accent instead of both
        // swapping in one frame.
        Behavior on color {
          // The opening cue is born in the accent: there is no line above it
          // to have come from, so it must not animate as if there were.
          enabled: root.animOn && line.index !== 0
          ColorAnimation {
            duration: Ui.normalMs
            easing.type: Easing.OutCubic
          }
        }
        // Held playback is its own transition, separate from the cue handover:
        // the accent fades toward the surface on pause and back on resume,
        // whether or not this row animates its color. Fading alpha over the
        // same accent is the muted tint, just carried by a property that the
        // opening row is allowed to animate.
        opacity: index === root.currentIndex && !root.playing ? 0.55 : 1
        Behavior on opacity {
          enabled: root.animOn
          NumberAnimation {
            duration: Ui.normalMs
            easing.type: Easing.OutCubic
          }
        }
        // Every row is shaped at the large size and the quiet ones are drawn
        // down, so a cue change never re-wraps or re-measures text: the rows
        // keep their geometry and the growth runs on the scene graph. That
        // fixed layout is what keeps the transition smooth and the cue still.
        font.pixelSize: Math.round(Ui.fontL * root.textScale)
        scale: index === root.currentIndex ? 1 : root.quietScale
        Behavior on scale {
          enabled: root.animOn && line.index !== 0
          NumberAnimation {
            duration: MotionPolicy.scaled(320)
            easing.type: Easing.InOutCubic
          }
        }
        font.family: Ui.fontFamily
        // The weight swap is one re-measure at the switch, not a per-frame
        // re-shape: the size travel above is a transform, so only the layout
        // pass at the moment the cue moves actually costs anything.
        font.bold: index === root.currentIndex
        horizontalAlignment: Text.AlignHCenter
        wrapMode: Text.Wrap
        textFormat: Text.PlainText

        // A tap names a line; a drag belongs to the transcript. Handlers
        // rather than a MouseArea: an area takes the press, so a drag the
        // flickable has not claimed yet lands as a click on the row under the
        // pointer - a seek and a recentre instead of a scroll.
        TapHandler {
          enabled: root.interactive
          acceptedButtons: Qt.LeftButton
          cursorShape: root.interactive && root.seekable && root.synced ? Qt.PointingHandCursor : Qt.ArrowCursor
          onTapped: {
            if (!root.seekable || !root.synced) return
            // Acting on a line asks for the clock to take the view back: the
            // seek moves the cue, and following centres it again.
            root._pinnedByUser = false
            root._freshAnchor = false
            root.seekRequested(line.modelData.t)
          }
        }

        HoverHandler {
          enabled: root.interactive
          onHoveredChanged: line.lineHovered = hovered
        }
      }
    }

    // Track-switch exit: the sheet being replaced slides and fades out before
    // the ask starts, so the loading text takes over an already-empty slot.
    NumberAnimation {
      id: sheetOutSlide

      target: root
      property: "_sheetX"
      from: 0
      to: -24
      duration: Ui.fastMs
      easing.type: Easing.OutCubic
      onFinished: {
        if (!root._exitingSheet) return
        root._exitingSheet = false
        root._sheetX = 0
        root._sheetOpacity = 1
        root._load()
      }
    }

    NumberAnimation {
      id: sheetOutFade

      target: root
      property: "_sheetOpacity"
      from: 1
      to: 0
      duration: Ui.fastMs
      easing.type: Easing.OutCubic
    }

    // Track-switch entrance: the incoming sheet rises from the right and fades
    // in as the loading text leaves, the same slidefade the island gives its
    // name rows. A host that stages its own switch leaves this off.
    NumberAnimation {
      id: sheetSlide

      target: root
      property: "_sheetX"
      from: 24
      to: 0
      duration: Ui.fastMs
      easing.type: Easing.OutCubic
    }

    NumberAnimation {
      id: sheetFade

      target: root
      property: "_sheetOpacity"
      from: 0
      to: 1
      duration: Ui.fastMs
      easing.type: Easing.OutCubic
    }

    Text {
      anchors.centerIn: parent
      width: parent.width - 16
      // The placeholder fades with the load state: in as the ask starts, out
      // as a ready sheet lands behind it.
      opacity: root.status === "idle" || root.status === "ready" ? 0 : 1
      visible: opacity > 0.001
      Behavior on opacity {
        enabled: root.animOn
        NumberAnimation {
          duration: Ui.fastMs
          easing.type: Easing.OutCubic
        }
      }
      text: root.status === "loading" ? "Getting lyrics..."
        : root.status === "none" ? "No lyrics"
        : root.status === "error" ? "Lyrics unavailable" : ""
      color: Ui.tint("foreground_1", 0.55)
      font.pixelSize: Math.round(Ui.fontL * Math.min(2, root.textScale))
      font.family: Ui.fontFamily
      horizontalAlignment: Text.AlignHCenter
      wrapMode: Text.Wrap
      textFormat: Text.PlainText
    }

    // Back to the cover. Only the right button, so a left drag still scrolls
    // the transcript and a left click does nothing.
    MouseArea {
      anchors.fill: parent
      enabled: root.dismissable && root.interactive
      acceptedButtons: Qt.RightButton
      cursorShape: root.interactive && root.dismissable ? Qt.PointingHandCursor : Qt.ArrowCursor
      onClicked: root.dismissed()
    }
  }
}
