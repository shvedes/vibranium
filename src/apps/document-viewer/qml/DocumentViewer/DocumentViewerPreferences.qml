pragma ComponentBehavior: Bound

import QtQml
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Context 1.0
import Vibranium.Host 1.0
import DocumentViewer 1.0
import "DocumentViewerUtils.js" as Utils

// Preference loading/persistence and setting verbs for the Document
// Viewer. All authoritative state stays on the window holder (win);
// this component owns only preference lifecycle and setters.

QtObject {
  id: preferences

  required property var win

  function _osUsername() {
    const keys = ["USER", "LOGNAME", "USERNAME"]
    for (let i = 0; i < keys.length; i++) {
      const v = VbHost.env(keys[i])
      if (v !== null && v !== undefined && String(v).trim() !== "")
        return String(v).trim()
    }
    const home = String(Paths.home ?? "")
    const cut = home.lastIndexOf("/")
    return cut >= 0 && cut + 1 < home.length ? home.substring(cut + 1) : ""
  }

  function _loadPrefs() {
    if (win._prefsLoaded) return
    win._prefsLoaded = true
    const s = ShellState.section("documentViewer")
    if (s === null || typeof s !== "object") {
      win.defaultNoteAuthor = win._osUsername()
      win._persistPrefs()
      return
    }
    if (typeof s.invert === "boolean") win.invertMode = s.invert
    if (typeof s.copyOnSelect === "boolean") win.copyOnSelect = s.copyOnSelect
    if (typeof s.ocrLanguage === "string") win.ocrLanguage = s.ocrLanguage
    if (s.defaultFit === "page" || s.defaultFit === "width") win.defaultFit = s.defaultFit
    if (typeof s.twoPageView === "boolean") win.twoPageView = s.twoPageView
    if (typeof s.hideTabsOnScroll === "boolean") win.hideTabsOnScroll = s.hideTabsOnScroll
    if (typeof s.restoreLastDocument === "boolean") win.restoreLastDocument = s.restoreLastDocument
    if (typeof s.rememberLastPage === "boolean") win.rememberLastPage = s.rememberLastPage
    const savedPages = s.lastPages
    if (savedPages !== null && savedPages !== undefined && typeof savedPages === "object") {
      const pages = {}
      for (const key in savedPages) {
        const p = Number(savedPages[key])
        if (String(key) !== "" && isFinite(p) && p >= 0)
          pages[String(key)] = Math.floor(p)
      }
      win.lastPages = pages
    }
    let authorPrefilled = false
    if (typeof s.defaultNoteAuthor === "string") {
      win.defaultNoteAuthor = s.defaultNoteAuthor
    } else {
      win.defaultNoteAuthor = win._osUsername()
      authorPrefilled = true
    }
    if (typeof s.sidebarVisible === "boolean") win.sidebarVisible = s.sidebarVisible
    if (typeof s.sidebarWidth === "number" && s.sidebarWidth > 0)
      win.sidebarWidth = Utils.clamp(Math.round(s.sidebarWidth), 180, 520)
    if (typeof s.markupColor === "string" && s.markupColor !== "") win.markupColor = s.markupColor
    if (typeof s.drawingColor === "string" && s.drawingColor !== "") win.drawingColor = s.drawingColor
    if (typeof s.shapeType === "string" && s.shapeType !== "") win.shapeType = s.shapeType
    if (typeof s.inkWidth === "number" && s.inkWidth > 0) win.inkWidth = s.inkWidth
    if (typeof s.signatureText === "string") win.signatureText = s.signatureText
    if (typeof s.signatureStyle === "string" && s.signatureStyle !== "") win.signatureStyle = s.signatureStyle
    if (typeof s.signatureColor === "string" && s.signatureColor !== "") win.signatureColor = s.signatureColor
    if (typeof s.signatureKind === "string")
      win.signatureKind = s.signatureKind === "drawn" ? "drawn"
        : (s.signatureKind === "key" ? "key" : "typed")
    if (typeof s.signatureCertPath === "string") win.signatureCertPath = s.signatureCertPath
    if (typeof s.signatureKeyPath === "string") win.signatureKeyPath = s.signatureKeyPath
    if (typeof s.signatureKeyReason === "string") win.signatureKeyReason = s.signatureKeyReason
    if (typeof s.signatureKeyLocation === "string") win.signatureKeyLocation = s.signatureKeyLocation
    if (win.signatureKind === "key" && win.signatureCertPath !== "")
      Qt.callLater(win._validateStoredSigningKey)
    if (typeof s.signatureAspect === "number" && s.signatureAspect > 0.2)
      win.signatureAspect = s.signatureAspect
    const savedStrokes = win._deepList(s.signatureStrokes)
    if (win._hasStroke(savedStrokes)) win.signatureStrokes = savedStrokes
    const libSrc = win._list(s.signatureLibrary)
    const lib = []
    for (let i = 0; i < libSrc.length; i++) {
      const it = libSrc[i]
      if (it === null || it === undefined || typeof it !== "object") continue
      const kind = String(it.kind ?? "typed") === "drawn" ? "drawn" : "typed"
      const item = {
        kind: kind,
        text: String(it.text ?? ""),
        style: String(it.style ?? "script"),
        color: String(it.color ?? "#1d1d1d"),
        strokes: kind === "drawn" ? win._deepList(it.strokes) : [],
        aspect: Number(it.aspect) > 0 ? Number(it.aspect) : 3.0
      }
      if (kind === "drawn" ? win._hasStroke(item.strokes) : item.text.trim() !== "")
        lib.push(item)
    }
    if (lib.length > 0) win.signatureLibrary = lib
    const recentSrc = win._list(s.recentFiles)
    const recent = []
    for (let i = 0; i < recentSrc.length && recent.length < 8; i++) {
      const p = String(recentSrc[i] ?? "")
      if (p !== "" && recent.indexOf(p) < 0) recent.push(p)
    }
    if (recent.length > 0) win.recentFiles = recent
    const pinsSrc = win._list(s.pinnedFiles)
    const pins = []
    for (let i = 0; i < pinsSrc.length; i++) {
      const p = String(pinsSrc[i] ?? "")
      if (p !== "" && pins.indexOf(p) < 0) pins.push(p)
    }
    if (pins.length > 0) win.pinnedFiles = pins
    if (authorPrefilled) win._persistPrefs()
  }

  function _recordRecent(path) {
    const target = String(path ?? "")
    if (target === "") return
    const next = [target]
    const cur = win._list(win.recentFiles)
    for (let i = 0; i < cur.length; i++) {
      const p = String(cur[i] ?? "")
      if (p !== "" && p !== target && next.indexOf(p) < 0) next.push(p)
      if (next.length >= 8) break
    }
    win.recentFiles = next
    win._persistPrefs()
  }

  function _persistPrefs() {
    ShellState.updateSection("documentViewer", {
      invert: win.invertMode,
      sidebarVisible: win.sidebarVisible,
      copyOnSelect: win.copyOnSelect,
      ocrLanguage: win.ocrLanguage,
      defaultFit: win.defaultFit,
      twoPageView: win.twoPageView,
      hideTabsOnScroll: win.hideTabsOnScroll,
      restoreLastDocument: win.restoreLastDocument,
      rememberLastPage: win.rememberLastPage,
      lastPages: win.lastPages,
      pinnedFiles: win.pinnedFiles,
      defaultNoteAuthor: win.defaultNoteAuthor,
      sidebarWidth: win.sidebarWidth,
      markupColor: win.markupColor,
      drawingColor: win.drawingColor,
      shapeType: win.shapeType,
      inkWidth: win.inkWidth,
      signatureText: win.signatureText,
      signatureStyle: win.signatureStyle,
      signatureColor: win.signatureColor,
      signatureKind: win.signatureKind,
      signatureStrokes: win.signatureStrokes,
      signatureAspect: win.signatureAspect,
      signatureLibrary: win.signatureLibrary,
      signatureCertPath: win.signatureCertPath,
      signatureKeyPath: win.signatureKeyPath,
      signatureKeyReason: win.signatureKeyReason,
      signatureKeyLocation: win.signatureKeyLocation,
      recentFiles: win.recentFiles
    })
  }

  function setMarkupColor(color) {
    win.markupColor = String(color)
    win._persistPrefs()
  }

  function setDrawingColor(color) {
    win.drawingColor = String(color)
    win._persistPrefs()
  }

  function setShapeType(shape) {
    win.shapeType = String(shape ?? "rectangle")
    win._persistPrefs()
  }

  function setTextColor(color) {
    win.textColor = String(color)
    win._persistPrefs()
  }

  function setNoteColor(color) {
    win.noteColor = String(color)
    win._persistPrefs()
  }

  function setInkWidth(width) {
    win.inkWidth = Number(width) || 2.5
    win._persistPrefs()
  }

  function toggleInvert() {
    win.invertMode = !win.invertMode
  }

  function setCopyOnSelect(on) {
    win.copyOnSelect = on === true
    win._persistPrefs()
  }

  function setOcrLanguage(code) {
    win.ocrLanguage = String(code ?? "")
    win._persistPrefs()
  }

  function setDefaultFit(fit) {
    win.defaultFit = String(fit) === "page" ? "page" : "width"
    if (win.hasDoc)
      win.setFitMode(win.defaultFit === "page" ? "fitPage" : "fitWidth")
    win._persistPrefs()
  }

  function setTwoPageView(on) {
    const next = on === true
    if (win.twoPageView === next) return
    if (win._layoutTransition !== null)
      win._finishLayoutTransition(false)

    const hasDoc = win.hasDoc && win.pageCount > 0
    const oldZoom = win.zoom
    const oldTops = win.pageTops
    const oldLefts = win.pageLefts
    const oldVisible = win._list(win.visiblePageIndices).slice()
    const oldContentX = win.viewportFrame.contentX
    const oldContentY = win.viewportFrame.contentY
    const oldContentWidth = win.viewportFrame.contentWidth
    const oldContentHeight = win.viewportFrame.contentHeight

    let anchor = null
    if (hasDoc) {
      const tops = win._list(oldTops)
      const dims = win._pageDisplaySize(win.currentPage)
      const top = Number(tops[win.currentPage] ?? 0)
      const frac = (oldContentY + win.viewportFrame.viewHeight / 2 - top - 12)
        / Math.max(1, dims.h)
      anchor = { page: win.currentPage, frac: frac }
    }

    const animate = MotionPolicy.enabled && hasDoc
    const transition = animate ? {
      fromZoom: oldZoom,
      fromTops: oldTops,
      fromLefts: oldLefts,
      fromContentX: oldContentX,
      fromContentY: oldContentY,
      toContentX: oldContentX,
      toContentY: oldContentY,
      toContentWidth: oldContentWidth,
      toContentHeight: oldContentHeight,
      pages: oldVisible
    } : null
    if (transition !== null) {
      win._layoutTransition = transition
      win._layoutTransitionProgress = 0
      win._layoutTransitionElapsed = 0
    } else {
      win._layoutTransition = null
      win._layoutTransitionProgress = 1
      win._layoutTransitionRunning = false
    }

    win.twoPageView = next
    win.layoutTimer.stop()
    win._persistPrefs()
    if (!hasDoc) {
      win._cancelLayoutTransition()
      return
    }

    win._computeMaxDims()
    win._recomputeLayout(false)

    const newContentWidth = win.viewportFrame.contentWidth
    const newContentHeight = win.viewportFrame.contentHeight
    const maxY = Math.max(0, newContentHeight - win.viewportFrame.viewHeight)
    const maxX = Math.max(0, newContentWidth - win.viewportFrame.viewWidth)
    let targetY = Utils.clamp(oldContentY, 0, maxY)
    let targetX = Utils.clamp(oldContentX, 0, maxX)
    if (anchor !== null) {
      const tops = win._list(win.pageTops)
      const dims = win._pageDisplaySize(anchor.page)
      const top = Number(tops[anchor.page] ?? 0)
      targetY = Utils.clamp(
        top + 12 + anchor.frac * dims.h - win.viewportFrame.viewHeight / 2, 0, maxY)
    }

    if (transition !== null) {
      transition.toContentX = targetX
      transition.toContentY = targetY
      transition.toContentWidth = newContentWidth
      transition.toContentHeight = newContentHeight
      const targetVisible = win._visiblePagesAt(targetY)
      if (targetVisible !== null) {
        const pages = oldVisible.slice()
        for (let i = 0; i < targetVisible.length; i++) {
          const p = Number(targetVisible[i])
          if (pages.indexOf(p) < 0) pages.push(p)
        }
        pages.sort(function(a, b) { return a - b })
        transition.pages = pages
      }
      // Keep the old scroll position valid while the viewport pans to the
      // target; the final extents are restored when the animation settles.
      win.viewportFrame.contentWidth = Math.max(oldContentWidth, newContentWidth)
      win.viewportFrame.contentHeight = Math.max(oldContentHeight, newContentHeight)
      win.viewportFrame.contentX = oldContentX
      win.viewportFrame.contentY = oldContentY
      win._layoutTransitionRunning = true
    } else {
      win.viewportFrame.contentX = targetX
      win.viewportFrame.contentY = targetY
      win._layoutTransitionRunning = false
    }

    win.layoutRev++
    win.overlayRev++
    win._updateVisiblePages()
    win._scheduleSessionSave()
  }

  function setHideTabsOnScroll(on) {
    win.hideTabsOnScroll = on === true
    if (!win.hideTabsOnScroll) win._tabsHidden = false
    win._persistPrefs()
  }

  function setRestoreLastDocument(on) {
    win.restoreLastDocument = on === true
    win._persistPrefs()
  }

  function setRememberLastPage(on) {
    win.rememberLastPage = on === true
    if (win.rememberLastPage) win._rememberLastPage()
    win._persistPrefs()
  }

  function setDefaultNoteAuthor(name) {
    win.defaultNoteAuthor = String(name ?? "")
    win._persistPrefs()
  }

  function setSidebarVisible(on) {
    const next = on === true
    if (win.sidebarVisible === next) return
    win.toggleSidebar()
  }
  function focusTabNumber(n) {
    const tabs = win._list(win.tabList)
    const i = Number(n) - 1
    if (i < 0 || i >= tabs.length) return
    const id = Number(tabs[i].id) || 0
    if (id > 0) win._activateTab(id)
  }

}
