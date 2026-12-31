// Pure selection and accept-path helpers for the portal file picker.
//
// Extracted from FilePickerWindow.qml. Data in, data out: modifier-aware
// selection updates, visual-step index arithmetic, save-target resolution,
// pending-select lookup and stat-gate verdicts. No Qt/Quickshell imports;
// `Qt` modifier constants and `model` are injected by the controller.
.pragma library

function selectionForIndex(rows, index, modifiers, state, qt) {
  const row = rows[index]
  if (row === undefined || row === null) return null
  const ctrl = (modifiers & qt.ControlModifier) !== 0
  const shift = (modifiers & qt.ShiftModifier) !== 0
  const next = {
    selectedPath: row.path,
    selectedPaths: state.selectedPaths,
    anchorIndex: state.anchorIndex,
    anchorPath: state.anchorPath
  }
  if (state.multiple && shift && state.anchorIndex >= 0) {
    const from = Math.min(state.anchorIndex, index)
    const to = Math.max(state.anchorIndex, index)
    const range = []
    for (let i = from; i <= to; i++) range.push(rows[i].path)
    next.selectedPaths = range
    return next
  }
  if (state.multiple && ctrl) {
    const list = state.selectedPaths.slice()
    const at = list.indexOf(row.path)
    if (at >= 0) list.splice(at, 1)
    else list.push(row.path)
    next.selectedPaths = list
    if (list.length === 0) next.selectedPath = ""
    next.anchorIndex = index
    next.anchorPath = row.path
    return next
  }
  next.selectedPaths = [row.path]
  next.anchorIndex = index
  next.anchorPath = row.path
  return next
}

function moveIndex(rows, selectedPath, delta) {
  if (rows.length === 0) return -1
  let at = -1
  for (let i = 0; i < rows.length; i++) {
    if (rows[i].path === selectedPath) {
      at = i
      break
    }
  }
  // With no current row, Down selects the first entry and Up the last.
  if (at < 0) return delta > 0 ? 0 : rows.length - 1
  return Math.max(0, Math.min(rows.length - 1, at + delta))
}

function selectedFilePaths(rows, selectedPaths) {
  const files = Object.create(null)
  for (let i = 0; i < rows.length; i++) {
    const row = rows[i]
    if (row.isDir !== true) files[row.path] = true
  }
  const out = []
  for (let i = 0; i < selectedPaths.length; i++) {
    const p = selectedPaths[i]
    if (files[p] === true) out.push(p)
  }
  return out
}

function rowForPath(rows, path) {
  for (let i = 0; i < rows.length; i++) {
    if (rows[i].path === path) return rows[i]
  }
  return null
}

function selectAll(rows) {
  const next = []
  for (let i = 0; i < rows.length; i++) next.push(rows[i].path)
  return {
    selectedPaths: next,
    selectedPath: next.length > 0 ? next[next.length - 1] : "",
    anchorIndex: next.length > 0 ? 0 : -1,
    anchorPath: next.length > 0 ? next[0] : ""
  }
}

function pendingIndex(rows, wanted) {
  for (let i = 0; i < rows.length; i++) {
    if (rows[i].path === wanted) return i
  }
  return -1
}

function saveTarget(raw, dir, home, model) {
  const text = String(raw ?? "").trim()
  if (text === "") return ""
  const expanded = model.expandHome(text, home)
  const absolute = model.isAbsolutePath(expanded)
    ? expanded : model.joinPath(dir, expanded)
  return model.normalizePath(absolute, dir)
}

function validatePaths(entries, expectDirs, folderPath) {
  const paths = []
  const keys = []
  for (let i = 0; i < entries.length; i++) {
    const entry = entries[i]
    if (entry === null || entry === undefined) continue
    paths.push(String(entry.path ?? ""))
    keys.push(String(entry.pathKey ?? ""))
  }
  return {
    paths: paths,
    keys: keys,
    finishPaths: folderPath !== null ? [folderPath] : paths,
    finishKeys: folderPath !== null ? [keys[0] ?? ""] : keys
  }
}

if (typeof module !== "undefined") {
  module.exports = {
    selectionForIndex: selectionForIndex,
    moveIndex: moveIndex,
    selectedFilePaths: selectedFilePaths,
    rowForPath: rowForPath,
    selectAll: selectAll,
    pendingIndex: pendingIndex,
    saveTarget: saveTarget,
    validatePaths: validatePaths
  }
}
