pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import qs.features.apps.fileManager
import qs.common

// Path matching, the live hidden filter and rapid typing in one search.
Item {
  id: probe

  readonly property string dir: Quickshell.env("VB_FM_SEARCH_DIR")
  property var fm: null
  property var field: null
  property int phase: 0
  property bool started: false
  property double since: 0
  property int retries: 0
  property bool revealOpenMid: false
  property bool revealCloseMid: false

  function report(key, value) {
    console.log("##KV## " + key + "=" + value)
  }

  function findNamed(item, name) {
    if (item === null || item === undefined) return null
    if (item.objectName === name) return item
    const children = item.children ?? []
    for (let i = 0; i < children.length; ++i) {
      const hit = probe.findNamed(children[i], name)
      if (hit !== null) return hit
    }
    return null
  }

  function paths() {
    return probe.fm.rows.map(row => String(row.path ?? ""))
  }

  function type(value) {
    probe.since = Date.now()
    probe.field.value = value
    probe.field.edited(value)
  }

  // A tiny fixture can finish inside one 5ms tick, so the debounce interval
  // is also the floor for accepting the settled result.
  function settled(searching) {
    return searching || (!probe.started && Date.now() - probe.since < 250)
  }

  Component {
    id: fmComp
    FileManagerWindow {}
  }

  Component.onCompleted: {
    MotionPolicy.debugForceOn = true
    FileManagerApp.setPref("showHidden", false)
    try {
      probe.fm = fmComp.createObject(probe, {})
      probe.fm.window.visible = true
      probe.fm._navigate(probe.dir, false)
    } catch (e) {
      probe.report("error", "construct: " + e)
      console.log("##DONE##")
    }
  }

  Timer {
    interval: 5
    repeat: true
    running: true

    onTriggered: {
      const fm = probe.fm
      if (!fm) return
      try {
        if (probe.phase === 0) {
          if (fm.loading || fm.dir !== probe.dir || fm.rows.length === 0) return
          probe.report("hiddenOffInitially", fm.prefs.showHidden === false)
          const collision = [{path: "/bad\uFFFD", pathKey: "a"},
            {path: "/bad\uFFFD", pathKey: "b"}]
          const changed = {path: collision[1].path, pathKey: "b", size: 12}
          const updates = new Map([["b", changed]])
          const patched = fm._replaceRowFacts(collision, updates)
          const uri = "sftp://example.invalid/test"
          fm._rememberRows([{path: uri}])
          probe.report("keyedUpdates", patched[0] === collision[0] && patched[1] === changed
            && fm._keysForPaths([changed.path], collision)[0] === changed.path
            && fm._prepareArgs({path: uri}).pathKey === undefined)
          fm._toggleSearch()
          probe.phase = 1
          return
        }
        if (probe.phase === 1) {
          if (probe.field === null)
            probe.field = probe.findNamed(fm.window.contentItem,
              "fileManagerSearchField")
          if (probe.field === null || !probe.field.visible) {
            if (++probe.retries > 400) {
              probe.report("error", "no search field")
              console.log("##DONE##")
              stop()
            }
            return
          }
          // Entering search fades the path bar's crumbs out and its field in
          // from one shared progress value; wait for that motion to settle and
          // remember whether it passed through a real intermediate frame.
          if (fm.searchReveal < 0.999) {
            if (fm.searchReveal > 0.001) probe.revealOpenMid = true
            if (++probe.retries > 400) {
              probe.report("error", "search reveal never settled")
              console.log("##DONE##")
              stop()
            }
            return
          }
          probe.type("needle")
          probe.started = false
          probe.phase = 2
          return
        }
        if (probe.phase === 2) {
          if (fm.searching) probe.started = true
          if (probe.settled(fm.searching)) return
          const paths = probe.paths()
          probe.report("pathMatchedSubtext", paths.some(path =>
            path.endsWith("/needle-dir/plain.txt")))
          probe.report("hiddenExcluded", !paths.some(path =>
            path.includes("/.hidden/")))
          probe.report("visibleResultCount", paths.length === 4)
          // The result whose name has no hit still paints the matched run from
          // its containing folder; the name slot stays plain.
          const plain = paths.find(path => path.endsWith("/needle-dir/plain.txt")) ?? ""
          probe.report("pathOnlyHighlight",
            fm._searchMatchHtml("plain.txt", "needle") === ""
              && fm._searchPathHtml(plain, "needle").indexOf("<span") >= 0)
          // Toggling hidden while search stays open must invalidate the
          // streamed generation: hidden-directory traversal was excluded, so
          // the active query restarts with the new visibility rule.
          fm._toggleHidden()
          probe.phase = 3
          return
        }
        if (probe.phase === 3) {
          if (fm.searching) return
          const paths = probe.paths()
          probe.report("hiddenReactiveInSearch", !fm.searching
            && fm.searchQuery === "needle" && paths.length === 5
            && paths.some(path => path.endsWith("/.hidden/needle-c.txt")))
          // A burst of keystrokes must end at the last query only.
          probe.type("n")
          probe.field.accepted("n")
          const generation = fm._searchGen
          const stopped = !fm.searchTimer.running
          probe.type("ne")
          probe.report("debounceRetired", stopped && generation !== fm._searchGen)
          probe.type("nee")
          probe.type("needle-dir")
          probe.started = false
          probe.phase = 4
          return
        }
        if (probe.phase === 4) {
          if (fm.searching) probe.started = true
          if (probe.settled(fm.searching)) return
          const paths = probe.paths()
          const unique = new Set(paths)
          probe.report("rapidTypingFinalQuery", paths.length === 3
            && paths.every(path => path.includes("needle-dir"))
            && !paths.some(path => path.endsWith("/needle-a.txt")))
          probe.report("rapidTypingNoDuplicates", unique.size === paths.length)
          probe.report("searchRevealAnimatedIn", probe.revealOpenMid)
          fm._toggleHidden()
          FileManagerApp.setPref("showHidden", false)
          fm._closeSearch(false)
          probe.phase = 5
          probe.retries = 0
          return
        }
        if (probe.phase === 5) {
          if (fm.searchReveal > 0.001) {
            if (fm.searchReveal < 0.999) probe.revealCloseMid = true
            if (++probe.retries > 400) {
              probe.report("error", "search reveal never closed")
              console.log("##DONE##")
              stop()
            }
            return
          }
          probe.report("searchRevealAnimatedOut", probe.revealCloseMid)
          // Filter shares the bar and field but not the walk: it must apply
          // synchronously to the rows already in this directory.
          fm._toggleSearch("filter")
          probe.phase = 6
          probe.retries = 0
          return
        }
        if (probe.phase === 6) {
          if (fm.searchReveal < 0.999)
            return
          probe.report("filterModeOpened", fm.searchOpen
            && fm.queryMode === "filter" && fm.mainViewMode === fm.prefs.view)
          probe.type("needle")
          probe.phase = 7
          return
        }
        if (probe.phase === 7) {
          const paths = probe.paths()
          probe.report("filterLocalAndImmediate", !fm.searching
            && fm.queryMode === "filter" && paths.length === 1
            && paths[0].endsWith("/needle-dir"))
          probe.type("")
          probe.phase = 8
          return
        }
        if (probe.phase === 8) {
          const paths = probe.paths()
          probe.report("emptyFilterRestoresDirectory", !fm.searching
            && paths.length === 3 && paths.some(path => path.endsWith("/alpha"))
            && paths.some(path => path.endsWith("/needle-dir"))
            && paths.some(path => path.endsWith("/gamma")))
          // Switching mode in place must cancel any lingering state and put
          // the same field back into its search semantics.
          fm._toggleSearch("search")
          probe.phase = 9
          return
        }
        if (probe.phase === 9) {
          if (fm.searchReveal < 0.999) return
          probe.report("filterToSearchSwitchesMode", fm.queryMode === "search"
            && fm.searchOpen && fm.searchQuery === "")
          probe.type("needle")
          probe.started = false
          probe.phase = 10
          return
        }
        if (probe.phase === 10) {
          if (fm.searching) probe.started = true
          if (probe.settled(fm.searching)) return
          probe.report("searchAfterFilterReturnsResults",
            probe.paths().length === 4)
          probe.phase = 11
          return
        }
        if (probe.phase === 11) {
          probe.report("searchToFilterRestoresView", (() => {
            fm._toggleSearch("filter")
            return fm.queryMode === "filter" && fm.mainViewMode === fm.prefs.view
          })())
          console.log("##DONE##")
          stop()
        }
      } catch (e) {
        probe.report("error", "phase " + probe.phase + ": " + e)
        console.log("##DONE##")
        stop()
      }
    }
  }
}
