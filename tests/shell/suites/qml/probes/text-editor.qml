// Probe: the real Text Editor window, headlessly.
//
// The companion suite owns the expected values and the files on disk. This
// probe drives the window's own functions: file I/O, decorations, Settings,
// Vim, focus mode and the unsaved-close guard.

import QtQuick
import Quickshell
import Quickshell.Io
import qs.common
import qs.features.apps.textEditor
import "features/apps/textEditor/TextEditorModel.mjs" as Model

Item {
  id: probe
  width: 1000
  height: 700

  property int phase: 0
  property real smoothBefore: 0
  property real smoothStart: 0
  property real revealStart: 0
  property real firstStep: 0
  property real smoothEnd: 0
  property real fadeStart: -1
  property string failure: ""
  property int largeWords: 0
  property int analysisWaits: 0
  property bool largeDiffArrivedSliding: false
  property var tabChip: null
  property real edgeHighlightY: 0
  property real edgeScrollY: 0
  property real edgeDrift: 0
  property int edgeFrames: 0
  property bool edgeGlided: false
  property string openPath: Quickshell.env("TEXT_EDITOR_TEST_OPEN")
  property bool openSettled: false
  property bool diffEdited: false
  property int findStep: 0
  property int replaceStep: 0
  property bool saveStarted: false
  property int saveWaits: 0
  property bool largeSaveStarted: false
  property bool largeSaveOk: false
  property string largeSaveSnapshot: ""
  property string vimCommandColor: ""
  property string vimSearchColor: ""
  property string noopText: ""
  property int noopDepth: 0
  property string visualText: ""
  property real zoomAnchorY: 0
  property int zoomBefore: 0

  // The document service answers asynchronously. Observations that depend on
  // a fresh analysis wait for the ordered reply instead of reading a stale
  // counter; the probe's timer keeps the event loop alive while it does.
  function analysisSettled() {
    return !editWin._statsStale && !editWin._nativeAnalysisBusy
  }

  function searchReady(query) {
    return editWin._largeSearchKey === "0|" + query
  }

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value).replace(/\n/g, "\\n"))
  }

  // The caret paints only while the editor holds focus, which a presented
  // window grants by activating. This probe constructs the window
  // standalone: its surface is a secondary offscreen window, which the
  // platform never activates, so editor.activeFocus can never be
  // satisfied here no matter what forceActiveFocus does. (At the
  // pre-migration HEAD the editor sat in this probe's own window, which
  // is active offscreen, and the focus term held by accident.) Assert
  // every other term of the visibility chain instead: caret exists,
  // editor is visible, and the main/visual caret gating matches the
  // mode. The focus term itself is production code (visible ->
  // requestActivate -> _focusEditor), exercised live, not offscreen.
  function caretPaints(visual) {
    const caret = probe.item(visual ? "textEditorVisualCaret" : "textEditorCaret")
    const input = probe.item("textEditorInput")
    if (caret === null || caret === undefined || input === null || input === undefined)
      return false
    if (!input.visible) return false
    return visual ? editWin.vimVisualMode === true : editWin.vimVisualMode !== true
  }

  function fail(where, error) {
    if (probe.failure === "") probe.failure = where + ": "
      + (error && error.message ? error.message : error)
  }

  function findItem(item, name) {
    if (item === null || item === undefined) return null
    if (item.objectName === name) return item
    const kids = item.children || []
    for (let i = 0; i < kids.length; i++) {
      const hit = probe.findItem(kids[i], name)
      if (hit !== null) return hit
    }
    return null
  }

  function item(name) {
    return probe.findItem(editWin.window ? editWin.window.contentItem : null, name)
  }

  // Hover handlers are non-visual children, so they are not in `children`.
  function resource(name) {
    function walk(item) {
      if (item === null || item === undefined) return null
      const res = item.resources || []
      for (let i = 0; i < res.length; i++) {
        if (res[i].objectName === name) return res[i]
        const hit = walk(res[i])
        if (hit !== null) return hit
      }
      const kids = item.children || []
      for (let i = 0; i < kids.length; i++) {
        const hit = walk(kids[i])
        if (hit !== null) return hit
      }
      return null
    }
    return walk(editWin.window ? editWin.window.contentItem : null)
  }

  function inkOf(objectName) {
    const canvas = probe.item(objectName)
    if (canvas === null || canvas === undefined) return 0
    const ctx = canvas.getContext("2d")
    if (ctx === null) return 0
    const data = ctx.getImageData(0, 0, Math.max(1, Math.floor(canvas.width)),
      Math.max(1, Math.floor(canvas.height))).data
    let ink = 0
    for (let i = 3; i < data.length; i += 4) if (data[i] > 0) ink++
    return ink
  }

  function parkAtScrolloff(bottom) {
    const input = probe.item("textEditorInput")
    const view = probe.item("textEditorView")
    const cell = input.positionToRectangle(input.cursorPosition)
    const margin = 3 * editWin.editorLineHeight
    view.contentY = input.y + cell.y + (bottom ? cell.height + margin - view.height : -margin)
    editWin._scrollTarget = view.contentY
    probe.edgeHighlightY = probe.item("textEditorCurrentLine").y
    probe.edgeScrollY = view.contentY
    probe.edgeDrift = 0
    probe.edgeFrames = 0
    probe.edgeGlided = false
  }

  function sampleScrolloff(direction) {
    const distance = direction * (probe.item("textEditorView").contentY - probe.edgeScrollY)
    probe.edgeDrift = Math.max(probe.edgeDrift,
      Math.abs(probe.item("textEditorCurrentLine").y - probe.edgeHighlightY))
    if (distance > 0.5 && distance < editWin.editorLineHeight - 0.5) probe.edgeGlided = true
    if (++probe.edgeFrames < 15) return null
    return probe.edgeGlided && probe.edgeDrift < 1
      && Math.abs(distance - editWin.editorLineHeight) < 1
  }

  readonly property string historyFixture: Quickshell.env("TEXT_EDITOR_TEST_SAVE") + ".history"
  readonly property string historyBase: "start\n" + "unchanged text\n".repeat(900)
  property string editedHistoryText: ""

  // The shared-journal scenario, one settled step at a time. Each phase
  // asserts the previous action's effects, then issues the next.
  function historyStep() {
    const input = probe.item("textEditorInput")
    const phase = probe.phase
    const other = probe.historyFixture + ".other"
    if (phase === 300) {
      editWin.toggleVim()
      editWin._writeText(probe.historyFixture, probe.historyBase)
      editWin._setText(probe.historyBase, probe.historyFixture)
      probe.phase = 301
    } else if (phase === 301) {
      input.insert(0, "plain ")
      editWin._enableVim()
      probe.phase = 302
    } else if (phase === 302) {
      editWin.undo()
      probe.phase = 303
    } else if (phase === 303) {
      kv("history.vimUndoesPlain", input.text === probe.historyBase)
      editWin.redo()
      probe.phase = 304
    } else if (phase === 304) {
      editWin.vimKey("x")
      probe.phase = 305
    } else if (phase === 305) {
      probe.editedHistoryText = input.text
      editWin.toggleVim()
      editWin.undo()
      probe.phase = 306
    } else if (phase === 306) {
      kv("history.plainUndoesVim", probe.editedHistoryText !== input.text
        && input.text === "plain " + probe.historyBase)
      editWin.saveTo(probe.historyFixture)
      probe.phase = 307
    } else if (phase === 307) {
      const checkpoint = probe.readFixture(editWin._historyPath)
      kv("history.compact", checkpoint.ok && checkpoint.text.length < 2048
        && !checkpoint.text.includes("unchanged text"))
      editWin._setText(probe.readFixture(probe.historyFixture).text, probe.historyFixture)
      probe.phase = 308
    } else if (phase === 308) {
      editWin.redo()
      probe.phase = 309
    } else if (phase === 309) {
      kv("history.redoReopens", input.text === probe.editedHistoryText)
      editWin.undo()
      probe.phase = 310
    } else if (phase === 310) {
      kv("history.undoReopens", input.text === "plain " + probe.historyBase)
      editWin._writeText(other, probe.historyBase)
      editWin._setText(probe.historyBase, other)
      probe.phase = 311
    } else if (phase === 311) {
      input.insert(0, "other ")
      editWin.saveTo(other)
      probe.phase = 312
    } else if (phase === 312) {
      const external = "external " + probe.historyBase
      editWin._writeText(probe.historyFixture, external)
      editWin._setText(probe.readFixture(probe.historyFixture).text, probe.historyFixture)
      probe.phase = 313
    } else if (phase === 313) {
      kv("history.externalPreserved", !editWin.canUndo && !editWin.canRedo
        && input.text === "external " + probe.historyBase)
      probe.phase = 314
    } else if (phase === 314) {
      const entries = JSON.parse(probe.readFixture(editWin._historyPath).text).files
      kv("history.external", !entries.some(row => row[0] === probe.historyFixture)
        && entries.some(row => row[0] === other))
      editWin._setText(probe.readFixture(other).text, other)
      probe.phase = 315
    } else if (phase === 315) {
      // A journal entry whose fingerprint no longer matches the file is
      // discarded at load: no undo, and the entry leaves the journal.
      const changed = "tampered " + probe.historyBase
      editWin._writeText(other, changed)
      editWin._setText(changed, other)
      probe.phase = 316
    } else if (phase === 316) {
      const inputNow = probe.item("textEditorInput")
      kv("history.mismatch", !editWin.canUndo && !editWin.canRedo
        && inputNow.text.startsWith("tampered "))
      probe.phase = 32
      stepTimer.start()
      return
    }
    stepTimer.start()
  }

  function step() {
    try {
      // Backend work is asynchronous now: a phase only reads state once
      // every mutation, load, save and journal write has settled.
      if (editWin._mutationPending || editWin._loadPending || editWin._journalPending
          || editWin._limitPending > 0 || TextEditorBackend.savePending) {
        stepTimer.start()
        return
      }
      if (probe.phase >= 300 && probe.phase < 400) {
        probe.historyStep()
        return
      }
      if (probe.phase === 32) {
        const entries = JSON.parse(probe.readFixture(editWin._historyPath).text).files
        kv("history.mismatchRemoved", !entries.some(row => row[0] === probe.historyFixture + ".other"))
        // Enter reuses the indentation above the caret; an unindented line is
        // left to the editor's own newline.
        editWin._setText("alpha\n    indented", "")
        let autoInput = probe.item("textEditorInput")
        autoInput.cursorPosition = autoInput.text.length
        editWin._autoIndentReturn()
        kv("autoIndent.copied", autoInput.text === "alpha\n    indented\n    "
          && autoInput.cursorPosition === autoInput.text.length)
        editWin._setText("alpha\nplain", "")
        autoInput = probe.item("textEditorInput")
        autoInput.cursorPosition = autoInput.text.length
        const plainBefore = autoInput.text
        kv("autoIndent.skipped", !editWin._autoIndentReturn()
          && autoInput.text === plainBefore)
        // Tab dots are plain items now; a tab on a visible line must produce
        // one dot with a real size.
        editWin._setText("alpha\n\tindented", "")
        editWin.tabIndicators = true
        editWin._rebuildTabDots()
        kv("tabs.dotBuilt", editWin._tabDots.length === 1
          && editWin._tabDots[0].size > 0)
        editWin.tabIndicators = false
        // A font change reaches the document layout after the layout-keyed
        // bindings run. The deferred re-measure must still land on the new
        // cell, or the caret and its band keep the previous row height.
        editWin.fontSize = 22
        probe.phase = 33
        stepTimer.start()
        return
      }

      if (probe.phase === 33) {
        const layoutInput = probe.item("textEditorInput")
        const layoutCell = layoutInput.positionToRectangle(0)
        kv("layout.fontCell", editWin.cursorCell !== null
          && editWin.cursorCell.height === layoutCell.height)
        kv("layout.fontBand", probe.item("textEditorCurrentLine")?.height
          === editWin.cursorCell?.height)
        kv("layout.fontLineHeight", editWin.editorLineHeight
          === Math.max(1, Math.round(layoutCell.height)))
        editWin.fontSize = 13
        probe.phase = 34
        stepTimer.start()
        return
      }

      if (probe.phase === 34) {
        const layoutInput = probe.item("textEditorInput")
        kv("layout.fontRestored", editWin.cursorCell !== null
          && editWin.cursorCell.height === layoutInput.positionToRectangle(0).height)
      }

      if (probe.phase === 0) {
        probe.phase = 1
        TextEditorApp.visible = true
        kv("window.visible", editWin.window.visible)
        kv("input.present", probe.item("textEditorInput") !== null)
        kv("gutter.present", probe.item("textEditorGutter") !== null)
        kv("gutter.width", probe.item("textEditorGutter")?.width ?? -1)
        kv("numbers.visible", probe.item("textEditorLineNumbers")?.visible ?? false)
        kv("status.present", probe.item("textEditorStatusBar") !== null)
        kv("status.visible", probe.item("textEditorStatusBar")?.visible ?? false)
        kv("font.available", editWin.availableFonts.length)
        kv("font.choices", editWin.fontChoices.length)
        kv("font.menu", editWin.fontMenuEntries.length)
        kv("defaults.lines", editWin.showLineNumbers)
        kv("defaults.status", editWin.showStatusBar)
        kv("defaults.wrap", editWin.wordWrap)
        kv("defaults.ruled", editWin.showRuledLines)
        kv("defaults.currentLine", editWin.highlightCurrentLine)
        kv("defaults.minimap", editWin.showMinimap)
        kv("defaults.vim", editWin.vimEnabled)
        kv("defaults.font", editWin.fontFamily)
        kv("button.save", probe.item("textEditorSaveButton") !== null)
        kv("button.saveAs", probe.item("textEditorSaveAsButton") !== null)
        kv("button.zoomOut", probe.item("textEditorZoomOutButton") !== null)
        kv("button.zoomIn", probe.item("textEditorZoomInButton") !== null)
        kv("button.zoomReset", probe.item("textEditorZoomResetButton") !== null)
        kv("button.settings", probe.item("textEditorSettingsButton") !== null)
        kv("button.openGone", probe.item("textEditorOpenButton") === null)
        kv("button.find", probe.item("textEditorFindButton") !== null)
        kv("button.replace", probe.item("textEditorReplaceActionButton") !== null)
        kv("button.goto", probe.item("textEditorGoToLineButton") !== null)
        kv("topbar.title", probe.item("textEditorTitle") !== null)
        kv("menu.settings", editWin.menuEntries.some(e => e.id === "settings"))
        kv("menu.find", editWin.menuEntries.some(e => e.id === "find"))
        kv("menu.replace", editWin.menuEntries.some(e => e.id === "replace"))
        kv("menu.open", editWin.menuEntries.some(e => e.id === "open"))
        kv("menu.saveAs", editWin.menuEntries.some(e => e.id === "saveAs"))
        kv("menu.goToLine", editWin.menuEntries.some(e => e.id === "goToLine"))
        kv("menu.findNext", editWin.menuEntries.some(e => e.id === "findNext"))
        kv("menu.ellipsis", editWin.menuEntries.some(e => String(e.label || "").indexOf("…") !== -1))
        kv("tabs.present", probe.item("textEditorTabs") !== null)
        kv("tabs.count", editWin.tabs.length)
        kv("tabs.newTab", probe.item("textEditorNewTab") !== null)
        kv("tabs.labelReadable", (probe.item("textEditorTabLabel")?.font.pixelSize ?? 0) >= 12)
        kv("save.untitledDisabled", !probe.item("textEditorSaveButton").enabled)
        kv("button.focus", probe.item("textEditorFocusButton") !== null)
        kv("dropArea", probe.item("textEditorDropArea") !== null)
        kv("settings.closed", !editWin.settingsOpen)
        stepTimer.start()
        return
      }

      if (probe.phase === 1) {
        probe.phase = 20
        MotionPolicy.debugForceOn = true
        kv("open.result", editWin.openFile(probe.openPath))
        return
      }

      if (probe.phase === 2) {
        if (!probe.openSettled) {
          if (!probe.analysisSettled()) {
            stepTimer.start()
            return
          }
          probe.openSettled = true
          kv("open.words", editWin.wordCount)
        }
        probe.phase = 3
        kv("open.fadeStart", probe.fadeStart > 0.9)
        kv("open.fadeMoved", (probe.item("textEditorContentVeil")?.opacity ?? 1)
          < probe.fadeStart)
        const input = probe.item("textEditorInput")
        probe.tabChip = probe.item("textEditorTab")
        let many = input.text + "delta\n"
        for (let i = 0; i < 80; i++) many += "line " + i + "\n"
        input.text = many
        // Adding lines renumbers the gutter. It must not restart a fade over
        // the numbers: that read as the whole panel flickering.
        kv("gutter.staysVisible",
          (probe.item("textEditorLineNumbers")?.opacity ?? 0) === 1)
        kv("tabs.delegateStable", probe.tabChip !== null
          && probe.item("textEditorTab") === probe.tabChip)
        kv("caret.typingSnap", editWin._typing)
        kv("edit.dirty", editWin.dirty)
        kv("edit.lines", editWin.lineCount)
        kv("save.enabledDirty", probe.item("textEditorSaveButton").enabled)
        editWin.toggleLineNumbers()
        kv("lines.off", editWin.showLineNumbers)
        kv("gutter.offWidth", probe.item("textEditorGutter").width)
        kv("gutter.numbersHidden", !probe.item("textEditorLineNumbers").visible)
        kv("gutter.diffVisible", probe.item("textEditorDiffBars").visible
          && probe.item("textEditorDiffBars").width === 10)
        input.text = input.text + "zzz\n"
        editWin.toggleLineNumbers()
        kv("gutter.onWidth", probe.item("textEditorGutter").width)
        editWin.toggleStatusBar()
        kv("status.off", editWin.showStatusBar)
        kv("status.offVisible", probe.item("textEditorStatusBar").visible)
        editWin.toggleStatusBar()
        kv("status.on", editWin.showStatusBar)
        kv("status.onVisible", probe.item("textEditorStatusBar").visible)
        editWin.toggleWordWrap()
        kv("wrap.off", editWin.wordWrap)
        kv("wrap.mode", input.wrapMode === TextEdit.NoWrap)
        editWin.toggleWordWrap()
        kv("wrap.on", editWin.wordWrap)
        kv("wrap.onMode", input.wrapMode === TextEdit.Wrap)
        editWin.toggleRuledLines()
        editWin.toggleMargin()
        kv("margin.on", editWin.showMargin)
        kv("margin.active", editWin.marginActive)
        kv("margin.columns", editWin.marginColumns)
        kv("margin.fieldWidth", probe.item("textEditorMarginInput")?.width ?? -1)
        kv("margin.fieldMaxLength", probe.item("textEditorMarginInput")?.input.maximumLength ?? -1)
        kv("margin.fieldClearable", probe.item("textEditorMarginInput")?.clearable ?? true)
        editWin.setMarginColumns(20)
        kv("margin.min", editWin.marginColumns)
        editWin.setMarginColumns(200)
        kv("margin.max", editWin.marginColumns)
        editWin.setMarginColumns(80)
        editWin.adjustMargin(4)
        kv("margin.adjusted", editWin.marginColumns)
        // The margin is a guide over the text, not a layout column: turning
        // wrap off must leave the document unwrapped and full width.
        editWin.toggleWordWrap()
        kv("margin.noWrap", input.wrapMode === TextEdit.NoWrap)
        const marginView = probe.item("textEditorView")
        kv("margin.fullWidth", input.width >= (marginView?.width ?? 0) - 16)
        editWin.toggleWordWrap()
        // Ruled lines and the margin are independent guides: turning the rules
        // off leaves the guide up and its canvas painting.
        editWin.toggleRuledLines()
        kv("margin.independent", editWin.marginActive
          && (probe.item("textEditorRuledLines")?.visible ?? false))
        editWin.toggleRuledLines()
        editWin.toggleMargin()
        editWin.toggleCurrentLine()
        editWin.toggleMinimap()
        kv("ruled.on", editWin.showRuledLines)
        kv("current.on", editWin.highlightCurrentLine)
        kv("minimap.on", editWin.showMinimap)
        kv("minimap.width", probe.item("textEditorMinimap")?.width ?? -1)
        kv("minimap.defaultWidth", editWin.minimapWidth)
        kv("minimap.resizeHandle", probe.item("textEditorMinimapResize") !== null)
        editWin.setMinimapWidth(10)
        kv("minimap.minWidth", editWin.minimapWidth)
        editWin.setMinimapWidth(300)
        kv("minimap.maxWidth", editWin.minimapWidth)
        editWin.setMinimapWidth(72)
        editWin.toggleWordWrap()
        kv("caret.visible", probe.caretPaints(false))
        const editorViewItem = probe.item("textEditorView")
        const caretClip = probe.item("textEditorCaret")?.parent
        kv("view.notDraggable", editorViewItem?.interactive === false)
        kv("caret.clipped", caretClip !== null && caretClip.clip === true
          && Math.abs(caretClip.x - editorViewItem.x) < 0.51
          && Math.abs(caretClip.width - editorViewItem.width) < 0.51)
        const longInput = probe.item("textEditorInput")
        const hbar = probe.item("textEditorHorizontalScrollBar")
        // The guide inset is not overflow: a short document and an empty one
        // both hide the bar, while a line wider than the viewport shows it.
        kv("hbar.hiddenShort", !(hbar?.visible ?? true))
        const shortText = longInput.text
        longInput.text = ""
        kv("hbar.hiddenEmpty", !(hbar?.visible ?? true))
        longInput.text = shortText + "\n" + "x".repeat(240)
        kv("hbar.visible", hbar?.visible ?? false)
        editWin.toggleWordWrap()
        probe.smoothBefore = probe.item("textEditorView").contentY
        // The isolated config leaves shell motion off. Turn it on for this
        // one check so the tween is observable in a headless run.
        MotionPolicy.debugForceOn = true
        editWin.scrollBy(-120, 0, true)
        // A smoothed move starts where the view already is and arrives later.
        // Reading the property in the same tick proves the step was tweened
        // rather than assigned. Motion only needs to be forced for the call:
        // the started tween keeps running when the gate goes back off.
        probe.smoothStart = probe.item("textEditorView").contentY
        // A distant caret reveal rides the same tween: requesting it must not
        // jump the viewport in the calling turn.
        probe.revealStart = probe.item("textEditorView").contentY
        editWin._revealY(probe.revealStart + 240)
        MotionPolicy.debugForceOn = false
        // Offscreen has no compositor frame clock, so drive the first few
        // frames by hand. The first step must move the view without arriving:
        // that is the difference between a tween and a jump.
        editWin._stepScroll(0.016)
        probe.firstStep = probe.item("textEditorView").contentY
        for (let i = 0; i < 5; i++) editWin._stepScroll(0.016)
        probe.smoothEnd = probe.item("textEditorView").contentY
        probe.phase = 40
        stepTimer.start()
        return
      }

      if (probe.phase === 40) {
        if (!probe.analysisSettled()) {
          stepTimer.start()
          return
        }
        kv("edit.words", editWin.wordCount)
        kv("diff.gutterOffTracks", editWin._diffMarks.length === editWin._lineStarts.length
          && editWin._diffMarks.some(mark => mark !== ""))
        probe.phase = 3
        stepTimer.start()
        return
      }

      if (probe.phase === 3) {
        probe.phase = 4
        kv("ruled.visible", probe.item("textEditorRuledLines")?.visible ?? false)
        kv("ruled.ink", probe.inkOf("textEditorRuledLines") > 0)
        kv("current.visible", probe.item("textEditorCurrentLine")?.visible ?? false)
        const view = probe.item("textEditorView")
        kv("minimap.view", view !== null)
        // The caret is positioned from document space minus the viewport, so
        // a wheel scroll moves it with the text instead of gliding after it.
        const caretNow = probe.item("textEditorCaret")
        const textCellY = probe.item("textEditorInput")
          ?.positionToRectangle(editWin.displayCursorPosition).y ?? -1
        kv("current.caretTracksText", caretNow !== null && textCellY >= 0
          && Math.abs(caretNow.y - (view.y + probe.item("textEditorInput").y
            + textCellY - view.contentY)) < 0.51)
        kv("minimap.contentHeight", view?.contentHeight ?? -1)
        kv("minimap.height", view?.height ?? -1)
        // A map drag scrolls the viewport; the caret stays on its line.
        const caretBeforeMinimap = editWin.displayCursorPosition
        editWin.scrollMinimap(0.65)
        kv("minimap.scrolled", view?.contentY > 0)
        kv("minimap.contentY", view?.contentY ?? -1)
        kv("minimap.caretHeld",
          editWin.displayCursorPosition === caretBeforeMinimap)
        const beforeWheel = view?.contentY ?? 0
        editWin.scrollBy(-120, 0)
        kv("wheel.scrolled", (view?.contentY ?? 0) > beforeWheel)
        const input = probe.item("textEditorInput")
        kv("ruled.measuredHeight", editWin.editorLineHeight
          === Math.max(1, Math.round(input.positionToRectangle(0).height)))
        kv("ruled.rowHeight", editWin.editorLineHeight > 0)
        const highlight = probe.item("textEditorCurrentLine")
        const expectedHighlightY = view.y + input.y + editWin._cursorDocY - view.contentY
        kv("current.scrollTied", highlight !== null
          && Math.abs(highlight.y - expectedHighlightY) < 0.01)
        const caret = probe.item("textEditorCaret")
        kv("current.caretTied", caret !== null && highlight !== null
          && Math.abs(highlight.y - caret.y) < 0.01)
        const starts = editWin._lineStarts
        const lineStep = input.positionToRectangle(starts[60]).y
          - input.positionToRectangle(starts[5]).y
        kv("ruled.lineStep", Math.abs(lineStep
          - (60 - 5) * editWin.editorLineHeight) < 1)
        // The rules are measured from the first line the viewport can show to
        // the first one below it, not across the whole document.
        const ruledCanvas = probe.item("textEditorRuledLines")
        editWin.paintRuledLines(ruledCanvas)
        const viewportRows = editWin.editorLineHeight > 0
          ? Math.floor(view.height / editWin.editorLineHeight) : 0
        kv("ruled.docLines", editWin._lineStarts.length)
        kv("ruled.viewportRows", viewportRows)
        kv("ruled.rowsCover", editWin._ruledRows >= viewportRows - 2)
        kv("ruled.rowsBounded", editWin._ruledRows <= viewportRows + 3)
        kv("ruled.shortDoc", editWin._lineStarts.length > viewportRows + 10)
        kv("gutter.ink", probe.inkOf("textEditorLineNumbers") > 0)
        editWin.openFind("find")
        kv("find.open", editWin.findOpen)
        kv("find.dim", probe.item("textEditorFindScrim") !== null)
        kv("find.icon", probe.item("textEditorFindField")?.inputRole ?? "")
        kv("find.heights", probe.item("textEditorReplaceField")?.height ===
          probe.item("textEditorReplaceButton")?.height)
        // The tools stay put while the document is used.
        probe.item("textEditorInput").forceActiveFocus()
        kv("find.editorLive", probe.item("textEditorInput")?.enabled ?? false)
        kv("find.staysOpen", editWin.findOpen)
        editWin.closeFind()

        // Opening the dock must not move the caret or the viewport. The
        // editor owns the keyboard when Settings opens, the case the live
        // window reported; Qt's readOnly setter used to send the cursor to
        // the end of the document here.
        const settingsInput = probe.item("textEditorInput")
        const settingsView = probe.item("textEditorView")
        settingsInput.forceActiveFocus()
        const settingsCursorBefore = settingsInput.cursorPosition
        const settingsScrollBefore = settingsView.contentY
        editWin.openSettings()
        kv("settings.cursorHeld",
          settingsInput.cursorPosition === settingsCursorBefore)
        kv("settings.scrollHeld", settingsView.contentY === settingsScrollBefore)
        kv("settings.open", editWin.settingsOpen)
        kv("settings.card", probe.item("textEditorSettings") !== null)
        const settingsContent = probe.item("textEditorTopBar")?.parent
        const settingsEditor = probe.item("textEditorEditorArea")
        kv("settings.scrim", probe.item("textEditorSettingsScrim")?.visible ?? false)
        const settingsTopBar = probe.item("textEditorTopBar")
        const settingsScrimItem = probe.item("textEditorSettingsScrim")
        const settingsShield = probe.item("textEditorSettingsBarShield")
        kv("settings.scrimBelowBar", settingsScrimItem !== null && settingsTopBar !== null
          && settingsScrimItem.y >= settingsTopBar.height - 0.5)
        kv("settings.barShield", settingsShield !== null && settingsShield.visible)
        kv("settings.barShieldHeight", settingsShield?.height ?? 0)
        kv("settings.editorInert", probe.item("textEditorInput")?.enabled === false)
        kv("settings.editorEnabled", probe.item("textEditorInput")?.enabled ?? true)
        kv("settings.overlayWidth", settingsEditor?.width ?? -1)
        kv("settings.contentWidth", settingsContent?.width ?? -1)
        kv("settings.overlay", settingsEditor !== null && settingsContent !== null
          && settingsEditor.width === settingsContent.width)
        kv("settings.cardWidth", probe.item("textEditorSettings")?.width ?? -1)
        kv("settings.cardHeight", probe.item("textEditorSettings")?.height ?? -1)
        kv("settings.width", probe.item("textEditorSettings")?.width ?? -1)
        kv("settings.visible", probe.item("textEditorSettings")?.visible ?? false)
        kv("settings.cardX", probe.item("textEditorSettings")?.x ?? -1)
        kv("settings.mapX", probe.item("textEditorSettings")?.mapToItem(
          probe.item("textEditorTopBar")?.parent, 0, 0).x ?? -1)
        kv("settings.scrollHeight", probe.item("textEditorSettingsBody")?.height ?? -1)
        kv("settings.contentHeight", probe.item("textEditorSettingsColumn")?.height ?? -1)
        kv("settings.columnHeight", probe.item("textEditorSettingsColumn")?.height ?? -1)
        kv("settings.columnImplicit", probe.item("textEditorSettingsColumn")?.implicitHeight ?? -1)
        kv("settings.rowHeight", probe.item("textEditorSetting_lineNumbers")?.height ?? -1)
        kv("settings.rowWidth", probe.item("textEditorSetting_lineNumbers")?.width ?? -1)
        kv("settings.rowY", probe.item("textEditorSetting_lineNumbers")?.y ?? -1)
        kv("settings.dockWidth", editWin.settingsDockWidth)
        kv("settings.vimRow", probe.item("textEditorSetting_vim") !== null)
        kv("settings.vimToggle", probe.item("textEditorToggle_vim") !== null)
        kv("settings.tabsRow", probe.item("textEditorSetting_tabsAsSpaces") !== null)
        kv("settings.tabsToggle", probe.item("textEditorToggle_tabsAsSpaces") !== null)
        kv("settings.tabIndicatorsRow", probe.item("textEditorSetting_tabIndicators") !== null)
        kv("tabs.defaultSpaces", editWin.tabsAsSpaces)
        editWin.toggleSetting("tabsAsSpaces")
        kv("tabs.canDisable", !editWin.tabsAsSpaces)
        editWin.toggleSetting("tabsAsSpaces")
        kv("tabs.restored", editWin.tabsAsSpaces)
        kv("tabs.indicatorDefault", editWin.tabIndicators)
        editWin.toggleSetting("tabIndicators")
        kv("tabs.indicatorOn", editWin.tabIndicators
          && probe.item("textEditorTabIndicators")?.visible === true)
        editWin.toggleSetting("tabIndicators")
        kv("tabs.indicatorOff", !editWin.tabIndicators
          && probe.item("textEditorTabIndicators")?.visible === false)
        kv("settings.autoIndentRow", probe.item("textEditorSetting_autoIndent") !== null)
        kv("settings.autoIndentToggle", probe.item("textEditorToggle_autoIndent") !== null)
        kv("autoIndent.default", editWin.autoIndent)
        editWin.toggleSetting("autoIndent")
        kv("autoIndent.off", !editWin.autoIndent)
        editWin.toggleSetting("autoIndent")
        kv("autoIndent.on", editWin.autoIndent)
        kv("settings.marginRow", probe.item("textEditorMarginRow") !== null)

        kv("settings.marginEditable", probe.item("textEditorMarginInput")?.enabled === true)
        kv("settings.scrolloffRow", probe.item("textEditorScrolloffRow") !== null)
        kv("settings.scrolloffEditable", probe.item("textEditorScrolloffInput")?.enabled === true)
        kv("settings.undoRow", probe.item("textEditorUndoRow") !== null)
        kv("settings.undoEditable", probe.item("textEditorUndoInput")?.enabled === true)
        // The dock's topmost wheel surface steps the numeric row under the
        // pointer and leaves everything else alone.
        const wheelSurface = probe.item("textEditorSettingsWheel")
        kv("settings.wheelSurface", wheelSurface !== null)
        const marginRow = probe.item("textEditorMarginRow")
        const marginPoint = marginRow.mapToItem(wheelSurface, marginRow.width / 2,
          marginRow.height / 2)
        const marginBefore = editWin.marginColumns
        kv("settings.wheelMargin", editWin.adjustNumericAt(wheelSurface,
          marginPoint.x, marginPoint.y, 120)
          && editWin.marginColumns === marginBefore + 2)
        const scrolloffRowItem = probe.item("textEditorScrolloffRow")
        const scrolloffPoint = scrolloffRowItem.mapToItem(wheelSurface,
          scrolloffRowItem.width / 2, scrolloffRowItem.height / 2)
        const scrolloffBefore = editWin.vimScrolloff
        kv("settings.wheelScrolloff", editWin.adjustNumericAt(wheelSurface,
          scrolloffPoint.x, scrolloffPoint.y, -120)
          && editWin.vimScrolloff === Math.max(0, scrolloffBefore - 1))
        kv("settings.wheelOutside",
          editWin.adjustNumericAt(wheelSurface, 4, 4, 120) === false)
        editWin.toggleSetting("margin")
        kv("settings.marginEnabled", probe.item("textEditorMarginInput")?.enabled === true)
        editWin.toggleSetting("margin")
        const lineToggleBefore = probe.item("textEditorToggle_lineNumbers")
        editWin.toggleSetting("lineNumbers")
        kv("settings.toggleStable", probe.item("textEditorToggle_lineNumbers") === lineToggleBefore)
        editWin.toggleSetting("lineNumbers")
        kv("settings.fontField", probe.item("textEditorFontField") !== null)
        kv("settings.fontOldButton", probe.item("textEditorFontButton") !== null)
        kv("settings.fontChoices", editWin.fontMenuEntries.length > 1)
        kv("font.label", editWin.fontLabel)
        editWin.openFontMenu()
        kv("font.menu.open", editWin.fontMenuOpen)
        kv("font.menu.card", probe.item("textEditorFontMenu") !== null)
        kv("font.dismissOn", probe.item("textEditorFontDismiss")?.enabled === true)
        editWin.closeFontMenu()
        kv("font.menu.closed", !editWin.fontMenuOpen)
        kv("font.dismissOff", probe.item("textEditorFontDismiss")?.enabled === false)
        // The field is the filter: typed text narrows the list in place, and
        // clearing it shows every face again.
        const fontField = probe.item("textEditorFontField")
        fontField.type("mono")
        kv("font.typedOpen", editWin.fontMenuOpen)
        kv("font.typedQuery", editWin.fontFilter)
        kv("font.typedMatches", editWin.filteredFontEntries.length > 0
          && editWin.filteredFontEntries.every(function(entry) {
            return String(entry.label).toLowerCase().indexOf("mono") !== -1 }))
        fontField.clear()
        kv("font.clearedAll",
          editWin.filteredFontEntries.length === editWin.fontMenuEntries.length)
        // Arrow keys walk the matches while the caret stays in the field,
        // and Return applies the highlighted row.
        kv("font.highlightStart", editWin.fontHighlight)
        fontField.navigationRequested(Qt.Key_Down, 0)
        kv("font.highlightDown", editWin.fontHighlight)
        const arrowTarget = editWin.filteredFontEntries[editWin.fontHighlight]
        fontField.accepted(fontField.text)
        kv("font.arrowCommit", arrowTarget !== undefined
          && editWin.fontFamily === arrowTarget.id)
        kv("font.arrowClosed", !editWin.fontMenuOpen)
        editWin.closeFontMenu()
        const installed = editWin.availableFonts.length > 0
          ? String(editWin.availableFonts[0]) : ""
        editWin.setFontFamily(installed)
        kv("font.selected", editWin.fontFamily === installed && installed !== "")
        editWin.fontFamily = "Not Installed Font"
        editWin._validateFont()
        kv("font.fallback", editWin.fontFamily)
        editWin.toggleSetting("vim")
        kv("vim.prompt", editWin.vimPromptOpen)
        kv("vim.prompt.card", probe.item("textEditorVimPrompt") !== null)
        kv("vim.prompt.noAnswer", probe.item("textEditorVimPromptField")?.placeholder !== ":q!")
        const vimPromptBefore = probe.item("textEditorVimPromptField")
        editWin.cancelVimPrompt()
        kv("vim.prompt.cancelled", !editWin.vimPromptOpen && !editWin.vimEnabled)
        kv("vim.prompt.backToSettings", editWin.settingsOpen)
        editWin.toggleSetting("vim")
        editWin.vimPromptValue = "not a quit command"
        kv("vim.prompt.invalid", !editWin.confirmVimPrompt() && editWin.vimPromptOpen)
        editWin.vimPromptValue = ":q!"
        kv("vim.confirm", editWin.confirmVimPrompt())
        kv("vim.enabled", editWin.vimEnabled)
        kv("vim.enable.toast", editWin.toast)
        kv("settings.scrolloffEnabled", probe.item("textEditorScrolloffInput")?.enabled === true)
        kv("settings.undoEnabled", probe.item("textEditorUndoInput")?.enabled === true)
        kv("vim.undo.value", editWin.undoLimit)
        editWin.setUndoLimit(80)
        kv("vim.undo.set", editWin.undoLimit)
        editWin.setUndoLimit(999)
        kv("vim.undo.clamp", editWin.undoLimit)
        editWin.setUndoLimit(50)
        editWin.setVimScrolloff(5)
        kv("vim.scrolloff", editWin.vimScrolloff)
        editWin.setVimScrolloff(99)
        kv("vim.scrolloff.max", editWin.vimScrolloff)
        editWin.setVimScrolloff(3)
        // Opening the app menu closes the dock instead of stacking under it.
        editWin.toggleMenu()
        kv("settings.menuExclusive", !editWin.settingsOpen && editWin.menuOpen)
        editWin.toggleMenu()
        // Escape dismisses the dock, the shortcut the live window lacked.
        editWin.openSettings()
        const settingsEscape = probe.resource("textEditorSettingsEscape")
        kv("settings.escFound", settingsEscape !== null)
        if (settingsEscape !== null) settingsEscape.activated()
        kv("settings.escClosed", !editWin.settingsOpen)
        editWin.closeSettings()
        // InputField defers accepted() one turn, so the dock is reopened with
        // a focused numeric field and the focus handoff is read next phase.
        editWin.openSettings()
        const numericField = probe.item("textEditorMarginInput")
        numericField.grabFocus()
        numericField.input.text = "88"
        numericField.input.accepted()
        stepTimer.start()
        return
      }

      if (probe.phase === 4) {
        const numericField = probe.item("textEditorMarginInput")
        kv("settings.numericDefocus", numericField !== null && !numericField.focused
          && editWin.marginColumns === 88)
        editWin.closeSettings()
        // Read the tween's recorded result, not the live view: the settings
        // pass below may reveal the caret again and move it.
        kv("smooth.start", probe.smoothStart === probe.smoothBefore)
        kv("smooth.eased", probe.firstStep > probe.smoothBefore
          && probe.firstStep < probe.revealStart + 240)
        kv("smooth.scrolled", probe.smoothEnd > probe.smoothBefore)
        kv("reveal.start", probe.revealStart === probe.smoothStart)
        kv("reveal.glided", probe.smoothEnd > probe.revealStart + 20)
        kv("caret.typingSettled", !editWin._typing)
        // Closing and reopening is the path a user takes repeatedly. The dock
        // has to rebuild its whole visible surface each time, not only the
        // first time the window is constructed.
        editWin.openSettings()
        const reopened = probe.item("textEditorSettings")
        kv("settings.reopen", reopened !== null && reopened !== undefined
          && reopened.visible)
        kv("settings.reopenContent", (probe.item("textEditorSettingsColumn")?.height ?? 0) > 0)
        kv("settings.reopenRows", (probe.item("textEditorSetting_vim")?.width ?? 0) > 100)
        editWin.closeSettings()
        kv("tab.dirtyAccent", String(probe.item("textEditorTabLabel")?.color)
          === String(Ui.solid("accent")))
        const marginRow = probe.item("textEditorMarginRow")
        const marginSetting = probe.item("textEditorSetting_margin")
        kv("settings.marginAdjacent", marginRow !== null && marginSetting !== null
          && marginRow.y >= marginSetting.y + marginSetting.height
          && marginRow.y < marginSetting.y + marginSetting.height + marginRow.height + 1)
        const reloaded = probe.readFixture(probe.openPath)
        MotionPolicy.debugForceOn = true
        editWin._setText(reloaded.text, probe.openPath)
        const input = probe.item("textEditorInput")
        kv("load.cursorSnap", Math.abs(editWin._cursorDocY
          - input.positionToRectangle(editWin.displayCursorPosition).y) < 0.51)
        MotionPolicy.debugForceOn = false
        kv("vim.cursor.block", editWin.vimCursorBlock)
        kv("vim.cursor.visible", probe.caretPaints(false))
        kv("vim.cursor.block.opacity", probe.item("textEditorCaret")?.opacity ?? -1)
        kv("vim.cursor.nativeHidden",
          (probe.item("textEditorInput")?.cursorDelegate ?? null) !== null)
        probe.phase = 410
        stepTimer.start()
        return
      }

      if (probe.phase === 410) {
        editWin.vimKey("2")
        probe.phase = 411
        stepTimer.start()
        return
      }

      if (probe.phase === 411) {
        kv("vim.pending.count", editWin.vimPendingKeys)
        editWin.vimKey("Escape")
        editWin.vimKey("d")
        probe.phase = 412
        stepTimer.start()
        return
      }

      if (probe.phase === 412) {
        kv("vim.pending.operator", editWin.vimPendingKeys)
        kv("vim.pending.visible", probe.item("textEditorVimPending")?.visible ?? false)
        editWin.vimKey("Escape")
        editWin.vimKey(":")
        probe.phase = 413
        stepTimer.start()
        return
      }

      if (probe.phase === 413) {
        kv("vim.command.mode", editWin.vimCommandMode)
        kv("vim.command.status", probe.item("textEditorStatusBar")?.visible ?? false)
        kv("vim.command.oldBar", probe.item("textEditorVimCommand") === null)
        kv("vim.command.label", editWin.vimModeLabel)
        probe.vimCommandColor = String(editWin.vimModeColor)
        editWin.vimKey("b")
        editWin.vimKey("e")
        editWin.vimKey("Backspace")
        probe.phase = 414
        stepTimer.start()
        return
      }

      if (probe.phase === 414) {
        kv("vim.command.backspace", editWin.vimState.command)
        editWin.vimKey("Escape")
        probe.item("textEditorView").contentY = 0
        editWin.vimKey("/")
        probe.phase = 415
        stepTimer.start()
        return
      }

      if (probe.phase === 415) {
        kv("vim.search.label", editWin.vimModeLabel)
        probe.vimSearchColor = String(editWin.vimModeColor)
        kv("vim.modes.distinct", probe.vimCommandColor !== probe.vimSearchColor)
        editWin.vimKey("b")
        editWin.vimKey("e")
        editWin.vimKey("t")
        editWin.vimKey("a")
        probe.phase = 50
        stepTimer.start()
        return
      }

      if (probe.phase === 50) {
        const commandColor = String(probe.vimCommandColor)
        const searchColor = String(probe.vimSearchColor)
        editWin._refreshLargeSearch()
        if (!probe.searchReady("beta")) {
          stepTimer.start()
          return
        }
        kv("vim.search.query", editWin.vimSearchQuery)
        kv("vim.search.canvas", (probe.item("textEditorVimSearch")?.visible ?? false))
        kv("vim.search.matches", editWin.vimSearchMatches.length > 0)
        kv("vim.search.count", editWin.vimSearchMatches.length)
        editWin.vimKey("Enter")
        probe.phase = 51
        stepTimer.start()
        return
      }

      if (probe.phase === 51) {
        editWin._refreshLargeSearch()
        if (!probe.searchReady("beta")) {
          stepTimer.start()
          return
        }
        const input = probe.item("textEditorInput")
        kv("vim.search.mode", editWin.vimState.mode)
        // Accepting keeps the pattern painted until Escape, insert or :noh.
        kv("vim.search.persist", editWin.vimSearchQuery)
        kv("vim.search.persistCanvas", probe.item("textEditorVimSearch")?.visible ?? false)
        kv("search.module", probe.item("textEditorSearchMatches")?.visible ?? false)
        kv("search.module.current",
          probe.item("textEditorSearchMatchCurrent")?.text ?? "")
        kv("search.module.text", probe.item("textEditorSearchMatchLabel")?.text ?? "")
        editWin.vimKey("S-Enter")
        probe.phase = 510
        stepTimer.start()
        return
      }

      if (probe.phase === 510) {
        const input = probe.item("textEditorInput")
        kv("vim.search.back", editWin.vimState.mode)
        editWin.vimKey("Escape")
        probe.phase = 511
        stepTimer.start()
        return
      }

      if (probe.phase === 511) {
        const input = probe.item("textEditorInput")
        kv("vim.search.cleared", editWin.vimSearchQuery)
        kv("search.module.cleared", !(probe.item("textEditorSearchMatches")?.visible ?? false))
        // :noh is the other clearing path, and it keeps the pattern for n.
        editWin.vimKey("/")
        editWin.vimKey("b")
        editWin.vimKey("e")
        editWin.vimKey("t")
        editWin.vimKey("a")
        editWin.vimKey("Enter")
        editWin.vimKey(":")
        editWin.vimKey("n")
        editWin.vimKey("o")
        editWin.vimKey("h")
        editWin.vimKey("Enter")
        probe.phase = 512
        stepTimer.start()
        return
      }

      if (probe.phase === 512) {
        const input = probe.item("textEditorInput")
        kv("vim.search.noh", editWin.vimSearchQuery)
        kv("vim.search.nohPattern", editWin.vimState.lastSearch)
        input.cursorPosition = 0
        editWin.vimKey("l")
        editWin.vimKey("x")
        probe.phase = 513
        stepTimer.start()
        return
      }

      if (probe.phase === 513) {
        const input = probe.item("textEditorInput")
        kv("vim.x.text", input.text)
        kv("vim.undo.available", editWin.canUndo)
        editWin.undo()
        probe.phase = 514
        stepTimer.start()
        return
      }

      if (probe.phase === 514) {
        const input = probe.item("textEditorInput")
        kv("vim.undo.text", input.text)
        kv("vim.redo.available", editWin.canRedo)
        editWin.vimKey("d")
        editWin.vimKey("d")
        probe.phase = 515
        stepTimer.start()
        return
      }

      if (probe.phase === 515) {
        const input = probe.item("textEditorInput")
        kv("vim.dd.text", input.text)
        editWin.undo()
        probe.phase = 516
        stepTimer.start()
        return
      }

      if (probe.phase === 516) {
        const input = probe.item("textEditorInput")
        kv("vim.dd.undo", input.text)
        // A command that changes no bytes (D at the line end) must not leave
        // a dead undo step behind.
        input.cursorPosition = editWin.lineEndAt(0)
        probe.noopText = input.text
        probe.noopDepth = editWin._undoDepth
        editWin.vimKey("D")
        probe.phase = 517
        stepTimer.start()
        return
      }

      if (probe.phase === 517) {
        const input = probe.item("textEditorInput")
        kv("vim.noDeadUndo", editWin._undoDepth === probe.noopDepth
          && input.text === probe.noopText)
        input.cursorPosition = 0
        editWin.vimKey("v")
        editWin.vimKey("l")
        probe.phase = 518
        stepTimer.start()
        return
      }

      if (probe.phase === 518) {
        const input = probe.item("textEditorInput")
        kv("vim.visual.selected", input.selectedText)
        kv("vim.visual.cursor", editWin.vimState.cursor)
        kv("vim.visual.caret", probe.caretPaints(true))
        kv("vim.visual.caret.opacity", probe.item("textEditorVisualCaret")?.opacity ?? -1)
        probe.visualText = input.text
        editWin.vimKey("y")
        probe.phase = 519
        stepTimer.start()
        return
      }

      if (probe.phase === 519) {
        const input = probe.item("textEditorInput")
        kv("vim.visual.yank", editWin.vimState.register)
        kv("vim.visual.yank.leavesText", input.text === probe.visualText)
        kv("vim.visual.yank.normal", editWin.vimState.mode === "normal")
        kv("vim.copy.toast", editWin.toast)
        input.cursorPosition = 0
        editWin.vimKey("v")
        editWin.vimKey("l")
        probe.phase = 520
        stepTimer.start()
        return
      }

      if (probe.phase === 520) {
        const input = probe.item("textEditorInput")
        kv("vim.visual.selected2", input.selectedText)
        editWin.vimKey("d")
        probe.phase = 521
        stepTimer.start()
        return
      }

      if (probe.phase === 521) {
        const input = probe.item("textEditorInput")
        kv("vim.visual.text", input.text)
        editWin.undo()
        editWin.vimKey("V")
        editWin.vimKey("j")
        probe.phase = 522
        stepTimer.start()
        return
      }

      if (probe.phase === 522) {
        const input = probe.item("textEditorInput")
        kv("vim.visualLine.mode", editWin.vimState.mode)
        kv("vim.visualLine.cursorLine", editWin.cursorLine)
        editWin.vimKey("Escape")
        editWin.flushHistoryNow()
        probe.phase = 523
        stepTimer.start()
        return
      }

      if (probe.phase === 523) {
        const input = probe.item("textEditorInput")
        const journal = JSON.parse(probe.readFixture(editWin._historyPath).text)
        const saved = journal.files.find(row => row[0] === probe.openPath)
        kv("vim.undo.persisted", saved !== undefined
          && (saved[2].length > 0 || saved[3].length > 0))
        kv("vim.redo.persisted", saved !== undefined && saved[3].length > 0)
        kv("vim.undo.limit", editWin.undoLimit)
        // Reopening the same path is the restart path: the editor text is
        // rebuilt from disk and the stacks come back from the editor journal.
        const reopen = probe.readFixture(probe.openPath)
        editWin._setText(reopen.text, probe.openPath)
        probe.phase = 524
        stepTimer.start()
        return
      }

      if (probe.phase === 524) {
        const input = probe.item("textEditorInput")
        const reopen = probe.readFixture(probe.openPath)
        kv("vim.undo.reloaded", editWin._undoDepth + editWin._redoDepth > 0)
        kv("vim.undo.reloadText", input.text === reopen.text)
        editWin.setUndoLimit(1)
        probe.phase = 525
        stepTimer.start()
        return
      }

      if (probe.phase === 525) {
        const input = probe.item("textEditorInput")
        kv("vim.undo.capped", editWin._undoDepth <= 1)
        editWin.setUndoLimit(50)
        input.cursorPosition = 1
        editWin.vimKey("i")
        probe.phase = 526
        stepTimer.start()
        return
      }

      if (probe.phase === 526) {
        const input = probe.item("textEditorInput")
        kv("vim.insert.mode", editWin.vimState.mode)
        kv("vim.cursor.beam", !editWin.vimCursorBlock)
        kv("vim.cursor.beam.opacity", probe.item("textEditorCaret")?.opacity ?? -1)
        const insertColor = String(editWin.vimModeColor)
        kv("vim.insert.distinct", insertColor !== String(probe.vimCommandColor)
          && insertColor !== String(probe.vimSearchColor))
        input.insert(input.cursorPosition, "Z")
        editWin.vimKey("Escape")
        probe.phase = 527
        stepTimer.start()
        return
      }

      if (probe.phase === 527) {
        const input = probe.item("textEditorInput")
        kv("vim.insert.left", editWin.vimState.mode)
        kv("vim.insert.text", input.text)
        kv("vim.insert.kept", input.cursorPosition === 2)
        kv("vim.mode.label", editWin.vimModeLabel)
        editWin.vimKey(":")
        editWin.vimKey("n")
        editWin.vimKey("o")
        editWin.vimKey("t")
        editWin.vimKey("a")
        editWin.vimKey("c")
        editWin.vimKey("o")
        editWin.vimKey("m")
        editWin.vimKey("m")
        editWin.vimKey("a")
        editWin.vimKey("n")
        editWin.vimKey("d")
        editWin.vimKey("Enter")
        probe.phase = 528
        stepTimer.start()
        return
      }

      if (probe.phase === 528) {
        kv("vim.invalid.status", editWin.statusMessage.indexOf("E492") === 0)
        editWin.toggleVim()
        kv("vim.disabled", !editWin.vimEnabled)
        editWin.toggleVim()
        kv("vim.confirm.remembered", editWin.vimEnabled && !editWin.vimPromptOpen)
        kv("vim.confirm.persisted",
          ShellState.section("textEditor")?.vimConfirmed === true)
        editWin.toggleVim()
        kv("vim.disabledAgain", !editWin.vimEnabled)
        probe.phase = 5
        stepTimer.start()
        return
      }

      if (probe.phase === 5) {
        if (!probe.findStep) {
          probe.findStep = 1
          const reloaded = probe.readFixture(probe.openPath)
          editWin._setText(reloaded.text, probe.openPath)
          const field = probe.item("textEditorInput")
          field.text = field.text + "delta\n"
          editWin.findOpen = true
          editWin.findQuery = "BETA"
          editWin._refreshLargeSearch()
          stepTimer.start()
          return
        }
        const input = probe.item("textEditorInput")
        if (probe.findStep === 1) {
          editWin._refreshLargeSearch()
          if (!probe.searchReady("BETA")) {
            stepTimer.start()
            return
          }
          probe.findStep = 2
          kv("find.result", editWin.findNext())
          kv("find.selected", input.selectedText)
          kv("find.caseInsensitive", input.selectedText === "beta")
          kv("find.previous.present", probe.item("textEditorFindPrevious") !== null)
          kv("find.next.present", probe.item("textEditorFindNext") !== null)
          kv("find.chevronHeights", probe.item("textEditorFindPrevious")?.height
            === probe.item("textEditorFindField")?.height)
          kv("find.chevronSize", (probe.item("textEditorFindPrevious")?.children?.[0]?.width ?? 0)
            >= 16)
          kv("find.chevronThickness", (probe.item("textEditorFindPrevious")?.children?.[0]?.thickness ?? 0)
            >= 2)
          input.cursorPosition = input.text.length
          editWin.findQuery = "alpha"
          editWin._refreshLargeSearch()
          stepTimer.start()
          return
        }
        if (probe.findStep === 2) {
          editWin._refreshLargeSearch()
          if (!probe.searchReady("alpha")) {
            stepTimer.start()
            return
          }
          probe.findStep = 3
          editWin.toastActive = false
          kv("find.wrap.result", editWin.findNext())
          kv("find.wrap.quiet", !editWin.toastActive)
        }
        if (!probe.replaceStep) {
          probe.replaceStep = 1
          editWin.findQuery = "a"
          editWin.replaceQuery = "A"
          kv("replace.started", editWin.replaceAll())
          stepTimer.start()
          return
        }
        if (probe.replaceStep === 1) {
          if (editWin._replacePending) {
            stepTimer.start()
            return
          }
          probe.replaceStep = 2
          kv("replace.count", editWin._replaceCount)
          kv("replace.text", input.text)
        }
        editWin.gotoQuery = "2"
        kv("goto.result", editWin.goToLine())
        kv("goto.line", editWin.cursorLine)
        kv("goto.column", editWin.cursorColumn)
        kv("zoom.before", editWin.fontSize)
        editWin.zoomBy(1)
        kv("zoom.after", editWin.fontSize)
        editWin.zoomBy(1)
        kv("zoom.after2", editWin.fontSize)
        editWin.resetZoom()
        kv("zoom.reset", editWin.fontSize)
        const previousText = input.text
        const tabsBefore = editWin.tabs.length
        editWin.newDocument()
        kv("tabs.added", editWin.tabs.length === tabsBefore + 1)
        kv("tabs.untitled", editWin.currentPath === "")
        editWin._activateTabNumber(1)
        kv("tabs.altSwitch", editWin.activeTabIndex === 0)
        editWin._activateTabNumber(2)
        kv("tabs.altBack", editWin.activeTabIndex === tabsBefore)
        const newInput = probe.item("textEditorInput")
        newInput.text = "scratch"
        kv("tabs.untitledDirty", editWin.dirty)
        kv("tabs.untitledSaveDisabled", !probe.item("textEditorSaveButton").enabled)
        editWin.closeTabAt(editWin.activeTabId)
        kv("tabs.closePrompt", editWin.closePromptOpen)
        editWin.confirmDiscard()
        kv("tabs.closed", editWin.tabs.length === tabsBefore)
        kv("tabs.reactivated", editWin.currentPath === probe.openPath)
        kv("tabs.previousPreserved", newInput.text === previousText)
        probe.phase = 6
        stepTimer.start()
        return
      }

      if (probe.phase === 6) {
        const savePath = Quickshell.env("TEXT_EDITOR_TEST_SAVE")
        if (!probe.saveStarted) {
          probe.saveStarted = true
          kv("save.result", editWin.saveTo(savePath))
          stepTimer.start()
          return
        }
        if (TextEditorBackend.savePending || editWin.currentPath !== savePath
            || editWin.dirty) {
          if (++probe.saveWaits < 60) {
            stepTimer.start()
            return
          }
        }
        probe.phase = 7
        kv("save.path", editWin.currentPath)
        kv("save.dirty", editWin.dirty)
        kv("save.disabledSaved", !probe.item("textEditorSaveButton").enabled)
        kv("save.size", editWin.documentBytes)
        kv("save.sizeText", probe.item("textEditorFileSize")?.text ?? "")
        kv("save.tabPath", editWin.tabs.find(t => t.id === editWin.activeTabId)?.path ?? "")
        const focusArea = probe.item("textEditorEditorArea")
        // The offscreen pointer sits on the window origin, so every hover
        // handler reports hovered. Turn them off to reach the parked chrome
        // a real pointer away from the edges gives.
        const chromeHover = probe.resource("textEditorChromeHover")
        const topHover = probe.resource("textEditorTopBarHover")
        const statusHover = probe.resource("textEditorStatusBarHover")
        kv("focus.hoverFound", chromeHover !== null && topHover !== null
          && statusHover !== null)
        if (chromeHover !== null) chromeHover.enabled = false
        if (topHover !== null) topHover.enabled = false
        if (statusHover !== null) statusHover.enabled = false
        editWin.toggleFocusMode()
        kv("focus.on", editWin.focusMode)
        kv("focus.status", editWin.statusBarShown)
        // Focus mode lets the bars pass over the editor: no layout edge
        // follows the sliding chrome.
        kv("focus.areaMargins", focusArea !== null
          && focusArea.anchors.topMargin === 0
          && focusArea.anchors.bottomMargin === 0)
        const focusBar = probe.item("textEditorTopBar")
        kv("focus.barParked", focusBar !== null
          && Math.abs(focusBar.y + focusBar.height) < 0.51)
        // Settings in focus mode: the bar is parked above the window, so the
        // dock must run from the window's top edge to its bottom edge. It
        // used to subtract a constant bar height and stop short.
        editWin.openSettings()
        const focusCard = probe.item("textEditorSettings")
        kv("focus.settingsOpen", editWin.settingsOpen && focusCard !== null
          && focusCard.visible)
        kv("focus.settingsTop", focusCard?.y ?? -1)
        kv("focus.settingsFlush", focusCard !== null
          && focusCard.parent !== null
          && Math.abs(focusCard.y) < 0.51
          && Math.abs(focusCard.y + focusCard.height
            - focusCard.parent.height) < 0.51)
        // The font list is a Settings control: opening it must not reveal
        // the parked bar or push the dock down.
        editWin.openFontMenu()
        kv("focus.fontMenu", editWin.fontMenuOpen)
        kv("focus.fontBarParked", focusBar !== null
          && Math.abs(focusBar.y + focusBar.height) < 0.51)
        kv("focus.fontDockTop", focusCard !== null
          && Math.abs(focusCard.y) < 0.51)
        editWin.closeFontMenu()
        editWin.closeSettings()
        if (chromeHover !== null) chromeHover.enabled = true
        if (topHover !== null) topHover.enabled = true
        if (statusHover !== null) statusHover.enabled = true
        editWin.toggleFocusMode()
        kv("focus.off", !editWin.focusMode)
        kv("focus.areaSettled", focusArea !== null
          && focusArea.anchors.topMargin === probe.item("textEditorTopBar").height
          && focusArea.anchors.bottomMargin
            === probe.item("textEditorStatusBar").height)
        stepTimer.start()
        return
      }

      if (probe.phase === 9) {
        if (editWin._statsStale && ++probe.analysisWaits < 20) {
          stepTimer.start()
          return
        }
        kv("large.flushed", !editWin._statsStale && editWin.wordCount === probe.largeWords)
        // Zoom anchoring: a distant cursor keeps its viewport-relative
        // position across the font change, on the layout edge after it.
        const at91 = probe.item("textEditorInput")
        editWin.gotoQuery = "6000"
        editWin.goToLine()
        const rect91 = at91.positionToRectangle(at91.cursorPosition)
        probe.zoomAnchorY = at91.y + rect91.y - probe.item("textEditorView").contentY
        probe.zoomBefore = editWin.fontSize
        editWin.zoomBy(1)
        probe.phase = 92
        stepTimer.start()
        return
      }

      if (probe.phase === 92) {
        const at92 = probe.item("textEditorInput")
        const rect92 = at92.positionToRectangle(at92.cursorPosition)
        const relY92 = at92.y + rect92.y - probe.item("textEditorView").contentY
        kv("zoom.fontStepped", editWin.fontSize === probe.zoomBefore + 1)
        kv("zoom.anchorHeld", Math.abs(relY92 - probe.zoomAnchorY) < 2.5)
        editWin.resetZoom()
        // The status bar stays pinned on every resize frame. Each step
        // asserts one frame-height change after a layout pass -- well
        // inside the old slide animation's duration.
        editWin.window.height = 640
        probe.phase = 93
        stepTimer.start()
        return
      }

      if (probe.phase === 93) {
        const bar93 = probe.item("textEditorStatusBar")
        kv("zoom.statusPinned", bar93 !== null
          && Math.abs(bar93.y + bar93.height - editWin.window.height) < 0.51)
        editWin.window.height = 760
        probe.phase = 94
        stepTimer.start()
        return
      }

      if (probe.phase === 94) {
        const bar94 = probe.item("textEditorStatusBar")
        kv("zoom.statusPinned760", bar94 !== null
          && Math.abs(bar94.y + bar94.height - editWin.window.height) < 0.51)
        editWin.window.height = 700
        const path = Quickshell.env("TEXT_EDITOR_TEST_VIRTUAL")
        TextEditorApp.visible = true
        editWin.showLineNumbers = false
        MotionPolicy.debugForceOn = true
        probe.phase = 21
        editWin.openFile(path)
        return
      }

      if (probe.phase === 10) {
        kv("virtual.fadeMoved", probe.item("textEditorContentVeil").opacity < probe.fadeStart)
        const input = probe.item("textEditorInput")
        const view = probe.item("textEditorView")
        const at = input.cursorPosition
        const cell = input.positionToRectangle(at)
        kv("virtual.reveal", editWin.cursorLine === 14500 && input._start > 0
          && cell.y + input.y >= view.contentY
          && cell.y + input.y < view.contentY + view.height
          && input.getText(at, at + 9) === "Row 14500")
        input.select(0, at + 9)
        kv("virtual.selection", input.selectionStart === 0 && input.selectedText.endsWith("Row 14500"))
        input.deselect()
        input.insert(at, "é😀\n")
        kv("virtual.edit", editWin.dirty && editWin.lineCount === 16002
          && input.getText(at, at + 4) === "é😀\n")
        probe.phase = 151
        Qt.callLater(probe.step)
        return
      }

      if (probe.phase === 151) {
        const input = probe.item("textEditorInput")
        const at = Model.offsetForLineStarts(editWin._lineStarts, 14500)
        kv("virtual.diffBeforeAnalysis", editWin._statsStale
          && Model.diffRunMark(editWin._largeDiffRuns, 14499) === "added")
        kv("virtual.diffSlidesIn", probe.largeDiffArrivedSliding)
        const runs = editWin._largeDiffRuns
        input.insert(at + 3, "!")
        kv("virtual.diffDuringTyping", editWin._statsStale && editWin._largeDiffRuns === runs
          && editWin._pendingDiffRuns === null)
        editWin.undo()
        editWin.undo()
        probe.phase = 152
        stepTimer.start()
        return
      }

      if (probe.phase === 152) {
        const input = probe.item("textEditorInput")
        const at = Model.offsetForLineStarts(editWin._lineStarts, 14500)
        kv("virtual.undo", !editWin.dirty && editWin.lineCount === 16001
          && input.getText(at, at + 9) === "Row 14500")
        kv("virtual.diffUndo", editWin._statsStale && editWin._largeDiffRuns.length === 0)
        probe.phase = 16
        stepTimer.start()
        return
      }

      if (probe.phase === 16) {
        const input = probe.item("textEditorInput")
        const at = Model.offsetForLineStarts(editWin._lineStarts, 14500)
        editWin.redo()
        probe.phase = 161
        stepTimer.start()
        return
      }

      if (probe.phase === 161) {
        const input = probe.item("textEditorInput")
        const at = Model.offsetForLineStarts(editWin._lineStarts, 14500)
        kv("virtual.redo", editWin.dirty && input.getText(at, at + 4) === "é😀\n")
        probe.phase = 11
        probe.analysisWaits = 0
        stepTimer.start()
        return
      }

      if (probe.phase === 11) {
        if (editWin._statsStale && ++probe.analysisWaits < 20) {
          stepTimer.start()
          return
        }
        kv("virtual.diff", !editWin._statsStale
          && Model.diffRunMark(editWin._largeDiffRuns, 14499) === "added")
        kv("virtual.diffWhenNumbersOff", !probe.item("textEditorLineNumbers").visible
          && probe.item("textEditorDiffBars").visible && probe.item("textEditorGutter").width === 10)
        editWin._stepDiffSlide(1)
        const view = probe.item("textEditorView")
        const line = editWin.cursorLine - 3
        editWin._setLargeDiffRuns([[0, editWin.lineCount, "modified"]])
        const slide = editWin._largeDiffSlides[line]
        kv("virtual.diffBounded", Object.keys(editWin._largeDiffSlides).length > 0
          && Object.keys(editWin._largeDiffSlides).length <= Math.ceil(view.height / editWin.editorLineHeight) + 2)
        editWin._stepDiffSlide(0.04)
        kv("virtual.diffMoves", slide !== undefined && slide.enter > 0 && slide.enter < 1)
        let barX = -8
        editWin._paintDiffBar({ fillRect: x => { barX = x } }, "modified", 0, 10, 0.25)
        kv("virtual.diffVisibleEarly", barX + 3 > 0 && barX < 1)
        editWin._stepDiffSlide(1)
        editWin._setLargeDiffRuns([])
        kv("virtual.diffSlidesOut", editWin._largeDiffSlides[line]?.exit === 1)
        MotionPolicy.debugForceOn = false
        editWin._stepDiffSlide()
        kv("virtual.diffMotionOff", !editWin.diffSlide.running
          && Object.keys(editWin._largeDiffSlides).length === 0)
        probe.phase = 110
        probe.saveWaits = 0
        stepTimer.start()
        return
      }

      if (probe.phase === 110) {
        const path = Quickshell.env("TEXT_EDITOR_TEST_SAVE") + ".large"
        if (!probe.largeSaveStarted) {
          probe.largeSaveStarted = true
          editWin.toggleLineNumbers()
          probe.largeSaveSnapshot = editWin._documentText()
          probe.largeSaveOk = editWin.saveTo(path)
          stepTimer.start()
          return
        }
        if (TextEditorBackend.savePending || editWin.currentPath !== path
            || editWin.dirty) {
          if (++probe.saveWaits < 60) {
            stepTimer.start()
            return
          }
        }
        kv("virtual.save", probe.largeSaveOk && !editWin.dirty
          && probe.readFixture(path).text === probe.largeSaveSnapshot)
        const tab = editWin.activeTabIndex
        editWin.newDocument()
        editWin._activateTab(tab)
        kv("virtual.switch", editWin._useVirtualEditor && !editWin.dirty
          && editWin._documentText() === probe.largeSaveSnapshot)
        editWin.newDocument()
        const input = probe.item("textEditorInput")
        input.text = "A short Vim line\n".repeat(160)
        editWin.highlightCurrentLine = true
        editWin.setVimScrolloff(3)
        editWin._enableVim()
        MotionPolicy.debugForceOn = true
        editWin.chromeReady = true
        input.cursorPosition = editWin.lineStartAt(750)
        probe.phase = 12
        stepTimer.start()
        return
      }

      if (probe.phase === 12) {
        probe.parkAtScrolloff(true)
        editWin.vimKey("j")
        probe.phase = 13
        stepTimer.start()
        return
      }

      if (probe.phase === 13) {
        const passed = probe.sampleScrolloff(1)
        if (passed !== null) {
          probe.kv("scrolloff.down", passed)
          probe.parkAtScrolloff(false)
          editWin.vimKey("k")
          probe.phase = 14
        }
        stepTimer.start()
        return
      }

      if (probe.phase === 14) {
        const passed = probe.sampleScrolloff(-1)
        if (passed === null) {
          stepTimer.start()
          return
        }
        probe.kv("scrolloff.up", passed)
        MotionPolicy.debugForceOn = false
        probe.phase = 300
        stepTimer.start()
        return
      }

      if (probe.phase === 8) {
        probe.phase = 9
        // A large document cannot afford the whole analysis inside every
        // keystroke: the line index is refreshed at once, and the counters
        // wait for the flush a typing pause would trigger. The window is
        // presented here because the document service runs with it, the
        // same reason the large-file phase presents before opening.
        TextEditorApp.visible = true
        const input = probe.item("textEditorInput")
        const rows = []
        for (let i = 0; i < 12000; i++) rows.push("line " + i + " with words")
        editWin.newDocument()
        input.text = rows.join("\n")
        kv("large.lines", editWin._lineStarts.length)
        kv("large.indexFresh", editWin._lineStarts.length === 12000)
        kv("large.deferred", editWin._statsStale)
        const before = editWin.wordCount
        input.insert(0, "extra ")
        kv("large.heldBack", editWin._statsStale && editWin.wordCount === before)
        // Let the first worker result race a newer edit. Only the result
        // for the latest revision may update the status bar.
        editWin._flushDocumentStats()
        input.insert(0, "another\n")
        probe.largeWords = Model.countWords(input.text)
        kv("large.linesAfterEdit", editWin.lineCount)
        stepTimer.start()
        return
      }
      if (probe.phase === 7) {
        const input = probe.item("textEditorInput")
        if (!probe.diffEdited) {
          probe.diffEdited = true
          input.text = input.text + "scratch"
        }
        if (!probe.analysisSettled()) {
          stepTimer.start()
          return
        }
        probe.phase = 8
        // The gutter tracks the edit against the saved copy.
        kv("diff.tracks", editWin._diffMarks.length === editWin._lineStarts.length
          && editWin._diffMarks.some(mark => mark !== ""))
        kv("diff.barsCanvas", probe.item("textEditorDiffBars") !== null)
        // With motion off a bar is simply there: no timer, no slide.
        editWin._setDiffMarks([])
        editWin._setDiffMarks(["", "added", ""])
        kv("diff.motionOffRest", editWin._diffSlides[1] >= 1
          && !editWin.diffSlide.running)
        // Force the gate on to observe the entrance, then release it
        // mid-slide: the bar must snap to rest and the timer must stop.
        MotionPolicy.debugForceOn = true
        editWin._setDiffMarks([])
        editWin._setDiffMarks(["", "added", ""])
        kv("diff.slidesIn", editWin._diffSlides[1] < 1)
        for (let i = 0; i < 24; i++) editWin._stepDiffSlide()
        kv("diff.slidIn", editWin._diffSlides[1] >= 1)
        editWin._setDiffMarks([])
        editWin._setDiffMarks(["", "changed", ""])
        const midSlide = editWin._diffSlides[1]
        MotionPolicy.debugForceOn = false
        editWin._stepDiffSlide()
        kv("diff.motionOffSnap", midSlide < 1 && editWin._diffSlides[1] >= 1
          && !editWin.diffSlide.running)
        editWin._refreshDiff()
        editWin.newDocument()
        input.text = "second"
        kv("diff.untitled", editWin._diffMarks.length === 0)
        editWin.saveTo(Quickshell.env("TEXT_EDITOR_TEST_SAVE") + ".second")
        input.text = input.text + "tail"
        kv("close.twoDirty", editWin.tabs.filter(t => t.dirty).length === 2)
        kv("close.dirty", editWin.dirty)
        kv("close.refused", editWin.requestClose())
        kv("close.prompt", editWin.closePromptOpen)
        kv("close.saveStarted", editWin.confirmSave())
        probe.phase = 150
        probe.saveWaits = 0
        stepTimer.start()
        return
      }

      if (probe.phase === 150) {
        if ((TextEditorBackend.savePending
              || editWin.currentPath !== Quickshell.env("TEXT_EDITOR_TEST_SAVE"))
            && ++probe.saveWaits < 60) {
          stepTimer.start()
          return
        }
        kv("close.nextDirty", editWin.closePromptOpen
          && editWin.currentPath === Quickshell.env("TEXT_EDITOR_TEST_SAVE"))
        editWin.confirmDiscard()
        kv("close.hidden", !TextEditorApp.visible)
        probe.phase = 8
        stepTimer.start()
        return
      }
    } catch (e) {
      probe.fail("phase " + probe.phase, e)
    }

    kv("probe.error", probe.failure === "" ? "none" : probe.failure)
    console.log("##DONE##")
  }

  function readFixture(path) {
    fixtureReader.path = ""
    fixtureReader.path = path
    const ok = fixtureReader.waitForJob()
    return { ok: ok, text: ok ? fixtureReader.text() : "" }
  }

  FileView {
    id: fixtureReader
    printErrors: false
  }

  Connections {
    target: editWin
    function on_LargeDiffSlidesChanged() {
      if (probe.phase === 151 && editWin._largeDiffRuns.length > 0
          && Object.values(editWin._largeDiffSlides).some(bar => bar.enter === 0)) {
        probe.largeDiffArrivedSliding = true
      }
    }

    function onFileOpened(path) {
      if (probe.phase === 20) {
        probe.phase = 2
        probe.fadeStart = probe.item("textEditorContentVeil")?.opacity ?? -1
        MotionPolicy.debugForceOn = false
        probe.kv("open.path", path)
        probe.kv("status.pathText", probe.item("textEditorPath")?.text ?? "")
        probe.kv("status.pathWide", (probe.item("textEditorPath")?.width ?? 0) > 360)
        probe.kv("open.lines", editWin.lineCount)
        probe.kv("open.dirty", editWin.dirty)
        probe.kv("open.length", probe.item("textEditorInput").text.length)
        probe.kv("open.bytes", editWin.documentBytes)
        probe.kv("save.disabledClean", !probe.item("textEditorSaveButton").enabled)
        stepTimer.start()
      } else if (probe.phase === 21) {
        probe.phase = 10
        const input = probe.item("textEditorInput")
        probe.fadeStart = probe.item("textEditorContentVeil")?.opacity ?? -1
        probe.kv("virtual.fadeStart", probe.fadeStart > 0.9)
        probe.kv("virtual.open", editWin._useVirtualEditor)
        probe.kv("virtual.lines", editWin.lineCount)
        probe.kv("virtual.bounded", input._end < input.length / 8)
        editWin.gotoQuery = "14500"
        editWin.goToLine()
        stepTimer.start()
      }
    }
  }

  Timer {
    id: stepTimer
    interval: probe.phase === 13 || probe.phase === 14 ? 16 : (probe.phase === 12 ? 220 : 130)
    repeat: false
    onTriggered: probe.step()
  }

  Component.onCompleted: stepTimer.start()

  TextEditorWindow { id: editWin }
}
