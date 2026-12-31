pragma ComponentBehavior: Bound

import QtQml
import Vibranium.Common.Ui 1.0
import Vibranium.Host 1.0

// Full-resolution export orchestration. The window owns the interactive
// edit document and the blur plate; this object owns one export job at a
// time: waiting for the plate when a blur needs it, building the
// immutable edit-document snapshot, handing it to the native backend's
// compose worker (inline or chunked), and publishing the clipboard copy
// afterwards. It emits exactly one `finished` per started job; the
// window settles close/home prompts from that edge.
QtObject {
  id: root

  required property var backend
  required property string sourcePath
  required property var exportSize
  required property real docWidth
  required property real docHeight
  required property int srcWidth
  required property int srcHeight
  required property real cropX
  required property real cropY
  required property int rotation
  required property var grade
  required property string blurPlatePath
  required property string runtimeDir
  required property var holder

  property bool exportBusy: false
  property bool copyBusy: false
  readonly property bool blurWaiting: root._blurWaitExport !== ""
  readonly property bool copyAfterExport: root._copyAfterExport

  signal finished(bool ok, string target, bool isCopy, string errorCode)
  signal needsBlurPlate()
  signal copyFinished(bool ok, string path)

  property int _seq: 0
  property string _blurWaitExport: ""
  property bool _blurWaitOverwrite: false
  property bool _blurWaitIsCopy: false
  property bool _copyAfterExport: false
  property string _activeJobKey: ""
  property bool _destroying: false

  Component.onDestruction: {
    root._destroying = true
    root.backend?.abortExport(root._activeJobKey)
  }

  function _orderedBlur() {
    return root.holder.annotations !== null && root.holder.annotations !== undefined
      && root.holder.annotations.exportOrderedBlur === true
  }

  function _hasBlur() {
    return root.holder.annotations !== null && root.holder.annotations !== undefined
      && root.holder.annotations.hasBlur === true
  }

  function _needsPlate() {
    return root._hasBlur() && !root._orderedBlur() && root.blurPlatePath === ""
  }

  // Start a save to `target`. `overwrite` is the frontend-confirmed
  // replace decision (the prompt lives in the window).
  function startExport(target, overwrite) {
    const dest = String(target ?? "")
    if (dest === "" || root.exportBusy || root.copyBusy || root.sourcePath === "")
      return false
    if (root._needsPlate()) {
      root.exportBusy = true
      root._blurWaitExport = dest
      root._blurWaitOverwrite = overwrite === true
      root._blurWaitIsCopy = false
      root.needsBlurPlate()
      return true
    }
    return root._compose(dest, overwrite === true, false)
  }

  // Copy the edited picture: compose to a temp file, then offer it through
  // VbHost.copyImageFile. The edit session survives the copy.
  function startCopy() {
    if (root.copyBusy || root.exportBusy || root.sourcePath === "" || root._destroying)
      return false
    const target = root.runtimeDir + "/media-player-"
      + Date.now() + "-" + root._seq + ".png"
    root.copyBusy = true
    root._copyAfterExport = true
    if (root._needsPlate()) {
      root.exportBusy = true
      root._blurWaitExport = target
      root._blurWaitOverwrite = false
      root._blurWaitIsCopy = true
      root.needsBlurPlate()
      return true
    }
    return root._compose(target, false, true)
  }

  function plateReady() {
    if (root._blurWaitExport === "" || root._destroying) return false
    const target = root._blurWaitExport
    const overwrite = root._blurWaitOverwrite
    const isCopy = root._blurWaitIsCopy
    root._blurWaitExport = ""
    root.exportBusy = false
    return root._compose(target, overwrite, isCopy)
  }

  function plateFailed() {
    if (root._blurWaitExport === "") return false
    const target = root._blurWaitExport
    const isCopy = root._blurWaitIsCopy
    root._blurWaitExport = ""
    root.exportBusy = false
    if (isCopy) {
      root._copyAfterExport = false
      root.copyBusy = false
    }
    root.finished(false, target, isCopy, "plate-unavailable")
    return true
  }

  function _strokeRows() {
    const snapshot = root.holder.annotations.documentSnapshot()
    const frames = snapshot !== null && snapshot !== undefined ? snapshot.history : []
    const committed = frames && frames.length > 0
      ? frames[Math.max(0, Math.min(frames.length - 1, snapshot.historyIndex || 0))] : []
    const out = []
    for (const stroke of committed) {
      const row = {
        tool: String(stroke.tool ?? ""),
        color: String(stroke.color ?? "#ff5555"),
        width: Number(stroke.width ?? 3),
        points: (stroke.points ?? []).map(p => [Number(p.x), Number(p.y)])
      }
      if (stroke.text !== undefined && stroke.text !== null)
        row.text = String(stroke.text)
      if (stroke.fontSize !== undefined && stroke.fontSize !== null)
        row.fontSize = Number(stroke.fontSize)
      out.push(row)
    }
    return out
  }

  function _compose(target, overwrite, isCopy) {
    if (root.backend === null || root.backend === undefined || root._destroying)
      return false
    const size = root.exportSize
    if (!size || !(size.w > 0) || !(size.h > 0))
      return false
    root.exportBusy = true
    root._seq++
    const jobKey = "export-" + root._seq
    root._activeJobKey = jobKey
    const doc = {
      sourcePath: root.sourcePath,
      // A blur plate is only consumed on the non-ordered path; the worker
      // re-derives orderedness from the strokes themselves.
      platePath: root._hasBlur() && !root._orderedBlur() ? root.blurPlatePath : "",
      exportW: Math.round(size.w),
      exportH: Math.round(size.h),
      docW: root.docWidth,
      docH: root.docHeight,
      cropX: root.cropX,
      cropY: root.cropY,
      srcW: root.srcWidth,
      srcH: root.srcHeight,
      rotation: root.rotation,
      // QtQuick Image does not auto-transform EXIF (measured), and the old
      // Canvas export did not either — keep the worker on the same rule.
      exifAuto: false,
      fontFamily: Ui.fontFamily,
      grade: root.grade ?? { brightness: 0, contrast: 0, saturation: 0 },
      strokes: root._strokeRows()
    }
    const started = root.backend.composeExport(jobKey, doc, target, overwrite,
      function(ok, error) {
        if (root._destroying || root._activeJobKey !== jobKey) return
        root._activeJobKey = ""
        root.exportBusy = false
        if (!ok) {
          if (isCopy) {
            root._copyAfterExport = false
            root.copyBusy = false
          }
          root.finished(false, target, isCopy,
                        String(error?.code ?? "failed"))
          return
        }
        if (isCopy) {
          root._copySnapshot(target)
          return
        }
        root.finished(true, target, false, "")
      })
    if (!started) {
      root.exportBusy = false
      root._activeJobKey = ""
      if (isCopy) {
        root._copyAfterExport = false
        root.copyBusy = false
      }
      root.finished(false, target, isCopy, "failed")
    }
    return started
  }

    function _copySnapshot(path) {
    const result = VbHost.copyImageFile(path)
    const ok = result !== null && result !== undefined && result.ok === true
    Exec.rm(path)
    root.copyBusy = false
    root._copyAfterExport = false
    root.copyFinished(ok, path)
  }
}
