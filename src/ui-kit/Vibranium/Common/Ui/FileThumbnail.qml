pragma ComponentBehavior: Bound

import QtQuick
import "../Core/text/FileUri.js" as FileUri

// The shared file thumbnail: an Image that asks a native backend engine for a
// decoded raster (or paints an SVG natively) and falls back to the caller's
// icon glyph while no raster exists. Both the File Manager and the File
// Picker use it; the only per-application inputs are the engine (which owns
// the vb-app-file-manager session and its thumbnail jobs), the byte budgets and
// the kind/view enablement policy, all passed in as properties.
//
// The engine must provide the subscribeThumbnail/unsubscribeThumbnail/
// prioritizeThumbnail/recentThumbnail/rememberThumbnail surface and a
// thumbnailRevision counter (see FileManagerBackend and FilePickerBackend).
Image {
  id: root

  property var entry: null
  property int zoom: 0
  required property int edge
  property bool active: true
  property bool paused: false
  property int priority: 0
  // "icons", "list" or "details"; empty follows only the media switches
  // (the preview pane).
  property string viewMode: ""
  required property var engine
  // Byte budgets for the thumbnail request, in the backend's spelling (0
  // disables remote, negative means unlimited for either). The caller owns
  // the policy that produces them.
  property int remoteMaxBytes: 0
  property int localMaxBytes: -1
  // Whether this entry's kind may be thumbnailed in this view at all.
  property bool kindEnabled: true

  readonly property string filePath: root.active && root.entry?.isDir !== true
    ? String(root.entry?.path ?? "") : ""
  // The listing's authoritative identity. A local row carries raw path bytes
  // as `pathKey`; the display path is never the target when a key exists.
  readonly property string identity: String(root.entry?.pathKey ?? "") !== ""
    ? String(root.entry.pathKey) : root.filePath
  readonly property string kind: root.filePath !== "" && !root.filePath.startsWith("pending:")
    ? String(root.entry?.kind ?? "") : ""
  // A network location is a URI; the backend downloads it with GIO and applies
  // the same size budget again before reading a byte.
  readonly property bool remote: /^[A-Za-z][A-Za-z0-9+.-]*:\/\//.test(root.filePath)
    && !/^(file|admin):\/\//i.test(root.filePath)
  readonly property bool enabledForKind: root.kindEnabled
    && (!root.remote || root.remoteMaxBytes !== 0)
  // Qt renders SVG from a file URI, which can only express display text. A
  // path with an invalid byte sequence is refused here instead of naming a
  // lossy URI that may resolve to a different file; the icon fallback is used.
  readonly property bool nativeSvg: root.enabledForKind && !root.remote
    && root.kind === "image" && root.filePath.indexOf("\uFFFD") < 0
    && (/\.svgz?$/i.test(root.filePath) || root.entry?.mime === "image/svg+xml")
  // Decoded rasters are quantized to these edges on both sides of the wire.
  // Must match ThumbnailWire::edgeBuckets; the native service snaps again, so
  // a mismatch can only cost a redundant request, never a wrong image.
  readonly property int edgeBucket: {
    const buckets = [32, 48, 64, 96, 128, 192, 256, 384, 512]
    for (let i = 0; i < buckets.length; i++)
      if (root.edge <= buckets[i]) return buckets[i]
    return 512
  }
  readonly property int _revision: Number(root.engine?.thumbnailRevision ?? 0)
  // Identity is the file's content and raw path, not the view's zoom: a zoom
  // step must not create a new thumbnail identity, cancel a decode, or reload
  // the image that is already painted.
  readonly property string contentKey: root.enabledForKind
    ? JSON.stringify([root._revision, root.identity, root.kind,
        root.entry?.modified, root.entry?.size, root.remoteMaxBytes,
        root.localMaxBytes]) : ""
  readonly property string requestKey: root.contentKey !== "" && !root.nativeSvg
    ? root.contentKey + ":" + root.edgeBucket : ""

  readonly property string _fallbackPath: root.requestKey !== "" && root.engine !== null
    ? String(root.engine.recentThumbnail(root.contentKey) ?? "") : ""
  readonly property string _rasterPath: root.contentKey === root._resolvedContent
    ? root._resolvedPath : root._fallbackPath
  // A raster decoded for a larger bucket is still a correct image for this
  // one: it is shown, and the smaller bucket needs no request until the file
  // itself changes.
  readonly property bool coveredByResolved: root.contentKey !== ""
    && root._resolvedContent === root.contentKey && root._resolvedPath !== ""
    && root._resolvedEdge >= root.edgeBucket
  readonly property bool hasThumbnail: root.contentKey !== "" && root._paintedContent === root.contentKey
    && (root.status === Image.Ready || root.status === Image.Loading)
  readonly property bool showPlaceholder: !root.hasThumbnail
    && (root._fallbackPath === "" || root.status === Image.Error)

  property string _settledRequest: ""
  property string _resolvedPath: ""
  property string _resolvedContent: ""
  property int _resolvedEdge: 0
  property string _paintedContent: ""
  property var _job: null
  property var _callback: null
  property int _retryCount: 0

  source: root.nativeSvg ? FileUri.toUri(root.filePath)
    : root.requestKey !== "" && root._rasterPath !== "" ? FileUri.toUri(root._rasterPath) : ""
  visible: root.hasThumbnail
  asynchronous: true
  // A constant retain value avoids a Qt Image reload stall when a binding
  // toggles retainWhileLoading in the same turn as source changes (A -> B -> A
  // otherwise stays Loading forever). Callers that show one frame at a time
  // can opt out with a constant false.
  retainWhileLoading: true
  // The backend already scales rasters. Changing sourceSize on zoom would
  // reload the previous raster while the replacement is still being found.
  sourceSize.width: root.nativeSvg ? root.edge : -1
  sourceSize.height: root.nativeSvg ? root.edge : -1
  cache: false

  onStatusChanged: {
    if (root.status === Image.Ready) {
      root._paintedContent = root.contentKey
      if (!root.nativeSvg && root.contentKey !== "" && root._rasterPath !== "" && root.engine !== null)
        root.engine.rememberThumbnail(root.contentKey, root._rasterPath)
    } else if (root.status !== Image.Loading) {
      root._paintedContent = ""
    }
  }

  onRequestKeyChanged: {
    _retryCount = 0
    retryTimer.stop()
    root._detach()
    Qt.callLater(root._refresh)
  }
  onPausedChanged: {
    if (root.paused) {
      retryTimer.stop()
      root._detach()
    } else Qt.callLater(root._refresh)
  }
  onPriorityChanged: {
    if (root.engine !== null)
      root.engine.prioritizeThumbnail(root._job, root._callback, root.priority)
  }
  // The engine may arrive after construction (a lazily started backend).
  onEngineChanged: Qt.callLater(root._refresh)
  Component.onCompleted: Qt.callLater(root._refresh)
  Component.onDestruction: root._detach()

  Timer {
    id: retryTimer
    onTriggered: root._refresh()
  }

  function _detach() {
    if (root.engine !== null && root._job !== null)
      root.engine.unsubscribeThumbnail(root._job, root._callback)
    root._job = null
    root._callback = null
  }

  function _refresh() {
    const key = root.requestKey
    if (root.engine === null || root.paused || key === "" || key === root._settledRequest
        || root._job !== null || retryTimer.running)
      return
    // Zooming out or landing in the bucket already decoded: keep the raster
    // on screen and settle this key without touching a worker.
    if (root.coveredByResolved) {
      root._settledRequest = key
      return
    }
    root._callback = (path, retry) => {
      // A queued job outlives a pooled delegate; its callback must not throw
      // or it would block the other subscribers sharing the same job.
      if (root === null) return
      root._job = null
      root._callback = null
      if (root.requestKey !== key) return
      if (retry && root._retryCount < 2) {
        root._retryCount += 1
        retryTimer.interval = 250 * root._retryCount
        retryTimer.restart()
        return
      }
      if (path !== "") {
        root._resolvedPath = path
        root._resolvedContent = root.contentKey
        root._resolvedEdge = root.edgeBucket
      }
      root._settledRequest = key
    }
    const args = {
      path: root.filePath, kind: root.kind, zoom: root.zoom, edge: root.edgeBucket,
      remoteMaxBytes: root.remoteMaxBytes, localMaxBytes: root.localMaxBytes
    }
    if (String(root.entry?.pathKey ?? "") !== "") args.pathKey = String(root.entry.pathKey)
    root._job = root.engine.subscribeThumbnail(key, args, root.priority, root._callback)
  }
}
