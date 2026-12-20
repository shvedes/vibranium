pragma ComponentBehavior: Bound

import QtQuick
import "TextEditorModel.mjs" as Model
import "TextEditorBuffer.mjs" as Buffer

// A native TextEdit shapes only the paragraphs around the viewport. All
// public offsets refer to the document, including the caret and selection.
FocusScope {
  id: root

  required property Flickable viewport
  required property font font
  required property int wrapMode
  required property color color
  required property color selectionColor
  required property color selectedTextColor

  property var _buffer: new Buffer.TextBuffer("")
  property int length: 0
  property var lineStarts: [0]
  property int byteCount: 0

  property int cursorPosition: 0
  property int _anchor: 0
  readonly property int selectionStart: Math.min(root._anchor, root.cursorPosition)
  readonly property int selectionEnd: Math.max(root._anchor, root.cursorPosition)
  readonly property string selectedText: root._buffer.slice(root.selectionStart, root.selectionEnd)
  readonly property int effectiveHorizontalAlignment: page.effectiveHorizontalAlignment
  readonly property real contentWidth: Math.max(root._widest, page.contentWidth)
  readonly property real contentHeight: root._pageY(root._pageCount)

  signal documentEdited(var edit, int before, int after, var previousLines)
  signal keyPressed(var event)
  signal viewportShift(real delta)

  property int _linesPerPage: 96
  readonly property int _pageCount: Math.max(1, Math.ceil(root.lineStarts.length / root._linesPerPage))
  property real _rowEstimate: Math.max(1, metrics.height)
  property var _measured: []
  property real _widest: 0
  property int _firstPage: 0
  property int _lastPage: 0
  property int _start: 0
  property int _end: 0
  property string _pageText: ""
  property bool _updating: false
  property bool _installing: false

  FontMetrics {
    id: metrics
    font: root.font
  }

  function buildLineIndex(parts, total) {
    return Buffer.LineIndex.fromParts(parts, total)
  }

  function loadDocument(value, starts, bytes, widthEstimate) {
    root._installBuffer(new Buffer.TextBuffer(value), String(value ?? "").length,
      starts, bytes, widthEstimate)
  }

  function loadDocumentParts(parts, total, starts, bytes, widthEstimate) {
    root._installBuffer(new Buffer.TextBuffer(parts), total, starts, bytes, widthEstimate)
  }

  function _installBuffer(buffer, total, starts, bytes, widthEstimate) {
    root._installing = true
    root._updating = true
    root._anchor = 0
    root.cursorPosition = 0
    const lineStarts = starts instanceof Buffer.LineIndex
      ? starts : new Buffer.LineIndex(starts)
    // Wide documents have fewer paragraphs per page, keeping the visible
    // window of text affordable to shape.
    const average = Math.max(1, total / lineStarts.length)
    root._linesPerPage = Math.max(1, Math.min(96, Math.floor(16384 / average)))
    root.lineStarts = lineStarts
    root.byteCount = bytes
    root._widest = widthEstimate
    root._measured = []
    root._rowEstimate = Math.max(1, metrics.height)
    root._buffer = buffer
    root.length = root._buffer.length
    page.horizontalAlignment = undefined
    root._updating = false
    root._showPage(0)
    page.horizontalAlignment = page.effectiveHorizontalAlignment
    root._installing = false
  }

  function documentText() { return root._buffer.text() }
  // The live chunk array. Buffer replacements always allocate a fresh
  // array, so a snapshot taken here stays valid after later edits.
  function documentParts() { return root._buffer.parts }
  function matchesText(value) { return root._buffer.equals(value) }
  function matchesParts(parts) { return root._buffer.equalsParts(parts) }
  function getText(start, end) { return root._buffer.slice(start, end) }

  function clear() {
    root.loadDocument("", [0], 0, 0)
  }

  // Unseen pages use the estimated row height. Measured pages contribute
  // their actual height, including wrapped rows.
  // The sparse adjustments keep the scroll extent cheap to update.
  function _pageY(index) {
    const rows = Math.min(root.lineStarts.length, index * root._linesPerPage)
    const measured = root._measured
    let low = 0
    let high = measured.length
    while (low < high) {
      const mid = (low + high) >> 1
      if (measured[mid].index < index) low = mid + 1
      else high = mid
    }
    return rows * root._rowEstimate + (low > 0 ? measured[low - 1].sum : 0)
  }

  function _pageAt(y) {
    let low = 0
    let high = root._pageCount - 1
    while (low < high) {
      const mid = (low + high + 1) >> 1
      if (root._pageY(mid) <= y) low = mid
      else high = mid - 1
    }
    return low
  }

  function _offsetAtPage(index) {
    const line = index * root._linesPerPage
    return line < root.lineStarts.length ? Model.lineOffset(root.lineStarts, line) : root.length
  }

  function _pageAtOffset(position) {
    return Math.floor((Model.lineForOffset(root.lineStarts, position) - 1) / root._linesPerPage)
  }

  function _measurePages() {
    if (root._lastPage <= root._firstPage) return
    const heights = root._measured.filter(entry =>
      entry.index < root._firstPage || entry.index >= root._lastPage)
    let localY = 0
    for (let index = root._firstPage; index < root._lastPage; index++) {
      const next = index + 1
      const endY = next === root._pageCount ? page.contentHeight
        : page.positionToRectangle(root._offsetAtPage(next) - root._start).y
      const rows = Math.min(root._linesPerPage, root.lineStarts.length - index * root._linesPerPage)
      heights.push({ index: index, delta: Math.max(1, endY - localY) - rows * root._rowEstimate })
      localY = endY
    }
    heights.sort((a, b) => a.index - b.index)
    let sum = 0
    for (const entry of heights) {
      sum += entry.delta
      entry.sum = sum
    }
    root._measured = heights
    if (root.wrapMode === TextEdit.NoWrap) root._widest = Math.max(root._widest, page.contentWidth)
  }

  function _showPage(index) {
    if (root._updating) return
    root._updating = true
    root._firstPage = Math.max(0, index - 1)
    const visiblePages = Math.ceil(root.viewport.height / (root._rowEstimate * root._linesPerPage))
    root._lastPage = Math.min(root._pageCount, index + Math.max(3, visiblePages + 2))
    root._start = root._offsetAtPage(root._firstPage)
    root._end = root._offsetAtPage(root._lastPage)
    root._pageText = root._buffer.slice(root._start, root._end)
    page.text = root._pageText
    root._pageText = page.text
    root._applySelection()
    root._measurePages()
    root._updating = false
  }

  function syncViewport() {
    if (root._updating || root._installing || page.inputMethodComposing) return
    const top = Math.max(0, root.viewport.contentY - root.y)
    const index = root._pageAt(top)
    const hasBelow = root._lastPage === root._pageCount
      || top + root.viewport.height < root._pageY(root._lastPage - 1)
    if (root._lastPage > 0 && index >= root._firstPage
        && (index > root._firstPage || index === 0) && hasBelow) return
    const before = root._pageY(index)
    root._showPage(index)
    const shift = root._pageY(index) - before
    if (shift !== 0) root.viewportShift(shift)
  }

  function _geometryChanged() {
    if (!root.visible || root._installing || root._updating || root._lastPage === 0) return
    root._measurePages()
  }

  function _resetGeometry() {
    if (!root.visible || root._installing) return
    const index = root._pageAt(Math.max(0, root.viewport.contentY - root.y))
    const before = root._pageY(index)
    root._measured = []
    root._rowEstimate = Math.max(1, metrics.height)
    root._measurePages()
    const shift = root._pageY(index) - before
    if (shift !== 0) root.viewportShift(shift)
  }

  onFontChanged: Qt.callLater(root._resetGeometry)
  onWidthChanged: if (root.wrapMode !== TextEdit.NoWrap) Qt.callLater(root._resetGeometry)
  onWrapModeChanged: Qt.callLater(root._resetGeometry)

  function positionToRectangle(position) {
    if (position >= root._start && (position < root._end || root._lastPage === root._pageCount)) {
      const rect = page.positionToRectangle(Math.min(page.length, position - root._start))
      return Qt.rect(rect.x, root._pageY(root._firstPage) + rect.y, rect.width, rect.height)
    }
    const line = Model.lineForOffset(root.lineStarts, position) - 1
    const index = Math.floor(line / root._linesPerPage)
    const y = root._pageY(index) + (line % root._linesPerPage) * root._rowEstimate
    return Qt.rect(0, y, 1, root._rowEstimate)
  }

  function positionAt(x, y) {
    const startY = root._pageY(root._firstPage)
    if (y >= startY && (y < root._pageY(root._lastPage) || root._lastPage === root._pageCount)) {
      return root._start + page.positionAt(x, y - startY)
    }
    return root._offsetAtPage(root._pageAt(y))
  }

  function _local(position) {
    return Math.max(0, Math.min(page.length, position - root._start))
  }

  function _applySelection() {
    const at = root._local(root.cursorPosition)
    const anchor = root._local(root._anchor)
    if (anchor !== at) page.select(anchor, at)
    else {
      page.cursorPosition = at
      page.deselect()
    }
  }

  function _ensureCaretPage() {
    const index = root._pageAtOffset(root.cursorPosition)
    if (index < root._firstPage || index >= root._lastPage
        || (index === root._firstPage && index > 0)
        || (index === root._lastPage - 1 && root._lastPage < root._pageCount)) {
      root._showPage(index)
    }
  }

  function _setSelection(anchor, position) {
    root._updating = true
    root._anchor = Math.max(0, Math.min(root.length, anchor))
    root.cursorPosition = Math.max(0, Math.min(root.length, position))
    root._updating = false
    root._ensureCaretPage()
    root._updating = true
    root._applySelection()
    root._updating = false
  }

  function select(first, last) { root._setSelection(first, last) }
  function selectAll() { root._setSelection(0, root.length) }
  function deselect() { root._setSelection(root.cursorPosition, root.cursorPosition) }

  onCursorPositionChanged: {
    if (!root._updating) root._setSelection(root.cursorPosition, root.cursorPosition)
  }

  function _updateDocument(start, end, added, position, fromPage) {
    const removed = root._buffer.slice(start, end)
    if (removed === added) return
    // Include the adjacent UTF-16 code units in case the change joins or
    // separates a surrogate pair at a replacement boundary.
    const left = root._buffer.slice(Math.max(0, start - 1), start)
    const right = root._buffer.slice(end, Math.min(root.length, end + 1))
    const bytes = Model.byteLength(left + added + right)
      - Model.byteLength(left + removed + right)
    const before = root.cursorPosition
    const previousLines = root.lineStarts
    const oldCount = previousLines.length
    const index = root._pageAtOffset(start)
    root._updating = true
    root.lineStarts = root.lineStarts.replace(start, end, added)
    root._buffer.replace(start, end, added)
    root.length = root._buffer.length
    root.byteCount += bytes
    root._anchor = position
    root.cursorPosition = position
    root.documentEdited([start, removed, added], before, position, previousLines)
    root._updating = false
    if (root.lineStarts.length !== oldCount) {
      root._measured = root._measured.filter(entry => entry.index < index)
    }
    if (fromPage) {
      root._end += added.length - removed.length
      if (root.lineStarts.length === oldCount) root._measurePages()
      else Qt.callLater(root._rebaseAfterLineEdit)
    } else {
      root._showPage(root._pageAtOffset(position))
    }
  }

  function _rebaseAfterLineEdit() {
    if (!root.visible) return
    const position = root.cursorPosition
    const y = root.positionToRectangle(position).y
    root._showPage(root._pageAtOffset(position))
    const shift = root.positionToRectangle(position).y - y
    if (shift !== 0) root.viewportShift(shift)
  }

  function insert(position, value) {
    const text = String(value).replace(/\r\n?/g, "\n")
    const cursor = root.cursorPosition >= position ? root.cursorPosition + text.length : root.cursorPosition
    root._updateDocument(position, position, text, cursor, false)
  }

  function replaceRange(start, end, value) {
    root._updateDocument(start, end, value, start + value.length, false)
  }

  function remove(start, end) {
    const cursor = root.cursorPosition <= start ? root.cursorPosition
      : Math.max(start, root.cursorPosition - (end - start))
    root._updateDocument(start, end, "", cursor, false)
  }

  function _nativeEdit() {
    if (root._updating) return
    const next = page.text
    const edit = Model.changedRange(root._pageText, next)
    if (edit === null) return
    root._pageText = next
    root._updateDocument(root._start + edit.start, root._start + edit.oldEnd,
      next.slice(edit.start, edit.newEnd), root._start + page.cursorPosition, true)
  }

  function _nativeSelection() {
    if (root._updating || page.text !== root._pageText) return
    root._updating = true
    const end = root._start + page.cursorPosition
    const anchor = root._start + (page.cursorPosition === page.selectionStart
      ? page.selectionEnd : page.selectionStart)
    if (root._local(root._anchor) !== anchor - root._start || anchor === end) root._anchor = anchor
    root.cursorPosition = end
    root._updating = false
  }

  function _nativeKey(event) {
    root.keyPressed(event)
    if (event.accepted) return
    if (event.matches(StandardKey.SelectAll)) {
      root.selectAll()
      event.accepted = true
      return
    }
    if (event.matches(StandardKey.MoveToStartOfDocument)
        || event.matches(StandardKey.MoveToEndOfDocument)
        || event.matches(StandardKey.SelectStartOfDocument)
        || event.matches(StandardKey.SelectEndOfDocument)) {
      const start = event.matches(StandardKey.MoveToStartOfDocument)
        || event.matches(StandardKey.SelectStartOfDocument)
      const position = start ? 0 : root.length
      const extend = (event.modifiers & Qt.ShiftModifier) !== 0
      root._setSelection(extend ? root._anchor : position, position)
      event.accepted = true
      return
    }
    root._ensureCaretPage()
    if (root.selectionStart < root._start || root.selectionEnd > root._end) {
      let value = event.text
      if (event.matches(StandardKey.Paste)) value = vbTextEditor.clipboardText
      else if (event.matches(StandardKey.Cut)) {
        vbTextEditor.clipboardText = root.selectedText
        value = ""
      }
      else if (event.key === Qt.Key_Backspace || event.key === Qt.Key_Delete) value = ""
      else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) value = "\n"
      else if (value === "" || (event.modifiers & (Qt.ControlModifier | Qt.MetaModifier)) !== 0) return
      const at = root.selectionStart
      root._updateDocument(at, root.selectionEnd, value, at + value.length, false)
      event.accepted = true
    }
  }

  TextEdit {
    id: page
    y: root._pageY(root._firstPage)
    width: root.width
    height: Math.max(contentHeight, root.viewport.height)
    font: root.font
    color: root.color
    selectionColor: root.selectionColor
    selectedTextColor: root.selectedTextColor
    wrapMode: root.wrapMode
    textFormat: TextEdit.PlainText
    focus: true
    selectByMouse: true
    cursorVisible: false
    cursorDelegate: Item {}
    onTextChanged: root._nativeEdit()
    onCursorPositionChanged: root._nativeSelection()
    onSelectionStartChanged: root._nativeSelection()
    onSelectionEndChanged: root._nativeSelection()
    onInputMethodComposingChanged: if (!inputMethodComposing) root.syncViewport()
    onContentHeightChanged: Qt.callLater(root._geometryChanged)
    Keys.onShortcutOverride: event => {
      if (event.matches(StandardKey.Undo) || event.matches(StandardKey.Redo)) event.accepted = true
    }
    Keys.onPressed: event => root._nativeKey(event)
  }
}
