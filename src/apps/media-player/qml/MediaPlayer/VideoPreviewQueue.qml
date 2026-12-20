pragma ComponentBehavior: Bound

import QtQml
import Vibranium.Common.Ui 1.0
import Vibranium.Host 1.0
import "../Vibranium/Common/Core/collections/BoundedCache.js" as Cache

// Keep poster decoding independent from the seekbar's exact and overview sheets.
//
// Execution lives in the native backend now: this queue keeps the
// request identity, supersession and deferral policy (the parts that are
// presentation timing), and the backend owns decoder processes, keyframe
// seeking and the byte-accounted disk cache. Sheets arrive as cache-file
// URLs instead of base64 data URLs, so the Image element decodes from
// the same file the backend published — no string copies of pixels.
QtObject {
  id: root

  // The native backend client. Null only in probes that nest the queue
  // without a controller; every lane then fails soft (blank preview,
  // wanted key cleared so a later hover retries).
  property var backend: null

  property var _cache: Cache.create(64)
  property var _pending: []
  property var _active: null
  property bool _deferTimeline: false
  property int identityRevision: 0
  property var _identities: ({})

  // ---- filmstrip ----
  // Tile geometry is a constant of the component: the sheet is produced at
  // this size, and the consumer crops with the same numbers.
  readonly property int stripTiles: 4
  // A preview box is only about 130px wide on screen, so the sheet is decoded
  // at the size it is read at. 112x64 cuts the payload to under half of a
  // 160x90 sheet; height must stay even because the source is yuv420 and a
  // padded odd edge is rejected by ffmpeg.
  readonly property int stripTileWidth: 112
  readonly property int stripTileHeight: 64
  // Published as one replacement record, so a consumer never observes a new
  // URL beside the previous window's start or another file's path. The sheet
  // stays up while the next window loads: the small preview shows the nearest
  // edge of the previous window instead of blinking empty, and `path` lets a
  // consumer ignore a sheet from another file.
  property var stripSheet: null

  property var _stripCache: Cache.create(12)
  property string _stripWanted: ""
  property string _stripWantedPath: ""
  property string _stripWantedIdentity: ""
  property var _stripPending: null
  property var _stripActive: null

  // ---- timeline overview ----
  // A hover request is exact around a short window, which still pays
  // a decoder start when the pointer jumps. The overview is one coarse sheet
  // of the whole file, generated once in the background: while the exact
  // window is on its way the preview can already show the nearest overview
  // tile instead of the old window's edge. It is deliberately coarse (64
  // tiles) so the sheet stays one texture and one decode.
  readonly property int overviewTiles: 64
  // Same record contract as the filmstrip: URL, source and length change
  // together or not at all.
  property var overviewSheet: null
  property var _overviewCache: Cache.create(4)
  property string _overviewWanted: ""
  property string _overviewWantedPath: ""
  property string _overviewWantedIdentity: ""
  property var _overviewPending: null
  property var _overviewActive: null

  // ---- media identity ----

  // A preview belongs to one file identity. A replacement at the same path
  // changes mtime or size and retires every request for the old identity.
  function _statIdentity(path) {
    if (path === "") return ""
    if (typeof VbHost === "undefined") return path
    const info = VbHost.statPath(path)
    if (info && info.ok === true && info.exists === true)
      return path + "\u0000" + String(info.mtimeMs ?? 0) + "\u0000" + String(info.size ?? 0)
    return path + "\u0000missing"
  }

  function identity(path) {
    if (path === "") return ""
    const id = root._statIdentity(path)
    const prev = root._identities[path]
    if (prev === undefined) {
      root._identities[path] = id
    } else if (prev !== id) {
      root._identities[path] = id
      root.identityRevision++
      root._retirePath(path)
    }
    return id
  }

  function frameKey(path, milliseconds) {
    return String(milliseconds) + "\u0000" + root.identity(path)
  }

  function _retirePath(path) {
    root._pending = root._pending.filter(request => request.path !== path)
    if (root._active !== null && root._active.path === path) {
      root._cancel(root._active.replaceKey)
      root._active.retired = true
    }
    if (root._stripActive !== null && root._stripActive.path === path) {
      root._cancel("strip")
      root._stripActive.retired = true
    }
    if (root._stripPending !== null && root._stripPending.path === path)
      root._stripPending = null
    if (root._stripWantedPath === path) {
      root._stripWanted = ""
      root._stripWantedPath = ""
      root._stripWantedIdentity = ""
    }
    if (root._overviewActive !== null && root._overviewActive.path === path) {
      root._cancel("overview")
      root._overviewActive.retired = true
    }
    if (root._overviewPending !== null && root._overviewPending.path === path)
      root._overviewPending = null
    if (root._overviewWantedPath === path) {
      root._overviewWanted = ""
      root._overviewWantedPath = ""
      root._overviewWantedIdentity = ""
    }
  }

  // ---- single still ----

  // A consumer can have more than one queued request when the card moved
  // before its frame started. Drop all of them, not just the first: a stale
  // key left in the queue decodes a frame nobody is waiting for and can call
  // back into a delegate that has already asked for a different second.
  function _dropPending(consumer) {
    root._pending = root._pending.filter(request => request.consumer !== consumer)
  }

  function _cancel(replaceKey) {
    if (root.backend !== null && replaceKey !== "")
      root.backend.request("cancel", { replaceKey: replaceKey })
  }

  function release(consumer) {
    root._dropPending(consumer)
    // The request being decoded has no queue entry. Retire it when its own
    // consumer goes away and no other card still waits for the same frame;
    // otherwise it would keep a decoder busy and call back into a destroyed
    // delegate. The backend reply (cancelled) clears the active slot.
    const active = root._active
    if (active === null) return
    if (active.consumer === consumer) active.consumer = null
    if ((active.consumer === null || active.consumer === consumer)
        && !root._pending.some(request => request.key === active.key))
      root._cancel(active.replaceKey)
  }

  function request(consumer, path, milliseconds) {
    root._request(consumer, path, milliseconds, false)
  }

  // Frame-exact still for a settled hover timestamp: same single-flight
  // still lane, but the backend returns the frame covering the instant
  // and this request supersedes any exact decode still in flight.
  function requestExact(consumer, path, milliseconds) {
    root._request(consumer, path, milliseconds, true)
  }

  function _request(consumer, path, milliseconds, exact) {
    if (path === "") {
      root.release(consumer)
      return
    }
    const id = root.identity(path)
    const key = String(milliseconds) + "\u0000" + id
    const cached = Cache.get(root._cache, key)
    if (cached !== undefined) {
      root.release(consumer)
      consumer.acceptFrame(key, cached)
      return
    }
    // A repeated request for the frame already decoding joins its completion
    // instead of cancelling the decoder and starting the same job again. Drop
    // any older key this consumer queued before moving to this one.
    if (root._active !== null && root._active.key === key && !exact) {
      root._dropPending(consumer)
      root._pending.push({ consumer, path, milliseconds, key, exact: exact, identity: id })
      return
    }
    root.release(consumer)
    root._pending.push({ consumer, path, milliseconds, key, exact: exact, identity: id })
    Qt.callLater(root._pumpFrame)
  }

  // ---- filmstrip ----

  // Request the window that contains `milliseconds`. Repeated calls inside one
  // window are free: the key is already what this queue is showing, loading or
  // waiting for.
  function requestStrip(path, milliseconds) {
    if (path === "" || !(milliseconds >= 0)) return
    const id = root.identity(path)
    const span = root.stripTiles * 1000
    const start = Math.floor(milliseconds / span) * span
    const key = id + "\u0000" + start
    if (key === root._stripWanted) return
    if (root._stripWantedPath === path && root._stripWantedIdentity !== id) {
      if (root._stripActive !== null) root._cancel("strip")
      root._stripPending = null
    }
    root._stripWanted = key
    root._stripWantedPath = path
    root._stripWantedIdentity = id
    const cached = Cache.get(root._stripCache, key)
    if (cached !== undefined) {
      root._stripPending = null
      root._publishStrip(cached, path, start, id)
      return
    }
    root._stripPending = { path: path, start: start, key: key, identity: id }
    if (root._stripActive !== null && root._stripActive.key !== key) {
      // The visible window changed while a sheet was decoding. The old sheet
      // cannot answer this request, so stop paying for it and start the one
      // the pointer is actually over.
      root._cancel("strip")
      return
    }
    Qt.callLater(root._pump)
  }

  function requestOverview(path, duration) {
    if (path === "" || !(duration >= 1000)) return
    const id = root.identity(path)
    const key = id + "\u0000" + Math.round(duration)
    if (key === root._overviewWanted) return
    if (root._overviewWantedPath === path && root._overviewWantedIdentity !== id) {
      if (root._overviewActive !== null) root._cancel("overview")
      root._overviewPending = null
    }
    root._overviewWanted = key
    root._overviewWantedPath = path
    root._overviewWantedIdentity = id
    const cached = Cache.get(root._overviewCache, key)
    if (cached !== undefined) {
      root._overviewPending = null
      root._publishOverview(cached, path, duration, id)
      return
    }
    root._overviewPending = { path: path, duration: duration, key: key, identity: id }
    if (root._overviewActive !== null
        && root._overviewActive.key !== key) {
      root._cancel("overview")
      return
    }
    Qt.callLater(root._pump)
  }

  function _publishOverview(url, path, duration, identity) {
    root.overviewSheet = { url: url, path: path, duration: duration, identity: identity }
  }

  // Retire old work when playback changes source. Ready sheets remain in the
  // cache and only paint when their identity matches the current video.
  function cancelTimeline() {
    root._deferTimeline = false
    root._stripWanted = ""
    root._stripWantedPath = ""
    root._stripWantedIdentity = ""
    root._stripPending = null
    if (root._stripActive !== null) {
      root._cancel("strip")
      root._stripActive.retired = true
    }
    root._overviewWanted = ""
    root._overviewWantedPath = ""
    root._overviewWantedIdentity = ""
    root._overviewPending = null
    if (root._overviewActive !== null) {
      root._cancel("overview")
      root._overviewActive.retired = true
    }
    root._pending = root._pending.filter(request => request.exact !== true)
    if (root._active !== null && root._active.exact === true) {
      root._cancel(root._active.replaceKey)
      root._active.retired = true
    }
  }

  // Give the native player the decoder budget during a seek. Keep the latest
  // preview request and cached artwork available while the jobs yield.
  function deferTimeline(deferred) {
    if (root._deferTimeline === deferred) return
    root._deferTimeline = deferred
    if (!deferred) {
      Qt.callLater(root._pump)
      return
    }
    // A seek needs the decoder budget, including from a sheet that was
    // already stale when the pointer moved. Requeue only the window still
    // wanted; a stale one is retired and its reply resumes the pump.
    if (root._stripActive !== null) {
      if (root._stripActive.key === root._stripWanted) root._stripPending = root._stripActive
      root._cancel("strip")
    }
    if (root._overviewActive !== null) {
      if (root._overviewActive.key === root._overviewWanted) root._overviewPending = root._overviewActive
      root._cancel("overview")
    }
  }

  function _publishStrip(url, path, start, identity) {
    root.stripSheet = { url: url, path: path, start: start, identity: identity }
  }

  function _pump() {
    if (root._deferTimeline) return
    // The exact frame at the pointer goes first, then the strip around it,
    // then the background overview once the interactive work is idle.
    if (root._active === null && root._pending.some(request => request.exact === true)) {
      root._pumpFrame()
      return
    }
    if (root._stripActive === null && root._stripPending !== null) root._startStrip()
    if (root._overviewActive === null && root._overviewPending !== null
        && root._stripPending === null && root._stripActive === null
        && root._active === null && root._pending.length === 0) root._startOverview()
  }

  function _pumpFrame() {
    if (root._active === null && root._pending.length > 0) root._startFrame()
  }

  function _fileUrl(path) {
    return path === "" ? "" : Paths.toFileUrl(path)
  }

  function _startFrame() {
    // Keep requests in the list while decoding so every card with the same
    // path receives the result. An exact frame at the pointer goes ahead of
    // still cards waiting in the same lane.
    let index = root._pending.findIndex(request => request.exact === true)
    if (index < 0) index = 0
    const request = root._pending[index]
    const exact = request.exact === true
    const record = { consumer: request.consumer, path: request.path,
                     milliseconds: request.milliseconds, key: request.key,
                     exact: exact, identity: request.identity,
                     replaceKey: exact ? "exact"
                       : "still:" + request.path + ":" + request.milliseconds }
    root._active = record
    if (root.backend === null) {
      Qt.callLater(() => root._finishFrame(null, "", record))
      return
    }
    root.backend.request(exact ? "previewExact" : "previewStill",
      { path: request.path, tMs: request.milliseconds, durationMs: 0,
        w: 256, h: 256,
        replaceKey: record.replaceKey },
      result => root._finishFrame(result, "", record),
      () => root._finishFrame(null, "", record))
  }

  function _startOverview() {
    const request = root._overviewPending
    root._overviewPending = null
    if (request === null) return
    root._overviewActive = request
    if (root.backend === null) {
      Qt.callLater(() => root._finishOverview(null, request))
      return
    }
    root.backend.request("previewOverview",
      { path: request.path, durationMs: Math.round(request.duration),
        replaceKey: "overview" },
      result => root._finishOverview(result, request),
      () => root._finishOverview(null, request))
  }

  function _startStrip() {
    const request = root._stripPending
    root._stripPending = null
    if (request === null) return
    root._stripActive = request
    if (root.backend === null) {
      Qt.callLater(() => root._finishStrip(null, request))
      return
    }
    root.backend.request("previewStrip",
      { path: request.path, startMs: request.start, replaceKey: "strip" },
      result => root._finishStrip(result, request),
      () => root._finishStrip(null, request))
  }

  function _finishFrame(result, _unused, record) {
    const active = record ?? root._active
    if (root._active === active) root._active = null
    if (active === null || active === undefined) return
    const stale = active.retired === true
      || root._statIdentity(active.path) !== active.identity
    const frame = !stale && result !== null && result !== undefined
      && String(result.path ?? "") !== ""
      ? root._fileUrl(String(result.path)) : ""
    // A failed, retired or replaced-file decode is not an answer. Caching its
    // empty frame would make every later request paint a blank card without
    // starting a decoder.
    if (frame !== "") Cache.put(root._cache, active.key, frame)
    const completed = root._pending.filter(entry => entry.key === active.key)
    root._pending = root._pending.filter(entry => entry.key !== active.key)
    if (!stale) for (const entry of completed) entry.consumer?.acceptFrame(active.key, frame)
    Qt.callLater(root._pumpFrame)
    Qt.callLater(root._pump)
  }

  function _finishStrip(result, request) {
    if (root._stripActive === request) root._stripActive = null
    const stale = request !== null && (request.retired === true
      || root._statIdentity(request.path) !== request.identity)
    if (request !== null && !stale && result !== null && result !== undefined
        && String(result.path ?? "") !== "") {
      if (root._stripPending?.key === request.key) root._stripPending = null
      const url = root._fileUrl(String(result.path))
      Cache.put(root._stripCache, request.key, url)
      if (request.key === root._stripWanted)
        root._publishStrip(url, request.path, request.start, request.identity)
    } else if (request !== null && request.key === root._stripWanted
        && root._stripPending?.key !== request.key) {
      // A failed decode must not claim the window forever: clearing the key
      // lets the next hover over the same window ask again instead of being
      // short-circuited as already wanted. A decode interrupted for a seek is
      // still wanted and was requeued; its key must survive until that retry
      // lands.
      root._stripWanted = ""
      root._stripWantedPath = ""
      root._stripWantedIdentity = ""
    }
    Qt.callLater(root._pump)
  }

  function _finishOverview(result, request) {
    if (root._overviewActive === request) root._overviewActive = null
    const stale = request !== null && (request.retired === true
      || root._statIdentity(request.path) !== request.identity)
    if (request !== null && !stale && result !== null && result !== undefined
        && String(result.path ?? "") !== "") {
      if (root._overviewPending?.key === request.key) root._overviewPending = null
      const url = root._fileUrl(String(result.path))
      Cache.put(root._overviewCache, request.key, url)
      if (request.key === root._overviewWanted)
        root._publishOverview(url, request.path, request.duration, request.identity)
    } else if (request !== null && request.key === root._overviewWanted
        && root._overviewPending?.key !== request.key) {
      root._overviewWanted = ""
      root._overviewWantedPath = ""
      root._overviewWantedIdentity = ""
    }
    Qt.callLater(root._pump)
  }
}
