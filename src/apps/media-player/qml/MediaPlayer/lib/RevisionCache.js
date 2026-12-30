// Bounded cache of thumbnail revision tokens keyed by normalized file URL.
//
// The media player window is the single writer: a successful save calls
// `invalidate` and replaces its `_thumbnailRevisions` property with the
// returned map, so every card bound to `versionedSource` retires its old
// request and the pixmap cache cannot serve a stale preview. Pure functions,
// no Qt state.
.pragma library

function create() {
  return {}
}

// Version a source URL with its revision token, or return the source unchanged
// when no save has invalidated anything yet. The local reader ignores the
// query; the pixmap cache includes it.
function versioned(source, normalizedUrl, revisions) {
  if (source === "" || revisions === null || revisions === undefined) return source
  const revision = revisions[normalizedUrl]
  return revision === undefined ? source : normalizedUrl + "?vb-thumbnail=" + revision
}

// Publish a fresh token for `url` inside the bounded 64-entry cache. Returns
// the replacement map object so QML's property assignment notifies consumers.
function invalidate(revisions, url, stamp, limit) {
  const next = {}
  const entries = []
  if (revisions !== null && revisions !== undefined) {
    for (const key of Object.keys(revisions)) entries.push([key, revisions[key]])
  }
  const existing = entries.findIndex(e => e[0] === url)
  if (existing >= 0) entries.splice(existing, 1)
  entries.push([url, stamp])
  const cap = limit || 64
  while (entries.length > cap) entries.shift()
  for (const [key, value] of entries) next[key] = value
  return next
}
