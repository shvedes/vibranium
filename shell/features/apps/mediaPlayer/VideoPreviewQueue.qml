pragma ComponentBehavior: Bound

import QtQml
import Quickshell.Io
import "../../../common/collections/BoundedCache.js" as Cache

// Keep poster decoding independent from the seekbar's exact and overview sheets.
QtObject {
  id: root

  property var _cache: Cache.create(64)
  property var _pending: []
  property var _active: null
  property bool _deferTimeline: false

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
  property var _overviewPending: null
  property var _overviewActive: null

  // ---- single still ----

  // A consumer can have more than one queued request when the card moved
  // before its frame started. Drop all of them, not just the first: a stale
  // key left in the queue decodes a frame nobody is waiting for and can call
  // back into a delegate that has already asked for a different second.
  function _dropPending(consumer) {
    root._pending = root._pending.filter(request => request.consumer !== consumer)
  }

  function release(consumer) {
    root._dropPending(consumer)
    // The request being decoded has no queue entry. Retire it when its own
    // consumer goes away and no other card still waits for the same frame;
    // otherwise it would keep a decoder busy and call back into a destroyed
    // delegate. onExited clears the active slot.
    const active = root._active
    if (active === null) return
    if (active.consumer === consumer) active.consumer = null
    if ((active.consumer === null || active.consumer === consumer)
        && !root._pending.some(request => request.key === active.key))
      posterDecoder.running = false
  }

  function request(consumer, path, milliseconds) {
    if (path === "") {
      root.release(consumer)
      return
    }
    const key = milliseconds + "\u0000" + path
    const cached = Cache.get(root._cache, key)
    if (cached !== undefined) {
      root.release(consumer)
      consumer.acceptFrame(key, cached)
      return
    }
    // A repeated request for the frame already decoding joins its completion
    // instead of cancelling the decoder and starting the same job again. Drop
    // any older key this consumer queued before moving to this one.
    if (root._active !== null && root._active.key === key) {
      root._dropPending(consumer)
      root._pending.push({ consumer, path, milliseconds, key })
      return
    }
    root.release(consumer)
    root._pending.push({ consumer, path, milliseconds, key })
    Qt.callLater(root._pumpFrame)
  }

  // ---- filmstrip ----

  // Request the window that contains `milliseconds`. Repeated calls inside one
  // window are free: the key is already what this queue is showing, loading or
  // waiting for.
  function requestStrip(path, milliseconds) {
    if (path === "" || !(milliseconds >= 0)) return
    const span = root.stripTiles * 1000
    const start = Math.floor(milliseconds / span) * span
    const key = path + "\u0000" + start
    if (key === root._stripWanted) return
    root._stripWanted = key
    const cached = Cache.get(root._stripCache, key)
    if (cached !== undefined) {
      root._stripPending = null
      root._publishStrip(cached, path, start)
      return
    }
    root._stripPending = { path: path, start: start, key: key }
    if (root._stripActive !== null && root._stripActive.key !== key) {
      // The visible window changed while a sheet was decoding. The old sheet
      // cannot answer this request, so stop paying for it and start the one
      // the pointer is actually over.
      decoder.running = false
      return
    }
    Qt.callLater(root._pump)
  }

  function requestOverview(path, duration) {
    if (path === "" || !(duration >= 1000)) return
    const key = path + "\u0000" + Math.round(duration)
    if (key === root._overviewWanted) return
    root._overviewWanted = key
    const cached = Cache.get(root._overviewCache, key)
    if (cached !== undefined) {
      root._overviewPending = null
      root._publishOverview(cached, path, duration)
      return
    }
    root._overviewPending = { path: path, duration: duration, key: key }
    if (root._overviewActive !== null
        && root._overviewActive.key !== key) {
      overviewDecoder.running = false
      return
    }
    Qt.callLater(root._pump)
  }

  function _publishOverview(url, path, duration) {
    root.overviewSheet = { url: url, path: path, duration: duration }
  }

  // Retire old work when playback changes source. Ready sheets remain in the
  // cache and only paint when their path matches the current video.
  function cancelTimeline() {
    root._deferTimeline = false
    root._stripWanted = ""
    root._stripPending = null
    if (root._stripActive !== null) decoder.running = false
    root._overviewWanted = ""
    root._overviewPending = null
    if (root._overviewActive !== null) overviewDecoder.running = false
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
    // wanted; a stale one is retired and its onExited resumes the pump.
    if (root._stripActive !== null) {
      if (root._stripActive.key === root._stripWanted) root._stripPending = root._stripActive
      decoder.running = false
    }
    if (root._overviewActive !== null) {
      if (root._overviewActive.key === root._overviewWanted) root._overviewPending = root._overviewActive
      overviewDecoder.running = false
    }
  }

  function _publishStrip(url, path, start) {
    root.stripSheet = { url: url, path: path, start: start }
  }

  function _pump() {
    if (root._deferTimeline) return
    if (root._stripActive === null && root._stripPending !== null) root._startStrip()
    if (root._overviewActive === null && root._overviewPending !== null
        && root._stripPending === null && root._stripActive === null) root._startOverview()
  }

  function _pumpFrame() {
    if (root._active === null && root._pending.length > 0) root._startFrame()
  }

  function _startFrame() {
    // Keep requests in the list while decoding so every card with the same
    // path receives the result.
    const request = root._pending[0]
    const frame = 'ffmpeg -nostdin -loglevel error -filter_threads 1 -threads 2 -i "$1" '
      + '-map 0:v:0 -frames:v 1 -vf scale=192:192:force_original_aspect_ratio=decrease '
      + '-c:v mjpeg -threads 1 -q:v 5 -f image2pipe -'
    const script = '(command -v ffmpegthumbnailer >/dev/null '
      + '&& ffmpegthumbnailer -i "$1" -o - -c jpeg -s 192 -t 10% -q 6 || ' + frame + ')'
    root._active = request
    posterDecoder.command = ["nice", "-n", "10", "timeout", "--kill-after=1s", "6s", "bash", "-o", "pipefail", "-c",
      script + " | base64 -w0", "video-preview", request.path]
    posterDecoder.running = true
  }

  function _startOverview() {
    const request = root._overviewPending
    root._overviewPending = null
    if (request === null) return
    root._overviewActive = request
    const seconds = Math.max(1, request.duration / 1000)
    const filter = 'fps=' + (root.overviewTiles / seconds).toFixed(6)
      + ',scale=' + root.stripTileWidth + ':' + root.stripTileHeight
      + ':force_original_aspect_ratio=decrease'
      + ',pad=' + root.stripTileWidth + ':' + root.stripTileHeight
      + ':(ow-iw)/2:(oh-ih)/2,tpad=stop_mode=clone:stop='
      + root.overviewTiles + ',tile=' + root.overviewTiles + 'x1'
    const script = 'command -v ffmpeg >/dev/null || exit 127\n'
      // Decode keyframes only so the approximation is ready without a full
      // software decode running beside playback.
      + 'ffmpeg -nostdin -loglevel error -filter_threads 1 -threads 2 -skip_frame nokey -an -sn -dn -i "$1" -t "$2" '
      + '-map 0:V:0 -vf "' + filter + '" -frames:v 1 -c:v mjpeg -threads 1 -q:v 14 '
      + '-f image2pipe - | base64 -w0'
    overviewDecoder.command = ["nice", "-n", "10", "timeout", "--kill-after=2s", "15s", "bash", "-o", "pipefail", "-c",
      script, "video-overview", request.path, String(seconds)]
    overviewDecoder.running = true
  }

  function _startStrip() {
    const request = root._stripPending
    root._stripPending = null
    if (request === null) return
    root._stripActive = request
    // One short input range, sampled at one frame per second and tiled with
    // `pad` so every tile is the same size even when the source is not 16:9.
    // `-ss` before `-i` is the keyframe seek, which is what keeps this cheap
    // on a long file.
    const filter = 'fps=1,scale=' + root.stripTileWidth + ':' + root.stripTileHeight
      + ':force_original_aspect_ratio=decrease'
      + ',pad=' + root.stripTileWidth + ':' + root.stripTileHeight
      + ':(ow-iw)/2:(oh-ih)/2,tpad=stop_mode=clone:stop='
      + root.stripTiles + ',tile=' + root.stripTiles + 'x1'
    const script = 'command -v ffmpeg >/dev/null || exit 127\n'
      + 'ffmpeg -nostdin -loglevel error -filter_threads 1 -threads 4 -an -sn -dn -ss "$2" -t "$3" -i "$1" '
      + '-map 0:V:0 -vf "' + filter + '" -frames:v 1 -c:v mjpeg -threads 1 -q:v 8 '
      + '-f image2pipe - | base64 -w0'
    decoder.command = ["nice", "-n", "10", "timeout", "--kill-after=1s", "8s", "bash", "-o", "pipefail", "-c",
      script, "video-strip", request.path, String(request.start / 1000),
      String(root.stripTiles)]
    decoder.running = true
  }

  function _finishFrame(code, output) {
    const request = root._active
    root._active = null
    if (request === null) return
    const frame = code === 0 && output !== "" ? "data:image/jpeg;base64," + output : ""
    // A failed or retired decode is not an answer. Caching its empty frame
    // would make every later request for the same second paint a blank card
    // without starting a decoder.
    if (frame !== "") Cache.put(root._cache, request.key, frame)
    const completed = root._pending.filter(entry => entry.key === request.key)
    root._pending = root._pending.filter(entry => entry.key !== request.key)
    for (const entry of completed) entry.consumer?.acceptFrame(request.key, frame)
    Qt.callLater(root._pumpFrame)
  }

  function _finishStrip(code, output) {
    const request = root._stripActive
    root._stripActive = null
    if (request !== null && code === 0 && output !== "") {
      if (root._stripPending?.key === request.key) root._stripPending = null
      const url = "data:image/jpeg;base64," + output
      Cache.put(root._stripCache, request.key, url)
      if (request.key === root._stripWanted)
        root._publishStrip(url, request.path, request.start)
    } else if (request !== null && request.key === root._stripWanted
        && root._stripPending?.key !== request.key) {
      // A failed decode must not claim the window forever: clearing the key
      // lets the next hover over the same window ask again instead of being
      // short-circuited as already wanted. A decode interrupted for a seek is
      // still wanted and was requeued; its key must survive until that retry
      // lands.
      root._stripWanted = ""
    }
    Qt.callLater(root._pump)
  }

  function _finishOverview(code, output) {
    const request = root._overviewActive
    root._overviewActive = null
    if (request !== null && code === 0 && output !== "") {
      if (root._overviewPending?.key === request.key) root._overviewPending = null
      const url = "data:image/jpeg;base64," + output
      Cache.put(root._overviewCache, request.key, url)
      if (request.key === root._overviewWanted)
        root._publishOverview(url, request.path, request.duration)
    } else if (request !== null && request.key === root._overviewWanted
        && root._overviewPending?.key !== request.key) {
      root._overviewWanted = ""
    }
    Qt.callLater(root._pump)
  }

  property Process posterProcess: Process {
    id: posterDecoder

    stdout: StdioCollector { id: posterFrame; waitForEnd: true }
    stderr: StdioCollector {}
    onExited: exitCode => root._finishFrame(exitCode, posterFrame.text.trim())
  }

  property Process overviewProcess: Process {
    id: overviewDecoder

    stdout: StdioCollector { id: overviewFrames; waitForEnd: true }
    stderr: StdioCollector {}
    onExited: exitCode => root._finishOverview(exitCode, overviewFrames.text.trim())
  }

  property Process previewProcess: Process {
    id: decoder

    stdout: StdioCollector { id: frames; waitForEnd: true }
    stderr: StdioCollector {}
    onExited: exitCode => root._finishStrip(exitCode, frames.text.trim())
  }
}
