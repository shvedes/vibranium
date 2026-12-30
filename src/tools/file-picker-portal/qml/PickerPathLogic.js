// Pure path-field query and completion helpers for the portal file picker.
//
// Extracted from FilePickerWindow.qml. Everything here is data in, data out:
// splitting the typed draft into a directory/prefix pair and projecting a
// backend directory listing into at most 12 matching folder suggestions.
.pragma library

function pathQuery(raw, dir, home, model) {
  const text = String(raw ?? "")
  if (text.trim() === "") return { base: dir, prefix: "" }
  const expanded = model.expandHome(text, home)
  const absolute = model.isAbsolutePath(expanded) ? expanded : model.joinPath(dir, expanded)
  if (text.endsWith("/")) return { base: model.normalizePath(absolute), prefix: "" }
  return { base: model.parentPath(absolute), prefix: model.basename(absolute) }
}

function completions(entries, prefix, currentDir, model, limit) {
  const out = []
  const source = Array.isArray(entries) ? entries : []
  const lowered = String(prefix ?? "").toLowerCase()
  const cap = Number.isFinite(limit) && limit > 0 ? limit : 12
  for (let i = 0; i < source.length && out.length < cap; i++) {
    const entry = source[i]
    if (entry?.isDir !== true) continue
    const name = String(entry.name ?? "")
    if (!name.toLowerCase().startsWith(lowered)) continue
    const path = String(entry.path ?? "")
    if (model.normalizePath(path) === currentDir) continue
    out.push({ name: name, path: path, icon: "file-folder" })
  }
  // Folders first, then name: the backend already emits that order.
  return out
}

if (typeof module !== "undefined") {
  module.exports = {
    pathQuery: pathQuery,
    completions: completions
  }
}
