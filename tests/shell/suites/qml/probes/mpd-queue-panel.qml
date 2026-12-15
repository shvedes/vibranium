// Probe: the shared kit QueuePanel driven by an MPD-shaped fake
// adapter — the exact surface MpdPlayerController exposes
// (queueEntries [{entryId, track, queueIndex}] with entryId the MPD
// song id, optimistic clear/move intents, closeQueuePanel).
//
// Asserts: rows + count title render, current-entry highlight,
// hide strip closes through closeQueuePanel (not a settings write),
// drag reorder maps model slots to global queue positions, Clear
// calls clearQueue and the panel reflects the kept-current queue,
// Load more gates on queueHasMore, the empty state shows, and a
// right-click row reaches the host menu surface. A final section
// measures delegate creation for array-model replacement vs
// append-only ListModel growth (the Part 3 mirror pattern).

import QtQuick
import qs.common
import qs.common.music

Item {
  id: root

  function kv(key, value) { console.log("##KV## " + key + "=" + value) }

  property int phase: 0
  property int waitFrames: 0
  property var timer: null
  property var panel: null
  property var panelComponent: null
  property var calls: []
  property var menuItem: null
  property bool menuViaMouse: false

  property int arrayCreates: 0
  property int listCreates: 0
  property var arrayModel: []
  property int arrayBefore: 0
  property int listBefore: 0

  ListModel { id: listModel }

  function mkTrack(n) {
    return { id: "file" + n + ".mp3", title: "Track " + n,
      artist: "Artist " + n, artists: [{ name: "Artist " + n }],
      album: "Album " + n, durationSec: 180 + n, local: true,
      song: { file: "file" + n + ".mp3", id: n } }
  }

  function mkEntries() {
    const out = []
    for (let n = 0; n < 3; n++)
      out.push({ entryId: "e" + n, queueIndex: 100 + n, track: mkTrack(n) })
    return out
  }

  QtObject {
    id: fake

    property var queueEntries: root.mkEntries()
    property int queueLength: -1
    property bool queueLoading: false
    property bool queueHasMore: true
    property string currentEntryId: "e1"
    property bool queuePanelPref: true
    property bool isPlaying: false
    property string contextArtistId: ""
    property bool offline: false
    property bool canLike: false
    property bool canDislike: false
    property bool canDownload: false
    property bool hasPlays: false
    property bool canEditPlaylist: false
    property bool accountWrites: false

    function loadQueue() { root.calls.push("loadQueue") }
    function closeQueuePanel() { root.calls.push("closeQueuePanel") }
    function clearQueue() {
      root.calls.push("clearQueue")
      // MPD semantics: clear everything except the playing entry.
      queueEntries = queueEntries.filter(
        e => String(e.entryId) === String(fake.currentEntryId))
      queueLength = 1
    }
    function loadMoreQueue() {
      root.calls.push("loadMoreQueue")
      queueHasMore = false
    }
    function moveQueueEntry(id, toGlobal, toLocal) {
      root.calls.push("move:" + id + ":" + toGlobal + ":" + toLocal)
    }
    function playQueueEntry(id) { root.calls.push("play:" + id) }
    function removeQueueEntry(id) { root.calls.push("remove:" + id) }
    function fmtTime(sec) {
      const s = Math.max(0, Math.round(Number(sec) || 0))
      return Math.floor(s / 60) + ":" + String(s % 60).padStart(2, "0")
    }
    function artworkFor(input, edge) { return { key: "", url: "" } }
    function ensureArtworkFor(input, edge) { return "" }
    function releaseArtworkFor(key, edge) {}
    function invalidateArtworkFor(key, edge) {}
    function itemMenuRequested(item, siblings, anchor, x, y) {
      root.menuItem = item
      root.calls.push("menu")
    }
  }

  Window {
    id: win

    width: 1200
    height: 800
    visible: true

    QueuePanel {
      id: panelDirect

      x: 16
      y: 16
      width: 360
      height: 420
      adapter: fake
      panelOpened: true
    }

    // Delegate-creation measurement surfaces (bottom strip).
    ListView {
      id: arrayList

      x: 16
      y: 460
      width: 200
      height: 200
      clip: true
      cacheBuffer: 0
      model: root.arrayModel

      delegate: Item {
        required property var modelData
        required property int index

        width: parent ? parent.width : 0
        height: 20
        Component.onCompleted: root.arrayCreates++
      }
    }
    ListView {
      id: listList

      x: 232
      y: 460
      width: 200
      height: 200
      clip: true
      cacheBuffer: 0
      model: listModel

      delegate: Item {
        required property var modelData
        required property int index

        width: parent ? parent.width : 0
        height: 20
        Component.onCompleted: root.listCreates++
      }
    }
  }

  Component.onCompleted: {
    root.panel = panelDirect
    for (let i = 0; i < 50; i++) {
      root.arrayModel.push({ n: i })
      listModel.append({ modelData: { n: i } })
    }
    root.timer = Qt.createQmlObject(
      'import QtQuick; Timer { interval: 30; repeat: true; running: true }',
      root)
    root.timer.triggered.connect(root.tick)
  }

  function done(error) {
    kv("probe.error", error)
    timer.stop()
    console.log("##DONE##")
    Qt.quit()
  }

  function findAll(item, predicate, out) {
    if (item === null || item === undefined) return
    if (predicate(item)) out.push(item)
    for (const child of item.children) root.findAll(child, predicate, out)
  }

  function findText(text) {
    const hits = []
    root.findAll(root.panel, it => it.text === text, hits)
    return hits.length > 0 ? hits[0] : null
  }

  function queueRows() {
    const rows = []
    root.findAll(root.panel,
      it => it.queueMode === true && it.track !== null, rows)
    return rows
  }

  function findButton(label) {
    const hits = []
    root.findAll(root.panel,
      it => it.label === label && typeof it.clicked === "function", hits)
    return hits.length > 0 ? hits[0] : null
  }

  function tick() {
    if (root.phase === 0) {
      root.waitFrames++
      const list = root.panel ? root.panel.listItem : null
      if (list === null || list === undefined || list.count !== 3) {
        if (root.waitFrames < 180) return
        kv("queue.rows", -1)
        root.phase = 90
        return
      }
      root.waitFrames = 0
      kv("queue.rows", list.count)
      kv("queue.title", findText("Queue (3)") !== null)
      const rows = root.queueRows()
      kv("queue.currentFlags",
        rows.map(r => r.isCurrent === true).join("|"))
      kv("queue.loadCalled", root.calls.indexOf("loadQueue") >= 0)
      // Hide strip: emit the strip MouseArea's clicked signal.
      const strips = []
      root.findAll(root.panel, it => it.objectName === "queueHideStrip", strips)
      kv("queue.hideStripFound", strips.length > 0)
      if (strips.length > 0) {
        const areas = []
        root.findAll(strips[0], it => typeof it.clicked === "function"
          && it.acceptedButtons !== undefined, areas)
        if (areas.length > 0)
          areas[0].clicked({ button: Qt.LeftButton, x: 5, y: 5 })
      }
      kv("queue.hideCloses", root.calls.indexOf("closeQueuePanel") >= 0)
      root.phase = 1
      return
    }

    if (root.phase === 1) {
      // Right-click a queue row reaches the host menu surface with
      // the queue entry marker (the panel's remove path).
      const rows = root.queueRows()
      if (rows.length > 0) {
        const row = rows[0]
        const before = root.calls.indexOf("menu") >= 0
        if (row.rowAreaItem) {
          row.rowAreaItem.clicked({ button: Qt.RightButton, x: 10, y: 10 })
          root.menuViaMouse = root.calls.indexOf("menu") >= 0 && !before
        }
        if (root.calls.indexOf("menu") < 0 && typeof row._requestMenu === "function")
          row._requestMenu(row.menuTrack, row.siblings, row, 10, 10)
      }
      kv("queue.menuViaMouse", root.menuViaMouse)
      kv("queue.menuRecorded", root.calls.indexOf("menu") >= 0)
      kv("queue.menuEntryId", root.menuItem !== null
        ? String(root.menuItem._queueEntryId ?? "") : "")
      root.phase = 2
      return
    }

    if (root.phase === 2) {
      // Drag reorder through the shared engine's drag entry points:
      // row 0 down two slots must map to global queueIndex 102.
      const col = root.panel.reorderColumnItem
      const list = root.panel.listItem
      const top = list.mapToItem(null, 0, 0)
      col.beginDrag(0, top.y + 10)
      col.updateDrag(top.y + 10 + 110)
      col.endDrag()
      kv("queue.moveCall", root.calls.filter(c => c.startsWith("move:")).join("|"))
      root.phase = 3
      return
    }

    if (root.phase === 3) {
      const clearBtn = findButton("Clear")
      kv("queue.clearFound", clearBtn !== null)
      if (clearBtn !== null) clearBtn.clicked()
      root.waitFrames = 0
      root.phase = 4
      return
    }

    if (root.phase === 4) {
      root.waitFrames++
      const list = root.panel.listItem
      if (list.count !== 1 && root.waitFrames < 180) return
      root.waitFrames = 0
      kv("queue.afterClearRows", list.count)
      kv("queue.afterClearTitle", findText("Queue (1)") !== null)
      kv("queue.clearCalled", root.calls.indexOf("clearQueue") >= 0)
      // Restore three entries with more to load, then Load more.
      fake.queueEntries = root.mkEntries()
      fake.queueLength = -1
      fake.queueHasMore = true
      root.phase = 5
      return
    }

    if (root.phase === 5) {
      root.waitFrames++
      if (root.panel.listItem.count !== 3 && root.waitFrames < 180) return
      root.waitFrames = 0
      const moreBtn = findButton("Load more")
      kv("queue.moreFound", moreBtn !== null && moreBtn.visible === true)
      if (moreBtn !== null) moreBtn.clicked()
      kv("queue.moreCalled", root.calls.indexOf("loadMoreQueue") >= 0)
      fake.queueEntries = []
      fake.queueHasMore = false
      root.phase = 6
      return
    }

    if (root.phase === 6) {
      root.waitFrames++
      const empty = findText("The queue is empty")
      if (empty === null && root.waitFrames < 180) return
      kv("queue.emptyShown", empty !== null && empty.visible === true)
      root.arrayBefore = root.arrayCreates
      root.listBefore = root.listCreates
      const more = []
      for (let i = 50; i < 100; i++) {
        more.push({ n: i })
        listModel.append({ modelData: { n: i } })
      }
      root.arrayModel = root.arrayModel.concat(more)
      root.waitFrames = 0
      root.phase = 7
      return
    }

    if (root.phase === 7) {
      root.waitFrames++
      if (root.waitFrames < 20) return
      kv("append.arrayDelta", root.arrayCreates - root.arrayBefore)
      kv("append.arrayRecreated",
        (root.arrayCreates - root.arrayBefore) >= 10)
      kv("append.listDelta", root.listCreates - root.listBefore)
      kv("append.arrayCreates", root.arrayCreates)
      kv("append.listCreates", root.listCreates)
      done("")
      return
    }

    if (root.phase === 90) done("queue never populated")
  }
}
