.pragma library

// Pure geometry, path-validity and payload rules shared by the File Manager's
// drag/drop routing. The QML window and FileManagerDragRouting.qml own all
// live state and view lookups; this module never reads or writes QML objects
// other than coordinate mapping through the supplied `content` item.

function pointInRect(rect, x, y) {
  return x >= rect.x && y >= rect.y
    && x <= rect.x + rect.width && y <= rect.y + rect.height
}

function contentRect(item, content) {
  const point = item.mapToItem(content, 0, 0)
  return { x: point.x, y: point.y, width: item.width, height: item.height }
}

// Whether `folder` is `path` itself or a descendant of it (so `path` is the
// prospective ancestor). Normalization is injected so the rule is testable
// without the native FilePickerModel.
function pathNestsIn(path, folder, normalize) {
  const norm = typeof normalize === "function"
    ? normalize : (value) => String(value ?? "")
  const clean = norm(String(path ?? ""))
  const target = norm(String(folder ?? ""))
  if (clean === "" || target === "") return false
  return target === clean || target.startsWith(clean + "/")
}

// A destination folder must not be one of the dragged folders or inside one,
// and at least one dragged entry must leave its current folder.
function dropFolderValid(paths, target, opts) {
  const folder = String(target ?? "")
  if (folder === "") return false
  const nestsIn = opts.nestsIn
  const parentPath = opts.parentPath
  let moves = 0
  for (let i = 0; i < paths.length; i++) {
    const source = String(paths[i] ?? "")
    if (nestsIn(source, folder)) return false
    if (parentPath(source) !== folder) moves++
  }
  return moves > 0
}

// Pick the first candidate folder that satisfies dropFolderValid. Both the
// local drag hover and external URL drops resolve their row destination
// through this one rule.
function chooseDropFolder(paths, candidates, opts) {
  for (let i = 0; i < candidates.length; i++) {
    const candidate = candidates[i]
    if (candidate === null || candidate === undefined) continue
    if (dropFolderValid(paths, candidate.path, opts)) return candidate
  }
  return null
}

// Which pane owns a pointer position for an in-window drag. A tab hover is
// resolved before this in the caller because a tab has its own destination.
function dropPaneAt(x, y, opts) {
  const splitTop = opts.splitRect.y + opts.splitTop
  if (opts.sourcePane === "main"
      && x >= opts.splitRect.x && x <= opts.splitRect.x + opts.splitRect.width
      && y >= splitTop && y <= opts.splitRect.y + opts.splitRect.height)
    return "split"
  if (opts.sourcePane === "split"
      && pointInRect(opts.mainRect, x, y)) return "main"
  return ""
}

// Local absolute paths are URI-encoded per segment; network URIs are kept as
// written (GVfs already percent-encoded them). Any other path refuses the
// native drag by returning an empty payload. CRLF per RFC 2483.
function externalFileUris(paths, opts) {
  if (paths.length === 0) return ""
  const uris = []
  for (let i = 0; i < paths.length; i++) {
    const text = String(paths[i] ?? "")
    if (text.startsWith("/")) uris.push(opts.toUri(text))
    else if (opts.isRemote(text)) uris.push(text)
    else return ""
  }
  return uris.join("\r\n") + "\r\n"
}

function sourcesNotInDestination(paths, destination, parentPath) {
  return paths.filter(path => parentPath(String(path ?? "")) !== destination)
}

function isCopyModifiers(modifiers, controlModifier) {
  return (modifiers & controlModifier) !== 0
}
