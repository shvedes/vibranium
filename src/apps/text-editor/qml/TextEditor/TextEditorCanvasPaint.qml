pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

import "TextEditorModel.mjs" as Model

// Decoration painting and viewport scrolling for the text editor window.
//
// Extracted from TextEditorWindow.qml: the gutter, ruled lines, diff bars,
// tab indicators, Vim search highlights, minimap and wheel/caret scroll
// plumbing. All document and presentation state stays owned by `host`; the
// surface exposes its geometry ids so every canvas and animation is the same
// object the window binds.
QtObject {
  id: root

  required property var host
  required property var surface

  // ---------------------------------------------------------------- decorations

  function _repaintScrolling() {
    if (root.host.showLineNumbers) root.surface.gutterCanvasItem.requestPaint()
    // Change bars use viewport coordinates even when the numbers are hidden.
    if (root.host._diffMarks.length || root.host._largeDiffRuns.length || root.host.diffSlideAnimationItem.running) {
      root.surface.diffCanvasItem.requestPaint()
    }
    if (root.host.showRuledLines || root.host.marginActive) root.surface.ruledCanvasItem.requestPaint()
    if (root.host.showMinimap) root.surface.minimapViewportItem.requestPaint()
    if (root.host.vimSearchQuery !== "") root.surface.vimSearchOverlayItem.requestPaint()
  }

  function _repaintDecorations() {
    // The minimap's glyph map only depends on the document, so it is repainted
    // here rather than on every scroll frame.
    if (root.host.showMinimap) root.surface.minimapCanvasItem.requestPaint()
    root._scheduleTabDots()
    root._repaintScrolling()
  }

  function paintRuledLines(canvas) {
    if (!canvas.available) return
    const ctx = canvas.getContext("2d")
    if (ctx === null) return
    ctx.clearRect(0, 0, canvas.width, canvas.height)
    if (!root.host.showRuledLines && !root.host.marginActive) return

    if (root.host.showRuledLines && root.host._lineStarts.length > 0) {
      // Every rule is measured from the line it belongs to. A constant row
      // step accumulates Qt's fractional text metrics at some zoom levels, so
      // the paper would drift away from the glyphs further down the viewport.
      // Drawing each line's own bottom edge keeps the rule attached at every
      // font size and when a line wraps.
      //
      // The walk starts at the first line the viewport can show and stops at
      // the first one below it. Measuring the whole document instead cost
      // 58 ms per scroll frame on a 20k-line file (measured), and every rule
      // it produced outside the viewport was discarded by the bounds test.
      const starts = root.host._lineStarts
      ctx.strokeStyle = Ui.tint("foreground_1", 0.11)
      ctx.lineWidth = 1
      root.host._ruledRows = 0
      let index = root._visibleFrom(starts)
      let rect = root.host.editor.positionToRectangle(Model.lineOffset(starts, index))
      while (index < starts.length) {
        // A wrapped logical line occupies several visual rows. The next logical
        // line's top is the end of that run; step by the measured cell height so
        // every visual row receives its rule without assuming a viewport-wide
        // constant baseline.
        const endRect = index + 1 < starts.length
          ? root.host.editor.positionToRectangle(Model.lineOffset(starts, index + 1))
          : root.host.editor.positionToRectangle(root.host.editor.length)
        if (rect.height > 0) {
          const startY = root.host.editor.y + rect.y - root.surface.viewItem.contentY
          if (startY > canvas.height + 1) break
          const nextY = index + 1 < starts.length
            ? root.host.editor.y + endRect.y - root.surface.viewItem.contentY
            : root.host.editor.y + endRect.y + endRect.height - root.surface.viewItem.contentY
          const rows = Math.max(1, Math.round((nextY - startY) / rect.height))
          const firstRow = Math.max(1, Math.ceil((-1 - startY) / rect.height))
          const lastRow = Math.min(rows, Math.floor((canvas.height + 1 - startY) / rect.height))
          for (let row = firstRow; row <= lastRow; row++) {
            const y = startY + row * rect.height
            ctx.beginPath()
            ctx.moveTo(0, y - 0.5)
            ctx.lineTo(canvas.width, y - 0.5)
            ctx.stroke()
            root.host._ruledRows++
          }
        }
        rect = endRect
        index++
      }
    }

    if (root.host.marginActive) {
      const marginX = root.host.editor.x + root.host.marginWidth - root.surface.viewItem.contentX
      if (marginX >= 0 && marginX <= canvas.width) {
        ctx.strokeStyle = Ui.tint("accent", 0.2)
        ctx.beginPath()
        ctx.moveTo(marginX + 0.5, 0)
        ctx.lineTo(marginX + 0.5, canvas.height)
        ctx.stroke()
      }
    }
  }

  // A tab is invisible whitespace, so the indicator puts a small dot at the
  // start of each tab cell. The dots are plain items in content coordinates:
  // scrolling moves them with the text instead of uploading a viewport-sized
  // canvas per frame. Only visible rows are read, and the scan stops at the
  // first tab below them.
  function _rebuildTabDots() {
    root.surface.tabDotClockItem.stop()
    if (!root.host.tabIndicators || root.host.editor === null || root.host._lineStarts.length === 0) {
      root.host._tabDots = []
      root.host._tabDotFirst = -1
      return
    }

    const starts = root.host._lineStarts
    const radius = Math.max(1, Math.round(root.host.fontSize / 8))
    const inset = Math.max(2, root.surface.editorMetricsItem.averageCharacterWidth / 2)
    const top = root.surface.viewItem.contentY
    // Build one screen past the viewport so ordinary scrolling does not need
    // a rebuild at every line boundary.
    const bottom = top + 2 * root.surface.viewItem.height
    const first = root._visibleFrom(starts)
    const dots = []
    for (let index = first; index < starts.length && dots.length < 256; index++) {
      const start = Model.lineOffset(starts, index)
      const end = index + 1 < starts.length
        ? Model.lineOffset(starts, index + 1) - 1 : root.host.editor.length
      if (end > start) {
        const line = root.host.editor.getText(start, end)
        let at = line.indexOf("\t")
        while (at !== -1 && dots.length < 256) {
          const rect = root.host.editor.positionToRectangle(start + at)
          const y = root.host.editor.y + rect.y
          if (y > bottom) {
            root.host._tabDotFirst = first
            root.host._tabDots = dots
            return
          }
          if (y + rect.height >= top) {
            const x = root.host.editor.x + rect.x
            // Unwrapped rows continue to the right, so x alone can stop the
            // scan there. Wrapped rows continue below, where y is the stop.
            if (!root.host.wordWrap && x > root.surface.viewItem.width + root.surface.viewItem.contentX) break
            dots.push({ x: x + inset, y: y + rect.height / 2, size: radius * 2 })
          }
          at = line.indexOf("\t", at + 1)
        }
      }
    }
    root.host._tabDotFirst = first
    root.host._tabDots = dots
  }

  // Dots move with the content, so a scroll only needs a rebuild when the
  // first visible line changes (or the viewport resized).
  function _syncTabDots() {
    if (!root.host.tabIndicators) return
    if (root._visibleFrom(root.host._lineStarts) !== root.host._tabDotFirst) {
      root._scheduleTabDots()
    }
  }

  // Typing restarts this: one rebuild at the pause beats one per keystroke.
  function _scheduleTabDots() {
    if (root.host.tabIndicators) root.surface.tabDotClockItem.restart()
  }

  function paintVimSearch(canvas) {
    if (!canvas.available) return
    const ctx = canvas.getContext("2d")
    if (ctx === null) return
    ctx.clearRect(0, 0, canvas.width, canvas.height)
    if (root.host.vimSearchQuery === "") return
    const matches = root.host.vimSearchMatches
    ctx.fillStyle = Ui.tint("accent", 0.36)
    // Matches are in document order and their cells are monotonic, so the
    // first one that can be on screen is found by bisecting instead of
    // measuring every hit on every scroll frame.
    let low = 0
    let high = matches.length - 1
    let first = matches.length
    while (low <= high) {
      const mid = (low + high) >> 1
      const rect = root.host.editor.positionToRectangle(matches[mid].start)
      if (root.host.editor.y + rect.y - root.surface.viewItem.contentY + rect.height >= 0) {
        first = mid
        high = mid - 1
      } else low = mid + 1
    }
    for (let i = first; i < matches.length; i++) {
      const match = matches[i]
      const rect = root.host.editor.positionToRectangle(match.start)
      const y = root.host.editor.y + rect.y - root.surface.viewItem.contentY
      if (y > canvas.height) break
      const end = root.host.editor.positionToRectangle(match.start + match.length)
      const x = root.host.editor.x + rect.x - root.surface.viewItem.contentX
      const width = Math.max(1, end.y === rect.y
        ? end.x - rect.x : root.surface.viewItem.width - rect.x)
      ctx.fillRect(x, y, width, Math.max(1, rect.height))
    }
  }

  function paintMinimap(canvas) {
    if (!canvas.available) return
    const ctx = canvas.getContext("2d")
    if (ctx === null) return
    const w = canvas.width, h = canvas.height
    ctx.clearRect(0, 0, w, h)
    ctx.fillStyle = Ui.solid("background_0")
    ctx.fillRect(0, 0, w, h)

    const starts = root.host._lineStarts
    const count = starts.length
    const body = Math.max(1, h - 8)
    const innerW = Math.max(1, w - 8)
    // Draw the real glyph distribution, one sampled line at a time. This is
    // deliberately a density map rather than a length bar: indentation, word
    // groups and punctuation all survive at a scale where letters cannot.
    // Contiguous glyphs become one rect per run instead of one per pixel, so
    // a wide map costs a handful of draws per sampled line.
    if (count > 0) {
      const stride = Math.max(1, Math.ceil(count / 900))
      const band = Math.max(1, Math.min(3, Math.round(body / Math.max(1, count / stride))))
      ctx.fillStyle = Ui.tint("foreground_1", 0.34)
      for (let i = 0; i < count; i += stride) {
        const start = Model.lineOffset(starts, i)
        const end = i + 1 < count ? Model.lineOffset(starts, i + 1) - 1 : root.host.editor.length
        const len = Math.max(0, end - start)
        if (len === 0) continue
        const y = 4 + (i / Math.max(1, count - 1)) * (body - 1)
        const line = root.host.editor.getText(start, end)
        let runStart = -1
        for (let x = 0; x < innerW; x++) {
          const at = Math.min(len - 1, Math.floor(x / innerW * len))
          const ch = line.charAt(at)
          const blank = ch === " " || ch === "\t" || ch === "\n" || ch === "\r"
          if (!blank && runStart < 0) runStart = x
          else if (blank && runStart >= 0) {
            ctx.fillRect(4 + runStart, y, x - runStart, band)
            runStart = -1
          }
        }
        if (runStart >= 0) ctx.fillRect(4 + runStart, y, innerW - runStart, band)
      }
    }
  }

  // The viewport box is the only part that moves while scrolling. Keeping it
  // on its own canvas means a wheel step repaints one small outline instead
  // of rescanning the whole document.
  function paintMinimapViewport(canvas) {
    if (!canvas.available) return
    const ctx = canvas.getContext("2d")
    if (ctx === null) return
    const w = canvas.width, h = canvas.height
    ctx.clearRect(0, 0, w, h)
    const body = Math.max(1, h - 8)
    const maxY = Math.max(1, root.surface.viewItem.contentHeight)
    const vy = 4 + (root.surface.viewItem.contentY / maxY) * body
    const vh = Math.min(body, Math.max(6, (root.surface.viewItem.height / maxY) * body))
    ctx.fillStyle = Ui.tint("accent", 0.2)
    ctx.fillRect(2, vy, w - 4, vh)
    ctx.strokeStyle = Ui.tint("accent", 0.6)
    ctx.lineWidth = 1
    ctx.strokeRect(2.5, vy + 0.5, w - 5, vh - 1)
  }

  // The minimap moves the viewport and nothing else. The caret and any
  // selection belong to the document, not to the view: dragging the map past
  // them leaves them on their line. Revealing the caret here would also pull
  // the viewport straight back to it, undoing the scroll.
  function scrollMinimap(fraction) {
    root.host._followingCursorScroll = false
    const f = Math.max(0, Math.min(1, Number(fraction) || 0))
    const maxY = Math.max(0, root.surface.viewItem.contentHeight - root.surface.viewItem.height)
    root.surface.scrollAnimationItem.stop()
    root.host._scrollTarget = f * maxY
    root.surface.viewItem.contentY = f * maxY
  }

  // Everything a wheel event carries, in the editor's own travel units. A
  // 120-unit angle detent is authoritative over any pixel axis beside it: a
  // Wayland mouse can report both, and a device typed as a touchpad may still
  // send detents. A real pixel stream follows its device instead — a touchpad
  // keeps its resolution, and a coarse mouse with no angle detent is scaled
  // up to a detent's worth so one notch is not a single line.
  function _stepScroll(frameTime) {
    const dt = frameTime === undefined ? root.surface.scrollAnimationItem.frameTime : frameTime
    const maxY = Math.max(0, root.surface.viewItem.contentHeight - root.surface.viewItem.height)
    const target = Math.max(0, Math.min(maxY, root.host._scrollTarget))
    const next = Model.scrollStep(root.surface.viewItem.contentY, target, dt, 30, 1200)
    if (Math.abs(target - next) < 0.5) {
      root.surface.viewItem.contentY = target
      root.host._scrollTarget = target
      root.surface.scrollAnimationItem.stop()
      return
    }
    root.surface.viewItem.contentY = Math.max(0, Math.min(maxY, next))
  }

  // Enter copies the indentation of the text before the caret, which becomes
  // the previous line once the break lands. A caret inside the indent keeps
  // only the part that stays above. No indent returns false so the editor's
  // own newline handles the line.
  // Read only the whitespace run, never the rest of the line: a caret at the

  // A reveal is a scroll like any other. A distant jump — PageDown, a
  // go-to-line, a click far below — rides the wheel's tween; a line or two is
  // ordinary typing and lands immediately so the caret never trails the edit.
  function _stepCursorScroll() {
    if (!root.host._followingCursorScroll || root.host._writingCursorScroll) return
    const done = Math.abs(root.host._cursorDocY - root.host._cursorScrollEnd) < 0.1
    const position = done ? root.host._scrollTarget
      : root.host._cursorDocY * root.host._cursorScrollScale + root.host._cursorScrollOffset
    root.host._writingCursorScroll = true
    root.surface.viewItem.contentY = Math.max(0, Math.min(root.surface.viewItem.contentHeight - root.surface.viewItem.height, position))
    root.host._writingCursorScroll = false
    if (done) root.host._followingCursorScroll = false
  }

  function _revealY(y, cursorY) {
    const maxY = Math.max(0, root.surface.viewItem.contentHeight - root.surface.viewItem.height)
    const target = Math.max(0, Math.min(maxY, Number(y) || 0))
    const travel = target - root.surface.viewItem.contentY
    const cursorTravel = cursorY - root.host._cursorDocY
    // At scrolloff, the caret glide drives the viewport as well. While both
    // travel one row together the highlighted row stays fixed on screen.
    if (root.host.vimCursorBlock && root.host.vimScrolloff > 0 && MotionPolicy.enabled
        && root.host.chromeReady && root.host._cursorGlide && !root.host._typing
        && Math.abs(travel) > 0.1 && Math.abs(travel) <= root.surface.viewItem.height / 2
        && Math.abs(cursorTravel) > 0.1 && travel * cursorTravel > 0) {
      root.surface.scrollAnimationItem.stop()
      root.host._scrollTarget = target
      root.host._cursorScrollEnd = cursorY
      root.host._cursorScrollScale = travel / cursorTravel
      root.host._cursorScrollOffset = root.surface.viewItem.contentY - root.host._cursorDocY * root.host._cursorScrollScale
      root.host._followingCursorScroll = true
      return
    }
    root.host._followingCursorScroll = false
    if (!MotionPolicy.enabled
        || (root.host._useVirtualEditor && Math.abs(travel) > root.surface.viewItem.height)
        || Math.abs(travel) <= root.host.editorLineHeight * 2) {
      root.surface.scrollAnimationItem.stop()
      root.host._scrollTarget = target
      root.surface.viewItem.contentY = target
      return
    }
    root.host._scrollTarget = target
    if (!root.surface.scrollAnimationItem.running) root.surface.scrollAnimationItem.start()
  }

  function _revealCursor() {
    if (root.host.editor === null || root.host.editor === undefined || !root.host.editor.visible) return
    const rect = root.host.editor.positionToRectangle(root.host.displayCursorPosition)
    const top = root.host.editor.y + rect.y
    const bottom = top + Math.max(1, rect.height)
    // scrolloff is a cursor-motion margin, not a general scroll limit: the
    // viewport reserves that many text rows around the caret whenever a
    // motion reveals it. Zero restores the editor's ordinary 20px inset.
    const margin = root.host.vimEnabled && root.host.vimScrolloff > 0
      ? Math.min(root.host.vimScrolloff * root.host.editorLineHeight,
        Math.max(0, (root.surface.viewItem.height - rect.height) / 2)) : 20
    // scrolloff is vertical only. A large value must not turn the horizontal
    // reveal into a page jump when a long unwrapped line is entered.
    const horizontalPad = 20
    if (top < root.surface.viewItem.contentY + margin) {
      root._revealY(top - margin, rect.y)
    } else if (bottom > root.surface.viewItem.contentY + root.surface.viewItem.height - margin) {
      root._revealY(bottom + margin - root.surface.viewItem.height, rect.y)
    } else if (root.host._followingCursorScroll && Math.abs(rect.y - root.host._cursorScrollEnd) > 0.1) {
      root.host._followingCursorScroll = false
    }
    if (!root.host.wordWrap) {
      const left = root.host.editor.x + rect.x
      const right = left + Math.max(1, rect.width)
      const maxX = Math.max(0, root.surface.viewItem.contentWidth - root.surface.viewItem.width)
      if (left < root.surface.viewItem.contentX + horizontalPad) {
        root.surface.viewItem.contentX = Math.min(maxX, Math.max(0, left - horizontalPad))
      } else if (right > root.surface.viewItem.contentX + root.surface.viewItem.width - horizontalPad) {
        root.surface.viewItem.contentX = Math.min(maxX,
          Math.max(0, right + horizontalPad - root.surface.viewItem.width))
      }
    }
  }
  // The first logical line that can intersect the viewport. Every line is
  // found by searching the line starts rather than dividing by the row
  // height: a rounded row height drifts by a row every few thousand lines,
  // and past that point the gutter would start painting below the viewport
  // top instead of at it.
  function _visibleFrom(starts) {
    const visibleTop = root.surface.viewItem.contentY - root.host.editor.y
    let low = 0
    let high = starts.length - 1
    while (low < high) {
      const mid = (low + high + 1) >> 1
      const y = root.host.editor.positionToRectangle(Model.lineOffset(starts, mid)).y
      if (y <= visibleTop) low = mid
      else high = mid - 1
    }
    return Math.max(0, low - 1)
  }

  function paintGutter(canvas) {
    if (!canvas.available) return
    const ctx = canvas.getContext("2d")
    if (ctx === null) return
    ctx.clearRect(0, 0, canvas.width, canvas.height)
    if (!root.host.showLineNumbers || root.host._lineStarts.length === 0) return

    const starts = root.host._lineStarts
    const first = root._visibleFrom(starts)
    ctx.fillStyle = Ui.tint("foreground_1", 0.55)
    ctx.font = root.host.fontSize + "px " + JSON.stringify(root.host.editorFont)
    ctx.textAlign = "right"
    ctx.textBaseline = "middle"
    const right = canvas.width - 8
    for (let i = first; i < starts.length; i++) {
      const rect = root.host.editor.positionToRectangle(Model.lineOffset(starts, i))
      const height = Math.max(1, rect.height)
      const y = root.host.editor.y + rect.y - root.surface.viewItem.contentY
      if (y > root.surface.viewItem.height) break
      if (y + height >= 0) ctx.fillText(String(i + 1), right, y + height / 2)
    }
  }

  // One change bar at a row's top edge: a solid bar for a line that exists,
  // a triangle for the seam where removed lines used to be. Ease the slide
  // so the bar crosses the clipped edge early and slows into place.
  function _paintDiffBar(ctx, mark, y, height, progress) {
    const remaining = 1 - progress
    const offset = -8 * remaining * remaining * remaining
    if (mark === "added" || mark === "modified") {
      ctx.fillStyle = mark === "added" ? Ui.solid("green") : Ui.solid("yellow")
      ctx.fillRect(1 + offset, y + 1, 3, Math.max(2, height - 2))
      return
    }
    if (mark !== "deleted" && mark !== "deletedEnd") return
    ctx.fillStyle = Ui.solid("red")
    ctx.beginPath()
    if (mark === "deleted") {
      ctx.moveTo(1 + offset, y)
      ctx.lineTo(7 + offset, y)
      ctx.lineTo(1 + offset, y + 6)
    } else {
      ctx.moveTo(1 + offset, y + height)
      ctx.lineTo(7 + offset, y + height)
      ctx.lineTo(1 + offset, y + height - 6)
    }
    ctx.closePath()
    ctx.fill()
  }

  function paintDiffBars(canvas) {
    if (!canvas.available) return
    const ctx = canvas.getContext("2d")
    if (ctx === null) return
    ctx.clearRect(0, 0, canvas.width, canvas.height)
    if (root.host._lineStarts.length === 0) return

    const starts = root.host._lineStarts
    const first = root._visibleFrom(starts)
    const marks = root.host._diffMarks
    const slides = root.host._diffSlides
    const leaving = root.host._diffLeaving
    for (let i = first; i < starts.length; i++) {
      const rect = root.host.editor.positionToRectangle(Model.lineOffset(starts, i))
      const height = Math.max(1, rect.height)
      const y = root.host.editor.y + rect.y - root.surface.viewItem.contentY
      if (y > root.surface.viewItem.height) break
      if (y + height < 0) continue
      const transition = root.host._largeDocument ? root.host._largeDiffSlides[i] : undefined
      if (transition && transition.exit > 0) {
        root._paintDiffBar(ctx, transition.leaving, y, height, transition.exit)
      }
      const ghost = leaving[i]
      if (ghost !== undefined && ghost.slide > 0) {
        root._paintDiffBar(ctx, ghost.mark, y, height, ghost.slide)
      }
      const mark = root.host._largeDocument
        ? Model.diffRunMark(root.host._largeDiffRuns, i)
        : i < marks.length ? marks[i] : ""
      const slide = root.host._largeDocument ? (transition?.enter ?? 1) : (i < slides.length ? slides[i] : 1)
      if (mark !== "" && slide > 0) {
        root._paintDiffBar(ctx, mark, y, height, slide)
      }
    }
  }

}
