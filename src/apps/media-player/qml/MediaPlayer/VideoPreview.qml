pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Host 1.0

// A poster is one image. The seek preview translates a decoded sheet inside
// a fixed clip so moving within a cached window only changes an item transform.
Item {
  id: root
  // The filmstrip is a wide sheet translated under this fixed window. A
  // sourceClipRect would reload the raster for every hovered tile; clipping
  // one already-decoded sheet keeps moving inside it a pure x change.
  clip: true

  property VideoPreviewQueue queue: null
  property string path: ""
  property int milliseconds: -1
  property bool requested: false
  property int debounceMs: 0
  // Settled-hover exactness delay: the strip answers instantly at
  // 1-second granularity; this only arms after the pointer holds still.
  property int exactDebounceMs: 80
  property int fillMode: Image.PreserveAspectFit
  readonly property bool stripMode: root.milliseconds >= 0
  readonly property string mediaIdentity: {
    const q = root.queue
    if (q === null || q === undefined) return root.path
    const rev = q.identityRevision
    void rev
    return q.identity(root.path)
  }
  readonly property string requestKey: root.milliseconds + "\u0000" + root.mediaIdentity
  readonly property string windowKey: root.stripMode
    ? root.mediaIdentity + "\u0000" + Math.floor(root.milliseconds / (root.tileCount * 1000)) : ""

  readonly property int tileWidth: root.queue ? root.queue.stripTileWidth : 112
  readonly property int tileHeight: root.queue ? root.queue.stripTileHeight : 64
  readonly property int tileCount: root.queue ? root.queue.stripTiles : 4
  // Both sheets arrive as complete records. Reading one record per binding
  // means a tile can never be computed from the new URL and the previous
  // window's start during a publish.
  readonly property var stripSheet: root.queue ? root.queue.stripSheet : null
  readonly property var overviewSheet: root.queue ? root.queue.overviewSheet : null
  // Nearest tile in the sheet. A sheet for a different window still yields an
  // edge tile, which is the old frame rather than a hole while the next one
  // decodes.
  readonly property int tile: root.tileCount > 0 && root.stripSheet !== null
    ? Math.max(0, Math.min(root.tileCount - 1,
      Math.floor((root.milliseconds - root.stripSheet.start) / 1000)))
    : 0
  readonly property bool sheetMatches: root.stripSheet !== null
    && root.stripSheet.path === root.path
    && root.stripSheet.identity === root.mediaIdentity
    && root.stripSheet.url !== ""
  // The sheet currently in the queue may still be the previous window while
  // a new one decodes. It is only the exact answer when the requested time is
  // inside its window; otherwise the overview is the honest placeholder.
  readonly property bool sheetCovers: root.sheetMatches
    && root.milliseconds >= root.stripSheet.start
    && root.milliseconds < root.stripSheet.start + root.tileCount * 1000
  // The coarse full-file sheet is the immediate layer. It is already decoded
  // for the file, so the nearest overview tile can paint as soon as the
  // pointer arrives; the exact strip trades over it when its sheet decodes.
  readonly property bool overviewMatches: root.stripMode && root.overviewSheet !== null
    && root.overviewSheet.path === root.path
    && root.overviewSheet.identity === root.mediaIdentity
    && root.overviewSheet.url !== ""
    && root.overviewSheet.duration > 0
  readonly property int overviewCount: root.queue ? root.queue.overviewTiles : 64
  readonly property int overviewTile: root.overviewMatches
    ? Math.max(0, Math.min(root.overviewCount - 1,
      Math.floor(root.milliseconds / root.overviewSheet.duration * root.overviewCount)))
    : 0
  readonly property bool overviewShown: root.overviewMatches && overview.status === Image.Ready
  readonly property bool exactShown: root.sheetCovers && sheet.status === Image.Ready
  // Frame-exact layer: only counts while it answers the current
  // precise timestamp; a stale exact frame for another instant hides
  // itself and the 1-second strip underneath stays honest.
  property string _exactSource: ""
  property string _exactForKey: ""
  readonly property bool frameExactShown: root.stripMode
    && root._exactForKey === root.requestKey && root._exactSource !== ""
    && exactImage.status === Image.Ready
  readonly property int status: root.stripMode
    ? (root.frameExactShown || root.exactShown || root.overviewShown ? Image.Ready : sheet.status)
    : still.status
  readonly property bool previewShown: root.stripMode && root.requested
    && root.status === Image.Ready
  readonly property bool previewExact: root.stripMode && root.requested
    && root.frameExactShown
  function acceptFrame(key, frame) {
    if (!root.requested) return
    if (root.stripMode) {
      if (key === root.requestKey) {
        root._exactSource = frame
        root._exactForKey = key
      }
    } else if (key === root.requestKey) {
      still.source = frame
    }
  }

  function refresh() {
    if (!root.requested || root.queue === null || root.path === "") return
    if (root.stripMode) {
      if (root.debounceMs > 0) debounce.restart()
      else root.queue.requestStrip(root.path, root.milliseconds)
      exactDebounce.restart()
      return
    }
    still.source = ""
    root.queue.request(root, root.path, -1)
  }

  onRequestKeyChanged: root.refresh()
  onWindowKeyChanged: { if (root.stripMode) root.refresh() }
  onPreviewShownChanged: {
    if (root.previewShown) VbHost.trace("preview-visible")
  }
  onPreviewExactChanged: {
    if (root.previewExact) VbHost.trace("preview-exact")
  }
  // A parent can bind the queue after construction. Without this edge the
  // first request made while the queue was still null is never repeated, so
  // the preview stays blank even though its consumer is visible.
  onQueueChanged: { if (root.requested) root.refresh() }
  onRequestedChanged: {
    if (root.requested && root.stripMode) VbHost.trace("preview-requested")
    if (!root.requested) {
      // A card that left the viewport is not a request any more: drop the
      // queue entry instead of paying for a frame nobody will show.
      root.queue?.release(root)
      still.source = ""
      return
    }
    if (root.stripMode && root.queue !== null) {
      root.queue.requestStrip(root.path, root.milliseconds)
      exactDebounce.restart()
    } else root.refresh()
  }
  Component.onCompleted: root.refresh()
  Component.onDestruction: root.queue?.release(root)

  Image {
    id: overview

    asynchronous: true
    fillMode: Image.Stretch
    visible: root.overviewShown && !root.exactShown
    source: root.overviewMatches ? root.overviewSheet.url : ""
    width: root.overviewCount * root.tileWidth
    height: root.tileHeight
    readonly property real fit: Math.max(root.width / root.tileWidth,
      root.height / root.tileHeight)
    transformOrigin: Item.TopLeft
    scale: fit
    x: (root.width - root.tileWidth * fit) / 2 - root.overviewTile * root.tileWidth * fit
    y: (root.height - root.tileHeight * fit) / 2
  }

  Image {
    id: sheet

    fillMode: Image.Stretch
    // Without a ready overview, keep the previous window's raster painted
    // through the load. Once the overview can paint, it becomes the
    // placeholder and the exact sheet only takes the front when it decodes.
    visible: root.stripMode && root.sheetMatches
      && (root.exactShown || !root.overviewShown)
    source: root.stripMode && root.sheetMatches ? root.stripSheet.url : ""
    width: root.tileCount * root.tileWidth
    height: root.tileHeight
    readonly property real fit: Math.max(root.width / root.tileWidth,
      root.height / root.tileHeight)
    transformOrigin: Item.TopLeft
    scale: fit
    x: (root.width - root.tileWidth * fit) / 2 - root.tile * root.tileWidth * fit
    y: (root.height - root.tileHeight * fit) / 2
  }

  // Frame-exact settled layer, above both sheets: the frame covering
  // the precise hover instant, replacing the 1-second strip tile only
  // while it answers the current timestamp.
  Image {
    id: exactImage

    anchors.fill: parent
    visible: root.frameExactShown
    source: root._exactForKey === root.requestKey ? root._exactSource : ""
    asynchronous: true
    fillMode: Image.PreserveAspectFit
  }

  Image {
    id: still

    anchors.fill: parent
    visible: !root.stripMode
    asynchronous: true
    fillMode: root.fillMode
  }

  Timer {
    id: debounce
    interval: root.debounceMs
    onTriggered: {
      if (!root.requested || !root.stripMode) return
      // Only quote a new window. Inside the sheet the crop above is the whole
      // update and this is a no-op in the queue.
      root.queue?.requestStrip(root.path, root.milliseconds)
    }
  }

  Timer {
    id: exactDebounce
    interval: root.exactDebounceMs
    onTriggered: {
      if (!root.requested || !root.stripMode) return
      root.queue?.requestExact(root, root.path, root.milliseconds)
    }
  }
}
