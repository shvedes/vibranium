pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// Resolution-aware presentation for photographs too large for one
// full-resolution frontend decode/texture. The backend (libvips worker)
// owns decoding; this item owns only viewport geometry: it asks for the
// level whose resolution matches the live view scale and the tiles
// covering the visible source rect, and paints backend cache files.
// A low-resolution preview sits underneath so refinement never flashes
// blank, and cells are replaced in place as their PNGs land.
Item {
  id: root

  required property var backend
  required property string path
  required property real sourceW
  required property real sourceH
  required property real viewScale
  required property real viewRotation
  required property Item viewportItem

  // Ready means pixels actually landed (preview or any tile), not
  // merely requested: a failed request must not claim the stage is
  // showing the picture.
  readonly property bool ready: root._previewUrl !== "" || root._landedTiles > 0
  // The base preview exhausted its retries without landing: the owner
  // can show its load-error line instead of a silent blank stage.
  property bool failed: false
  readonly property int tilePx: 512

  property string _previewUrl: ""
  property int _previewBucket: 0
  property int _gen: 0
  property bool _queued: false
  property real _levelScale: 1
  property int _landedTiles: 0
  property var _retries: ({})

  // Bounded re-issue after a failed request (busy queue, transient
  // worker failure): clears the failed slot and re-queues a refresh,
  // at most three times per key so a permanently broken source cannot
  // spin the backend forever.
  function _noteRetry(key, retry, code) {
    const count = (root._retries[key] || 0) + 1
    root._retries[key] = count
    if (count <= 3) retry()
    else {
      if (key === "preview" && root._previewUrl === "") root.failed = true
      console.warn("media-tile: giving up on", key, "(" + (code ?? "unknown")
        + ") for", root.path)
    }
  }

  ListModel { id: cells }

  Image {
    anchors.fill: parent
    source: root._previewUrl
    fillMode: Image.Stretch
    asynchronous: true
    visible: root._previewUrl !== ""
  }

  Repeater {
    model: cells
    delegate: Image {
      required property string url
      required property real dx
      required property real dy
      required property real dw
      required property real dh
      x: dx
      y: dy
      width: dw
      height: dh
      source: url
      fillMode: Image.Stretch
      asynchronous: true
    }
  }

  onPathChanged: {
    // Retire the previous file's in-flight work first: release drops
    // the frontend pending entries and cancels the backend jobs by
    // replaceKey, so the lanes stop decoding a picture the user has
    // already left (the backlog that busy-starved fresh tiles).
    if (root.backend) root.backend.release(root)
    root._gen++
    root._previewUrl = ""
    root._previewBucket = 0
    root._landedTiles = 0
    root.failed = false
    root._retries = ({})
    cells.clear()
    root._queueRefresh()
  }
  // Requests exist only while this item presents. The window keeps
  // the grid instantiated (and pathed) for every file, including
  // videos and ordinary photos: without this gate each open fired a
  // doomed preview (and tile) attempt through the imagery lane —
  // journal-verified against video files — competing with the work
  // the open picture actually needs.
  onVisibleChanged: root._queueRefresh()
  // Lifetime token for deferred callbacks: handlers fire while bindings
  // unwind during teardown, queueing a callLater in the same turn this
  // item dies; the closure must then not touch root at all.
  property var _life: ({ alive: true })

  Component.onDestruction: {
    root._life.alive = false
    if (root.backend) root.backend.release(root)
  }
  onBackendChanged: root._queueRefresh()
  onWidthChanged: root._queueRefresh()
  onHeightChanged: root._queueRefresh()
  onXChanged: root._queueRefresh()
  onYChanged: root._queueRefresh()
  onViewScaleChanged: root._queueRefresh()
  onViewRotationChanged: root._queueRefresh()

  function _queueRefresh() {
    if (root._queued) return
    root._queued = true
    const life = root._life
    Qt.callLater(function() {
      if (!life.alive) return
      root._queued = false
      root._refresh()
    })
  }

  function _levelFor(scale) {
    let level = 1
    while (level / 2 >= scale && level > 1 / 512) level /= 2
    // Smallest ladder level that is still at least the view scale, so
    // tiles never upscale beyond a step of two.
    if (level < scale) level *= 2
    return Math.min(1, level)
  }

  function _visibleRect() {
    if (root.viewportItem === null || root.viewportItem === undefined
        || root.sourceW <= 0 || root.sourceH <= 0
        || root.viewportItem.width <= 0 || root.viewportItem.height <= 0)
      return null
    const vp = root.viewportItem
    const corners = [[0, 0], [vp.width, 0], [0, vp.height], [vp.width, vp.height]]
    let minX = Infinity, minY = Infinity, maxX = -Infinity, maxY = -Infinity
    for (const c of corners) {
      const p = root.mapFromItem(vp, c[0], c[1])
      minX = Math.min(minX, p.x); maxX = Math.max(maxX, p.x)
      minY = Math.min(minY, p.y); maxY = Math.max(maxY, p.y)
    }
    const x0 = Math.max(0, Math.floor(minX)), y0 = Math.max(0, Math.floor(minY))
    const x1 = Math.min(root.sourceW, Math.ceil(maxX))
    const y1 = Math.min(root.sourceH, Math.ceil(maxY))
    if (!(x1 > x0 && y1 > y0)) return null
    return { x: x0, y: y0, w: x1 - x0, h: y1 - y0 }
  }

  function _refresh() {
    if (!root.visible || root.backend === null || root.backend === undefined
        || root.path === "")
      return
    // Base preview bucketed by viewport size (device pixels ×2 headroom).
    const vp = root.viewportItem
    if (vp !== null && vp !== undefined) {
      const need = Math.max(1, Math.ceil(Math.max(vp.width, vp.height) * 2))
      const bucket = need <= 512 ? 512 : need <= 1024 ? 1024 : need <= 2048 ? 2048 : 4096
      if (bucket !== root._previewBucket) {
        root._previewBucket = bucket
        const path = root.path
        root.backend.imagePreview(path, bucket, bucket, function(result) {
          if (root.path !== path) return
          const file = String(result?.path ?? "")
          if (file !== "") {
            root._previewUrl = Paths.toFileUrl(file)
            root.failed = false
            delete root._retries["preview"]
          }
        }, function(error) {
          if (root.path !== path) return
          // The preview is only an underlay: once real tiles cover
          // the stage it is never worth lane time or a retry slot.
          if (root._landedTiles > 0) {
            delete root._retries["preview"]
            return
          }
          root._noteRetry("preview", function() {
            root._previewBucket = 0
            root._queueRefresh()
          }, String(error?.code ?? "unknown"))
        }, root)
      }
    }

    const rect = root._visibleRect()
    if (rect === null) {
      if (cells.count > 0) cells.clear()
      root._landedTiles = 0
      return
    }
    const scale = root._levelFor(Math.max(0.001, root.viewScale))
    const lx = Math.floor(rect.x * scale), ly = Math.floor(rect.y * scale)
    const lw = Math.ceil(rect.w * scale), lh = Math.ceil(rect.h * scale)
    const cell = root.tilePx
    const cx0 = Math.floor(lx / cell), cy0 = Math.floor(ly / cell)
    const cx1 = Math.floor((lx + lw - 1) / cell), cy1 = Math.floor((ly + lh - 1) / cell)
    const levelW = Math.max(1, Math.round(root.sourceW * scale))
    const levelH = Math.max(1, Math.round(root.sourceH * scale))

    // Desired cell keys; drop cells outside, add missing, keep landed ones.
    const wanted = {}
    for (let cy = cy0; cy <= cy1; cy++) {
      for (let cx = cx0; cx <= cx1; cx++) {
        const tx = cx * cell, ty = cy * cell
        const tw = Math.min(cell, levelW - tx), th = Math.min(cell, levelH - ty)
        if (tw <= 0 || th <= 0) continue
        wanted[scale + "|" + cx + "," + cy] = { x: tx, y: ty, w: tw, h: th }
      }
    }
    let changed = scale !== root._levelScale
    for (let i = cells.count - 1; i >= 0; i--) {
      const row = cells.get(i)
      const key = String(row.key)
      if (wanted[key] === undefined || changed) {
        if (String(row.url ?? "") !== "") root._landedTiles--
        cells.remove(i)
      } else {
        delete wanted[key]
      }
    }
    root._levelScale = scale
    const path = root.path
    for (const key in wanted) {
      const t = wanted[key]
      cells.append({
        key: key, url: "", dx: t.x / scale, dy: t.y / scale,
        dw: t.w / scale, dh: t.h / scale
      })
      root.backend.imageTile(
        { path: path, scale: scale, x: t.x, y: t.y, w: t.w, h: t.h },
        function(result) {
          // Stale answers find no row with this cell key (the scale is in
          // the key) or a different path — both drop silently.
          if (root.path !== path) return
          const file = String(result?.path ?? "")
          if (file === "") return
          for (let i = 0; i < cells.count; i++) {
            if (String(cells.get(i).key) === key) {
              cells.setProperty(i, "url", Paths.toFileUrl(file))
              root._landedTiles++
              // Landed pixels supersede any preview failure state.
              root.failed = false
              delete root._retries[key]
              return
            }
          }
        }, function(error) {
          if (root.path !== path) return
          // Drop the failed cell so the re-queued refresh re-adds it.
          for (let i = cells.count - 1; i >= 0; i--) {
            if (String(cells.get(i).key) === key) cells.remove(i)
          }
          root._noteRetry(key, function() { root._queueRefresh() },
            String(error?.code ?? "unknown"))
        }, root)
    }
  }
}
