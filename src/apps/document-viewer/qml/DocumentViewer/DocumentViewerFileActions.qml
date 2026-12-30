pragma ComponentBehavior: Bound

import QtQml
import DocumentViewer 1.0
import "DocumentViewerUtils.js" as Utils

// External file picker orchestration, saving, page PNG export and image
// stamp placement for the Document Viewer. All authoritative state stays on
// the window holder (win); this component owns only file actions.

QtObject {
  id: fileActions

  required property var win

  function _startPicker(title, filters, filename, save, accept) {
    if (win.externalPickerOpen) return false
    const target = String(filename ?? "")
    const cut = target.lastIndexOf("/")
    const dir = cut > 0 ? target.substring(0, cut) : Paths.home
    const name = cut >= 0 ? target.substring(cut + 1) : target
    win._pickerAccept = accept
    const id = win.picker.open({
      mode: save === true ? "save" : "open",
      title: title,
      filters: filters,
      currentFolder: dir,
      currentName: name
    })
    if (id === 0) {
      win._pickerAccept = null
      return false
    }
    win._pickerId = id
    return true
  }

  function _cancelPicker() {
    if (win._pickerId !== 0) win.picker.cancel(win._pickerId)
    win._pickerId = 0
    win._pickerAccept = null
  }

  function requestOpenPicker() {
    if (win.modalOpen) return
    win._startupRestorePending = false
    win._startPicker("Open document", [
      { name: "All supported documents", globs: ["*.pdf", "*.xps", "*.oxps", "*.epub", "*.fb2",
        "*.cbz", "*.svg", "*.png", "*.jpg", "*.jpeg", "*.tif", "*.tiff", "*.bmp",
        "*.gif", "*.webp", "*.mobi", "*.azw", "*.azw3"] },
      { name: "PDF documents", globs: ["*.pdf"] },
      { name: "E-books", globs: ["*.epub", "*.fb2", "*.mobi", "*.azw", "*.azw3"] },
      { name: "Comics", globs: ["*.cbz"] },
      { name: "Images and SVG", globs: ["*.png", "*.jpg", "*.jpeg", "*.tif", "*.tiff",
        "*.bmp", "*.gif", "*.webp", "*.svg"] },
      { name: "XPS documents", globs: ["*.xps", "*.oxps"] }
    ], Paths.home + "/", false, function(chosen) {
      if (chosen !== "") win.requestOpenPath(chosen)
    })
  }

  function _defaultSavePath() {
    if (win.currentPath !== "") return win.currentPath
    return Paths.home + "/Untitled.pdf"
  }

  function openSavePicker(afterSave) {
    win._startPicker("Save document", [
      { name: "PDF documents", globs: ["*.pdf"] }
    ], win._defaultSavePath(), true, function(chosen) {
      let target = String(chosen ?? "")
      if (target === "") return
      if (!/\.pdf$/i.test(target)) target += ".pdf"
      if (!win._saveTo(target)) return
      if (typeof afterSave === "function") {
        afterSave(target)
      } else if (win.pendingIntent !== null && win.pendingIntent !== undefined) {
        win._executeIntent(win.pendingIntent)
      }
    })
  }

  function save() {
    if (!win.hasDoc) return false
    if (!win.editableDocument) {
      win.notify("This document format is view-only")
      return false
    }
    if (win.currentPath === "") return win.openSavePicker(null)
    return win._saveTo(win.currentPath)
  }

  function saveAs() {
    if (!win.hasDoc) return false
    if (!win.editableDocument) {
      win.notify("This document format is view-only")
      return false
    }
    return win.openSavePicker(null)
  }

  function _saveTo(path) {
    const target = String(path ?? "")
    if (!win.hasDoc || target === "") return false
    const res = vbDocumentViewer.saveDocument(target)
    if (res?.ok !== true) {
      win.notifyError("Could not save document", String(res?.error ?? "Unknown error"))
      return false
    }
    win.sessionTimer.stop()
    win._clearEditedPages()
    win._writeSession()
    win._recordRecent(target)
    win.notify("Saved " + win._fileName(target))
    return true
  }

  function openExportPicker() {
    if (!win.hasDoc) return
    let base = win.currentPath !== "" ? win._fileName(win.currentPath) : "Untitled"
    base = base.replace(/\.[^.]+$/, "")
    const target = Paths.home + "/" + base + ".png"
    win._startPicker("Export page as PNG", [
      { name: "PNG image", globs: ["*.png"] }
    ], target, true, function(chosen) {
      let out = String(chosen ?? "")
      if (out === "") return
      if (!/\.png$/i.test(out)) out += ".png"
      const scale = Math.max(2, Math.min(4, win.zoom))
      const res = vbDocumentViewer.exportPageImage(win.currentPage, out, scale,
        win.viewRotation, win.invertMode, "png")
      if (res?.ok === true)
        win.notify("Exported page " + (win.currentPage + 1))
      else
        win.notifyError("Export failed", String(res?.error ?? ""))
    })
  }

  function _pasteImageAt(page, cx, cy, imagePath) {
    if (!win.hasDoc) return false
    const size = win._overlaySize(page)
    const w = Math.min(260, Math.max(96, size.w * 0.38))
    const h = Math.min(260, Math.max(72, size.h * 0.32))
    const px = Utils.clamp(cx - w / 2, 0, Math.max(0, size.w - w))
    const py = Utils.clamp(cy - h / 2, 0, Math.max(0, size.h - h))
    const res = vbDocumentViewer.addImageStamp(page, px, py, w, h, String(imagePath))
    if (res?.ok === true) {
      if (win.tool !== "select") win._applyTool("select", true)
      win._pendingSelect = { page: page, index: Number(res.index) || 0 }
      win._markPageEdited(page)
      win._refreshAfterPageMutation(page)
      win.notify("Image placed")
      return true
    }
    win.notifyError("Could not place image", String(res?.error ?? "Unknown error"))
    return false
  }

  function openImagePicker() {
    win._startPicker("Choose image", [
      { name: "Images", globs: ["*.png", "*.jpg", "*.jpeg", "*.webp", "*.bmp"] }
    ], Paths.home + "/", false, function(chosen) {
      if (chosen === "") return
      win.stampImagePath = chosen
      const page = win.currentPage
      const size = win._overlaySize(page)
      const placed = win._pasteImageAt(page, size.w / 2, size.h / 2, chosen)
      if (placed && win.tool === "image") win.setTool("select")
    })
  }
}
