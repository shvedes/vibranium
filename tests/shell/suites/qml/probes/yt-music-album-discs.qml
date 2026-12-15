pragma ComponentBehavior: Bound

import QtQuick
import qs.features.apps.ytMusic

// Album disc layout probe (fake backend): YouTube numbers a two-disc
// album 1..5; albumDiscs returns 3+2. The page must show "Disc 1" and
// "Disc 2" headings, number rows within their disc, carry discNumber
// into the tracks it plays, and drop the headings in a sorted view.
Item {
  id: root

  function kv(key, value) { console.log("##KV## " + key + "=" + value) }
  property int phase: 0
  property int waitFrames: 0
  property var timer: null

  Component.onCompleted: {
    YtMusicApp.show()
    root.timer = Qt.createQmlObject(
      'import QtQuick; Timer { interval: 30; repeat: true; running: true }', root)
    root.timer.triggered.connect(root.tick)
  }

  function done(error) {
    kv("probe.error", error)
    timer.stop()
    console.log("##DONE##")
    Qt.quit()
  }

  function findAll(item, name, out) {
    if (item === null || item === undefined) return
    if (item.objectName === name) out.push(item)
    for (const child of item.children) root.findAll(child, name, out)
  }

  function rows(item, out) {
    if (item === null || item === undefined) return
    if (item.detailsMode === true && item.track !== null && item.track !== undefined
        && item.numberText !== undefined) out.push(item)
    for (const child of item.children) root.rows(child, out)
  }

  function headerTexts() {
    const headers = []
    root.findAll(YtMusicApp.contentView.pageLoaderItem, "detailDiscHeader", headers)
    return headers.filter(h => h.visible).map(h => {
      for (const child of h.children)
        if (child.text !== undefined) return String(child.text)
      return ""
    }).join("|")
  }

  function tick() {
    const c = YtMusicApp.controller
    if (c === null || c === undefined || !c.backendReady) return
    const win = YtMusicApp.contentView
    if (win === null || win === undefined) return

    if (root.phase === 0) {
      c.openItem({ kind: "album", id: "MPREfake-discs", title: "Two Disc Album" })
      root.phase = 1
      return
    }
    if (root.phase === 1) {
      const found = []
      root.rows(win.pageLoaderItem, found)
      if (c.page !== "detail" || c.detailLoading || found.length !== 5
          || c.detailDiscLayout.length !== 2 || root.headerTexts() === "") {
        if (++root.waitFrames < 200) return
        done("disc layout did not arrive (layout=" + JSON.stringify(c.detailDiscLayout) + ")")
        return
      }
      kv("discs.layout", c.detailDiscLayout.join("+"))
      kv("discs.headers", root.headerTexts())
      kv("discs.numbers", found.map(r => r.numberText).join(","))
      kv("discs.trackDiscs", c.detailTracks.map(t => t.discNumber).join(","))
      kv("discs.trackNumbers", c.detailTracks.map(t => t.trackNumber).join(","))
      // Sorted by title descending: discs interleave, so no headings.
      const dh = []
      root.findAll(win.pageLoaderItem, "detailDiscHeader", dh)
      let section = dh.length > 0 ? dh[0] : null
      while (section !== null && section.sortColumn === undefined) section = section.parent
      if (section === null) { done("section not found"); return }
      section.sortColumn = "title"
      section.sortDescending = true
      root.waitFrames = 0
      root.phase = 2
      return
    }
    if (root.phase === 2) {
      if (++root.waitFrames < 5) return
      kv("discs.sortedHeaders", root.headerTexts())
      // A plain album (no layout) shows no headings.
      c.openItem({ kind: "album", id: "MPREfake-album", title: "Fake Album" })
      root.waitFrames = 0
      root.phase = 3
      return
    }
    if (root.phase === 3) {
      if (c.detailLoading || c.detailItem === null || c.detailItem.id !== "MPREfake-album"
          || ++root.waitFrames < 20) return
      kv("plain.headers", root.headerTexts())
      kv("plain.layout", c.detailDiscLayout.length)
      done("")
    }
  }
}
