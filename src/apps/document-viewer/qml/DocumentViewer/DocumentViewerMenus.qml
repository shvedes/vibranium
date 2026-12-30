pragma ComponentBehavior: Bound

import QtQml

// Context menus, recent/link/menu entry builders and OCR diagnostics
// helpers. All authoritative state and actions stay on the window holder
// (win); this component owns only menu/OCR presentation logic.
QtObject {
  id: menus

  property var win: null

  function closeContextMenus() {
    if (win.pageMenu !== null && win.pageMenu !== undefined) win.pageMenu.close()
    if (win.tabMenu !== null && win.tabMenu !== undefined) win.tabMenu.close()
    if (win.sidebarMenu !== null && win.sidebarMenu !== undefined) win.sidebarMenu.close()
    win.contextMenuOpen = false
    win.tabMenuOpen = false
    win.sidebarMenuOpen = false
  }

  function _openContextMenu(x, y, entries) {
    win.tabMenuOpen = false
    win.sidebarMenuOpen = false
    if (win.tabMenu !== null && win.tabMenu !== undefined) win.tabMenu.close()
    if (win.sidebarMenu !== null && win.sidebarMenu !== undefined) win.sidebarMenu.close()
    win.contextMenuEntries = entries
    win.contextMenuPoint = Qt.point(Number(x) || 0, Number(y) || 0)
    win.contextMenuOpen = true
    if (win.pageMenu !== null && win.pageMenu !== undefined)
      win.pageMenu.openAt(Number(x) || 0, Number(y) || 0)
  }

  function _openSidebarPageMenu(page, x, y) {
    const p = Number(page)
    if (!win.hasDoc || !isFinite(p) || p < 0 || p >= win.pageCount) return
    win.contextMenuOpen = false
    win.tabMenuOpen = false
    if (win.pageMenu !== null && win.pageMenu !== undefined) win.pageMenu.close()
    if (win.tabMenu !== null && win.tabMenu !== undefined) win.tabMenu.close()
    win.sidebarMenuEntries = win._pageMenuEntries(p)
    win.sidebarMenuPoint = Qt.point(Number(x) || 0, Number(y) || 0)
    win.sidebarMenuOpen = true
    if (win.sidebarMenu !== null && win.sidebarMenu !== undefined)
      win.sidebarMenu.openAt(Number(x) || 0, Number(y) || 0)
  }

  function _recentMenuEntries() {
    const files = win._list(win.recentFiles)
    const out = []
    for (let i = 0; i < files.length; i++) {
      const p = String(files[i] ?? "")
      if (p === "") continue
      out.push({
        id: "recent:" + p,
        label: win._fileName(p),
        icon: "file",
        payload: { act: "openRecent", path: p }
      })
    }
    if (out.length === 0)
      out.push({ label: "No recent documents", icon: "file", enabled: false })
    return out
  }

  function _linkMenuEntries(link) {
    return [
      { label: "Copy URL", icon: "copy", payload: { act: "copyUrl", link: link } },
      { label: "Open URL", icon: "link", payload: { act: "openUrl", link: link } }
    ]
  }

  function _ocrLanguages() {
    const src = win._list(win.ocrInfo?.languages)
    const out = []
    for (let i = 0; i < src.length; i++) {
      const code = String(src[i] ?? "")
      if (code !== "") out.push(code)
    }
    return out
  }

  function _effectiveOcrLanguage() {
    const code = String(win.ocrLanguage ?? "").trim()
    const langs = win._ocrLanguages()
    if (code !== "" && langs.indexOf(code) >= 0) return code
    return String(win.ocrInfo?.defaultLanguage ?? "")
  }

  function _ocrLanguageValue() {
    const code = String(win.ocrLanguage ?? "").trim()
    return win._ocrLanguages().indexOf(code) >= 0 ? code : ""
  }

  function _ocrLanguageLabel() {
    const langs = win._ocrLanguages()
    if (langs.length === 0) return "Not available"
    const code = win._ocrLanguageValue()
    if (code !== "") return code
    const fallback = String(win.ocrInfo?.defaultLanguage ?? "")
    return fallback !== "" ? "Automatic (" + fallback + ")" : "Automatic"
  }

  function _ocrLanguageEntries() {
    const langs = win._ocrLanguages()
    const out = [{ id: "", label: "Automatic",
      detail: String(win.ocrInfo?.defaultLanguage ?? "") }]
    for (let i = 0; i < langs.length; i++)
      out.push({ id: langs[i], label: langs[i] })
    return out
  }

  function _ocrStatusSummary() {
    const langs = win._ocrLanguages()
    if (langs.length === 0) return "No OCR language data installed"
    if (langs.length === 1) return "OCR ready · " + langs[0]
    return "OCR ready · " + langs.length + " languages"
  }

  function _refreshOcrInfo() {
    if (vbDocumentViewer === null || vbDocumentViewer === undefined) return
    const info = vbDocumentViewer.ocrInfo()
    win.ocrInfo = info !== null && typeof info === "object" ? info : ({})
  }

  function _refreshOcrDiagnostics() {
    win._refreshOcrInfo()
    if (vbDocumentViewer === null || vbDocumentViewer === undefined) return
    const report = vbDocumentViewer.ocrDiagnostics()
    win.ocrDiagnostics = report !== null && typeof report === "object" ? report : ({})
  }

  function _ocrDiagColor(state) {
    if (state === "healthy") return Ui.solid("green")
    if (state === "degraded") return Ui.solid("yellow")
    return Ui.solid("red")
  }

  function _ocrDiagSummaryColor(state) {
    if (state === "healthy") return Ui.solid("green")
    if (state === "partial") return Ui.solid("yellow")
    if (state === "degraded") return Ui.solid("red")
    return Ui.tint("foreground_1", 0.5)
  }

  function _ocrDiagSummaryLabel(state) {
    if (state === "healthy") return "Operational"
    if (state === "partial") return "Partially operational"
    if (state === "degraded") return "Degraded"
    return "Unknown"
  }

  function _ocrDiagCountRows() {
    const summary = win.ocrDiagnostics?.summary ?? ({})
    const counts = summary.counts ?? ({})
    const rows = []
    const states = ["healthy", "degraded", "missing", "blocked"]
    for (let i = 0; i < states.length; i++) {
      const count = Number(counts[states[i]] ?? 0)
      if (count > 0) rows.push({ state: states[i], count: count })
    }
    return rows
  }

  function _ocrDiagReport() {
    const summary = win.ocrDiagnostics?.summary ?? ({})
    const total = Number(summary.total ?? 0)
    const lines = ["OCR diagnostics", "",
      win._ocrDiagSummaryLabel(String(summary.state ?? "")) + " · " + total + " checks"]
    const counts = win._ocrDiagCountRows()
    if (counts.length > 0)
      lines.push(counts.map(row => row.count + " " + row.state).join("   "))
    const groups = win._list(win.ocrDiagnostics?.groups)
    for (let g = 0; g < groups.length; g++) {
      const group = groups[g]
      lines.push("", String(group.title ?? "").toUpperCase())
      const checks = win._list(group.checks)
      for (let c = 0; c < checks.length; c++) {
        const check = checks[c]
        const id = String(check.id ?? "")
        const description = String(check.description ?? "")
        let head = id
        if (description !== "") head += (head !== "" ? " · " : "") + description
        lines.push(head + " — " + String(check.state ?? ""))
        const message = String(check.message ?? "")
        if (message !== "") lines.push("  " + message)
        const details = win._list(check.details)
        for (let d = 0; d < details.length; d++)
          lines.push("  " + String(details[d] ?? ""))
        const impact = String(check.impact ?? "")
        if (impact !== "") lines.push("  Impact: " + impact)
        const resolution = String(check.resolution ?? "")
        if (resolution !== "") lines.push("  Resolution: " + resolution)
      }
    }
    return lines.join("\n") + "\n"
  }

  function _copyOcrDiagReport() {
    if (win._list(win.ocrDiagnostics?.groups).length === 0) return
    vbDocumentViewer.copyText(win._ocrDiagReport())
    win.notify("Diagnostics report copied")
  }

  function _startOcr(page) {
    if (!win.hasDoc || win.ocrBusy) return
    const p = Number(page)
    if (!isFinite(p) || p < 0 || p >= win.pageCount) return
    const id = String(vbDocumentViewer.startOcrWithLanguage(p, win._effectiveOcrLanguage()))
    if (id === "") {
      win.notifyError("Could not recognize text", "OCR is unavailable")
      return
    }
    win._ocrRequestId = id
    win.ocrBusy = true
    win.notify("Recognizing text...")
  }

  function _handleOcrFinished(requestId, page, ok, error) {
    if (String(requestId) !== win._ocrRequestId) return
    win._ocrRequestId = ""
    win.ocrBusy = false
    if (ok === true) {
      const p = Number(page)
      win.notify("Text recognized on page " + (isFinite(p) ? p + 1 : ""))
      win.bumpPageOverlay(p)
      if (String(win.searchQuery ?? "").trim() !== "") win._runSearchNow()
    } else {
      win.notifyError("Could not recognize text", String(error ?? "Unknown error"))
    }
  }

  function _pageMenuEntries(page) {
    const p = Number.isFinite(Number(page)) ? Number(page) : win.currentPage
    return [
      { label: "Rotate page clockwise", icon: "rotate-cw",
        enabled: win.editableDocument,
        payload: { act: "pageCommand", id: "rotatePageCW", page: p } },
      { label: "Rotate page counter-clockwise", icon: "rotate-ccw",
        enabled: win.editableDocument,
        payload: { act: "pageCommand", id: "rotatePageCCW", page: p } },
      { separator: true },
      { label: "Insert blank page after", icon: "plus",
        enabled: win.editableDocument,
        payload: { act: "pageCommand", id: "insertPage", page: p } },
      { label: "Move page up", icon: "arrow-down", iconRotation: 180,
        enabled: win.editableDocument && p > 0,
        payload: { act: "pageCommand", id: "movePageUp", page: p } },
      { label: "Move page down", icon: "arrow-down",
        enabled: win.editableDocument && p < win.pageCount - 1,
        payload: { act: "pageCommand", id: "movePageDown", page: p } },
      { label: "Delete page", icon: "trash", iconColor: "red",
        enabled: win.editableDocument && win.pageCount > 1,
        payload: { act: "pageCommand", id: "deletePage", page: p } },
      { separator: true },
      { label: "Apply all redactions", icon: "shredder",
        enabled: win.editableDocument && win.hasAnyRedactions,
        payload: { act: "pageCommand", id: "applyRedactions", page: p } },
      { separator: true },
      { label: "Recognize text (OCR)", icon: "text-input",
        enabled: win.hasDoc && !win.ocrBusy,
        payload: { act: "pageCommand", id: "ocrPage", page: p } }
    ]
  }

  function _openTabContextMenu(tabId, x, y) {
    const id = Number(tabId) || 0
    if (id <= 0) return
    const tabs = win._list(win.tabList)
    let tab = null
    for (let i = 0; i < tabs.length; i++) {
      if (tabs[i] !== null && tabs[i] !== undefined && Number(tabs[i].id) === id) {
        tab = tabs[i]
        break
      }
    }
    if (tab === null) return
    const path = String(tab.path ?? "")
    const pinned = win._tabPinned(path)
    win.contextMenuOpen = false
    win.sidebarMenuOpen = false
    if (win.pageMenu !== null && win.pageMenu !== undefined) win.pageMenu.close()
    if (win.sidebarMenu !== null && win.sidebarMenu !== undefined) win.sidebarMenu.close()
    win.tabMenuTabId = id
    win.tabMenuPoint = Qt.point(Number(x) || 0, Number(y) || 0)
    win.tabMenuEntries = [
      { label: pinned ? "Unpin tab" : "Pin tab", icon: "pin", enabled: path !== "",
        payload: { act: "pinTab", path: path } },
      { separator: true },
      { label: "Close tab", icon: "xmark", payload: { act: "closeTab", tabId: id } },
      { label: "Close other tabs", icon: "xmark", enabled: tabs.length > 1,
        payload: { act: "closeOtherTabs", tabId: id } },
      { label: "Discard all changes", icon: "undo-2", enabled: tab.dirty === true,
        payload: { act: "discardTab", tabId: id } }
    ]
    win.tabMenuOpen = true
    if (win.tabMenu !== null && win.tabMenu !== undefined)
      win.tabMenu.openAt(Number(x) || 0, Number(y) || 0)
  }

  function closeOtherTabs(id) {
    const keep = Number(id) || 0
    const tabs = win._list(win.tabList).slice()
    for (let i = 0; i < tabs.length; i++) {
      const tid = Number(tabs[i]?.id) || 0
      if (tid > 0 && tid !== keep) win._closeTab(tid)
    }
    if (win.hasDoc && Number(vbDocumentViewer.activeTabId) !== keep) win._activateTab(keep)
  }

  function _selectionMenuEntries() {
    const entries = [
      { label: "Copy selected", icon: "copy", payload: { act: "copy" } },
      { separator: true },
      { label: "Highlight", icon: "highlighter", payload: { act: "markup", tool: "highlight" } },
      { label: "Underline", icon: "underline", payload: { act: "markup", tool: "underline" } },
      { label: "Strikeout", icon: "strikethrough", payload: { act: "markup", tool: "strikeout" } },
      { label: "Squiggly underline", icon: "squiggly", payload: { act: "markup", tool: "squiggly" } },
      { separator: true },
      { label: "Clear selection", icon: "xmark", payload: { act: "clear" } }
    ]
    return entries
  }

  function _annotMenuEntries(page, index, annot) {
    const a = annot ?? ({})
    const entries = []
    const type = String(a.type ?? "")
    const hasText = type === "note" || type === "freetext"
    const isImageStamp = type === "stamp" && a.imageStamp === true
    if (hasText) {
      entries.push({ label: "Edit text", icon: "pencil", payload: { act: "edit", page: page, index: index, annot: a } })
      entries.push({ label: "Copy text", icon: "copy", payload: { act: "copyText", text: String(a.text ?? "") } })
    }
    if (isImageStamp) {
      entries.push({ label: "Keep aspect ratio", indicator: "radio",
        checked: a.imageStretch !== true,
        payload: { act: "imageMode", page: page, index: index, stretch: false } })
      entries.push({ label: "Stretch to fill", indicator: "radio",
        checked: a.imageStretch === true,
        payload: { act: "imageMode", page: page, index: index, stretch: true } })
      entries.push({ separator: true })
      entries.push({ label: "Drop shadow", indicator: "check",
        checked: a.imageShadow === true,
        payload: { act: "imageShadow", page: page, index: index,
          shadow: a.imageShadow !== true } })
    }
    if (entries.length > 0)
      entries.push({ separator: true })
    entries.push({ label: "Delete", icon: "trash", iconColor: "red",
      payload: { act: "delete", page: page, index: index } })
    return entries
  }

  function _runContextAction(entry) {
    const payload = entry !== null && entry !== undefined ? entry.payload : null
    if (payload === null || payload === undefined) return
    const act = String(payload.act ?? "")
    if (act === "copy") {
      win.copySelection()
    } else if (act === "markup") {
      win._applyMarkupTypeToSelection(String(payload.tool ?? "highlight"))
    } else if (act === "clear") {
      win.clearSelection()
    } else if (act === "copyText") {
      const text = String(payload.text ?? "")
      if (text.trim() !== "") {
        vbDocumentViewer.copyText(text)
        win.notify("Copied annotation text")
      }
    } else if (act === "edit") {
      win.openEditAnnot(Number(payload.page) || 0, Number(payload.index) || 0, payload.annot)
    } else if (act === "color") {
      const page = Number(payload.page) || 0
      const res = vbDocumentViewer.setAnnotationColor(page,
        Number(payload.index) || 0, String(payload.color ?? ""))
      if (res?.ok === true) {
        win._markPageEdited(page)
        win._refreshAfterPageMutation(page)
      } else {
        win.notifyError("Could not change the annotation color",
          String(res?.error ?? "Unknown error"))
      }
    } else if (act === "imageMode") {
      const page = Number(payload.page) || 0
      const res = vbDocumentViewer.setImageStampMode(page,
        Number(payload.index) || 0, payload.stretch === true)
      if (res?.ok === true) {
        win._markPageEdited(page)
        win._refreshAfterPageMutation(page)
      } else {
        win.notifyError("Could not change the image size mode",
          String(res?.error ?? "Unknown error"))
      }
    } else if (act === "imageShadow") {
      const page = Number(payload.page) || 0
      const enable = payload.shadow === true
      const res = vbDocumentViewer.setImageShadow(page, Number(payload.index) || 0, enable)
      if (res?.ok === true) {
        win._markPageEdited(page)
        win._refreshAfterPageMutation(page, true)
        win.notify(enable ? "Drop shadow added" : "Drop shadow removed")
      } else {
        win.notifyError("Could not change drop shadow",
          String(res?.error ?? "Unknown error"))
      }
    } else if (act === "delete") {
      const page = Number(payload.page) || 0
      const res = vbDocumentViewer.deleteAnnotation(page,
        Number(payload.index) || 0)
      if (res?.ok === true) {
        win._markPageEdited(page)
        win._refreshAfterPageMutation(page)
      } else {
        win.notifyError("Could not delete annotation", String(res?.error ?? "Unknown error"))
      }
    } else if (act === "copyUrl") {
      const uri = String(payload.link?.uri ?? payload.url ?? "")
      if (uri !== "") {
        vbDocumentViewer.copyText(uri)
        win.notify("Copied URL")
      }
    } else if (act === "openUrl") {
      win._followLink(payload.link ?? { uri: String(payload.url ?? "") })
    } else if (act === "pageCommand") {
      const target = payload.page !== undefined ? Number(payload.page) : win.currentPage
      const id = String(payload.id ?? "")
      if (id === "deletePage") {
        win.requestDeletePage(target)
      } else if (id === "ocrPage") {
        win._startOcr(target)
      } else {
        if (isFinite(target) && target >= 0 && target < win.pageCount
            && target !== win.currentPage) {
          win.currentPage = target
          win._syncPageField()
          win._recomputeLayout(true)
        }
        win.runMenu(id)
      }
    } else if (act === "openRecent") {
      win.requestOpenPath(String(payload.path ?? ""))
    } else if (act === "pinTab") {
      win.togglePinnedTab(String(payload.path ?? ""))
    } else if (act === "closeTab") {
      win._closeTab(Number(payload.tabId) || 0)
    } else if (act === "closeOtherTabs") {
      win.closeOtherTabs(Number(payload.tabId) || 0)
    } else if (act === "discardTab") {
      win.requestDiscardTab(Number(payload.tabId) || 0)
    }
  }

  function _applyMarkupTypeToSelection(tool) {
    if (!win.hasSelectionText || win.selection === null) return false
    const quads = win._list(win.selection.quads)
    if (quads.length === 0) return false
    const page = Number(win.selection.page) || win.currentPage
    return win._applyMarkupQuads(page, tool, quads)
  }

}
