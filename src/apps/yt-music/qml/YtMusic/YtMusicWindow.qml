pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Context 1.0
import Vibranium.Host 1.0
import Vibranium.Common.Music 1.0

// The YT Music window. A plain QtObject holder like the MPD
// player's: the real surface is the facade's lightweight
// AppWindow (it maps at once), and this content parents itself
// into it. A nav rail on the left, one demand-loaded page at a
// time, and the persistent playback bar along the bottom.
//
// The window owns attach/detach only: creating it attaches a
// client to the facade-owned backend, destroying it detaches.
// Neither starts nor stops the backend process, so closing the
// window never interrupts playback.
QtObject {
  id: root

  property YtMusicController controller: null
  property var app: null
  property AppWindow surface: null
  readonly property Window window: root.surface

  // The tab set, in rail order — the one definition the rail rows,
  // the keyboard walk and page selection all project from (the
  // AudioSettings/MixerTabs discipline). Settings is not a tab: it
  // is the pinned row above the rail lock, as in mpd-player, and
  // detail is not a tab at all.
  // Liked is always in the rail: signed out it stays visible but
  // disabled (greyed, blocked cursor, the controller's sign-in
  // reason as its tip) instead of vanishing, and the walk skips it.
  readonly property var tabs: {
    const signedIn = root.controller !== null
      && root.controller.accountAuthenticated
    return [
      { key: "home", icon: "home", label: "Home" },
      { key: "search", icon: "search", label: "Search" },
      { key: "library", icon: "music-track", label: "Library" },
      { key: "explore", icon: "globe", label: "Explore" },
      { key: "downloads", icon: "download", label: "Downloads" },
      { key: "local", icon: "file-music", label: "Local" },
      { key: "liked", icon: "heart", label: "Liked",
        disabled: !signedIn,
        disabledTip: signedIn || root.controller === null ? ""
          : root.controller.signInRequiredReason }
    ]
  }
  readonly property var tabKeys: root._tabKeys()

  // Alt+1..9 tab switching rides Shortcut dispatch (window
  // context), which runs ahead of the focused item: a focused
  // text field swallows Alt+digit as text before the content
  // Keys handler can see it. Armed under the same guards as the
  // Keys shortcuts (settings popup / modal dialogs own the
  // keyboard first).
  readonly property bool tabShortcutArmed: root.controller !== null
    && !root.controller.settingsOpen && !root.controller.creditsOpen
    && root.controller.pendingPlaylistDelete === null

  function activateTabAt(idx) {
    if (idx >= 0 && idx < root.tabs.length)
      root.activateNav(root.tabs[idx].key)
  }

  function _tabKeys() {
    const keys = []
    for (let i = 0; i < root.tabs.length; i++) keys.push(root.tabs[i].key)
    return keys
  }

  function activateNav(key) {
    if (root.controller === null) return
    for (let i = 0; i < root.tabs.length; i++) {
      if (root.tabs[i].key === key && root.tabs[i].disabled === true)
        return
    }
    // Already home: the rail Home tap teleports to the Home pill —
    // clear any mood and jump back to the top of the feed. With
    // the lyrics sheet open it only closes the lyrics instead.
    if (key === "home" && root.controller.page === "home") {
      if (root.controller.lyricsVisible) {
        root.controller.setLyricsVisible(false)
        return
      }
      root.controller.tapHomeChip({ selected: false, params: "",
                                    deselectParams: "" })
      const loaded = pageLoader.item
      // qmllint disable missing-property
      if (loaded !== null && loaded !== undefined
          && typeof loaded.scrollToTop === "function")
        loaded.scrollToTop()
      // qmllint enable missing-property
      return
    }
    // Settings is the pinned popup, not a tab: the gear opens it
    // over the current page, and a second gear tap (the rail sits
    // above the scrim's dim only visually — clicks land here when
    // the popup is down, on the scrim when it is up) closes it
    // through the popup's own close path.
    if (key === "settings") {
      const popup = settingsPopupLoader.item
      // qmllint disable missing-property
      if (root.controller.settingsOpen && popup !== null
          && popup !== undefined
          && typeof popup.handleEscape === "function")
        popup.handleEscape()
      // qmllint enable missing-property
      else
        root.controller.openSettings()
      return
    }
    if (key === "liked") root.controller.openLikedTab()
    else root.controller.setPage(key)
  }

  // The Up/Down walk, in tab order. The ends stop rather than
  // wrapping; from a page with no tab claim it starts from the
  // first tab, exactly as AudioSettings steps. Inside a
  // detail/generic stack the walk starts from the owning tab,
  // matching the rail's selection.
  function stepTab(delta) {
    const keys = root.tabKeys
    if (keys.length === 0) return
    let at = keys.indexOf(root.controller !== null
      ? root.controller.selectedTabKey : "")
    if (at === -1) at = 0
    // Disabled tabs (Liked signed out) are skipped, never landed on;
    // the ends stop rather than wrap, as before.
    let next = at
    while (next + delta >= 0 && next + delta < keys.length) {
      next += delta
      if (root.tabs[next].disabled !== true) break
    }
    if (root.tabs[next].disabled === true) return
    root.activateNav(keys[next])
  }

  // Rail geometry, mpd-player verbatim: 56px collapsed (the body
  // keeps this width as its left inset in both states), 196px open.
  readonly property int railW: 56
  readonly property int railOpenW: 196

  // Page crossfade clock, 1 at rest: a page change fades the
  // current page out, swaps the one demand Loader's source, then
  // fades in. Rapid switches only retarget _pendingPage — the
  // running fade-out swaps once, straight to the latest page, so
  // there is no mid-flight source thrash and no stuck blank.
  property real tabFade: 1
  property string _pendingPage: ""

  property NumberAnimation pageFadeOut: NumberAnimation {
    target: root
    property: "tabFade"
    to: 0
    duration: MotionPolicy.duration(Ui.fastMs)
    easing.type: Easing.OutCubic
    onStopped: {
      if (root._pendingPage === "") return
      const target = root._pendingPage
      root._pendingPage = ""
      // "__refresh__": an in-place swap (detail→detail drill-in)
      // fades under the already-loaded page; no source reload.
      if (target !== "__refresh__") root._loadPageFor(target)
      root.pageFadeIn.restart()
    }
  }

  property NumberAnimation pageFadeIn: NumberAnimation {
    target: root
    property: "tabFade"
    from: 0
    to: 1
    duration: MotionPolicy.duration(Ui.fastMs)
    easing.type: Easing.OutCubic
  }

  // In-place content swap fade (detail→detail, generic→generic):
  // the page value does not change, so onPageChanged never fires,
  // but the loaded page's data swaps underneath — fade out/in
  // around it on the same clock. A real page change retargets
  // _pendingPage and supersedes the refresh.
  function _fadeRefresh() {
    if (pageFadeOut === null || pageFadeOut === undefined
        || pageFadeIn === null || pageFadeIn === undefined) return
    if (!MotionPolicy.enabled) return
    root._pendingPage = "__refresh__"
    if (root.pageFadeIn.running) root.pageFadeIn.stop()
    if (!root.pageFadeOut.running) root.pageFadeOut.restart()
  }

  function _fadeToPage(page) {
    if (pageFadeOut === null || pageFadeOut === undefined
        || pageFadeIn === null || pageFadeIn === undefined) {
      // Construction edge (before the animations exist): swap now.
      root._loadPageFor(page)
      root.tabFade = 1
      return
    }
    if (!MotionPolicy.enabled) {
      root._pendingPage = ""
      root._loadPageFor(page)
      root.tabFade = 1
      return
    }
    root._pendingPage = String(page ?? "home")
    if (root.pageFadeIn.running) root.pageFadeIn.stop()
    if (!root.pageFadeOut.running) root.pageFadeOut.restart()
  }

  // Probe-facing handles onto the rail and page loader: geometry,
  // openness, selection and the lock row, without reaching into
  // the content tree from outside.
  readonly property var navRail: rail
  readonly property var navGlider: navSelection
  readonly property var railLockRow: railLock
  readonly property var pageLoaderItem: pageLoader
  readonly property var settingsPopupItem: settingsPopupLoader.item
  readonly property var queuePanelItem: queuePanel
  readonly property var rightPanelItem: rightPanel
  readonly property var artworkOverlayItem: artworkOverlay
  readonly property var playbackRetryButton: errorRetryButton
  readonly property var playbackConfirmButton: errorConfirmButton
  readonly property var playbackBarItem: playbackBar
  readonly property real railOpenness: rail.openness
  readonly property real panelSlideValue: root._panelSlide
  readonly property int panelLayoutRightMargin: root.layoutRightMargin
  readonly property int railSelectedIndex: rail.selectedIndex

  // Right queue panel, mpd-player pattern: persisted intent
  // (settings.queuePanelShown/queuePanelWidth), effective
  // visibility requires more than 1120px of content width. The
  // closed panel leaves a 28px strip, with a hover peek when
  // there is room to open. The resizer commits on release.
  //
  // Split geometry (00-reactive-design, "Neighbors that share
  // space"): the page is a cross-surface consumer of the panel's
  // footprint, so it reads the SETTLED footprint only
  // (`layoutRightMargin`, changed in one discrete step), while the
  // panel's own motion is a Translate driven by the one progress
  // value `_panelSlide` — no width animation, no per-frame reflow
  // of cards underneath. The discrete step rides its own edge:
  // slide-finished on open, slide-started on close (see
  // onPanelShownChanged / on_PanelSlideChanged). With motion off
  // both values snap and the step still commits.
  // Auto-hide on an empty queue: an expanded panel collapses
  // when the queue drains to literally nothing and re-expands
  // when tracks arrive — only while the persisted pref is on
  // (the latch never writes the pref; a manual close turns the
  // pref off and makes the latch irrelevant, a manual open
  // clears it). Snapshot queueLength is the emptiness fact.
  property bool _queueAutoHidden: false
  readonly property bool queueEmpty: root.controller !== null
    && Number(root.controller.snapshot.queueLength ?? -1) === 0

  onQueueEmptyChanged: {
    if (root.queueEmpty) {
      if (root.controller !== null && root.controller.queuePanelPref)
        root._queueAutoHidden = true
    } else {
      root._queueAutoHidden = false
    }
  }

  // Derived half of the latch (the startup race): the first
  // snapshot can land before settings load, so the edge above
  // fires while the pref still reads false and never re-fires
  // when the pref arrives — the panel would expand into an
  // empty queue and stay. Current facts alone decide it.
  readonly property bool _queueAutoHiddenEffective: root._queueAutoHidden
    || (root.queueEmpty && root.controller !== null
        && root.controller.queuePanelPref)

  readonly property bool panelFits: root.contentRoot !== null
    && root.contentRoot.width > 1120
  readonly property bool panelShown: root.controller !== null
    && root.controller.queuePanelPref && root.panelFits
    && !root._queueAutoHiddenEffective
  readonly property int panelWidth: root.controller !== null
    ? root.controller.queuePanelWidthSetting : 360
  // The settled footprint the page/lyrics/banner margins bind to.
  property int layoutRightMargin: 28
  // 0 = 28px peek strip at the right edge, 1 = panel fully in.
  // The closed hover peek is the same progress at the fraction
  // that exposes 84px, so peek never resizes the page either.
  property real _panelSlide: 0
  readonly property real _panelPeekFraction:
    56 / Math.max(1, root.panelWidth - 28)

  // The panel is ALWAYS laid out at its full (live/drag) width
  // and slid by transform: settled closed, the translate parks
  // all but the leftmost 28px off-window (the peek strip shows
  // the panel's left edge, exactly like the hover peek at 84px),
  // and a closing panel still covers the strip the page
  // reflows into. Shrinking the surface to 28px at rest would
  // instead lay the content out squeezed into the strip.
  readonly property int panelVisualWidth: root._panelDragWidth > 0
    ? Math.round(root._panelDragWidth) : root.panelWidth
  readonly property real panelSlideOffset:
    (1 - root._panelSlide) * Math.max(0, root.panelVisualWidth - 28)
  property real _panelDragWidth: -1
  property int _panelCommitWidth: -1
  property bool _panelResizing: false
  property real _panelResizeStartX: 0
  property real _panelResizeStartWidth: 0
  // Drag preview state: the content keeps the width latched at
  // press (`_panelContentDragWidth`) while the surface alone
  // follows the pointer; moves coalesce to one application per
  // frame (latest x wins, whole pixels).
  property real _panelContentDragWidth: -1
  property real _panelDragPendingX: -1
  property bool _panelDragQueued: false

  Behavior on _panelSlide {
    enabled: MotionPolicy.enabled && !root._panelResizing
    NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
  }

  // Computed from the source facts, not a target binding: read
  // inside a change handler, a binding may not have re-evaluated
  // yet and would hand back the previous target.
  function _syncPanelSlide() {
    root._panelSlide = root.panelShown ? 1
      : (rightPanel.peekOpen ? root._panelPeekFraction : 0)
  }

  // Current-entry scroll keeping (mpd-player pattern): the entry
  // id whose row must be brought into sight once the queue window
  // reload lands. Track moves bump queueRevision, so the reload
  // replaces queueEntries after the snapshot edge.
  property string _queueScrollEntry: ""

  function _scrollQueueToCurrent() {
    const c = root.controller
    if (c === null) return false
    const entryId = root._queueScrollEntry
    if (entryId === "") return false
    const entries = c.queueEntries ?? []
    let idx = -1
    for (let i = 0; i < entries.length; i++) {
      if (String(entries[i].entryId ?? "") === entryId) {
        idx = i
        break
      }
    }
    if (idx < 0) return false
    const list = queuePanel.listItem
    if (list === null || list === undefined) return false
    if (c.shuffle === true) {
      queuePanel.wheelBoostItem?.glideTo(list,
        idx * 52 - (list.height - 52) / 2,
        MotionPolicy.duration(Ui.normalMs))
    } else {
      list.positionViewAtIndex(idx, ListView.Contain)
    }
    return true
  }

  function _flushQueueScroll() {
    if (root._queueScrollEntry === "") return
    if (root._scrollQueueToCurrent()) root._queueScrollEntry = ""
  }

  function _resizePanel(sceneX) {
    const maxW = Math.max(360,
      Math.min(560, root.contentRoot.width - root.railW - 400))
    root._panelDragWidth = Math.round(Math.max(360,
      Math.min(maxW, root._panelResizeStartWidth
        - (sceneX - root._panelResizeStartX))))
  }

  function _panelDragPressed(sceneX) {
    root._panelResizing = true
    root._panelResizeStartX = sceneX
    root._panelResizeStartWidth = rightPanel.width
    root._panelContentDragWidth = queuePanel.width
    root._panelDragPendingX = -1
  }

  function _panelDragMoved(sceneX) {
    if (!root._panelResizing) return
    root._panelDragPendingX = sceneX
    if (!root._panelDragQueued) {
      root._panelDragQueued = true
      Qt.callLater(root._applyPanelDrag)
    }
  }

  function _applyPanelDrag() {
    root._panelDragQueued = false
    if (!root._panelResizing || root._panelDragPendingX < 0) return
    const sceneX = root._panelDragPendingX
    root._panelDragPendingX = -1
    root._resizePanel(sceneX)
  }

  function _panelDragReleased() {
    root._applyPanelDrag()
    root._panelResizing = false
    root._panelContentDragWidth = -1
    // A grab mid-slide froze the slide Behavior; land it now.
    root._syncPanelSlide()
    root._commitPanelWidth()
  }

  function _finishPanelWidthCommit() {
    const w = root._panelCommitWidth
    root._panelCommitWidth = -1
    root._panelDragWidth = -1
    if (w > 0 && root.panelShown)
      root.layoutRightMargin = w
  }

  function _commitPanelWidth() {
    if (root.controller === null || root._panelDragWidth <= 0) return
    const w = Math.round(root._panelDragWidth)
    root._panelCommitWidth = w
    root.controller.setSetting("queuePanelWidth", w)
    // The drag width stays visual until the setting lands
    // (onPanelWidthChanged finishes the commit); the page margin
    // moves only then, in the same single step.
    if (root.panelWidth === w) root._finishPanelWidthCommit()
  }

  onPanelWidthChanged: {
    if (root._panelCommitWidth > 0 && !root._panelResizing
        && root.panelWidth === root._panelCommitWidth) {
      root._finishPanelWidthCommit()
    } else if (root.panelShown && root._panelSlide === 1
        && !root._panelResizing && root._panelDragWidth < 0) {
      root.layoutRightMargin = root.panelWidth
    }
  }

  // Slide-finished edge (opening): the page takes its narrowed
  // footprint only now, under the landed panel. Motion-off snaps
  // _panelSlide to 1, so this edge still fires and commits.
  on_PanelSlideChanged: {
    if (root.panelShown && root._panelSlide === 1
        && !root._panelResizing)
      root.layoutRightMargin = root.panelWidth
  }

  onPanelShownChanged: {
    if (root.controller !== null)
      root.controller.noteQueueVisible(root.panelShown)
    if (root.panelShown) {
      // Opening: keep the old margin while sliding; the step
      // commits on the slide-finished edge above. Commit here if
      // motion is off or a resize reverses the close before it moves.
      if (!MotionPolicy.enabled || root._panelSlide === 1)
        root.layoutRightMargin = root.panelWidth
    } else {
      // Slide-started edge (closing): the page reflows once,
      // now, under the still-covering panel; then it slides out.
      root.layoutRightMargin = 28
    }
    root._syncPanelSlide()
  }

  function requestClose() {
    if (typeof app !== "undefined" && app !== null) app.closeWindow()
    return true
  }

  function _pageSource(page) {
    switch (page) {
    case "search": return Qt.resolvedUrl("SearchPage.qml")
    case "library": return Qt.resolvedUrl("LibraryPage.qml")
    case "liked": return Qt.resolvedUrl("LikedPage.qml")
    case "explore": return Qt.resolvedUrl("ExplorePage.qml")
    case "page": return Qt.resolvedUrl("PagePage.qml")
    case "downloads": return Qt.resolvedUrl("DownloadsPanel.qml")
    case "local": return Qt.resolvedUrl("LocalLibraryPage.qml")
    case "podcast": return Qt.resolvedUrl("PodcastPage.qml")
    case "episode": return Qt.resolvedUrl("EpisodePage.qml")
    // No "settings" page: settings is a popup over the current
    // page (see settingsPopupLoader below), never a page source.
    case "detail": return Qt.resolvedUrl("DetailPage.qml")
    default: return Qt.resolvedUrl("HomePage.qml")
    }
  }

  function _loadPage() {
    if (root.controller === null) return
    root._loadPageFor(root.controller.page)
  }

  function _loadPageFor(page) {
    if (root.controller === null) return
    pageLoader.setSource(root._pageSource(page),
                         { controller: root.controller })
  }

  // Conventional paging of the open page's scroller (Home/End/
  // PgUp/PgDn): pages expose flickItem; SearchPage's active
  // scroller rides its wheel boost target. Returns true when a
  // scroller took the key.
  function _pageScrollKey(key) {
    const page = pageLoader.item
    if (page === null || page === undefined) return false
    // qmllint disable missing-property
    let flick = page.flickItem ?? null
    if (flick === null || flick === undefined) {
      const boost = page.wheelBoostItem ?? null
      if (boost !== null && boost !== undefined)
        flick = boost.scrollTarget ?? null
    }
    // qmllint enable missing-property
    if (flick === null || flick === undefined) return false
    const minY = flick.originY ?? 0
    const maxY = minY + Math.max(0, flick.contentHeight - flick.height)
    if (key === Qt.Key_Home) flick.contentY = minY
    else if (key === Qt.Key_End) flick.contentY = maxY
    else if (key === Qt.Key_PageUp)
      flick.contentY = Math.max(minY, flick.contentY - flick.height)
    else if (key === Qt.Key_PageDown)
      flick.contentY = Math.min(maxY, flick.contentY + flick.height)
    else return false
    return true
  }

  Component.onCompleted: {
    // Settle at the persisted state with no opening animation:
    // a reopened window with the panel left open starts landed.
    root._syncPanelSlide()
    root.layoutRightMargin = root.panelShown ? root.panelWidth : 28
    if (root.controller !== null) {
      root.controller.attach()
      root.controller.noteQueueVisible(root.panelShown)
      // The rail lock is read before the settings popup ever opens.
      root.controller.loadSettings()
    }
  }

  Component.onDestruction: {
    if (root.controller !== null) root.controller.detach()
  }

  property Item contentRoot: Item {
    id: content

    parent: root.surface ? root.surface.contentItem : null
    opacity: root.surface ? root.surface.contentOpacity : 1
    anchors.fill: parent
    focus: true

    Keys.onPressed: event => {
      const c = root.controller
      if (c === null) return
      if (event.key === Qt.Key_Escape) {
        // The settings popup is modal over its page: Escape runs
        // its own close path (diagnostics sub-view first, then
        // the card) ahead of every other transient.
        if (c.settingsOpen) {
          const popup = settingsPopupLoader.item
          // qmllint disable missing-property
          if (popup !== null && popup !== undefined
              && typeof popup.handleEscape === "function")
            popup.handleEscape()
          // qmllint enable missing-property
          event.accepted = true
          return
        }
        if (browseMenu.opened) {
          browseMenu.close()
          event.accepted = true
        } else if (c.pendingPlaylistDelete !== null
            && c.pendingPlaylistDelete !== undefined) {
          c.dismissDeletePlaylist()
          event.accepted = true
        } else if (c.artworkExpanded) {
          c.closeArtwork()
          event.accepted = true
        } else if (c.page === "detail") {
          c.closeDetail()
          event.accepted = true
        } else if (c.page === "page") {
          c.closePage()
          event.accepted = true
        } else if (c.page === "podcast") {
          c.closePodcast()
          event.accepted = true
        } else if (c.page === "episode") {
          c.closeEpisode()
          event.accepted = true
        } else if (c.page === "local" && c.localCanGoBack) {
          c.backLocalLibrary()
          event.accepted = true
        } else if (c.queuePanelPref) {
          c.closeQueuePanel()
          event.accepted = true
        }
        return
      }
      // While the settings popup is up it owns the keyboard: keys
      // its fields and buttons consume never reach here, and the
      // rest (Space, arrows, walk) must not drive playback or
      // navigation behind the scrim.
      if (c.settingsOpen) return
      // Global shortcuts (modal dialogs ahead own the keyboard):
      // Ctrl+F search tab (refocus when already there), Ctrl+L
      // lyrics, Alt+F the local page's search field, Alt+1..9
      // switch rail tabs by order, and conventional
      // Home/End + PgUp/PgDn paging.
      if (!c.creditsOpen && c.pendingPlaylistDelete === null) {
        const ctrlMod = (event.modifiers & Qt.ControlModifier) !== 0
        const altMod = (event.modifiers & Qt.AltModifier) !== 0
        if (ctrlMod && event.key === Qt.Key_F) {
          if (c.page === "search") {
            const page = pageLoader.item
            // qmllint disable missing-property
            if (page !== null && page !== undefined
                && typeof page.focusSearch === "function")
              page.focusSearch()
            // qmllint enable missing-property
          } else {
            c.setPage("search")
          }
          event.accepted = true
          return
        }
        if (ctrlMod && event.key === Qt.Key_L) {
          c.toggleLyrics()
          event.accepted = true
          return
        }
        if (altMod && event.key >= Qt.Key_1 && event.key <= Qt.Key_9) {
          const tabIdx = event.key - Qt.Key_1
          if (tabIdx < root.tabs.length) {
            root.activateNav(root.tabs[tabIdx].key)
            event.accepted = true
            return
          }
        }
        if (altMod && event.key === Qt.Key_F && c.page === "local") {
          const page = pageLoader.item
          // qmllint disable missing-property
          if (page !== null && page !== undefined
              && typeof page.focusLocalSearch === "function")
            page.focusLocalSearch()
          // qmllint enable missing-property
          event.accepted = true
          return
        }
        if (!ctrlMod && !altMod
            && (event.modifiers & Qt.MetaModifier) === 0
            && (event.key === Qt.Key_Home || event.key === Qt.Key_End
                || event.key === Qt.Key_PageUp
                || event.key === Qt.Key_PageDown)) {
          // A text field's caret owns Home/End while editing.
          const focusItem = root.window !== null && root.window !== undefined
            ? root.window.activeFocusItem : null
          const caretOwns = (event.key === Qt.Key_Home
              || event.key === Qt.Key_End)
            && focusItem !== null && focusItem !== undefined
            && focusItem instanceof TextInput
          if (!caretOwns && root._pageScrollKey(event.key)) {
            event.accepted = true
            return
          }
        }
      }
      if (event.key === Qt.Key_Space && event.modifiers === Qt.NoModifier) {
        c.togglePlay()
        event.accepted = true
        return
      }
      if (event.key === Qt.Key_Up || event.key === Qt.Key_Down) {
        // Tab walk, AudioSettings style — but a text field's caret
        // owns its arrows: an unaccepted Up/Down that reaches us
        // with a TextInput holding focus is editing, not walking.
        // (An accepted key never reaches this handler at all; the
        // guard covers the propagation path.)
        if (event.accepted) return
        if ((event.modifiers & (Qt.ControlModifier | Qt.AltModifier
            | Qt.MetaModifier)) !== 0)
          return
        const focusItem = root.window !== null && root.window !== undefined
          ? root.window.activeFocusItem : null
        if (focusItem !== null && focusItem !== undefined
            && focusItem instanceof TextInput)
          return
        root.stepTab(event.key === Qt.Key_Down ? 1 : -1)
        event.accepted = true
        return
      }
      if (event.key === Qt.Key_Left || event.key === Qt.Key_Right) {
        const dir = event.key === Qt.Key_Left ? -1 : 1
        if ((event.modifiers & Qt.ControlModifier) !== 0) {
          if (dir < 0) c.previousTrack()
          else c.nextTrack()
        } else if (event.modifiers === Qt.NoModifier) {
          c.seekTo(c.position + dir * 5)
        } else {
          return
        }
        event.accepted = true
      }
    }

    // A tap anywhere in the window content releases the search
    // field's focus when it lands outside the field (the page
    // owns the field and its geometry; the window only routes
    // the tap point through). Taps inside the field keep it.
    // A left tap on empty space clears the track-row selection the
    // user made in the page's lists (selectedRow / selectedIndex).
    // A point is empty when no enabled pointer target under it takes
    // left clicks: a MouseArea accepting the left button, a native
    // control (Button, ScrollBar, Slider, TextField; they expose
    // `pressed`), or an item carrying a TapHandler or DragHandler.
    // Hover-only areas (acceptedButtons Qt.NoButton) do not count.
    function _acceptsLeftPress(buttonFlags) {
      return (buttonFlags & Qt.LeftButton) !== 0
    }

    function _isPointerTarget(item) {
      const name = String(item)
      if (name.indexOf("QQuickMouseArea") === 0)
        return item.acceptedButtons !== undefined
          && content._acceptsLeftPress(item.acceptedButtons)
      if ("pressed" in item && !(item instanceof Flickable))
        return true
      const res = item.resources
      for (let i = 0; i < res.length; i++) {
        const handler = res[i]
        if (handler === contentTap || handler.enabled === false)
          continue
        const kind = String(handler)
        if ((kind.indexOf("TapHandler") >= 0 || kind.indexOf("DragHandler") >= 0)
            && (handler.acceptedButtons === undefined
                || content._acceptsLeftPress(handler.acceptedButtons)))
          return true
      }
      return false
    }

    function _pointerTargetAt(item, pointInContent, inheritedEnabled) {
      if (item === null || item === undefined || !item.visible)
        return false
      const p = item.mapFromItem(content, pointInContent.x, pointInContent.y)
      const inside = p.x >= 0 && p.y >= 0 && p.x < item.width && p.y < item.height
      // A clipping item hides its children outside its own bounds.
      if (item.clip && !inside)
        return false
      const live = inheritedEnabled && item.enabled
      if (live && inside && content._isPointerTarget(item))
        return true
      const kids = item.children
      for (let i = 0; i < kids.length; i++) {
        if (content._pointerTargetAt(kids[i], pointInContent, live))
          return true
      }
      return false
    }

    function _clearListSelection(item) {
      if (item === null || item === undefined)
        return
      // qmllint disable missing-property
      if (typeof item.selectedRow === "number")
        item.selectedRow = -1
      if (typeof item.selectedIndex === "number")
        item.selectedIndex = -1
      // qmllint enable missing-property
      const kids = item.children
      for (let i = 0; i < kids.length; i++)
        content._clearListSelection(kids[i])
    }

    TapHandler {
      id: contentTap

      onTapped: eventPoint => {
        const page = pageLoader.item
        if (page !== null && page !== undefined && pageLoader.enabled
            && !content._pointerTargetAt(content,
              Qt.point(eventPoint.position.x, eventPoint.position.y), true))
          content._clearListSelection(page)
        // qmllint disable missing-property
        if (page === null || page === undefined
            || typeof page.releaseSearchFocusOutside !== "function")
          return
        const p = page.mapFromItem(content, eventPoint.position.x,
          eventPoint.position.y)
        page.releaseSearchFocusOutside(p)
        // qmllint enable missing-property
      }
    }

  // Ctrl+, toggles the settings popup, the shortcut the file manager
  // and text editor use for their settings cards. It rides Shortcut
  // dispatch so it also works while a text field (search) has focus.
  // Closing goes through the popup's own close path, called twice:
  // the first call leaves the diagnostics sub-view when it is up,
  // and the second starts the card's reveal out (a no-op once the
  // card is already closing). Credits and the playlist-delete
  // confirmation own the keyboard, so the toggle waits behind them.
  Shortcut {
    sequence: "Ctrl+,"
    context: Qt.WindowShortcut
    enabled: root.controller !== null && !root.controller.creditsOpen
      && root.controller.pendingPlaylistDelete === null
    onActivated: {
      const c = root.controller
      if (c === null) return
      if (c.settingsOpen) {
        const popup = settingsPopupLoader.item
        // qmllint disable missing-property
        if (popup !== null && popup !== undefined
            && typeof popup.handleEscape === "function") {
          popup.handleEscape()
          popup.handleEscape()
        } else {
          c.closeSettings()
        }
        // qmllint enable missing-property
        return
      }
      if (browseMenu.opened) browseMenu.close()
      c.openSettings()
    }
  }

  // Ctrl+Shift+R force-fetches fresh backend data (outside-the-app
  // library edits, etc.), bypassing the browse cache.
  Shortcut {
    sequence: "Ctrl+Shift+R"
    context: Qt.WindowShortcut
    enabled: root.tabShortcutArmed
    onActivated: if (root.controller !== null) root.controller.forceFetch()
  }

  Shortcut {
    sequence: "Alt+1"; context: Qt.WindowShortcut
    enabled: root.tabShortcutArmed
    onActivated: root.activateTabAt(0)
  }
  Shortcut {
    sequence: "Alt+2"; context: Qt.WindowShortcut
    enabled: root.tabShortcutArmed
    onActivated: root.activateTabAt(1)
  }
  Shortcut {
    sequence: "Alt+3"; context: Qt.WindowShortcut
    enabled: root.tabShortcutArmed
    onActivated: root.activateTabAt(2)
  }
  Shortcut {
    sequence: "Alt+4"; context: Qt.WindowShortcut
    enabled: root.tabShortcutArmed
    onActivated: root.activateTabAt(3)
  }
  Shortcut {
    sequence: "Alt+5"; context: Qt.WindowShortcut
    enabled: root.tabShortcutArmed
    onActivated: root.activateTabAt(4)
  }
  Shortcut {
    sequence: "Alt+6"; context: Qt.WindowShortcut
    enabled: root.tabShortcutArmed
    onActivated: root.activateTabAt(5)
  }
  Shortcut {
    sequence: "Alt+7"; context: Qt.WindowShortcut
    enabled: root.tabShortcutArmed
    onActivated: root.activateTabAt(6)
  }
  Shortcut {
    sequence: "Alt+8"; context: Qt.WindowShortcut
    enabled: root.tabShortcutArmed
    onActivated: root.activateTabAt(7)
  }
  Shortcut {
    sequence: "Alt+9"; context: Qt.WindowShortcut
    enabled: root.tabShortcutArmed
    onActivated: root.activateTabAt(8)
  }

    // Active page, demand-loaded: only the current page's graph
    // exists, and it unloads when the page changes.
    Loader {
      id: pageLoader

      // Modal dialogs (credits, playlist delete) and the open
      // context menu: the page behind them is inert — disabled
      // subtrees fire no hover handlers, so rows under the
      // scrim/menu stop reacting to the pointer.
      enabled: root.controller === null
        || (!root.controller.creditsOpen
            && root.controller.pendingPlaylistDelete === null
            && !browseMenu.opened)
      // The body keeps the collapsed rail's width in both states;
      // the expanded rail overlays it instead of reflowing it.
      anchors.left: parent.left
      anchors.leftMargin: root.railW
      anchors.right: parent.right
      // Settled footprint only (see layoutRightMargin): peek
      // hover and the slide itself never resize page content.
      anchors.rightMargin: root.layoutRightMargin
      anchors.top: offlineBanner.bottom
      anchors.bottom: playbackBar.top
      opacity: root.tabFade
      // Synchronous on purpose: an async Loader incubates the page
      // tree progressively (delegates can paint in reverse creation
      // order - the page visibly "streams" in from its end). Page
      // graphs are small; construct atomically in one frame instead.
      asynchronous: false

      Component.onCompleted: root._loadPage()

      onStatusChanged: {
        if (status === Loader.Error)
          Log.warn("ytMusic: page failed to load")
      }
    }

    Rectangle {
      id: offlineBanner

      anchors.left: pageLoader.left
      anchors.right: pageLoader.right
      anchors.top: parent.top
      visible: root.controller?.offline === true
      height: visible ? 32 : 0
      color: Ui.solid("background_2")

      Text {
        anchors.left: parent.left
        anchors.leftMargin: Ui.m
        anchors.verticalCenter: parent.verticalCenter
        text: "Offline · Play downloaded music in Local"
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
      }
      Button {
        anchors.right: parent.right
        anchors.rightMargin: Ui.s
        anchors.verticalCenter: parent.verticalCenter
        variant: "ghost"
        label: "Open Local"
        onClicked: root.controller.setPage("local")
      }
    }

    BrowseItemMenu {
      id: browseMenu

      anchors.fill: parent
      controller: root.controller
      z: 240
    }

    // Lyrics overlay, toggled from the playback bar: declared
    // UNDER the banner and bar so its slide-up emerges from behind
    // them. It owns its own visible/slide state from the
    // controller flag (see LyricsPanel); no binding here.
    LyricsPanel {
      id: lyricsPanel

      // Inert behind the modal dialogs and context menu, like
      // the page.
      enabled: root.controller === null
        || (!root.controller.creditsOpen
            && root.controller.pendingPlaylistDelete === null
            && !browseMenu.opened)
      anchors.left: parent.left
      anchors.leftMargin: root.railW
      anchors.right: parent.right
      // Settled footprint only (see layoutRightMargin): peek
      // hover and the slide itself never resize page content.
      anchors.rightMargin: root.layoutRightMargin
      anchors.top: parent.top
      anchors.bottom: playbackBar.top
      controller: root.controller
    }

    // Song-credits dialog (kind:"credits"), opened from item menus.
    CreditsDialog {
      anchors.fill: parent
      z: 40
      controller: root.controller
    }

    // Playlist-delete confirmation dialog, opened from item menus.
    DeletePlaylistDialog {
      anchors.fill: parent
      z: 41
      controller: root.controller
    }

    // The above-bar banner slider: playback errors (scope +
    // message, with their gated Retry/Confirm) take the slot when
    // present; otherwise app notifications (download starts, etc.)
    // show in the same strip. It slides out from behind the player
    // bar (_slideIn drives the translate, one progress value) and
    // overlays the page bottom - page anchors no longer end at its
    // top, so showing it never moves page content. One line,
    // never doubled.
    Rectangle {
      id: errorBanner
      objectName: "ytMusicErrorBanner"

      readonly property bool errorShown: root.controller !== null
        && (root.controller.backendFailed || !root.controller.canPlay
            || root.controller.settingsErrorText !== ""
            || root.controller.likeErrorText !== ""
            || root.controller.playbackErrorText !== "")
      readonly property var currentNotification: root.controller !== null
        && root.controller.notifications.length > 0
        ? root.controller.notifications[0] : null
      readonly property bool shown: errorBanner.errorShown
        || errorBanner.currentNotification !== null
      property real _slideIn: 0

      onShownChanged: errorBanner._slideIn = shown ? 1 : 0
      Component.onCompleted: errorBanner._slideIn = shown ? 1 : 0
      Behavior on _slideIn {
        enabled: MotionPolicy.enabled
        NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
      }
      transform: Translate { y: (1 - errorBanner._slideIn) * 36 }

      anchors.left: parent.left
      anchors.leftMargin: root.railW
      anchors.right: parent.right
      // Settled footprint only (see layoutRightMargin): peek
      // hover and the slide itself never resize page content.
      anchors.rightMargin: root.layoutRightMargin
      anchors.bottom: playbackBar.top
      height: 36
      // Above the page subtree (its scrollbars included) but below
      // the rail (z 3), the artwork overlay (4) and the item menu
      // (240): the strip overlays the page bottom, never the
      // window chrome around it.
      z: 2
      visible: errorBanner._slideIn > 0.01
      // Opaque in both modes: a translucent strip showed the page
      // (and its scrollbar) through the message.
      color: errorBanner.errorShown ? Ui.mix("background_2", "red", 0.12)
        : Ui.solid("background_2")

      // Notification mode: click anywhere on the strip dismisses.
      MouseArea {
        anchors.fill: parent
        enabled: !errorBanner.errorShown
          && errorBanner.currentNotification !== null
        cursorShape: Qt.ArrowCursor
        onClicked: if (root.controller !== null
            && errorBanner.currentNotification !== null)
          root.controller.dismissNotification(
            errorBanner.currentNotification.id)
      }

      Row {
        anchors.fill: parent
        anchors.leftMargin: Ui.m
        anchors.rightMargin: Ui.m
        spacing: Ui.m

        Icon {
          anchors.verticalCenter: parent.verticalCenter
          name: errorBanner.errorShown ? "warning"
            : String(errorBanner.currentNotification?.icon ?? "info")
          size: 15
          colorKey: errorBanner.errorShown ? "red" : "accent"
        }
        Text {
          anchors.verticalCenter: parent.verticalCenter
          width: Math.max(80, parent.width - 180
            - (errorRetryButton.visible ? 76 : 0)
            - (errorConfirmButton.visible ? 90 : 0)
            - (errorSignedButton.visible ? 124 : 0))
          text: !errorBanner.errorShown
            ? (errorBanner.currentNotification !== null
                ? String(errorBanner.currentNotification.text ?? "") : "")
            : root.controller !== null && root.controller.backendFailed
            ? (root.controller.backendFailure !== ""
                ? root.controller.backendFailure
                : "The YT Music backend is unavailable")
            : root.controller === null ? ""
            : root.controller.playbackErrorText !== ""
              ? root.controller.playbackErrorText
            : root.controller.settingsErrorText !== ""
              ? root.controller.settingsErrorText
            : root.controller.likeErrorText !== ""
              ? root.controller.likeErrorText
              : root.controller.playbackUnavailableText
          color: Ui.solid("foreground_0")
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontM
          elide: Text.ElideRight
        }
        Button {
          focusRing: false
          id: errorRetryButton

          anchors.verticalCenter: parent.verticalCenter
          width: implicitWidth
          variant: "outline"
          label: "Retry"
          takesFocus: false
          visible: errorBanner.errorShown && root.controller !== null
            && root.controller.errorRetryable
          onClicked: if (root.controller !== null) root.controller.retryPlayback()
        }
        Button {
          focusRing: false
          id: errorConfirmButton

          anchors.verticalCenter: parent.verticalCenter
          width: implicitWidth
          variant: "primary"
          label: "Confirm"
          takesFocus: false
          visible: errorBanner.errorShown && root.controller !== null
            && root.controller.canConfirmContent
          onClicked: if (root.controller !== null) root.controller.confirmContent()
        }
        Button {
          focusRing: false
          id: errorSignedButton

          anchors.verticalCenter: parent.verticalCenter
          width: implicitWidth
          variant: "primary"
          label: "Play signed-in"
          takesFocus: false
          visible: errorBanner.errorShown && root.controller !== null
            && root.controller.canRetrySigned
          onClicked: if (root.controller !== null) root.controller.confirmSignedPlayback()
        }
        Button {
          focusRing: false
          objectName: "errorBannerUndoButton"

          anchors.verticalCenter: parent.verticalCenter
          width: implicitWidth
          variant: "outline"
          label: String(errorBanner.currentNotification?.actionLabel ?? "")
          takesFocus: false
          visible: !errorBanner.errorShown
            && errorBanner.currentNotification !== null
            && String(errorBanner.currentNotification.actionLabel ?? "") !== ""
          onClicked: {
            const n = errorBanner.currentNotification
            if (n === null || root.controller === null) return
            const fn = n.action
            root.controller.dismissNotification(n.id)
            if (typeof fn === "function") fn()
          }
        }
        Button {
          focusRing: false
          anchors.verticalCenter: parent.verticalCenter
          width: implicitWidth
          label: "Settings"
          visible: errorBanner.errorShown
          onClicked: if (root.controller !== null) root.controller.openSettings()
        }
      }
    }

    // The player panel lifts off the lyrics sheet while that panel is
    // open. A sibling above the lyrics and under the full-width bar leaves
    // only the top edge of the halo visible over the sheet.
    SoftShadow {
      host: playbackBar
      z: 1
      visible: lyricsPanel.panelPresent
      radius: 0
      blur: 18
      spread: 0
      color: "#40000000"
    }

    PlaybackBar {
      id: playbackBar

      // Full width under the rail, mpd-player style: the rail stops
      // at the bar's top instead of the bar reflowing around it.
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.bottom: parent.bottom
      controller: root.controller
    }

    // ---------- right sidebar: the queue panel ----------
    // mpd-player's rightPanel pattern: always in the layout, a
    // 28px peek strip when closed (hover slides it to 84px with the
    // content faded, click pins it open), the persisted width when
    // shown; the body takes the settled footprint (see
    // layoutRightMargin). Toggled from the playback bar, the
    // panel's own hide chevron, peek click and Escape.
    // Faint halo outside the clipped panel: mirror the slide transform so
    // it follows the panel and stays visible over the closed peek strip.
    SoftShadow {
      host: rightPanel
      z: 1
      radius: 0
      blur: 14
      spread: 0
      color: "#33000000"
      transform: Translate { x: root.panelSlideOffset }
    }

    Rectangle {
      id: rightPanel

      // Hover hint: the closed peeking strip slides out a little
      // while hovered, its content faded, without changing the
      // persisted toggle. Both hover sources count.
      // No peek expansion while the queue is empty: there is
      // nothing to preview (the strip shows the blocked cursor).
      readonly property bool peekOpen: (panelHover.hovered || peekHover.hovered)
        && !VbContext.contextMenu.hoverBlocked
        && root.panelFits && !root.queueEmpty

      anchors.right: parent.right
      anchors.top: parent.top
      anchors.bottom: playbackBar.top
      // Laid out at the full visual width; the slide is a
      // Translate (root._panelSlide), never a width tween, so
      // nothing underneath reflows per frame. Opaque and above
      // the page (z 2) for the whole slide: the single reflow
      // step happens under this covering panel.
      width: root.panelVisualWidth
      transform: Translate {
        x: root.panelSlideOffset
      }
      z: 2
      color: Ui.solid("background_1")
      clip: true
      // Inert while a context menu is open anywhere (its rows
      // must not hover-react under the menu), like the page.
      enabled: !browseMenu.opened

      HoverHandler {
        id: panelHover
        enabled: !VbContext.contextMenu.hoverBlocked
      }

      onPeekOpenChanged: {
        if (!root.panelShown && root.controller !== null)
          root.controller.noteQueueVisible(peekOpen)
        root._syncPanelSlide()
      }

      Rectangle {
        anchors.left: parent.left
        anchors.top: parent.top
        anchors.bottom: parent.bottom
        width: 1
        color: (panelResizeArea.containsMouse
            && !VbContext.contextMenu.hoverBlocked)
            || panelResizeArea.pressed
          ? Ui.tint("accent", 0.45) : Ui.tint("foreground_1", 0.13)

        Behavior on color {
          enabled: MotionPolicy.enabled
          ColorAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }
      }

      // Input backdrop: empty panel areas swallow clicks here
      // (below QueuePanel, above the page) instead of passing
      // them to the entry under the expanded sidebar.
      MouseArea {
        objectName: "panelBackdrop"

        anchors.fill: parent
        acceptedButtons: Qt.LeftButton | Qt.RightButton | Qt.MiddleButton
        onClicked: mouse => mouse.accepted = true
      }

      // No visibility gate on the content: it popped a frame
      // mid-animation (threshold crossing while the slide was
      // still traveling). The panel's own clip + the translate
      // carry the slide transition.
      //
      // Drag preview ("Neighbors that share space"): while
      // resizing, the content keeps the layout width latched at
      // press, anchored to the panel's right edge and clipped
      // by the live surface — narrower hides its left part,
      // wider reveals background. No row re-lays out per pointer
      // move; release commits once. The slight fade while
      // dragging marks the preview as a preview.
      QueuePanel {
        id: queuePanel

        anchors.right: parent.right
        anchors.top: parent.top
        anchors.bottom: parent.bottom
        width: root._panelResizing && root._panelContentDragWidth > 0
          ? root._panelContentDragWidth : parent.width
        controller: root.controller
        panelOpened: root.panelShown
        // Dimmed whenever closed — resting strip and hover peek
        // alike; only the pinned-open panel is at full strength.
        opacity: (root.panelShown ? 1 : 0.35)
          * (root._panelResizing ? 0.6 : 1)
        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }
        enabled: root.panelShown
      }

      // The queue-scroll keeper: remember the new current entry and
      // seat its row once the reloaded window lands (deferred so the
      // ListView model swap has settled). Under shuffle the row glides
      // to centre through the panel's own WheelBoost animation, so a
      // wheel boost can never fight it over contentY.
      Connections {
        target: root.controller
        ignoreUnknownSignals: true

        function onCurrentEntryIdChanged() {
          root._queueScrollEntry = String(root.controller?.currentEntryId ?? "")
        }

        function onQueueEntriesChanged() {
          if (root._queueScrollEntry === "") return
          Qt.callLater(root._flushQueueScroll)
        }
      }
    }

    // Panel resizer: a 10px handle inside the panel's left edge, the
    // FileManager/mpd-player pattern. Dragging updates the live
    // width; the persisted width commits on release.
    Rectangle {
      id: panelResizer

      x: rightPanel.x + root.panelSlideOffset
      width: 10
      anchors.top: parent.top
      anchors.bottom: playbackBar.top
      z: 20
      visible: root.panelShown
      color: "transparent"

      MouseArea {
        id: panelResizeArea

        anchors.fill: parent
        enabled: root.controller === null || !root.controller.artworkExpanded
        hoverEnabled: true
        acceptedButtons: Qt.LeftButton
        preventStealing: true
        cursorShape: Qt.SplitHCursor
        onPressed: mouse =>
          root._panelDragPressed(mapToItem(root.contentRoot, mouse.x, 0).x)
        onPositionChanged: mouse => {
          if (!pressed) return
          root._panelDragMoved(mapToItem(root.contentRoot, mouse.x, 0).x)
        }
        onReleased: root._panelDragReleased()
        onCanceled: root._panelDragReleased()
      }
    }

    // Peeking strip: when the panel is closed (or forced hidden by
    // a narrow window) a slim edge strip with a chevron stays
    // visible; the strip opens the panel when it fits.
    Item {
      id: panelPeek

      // Above rightPanel (z 2): the chevron rides over the
      // dimmed resting/peeking content instead of under its
      // opaque surface.
      z: 3
      enabled: !browseMenu.opened
      x: rightPanel.x + root.panelSlideOffset
      width: Math.max(0, rightPanel.width - root.panelSlideOffset)
      anchors.top: parent.top
      anchors.bottom: playbackBar.top
      visible: !root.panelShown

      Item {
        anchors.left: parent.left
        anchors.top: parent.top
        anchors.bottom: parent.bottom
        width: 28

        Icon {
          objectName: "panelPeekChevron"

          anchors.centerIn: parent
          name: "chevron-left"
          size: 17
          colorKey: "foreground_0"
          // Half-strength at rest, full foreground while peeking.
          opacity: !root.panelFits ? Ui.disabledOpacity
            : (rightPanel.peekOpen ? 1 : 0.5)
        }
      }

      HoverHandler {
        id: peekHover
        enabled: !VbContext.contextMenu.hoverBlocked
      }

      MouseArea {
        anchors.fill: parent
        hoverEnabled: true
        enabled: root.controller === null || !root.controller.artworkExpanded
        cursorShape: root.panelFits && !root.queueEmpty
          ? Qt.ArrowCursor : Qt.ForbiddenCursor
        onClicked: if (root.panelFits && !root.queueEmpty && root.controller !== null) {
          // Manual open wins over the empty-queue auto-hide.
          root._queueAutoHidden = false
          root.controller.setSetting("queuePanelShown", true)
        }
      }

      ToolTip {
        anchorItem: panelPeek
        text: "Panel hidden: window too narrow"
        open: !root.panelFits && peekHover.hovered
          && !VbContext.contextMenu.hoverBlocked
        side: "left"
      }
    }

    // Enlarged artwork overlay: dimmed backdrop over the whole
    // window, the large tier preserveAspectFit within ~80%, any
    // click (or Escape, in the content key handler) closes.
    Item {
      id: artworkOverlay

      anchors.fill: parent
      z: 4
      visible: root.controller !== null && root.controller.artworkExpanded

      Rectangle {
        anchors.fill: parent
        color: Ui.tint("background_0", 0.78)
      }
      Image {
        id: expandedArt

        anchors.centerIn: parent
        width: Math.min(parent.width * 0.8, parent.height * 0.8)
        height: Math.min(parent.width * 0.8, parent.height * 0.8)
        asynchronous: true
        cache: true
        fillMode: Image.PreserveAspectFit
        readonly property string expandedArtUrl: root.controller !== null
          ? (root.controller.artworkExpandedUrl !== ""
              ? root.controller.artworkExpandedUrl
              : root.controller.currentArtworkUrl) : ""
        onStatusChanged: if (status === Image.Error
            && root.controller !== null)
          root.controller.invalidateArtwork(expandedArtUrl, 640)
        sourceSize.width: 640
        sourceSize.height: 640
        source: root.controller !== null
          ? root.controller.artworkSourceForUrl(expandedArtUrl, 640) : ""
      }
      // Hover capture too: without it the page under the dim
      // kept reacting to the pointer (card zoom, row lanes).
      MouseArea {
        anchors.fill: parent
        hoverEnabled: true
        acceptedButtons: Qt.LeftButton | Qt.RightButton | Qt.MiddleButton
        cursorShape: Qt.ArrowCursor
        onClicked: mouse => {
          if (mouse.button === Qt.LeftButton && root.controller !== null)
            root.controller.closeArtwork()
        }
      }
    }

    // ---------- rail (plain, AudioSettings/mpd-player pattern) ----------
    SoftShadow {
      host: rail
      blur: 14
      color: "#33000000"
    }

    Rectangle {
      id: rail

      anchors.left: parent.left
      anchors.top: parent.top
      anchors.bottom: playbackBar.top
      // Expansion latches: entering via the NAV zone opens the
      // rail and it stays open while the cursor is anywhere in it
      // (including the back row); the back row alone never expands
      // a collapsed rail entered from outside. The latch releases
      // when the cursor leaves the rail entirely.
      property bool railExpandedLatch: false
      width: (railExpandedLatch || navAreaHover.hovered)
        && !VbContext.contextMenu.hoverBlocked
        && !(root.controller !== null && root.controller.sidebarLockedSetting === true)
        ? root.railOpenW : root.railW

      // Input backdrop: the expanded rail overlays the page, so
      // clicks (context menu included) on its empty areas must
      // land here, never on the entry underneath. Declared first
      // so every rail row/button stays above it.
      MouseArea {
        objectName: "railBackdrop"

        anchors.fill: parent
        acceptedButtons: Qt.LeftButton | Qt.RightButton | Qt.MiddleButton
        onClicked: mouse => mouse.accepted = true
      }

      HoverHandler {
        id: railHover

        enabled: !VbContext.contextMenu.hoverBlocked
        acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
        onHoveredChanged: {
          if (!hovered) rail.railExpandedLatch = false
        }
      }
      z: 3
      color: Ui.solid("background_1")
      clip: true

      Behavior on width {
        enabled: MotionPolicy.enabled
        NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
      }

      readonly property real openness: Math.max(0, Math.min(1,
        (rail.width - root.railW) / (root.railOpenW - root.railW)))
      // Selection follows the controller's tab claim, not the raw
      // page: detail/generic excursions keep their originating tab
      // lit; only an explicit switch to another tab (or settings,
      // which claims none) moves it.
      readonly property int selectedIndex: {
        const c = root.controller
        if (c === null) return -1
        for (let i = 0; i < root.tabs.length; i++) {
          if (root.tabs[i].key === c.selectedTabKey) return i
        }
        return -1
      }

      readonly property bool backAvailable: root.controller !== null
        && (root.controller.page === "detail" || root.controller.page === "page"
          || root.controller.page === "podcast"
          || root.controller.page === "episode")

      // Back row pinned at the rail top, above a separator. It
      // never expands the rail by itself (see width binding).
      Column {
        id: backCol

        anchors.left: parent.left
        anchors.top: parent.top
        anchors.topMargin: Ui.m
        width: rail.width
        spacing: Ui.s / 2
        // Always present; dimmed and inert when there is nowhere
        // to go back to (tabs other than detail/generic pages).

        Item {
          id: backRow

          width: parent.width
          height: 36

          Rectangle {
            anchors.fill: parent
            anchors.leftMargin: Ui.s / 2
            anchors.rightMargin: Ui.s / 2
            radius: RoundingPolicy.radius
            color: rail.backAvailable && backHover.hovered
              ? Ui.tint("foreground_1", 0.06) : "transparent"
          }
          Icon {
            x: Math.round((root.railW - 18) / 2)
            anchors.verticalCenter: parent.verticalCenter
            name: "chevron-left"
            size: 18
            colorKey: "foreground_0"
            opacity: rail.backAvailable ? 1 : 0.35
          }
          Text {
            x: Math.round((root.railW - 18) / 2) + 18 + Ui.m
            anchors.verticalCenter: parent.verticalCenter
            width: Math.max(0, root.railOpenW - x - Ui.m)
            text: "Back"
            color: Ui.tint("foreground_1", 0.8)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontM
            elide: Text.ElideRight
            maximumLineCount: 1
            opacity: rail.openness * (rail.backAvailable ? 1 : 0.35)
          }
          HoverHandler {
            id: backHover
            enabled: !VbContext.contextMenu.hoverBlocked
            acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
            cursorShape: rail.backAvailable ? Qt.ArrowCursor
              : Qt.ForbiddenCursor
          }
          MouseArea {
            anchors.fill: parent
            enabled: rail.backAvailable
            cursorShape: rail.backAvailable ? Qt.ArrowCursor
              : Qt.ForbiddenCursor
            onClicked: {
              if (root.controller === null) return
              if (root.controller.page === "detail")
                root.controller.closeDetail()
              else if (root.controller.page === "page")
                root.controller.closePage()
              else if (root.controller.page === "podcast")
                root.controller.closePodcast()
              else if (root.controller.page === "episode")
                root.controller.closeEpisode()
            }
          }
        }
        Item {
          width: parent.width
          height: 13

          Rectangle {
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            height: 1
            color: Ui.tint("foreground_1", 0.08)
          }
        }
      }

      Rectangle {
        anchors.right: parent.right
        anchors.top: parent.top
        anchors.bottom: parent.bottom
        width: 1
        color: Ui.tint("foreground_1", 0.08)
      }

      // Travelling selection surface: one glider for the whole rail.
      Item {
        id: navSelection

        x: Ui.s / 2
        y: Ui.m + backCol.height + Ui.s / 2
          + Math.max(0, rail.selectedIndex) * (36 + Ui.s / 2)
        width: Math.max(0, rail.width - Ui.s)
        height: 36
        visible: rail.selectedIndex >= 0

        Behavior on y {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
        }

        Rectangle {
          anchors.fill: parent
          radius: RoundingPolicy.radius
          color: Ui.tint("accent", 0.12)
        }
        Rectangle {
          anchors.left: parent.left
          anchors.verticalCenter: parent.verticalCenter
          width: 2
          height: 16
          radius: 1
          color: Ui.solid("accent")
        }
      }

      Column {
        id: railNav

        anchors.left: parent.left
        anchors.top: parent.top
        anchors.topMargin: Ui.m + backCol.height + Ui.s / 2
        width: rail.width
        spacing: Ui.s / 2

        HoverHandler {
          id: navAreaHover
          enabled: !VbContext.contextMenu.hoverBlocked
          acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
          onHoveredChanged: {
            if (hovered) rail.railExpandedLatch = true
          }
        }

        Repeater {
          model: root.tabs

          delegate: Item {
            id: navRow

            required property var modelData
            required property int index

            readonly property bool selected: rail.selectedIndex === navRow.index
            readonly property bool hovered: navHover.hovered
              && !VbContext.contextMenu.hoverBlocked
            readonly property bool disabled: navRow.modelData.disabled === true
            readonly property int iconX: Math.round((root.railW - 18) / 2)
            readonly property int labelX: navRow.iconX + 18 + Ui.m

            width: railNav.width
            height: 36

            Rectangle {
              anchors.fill: parent
              anchors.leftMargin: Ui.s / 2
              anchors.rightMargin: Ui.s / 2
              radius: RoundingPolicy.radius
              color: navRow.hovered && !navRow.selected && !navRow.disabled
                ? Ui.tint("foreground_1", 0.06) : "transparent"
            }

            Icon {
              x: navRow.iconX
              anchors.verticalCenter: parent.verticalCenter
              // Liked glyph follows selection like every tab: outline
              // heart idle, filled heart in red when active.
              name: String(navRow.modelData.key ?? "") === "liked"
                ? (navRow.selected ? "heart-filled" : "heart")
                : navRow.modelData.icon
              size: 18
              colorKey: String(navRow.modelData.key ?? "") === "liked"
                && navRow.selected ? "red"
                : navRow.selected ? "accent" : "foreground_1"
              opacity: navRow.disabled ? Ui.disabledOpacity : 1
            }
            // Busy sweep over the Downloads tab glyph while a job
            // is queued/transferring (the statusbar downloader's
            // top-to-bottom frame switching, shared IconSweep).
            IconSweep {
              x: navRow.iconX
              anchors.verticalCenter: parent.verticalCenter
              visible: String(navRow.modelData.key ?? "") === "downloads"
              canvas: 18
              iconName: "download"
              active: visible && root.controller !== null
                && root.controller.downloadCounts.active
                  + root.controller.downloadCounts.queued > 0
            }

            Text {
              x: navRow.labelX
              anchors.verticalCenter: parent.verticalCenter
              width: Math.max(0, root.railOpenW - x - Ui.m)
              text: navRow.modelData.label
              color: navRow.selected ? Ui.solid("foreground_0") : Ui.tint("foreground_1", 0.8)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontM
              font.bold: navRow.selected
              elide: Text.ElideRight
              maximumLineCount: 1
              opacity: rail.openness * (navRow.disabled ? Ui.disabledOpacity : 1)
            }

            HoverHandler {
              id: navHover

              enabled: !VbContext.contextMenu.hoverBlocked
              cursorShape: navRow.disabled
                ? Qt.ForbiddenCursor : Qt.ArrowCursor
            }

            ToolTip {
              anchorItem: navRow
              text: String(navRow.modelData.disabledTip ?? "")
              open: navRow.disabled && navRow.hovered
              side: "right"
            }

            MouseArea {
              anchors.fill: parent
              enabled: !navRow.disabled
              cursorShape: Qt.ArrowCursor
              onClicked: root.activateNav(navRow.modelData.key)
            }
          }
        }
      }

      // Settings row above the lock; paints its own selected state
      // while the popup is up (the nav glider keeps its tab lit).
      Item {
        id: railSettingsRow

        anchors.left: parent.left
        anchors.right: parent.right
        anchors.bottom: railLock.top
        anchors.bottomMargin: Ui.s
        height: 36

        readonly property bool selected: root.controller !== null
          && root.controller.settingsOpen === true
        readonly property int iconX: Math.round((root.railW - 18) / 2)

        Rectangle {
          anchors.fill: parent
          anchors.leftMargin: Ui.s / 2
          anchors.rightMargin: Ui.s / 2
          radius: RoundingPolicy.radius
          color: railSettingsRow.selected ? Ui.tint("accent", 0.12)
            : (settingsHover.hovered ? Ui.tint("foreground_1", 0.06) : "transparent")
        }

        Icon {
          x: railSettingsRow.iconX
          anchors.verticalCenter: parent.verticalCenter
          name: "settings"
          size: 18
          colorKey: railSettingsRow.selected ? "accent" : "foreground_1"
        }

        Text {
          x: railSettingsRow.iconX + 18 + Ui.m
          anchors.verticalCenter: parent.verticalCenter
          width: Math.max(0, root.railOpenW - x - Ui.m)
          text: "Settings"
          color: railSettingsRow.selected ? Ui.solid("foreground_0")
            : Ui.tint("foreground_1", 0.8)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontM
          font.bold: railSettingsRow.selected
          elide: Text.ElideRight
          maximumLineCount: 1
          opacity: rail.openness
        }

        HoverHandler {
          id: settingsHover
          enabled: !VbContext.contextMenu.hoverBlocked
          cursorShape: Qt.ArrowCursor
        }

        MouseArea {
          anchors.fill: parent
          cursorShape: Qt.ArrowCursor
          onClicked: root.activateNav("settings")
        }
      }

      // The lock: on = locked shut (icons only, hover does not open).
      Item {
        id: railLock

        anchors.left: parent.left
        anchors.right: parent.right
        anchors.bottom: parent.bottom
        anchors.bottomMargin: Ui.m
        height: 36

        readonly property bool locked: root.controller !== null
          && root.controller.sidebarLockedSetting === true
        readonly property int iconX: Math.round((root.railW - 18) / 2)

        Rectangle {
          anchors.fill: parent
          anchors.leftMargin: Ui.s / 2
          anchors.rightMargin: Ui.s / 2
          radius: RoundingPolicy.radius
          color: lockHover.hovered ? Ui.tint("foreground_1", 0.06) : "transparent"
        }

        Icon {
          x: railLock.iconX
          anchors.verticalCenter: parent.verticalCenter
          name: railLock.locked ? "lock" : "lock-keyhole-open"
          size: 18
          colorKey: railLock.locked ? "accent" : "foreground_1"
        }

        Text {
          x: railLock.iconX + 18 + Ui.m
          anchors.verticalCenter: parent.verticalCenter
          width: Math.max(0, root.railOpenW - x - Ui.m)
          text: railLock.locked ? "Locked" : "Unlocked"
          color: Ui.tint("foreground_1", 0.75)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontM
          elide: Text.ElideRight
          maximumLineCount: 1
          opacity: rail.openness
        }

        HoverHandler {
          id: lockHover
          enabled: !VbContext.contextMenu.hoverBlocked
          cursorShape: Qt.ArrowCursor
        }

        ToolTip {
          anchorItem: railLock
          text: railLock.locked ? "Sidebar locked; click to unlock"
            : "Sidebar unlocked; click to lock"
          open: lockHover.hovered
          side: "right"
        }

        MouseArea {
          anchors.fill: parent
          cursorShape: Qt.ArrowCursor
          onClicked: if (root.controller !== null)
            root.controller.setSetting("sidebarLocked", !railLock.locked)
        }
      }
    }

    // Settings popup over the whole window content (the file
    // manager shape): the current page, rail and playback bar
    // stay mounted beneath its scrim, and closing it returns
    // focus to the content root that owns the window keys. The
    // popup graph is demand-loaded only while open — a window
    // that never opens settings never builds it (or the file
    // picker singleton it talks to).
    Loader {
      id: settingsPopupLoader

      anchors.fill: parent
      z: 45
      active: root.controller !== null && root.controller.settingsOpen === true
      sourceComponent: Component {
        SettingsPage {
          anchors.fill: parent
          controller: root.controller
          opened: root.controller !== null
            && root.controller.settingsOpen === true
          onSettingsClosed: {
            if (root.controller !== null) root.controller.closeSettings()
            Qt.callLater(function() {
              if (root.controller === null || !root.controller.settingsOpen)
                content.forceActiveFocus()
            })
          }
        }
      }
    }
  }

  property Connections controllerWatch: Connections {
    target: root.controller

    function onPageChanged() {
      root._fadeToPage(root.controller !== null ? root.controller.page : "home")
    }

    function onQueuePanelPrefChanged() {
      // Manual close (pref off) retires the auto-hide latch so
      // the next manual open starts clean.
      if (root.controller !== null && !root.controller.queuePanelPref)
        root._queueAutoHidden = false
    }

    // Drill-in within the detail/generic pages: the page value
    // is unchanged, so fade the in-place swap instead. Entering
    // detail from a tab sets detailItem while page is still the
    // tab — the guard skips, and onPageChanged runs the real
    // fade+reload right after.
    function onDetailItemChanged() {
      if (root.controller !== null && root.controller.page === "detail")
        root._fadeRefresh()
    }

    function onGenericPageItemChanged() {
      if (root.controller !== null && root.controller.page === "page")
        root._fadeRefresh()
    }
  }
}
