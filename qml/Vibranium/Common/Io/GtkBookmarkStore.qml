pragma ComponentBehavior: Bound

import QtQml
import Vibranium.Host 1.0
import Vibranium.Common.Io 1.0

// The GTK bookmark list, shared by the standalone picker (portal binary)
// and the shell File Manager. GTK3 and GTK4 keep separate files on some
// systems, so the store merges both rather than showing an empty list when
// the desktop writes only the newer one. Remote entries are preserved
// verbatim; local entries are what callers show. Writes go to the GTK3
// file always and to the GTK4 file only when that file already exists (the
// rule the shell picker kept: writing only GTK3 left a deleted entry in
// GTK4, where the next merge resurrected it).
//
// Moved from the shell FilePicker service in, over VbFileView and
// VbHost.makeDirectory, so the same type runs in Quickshell and in a plain Qt
// host. Two live
// instances (shell File Manager, portal picker) watch the same files; each
// edit rewrites the whole list from the publishing instance's view, and
// the watch reloads the other side, so ordering follows the last writer.
QtObject {
  id: root

  readonly property string configHome: {
    const xdg = String(VbHost.env("XDG_CONFIG_HOME") ?? "")
    if (xdg !== "") return xdg
    const home = String(VbHost.env("HOME") ?? "")
    return home !== "" ? home + "/.config" : ""
  }

  readonly property string bookmarkPath: root.configHome + "/gtk-3.0/bookmarks"
  readonly property string bookmarkPath4: root.configHome + "/gtk-4.0/bookmarks"
  property var bookmarks: []
  property bool bookmarksReady: false
  property bool _bookmark3Done: false
  property bool _bookmark4Done: false
  property string _bookmark3Text: ""
  property string _bookmark4Text: ""
  property bool _bookmarkDirReady: false
  property bool _bookmark4Exists: false
  // Empty text is a real write (removing the last bookmark). A separate flag
  // carries "pending" because the old empty-string sentinel silently skipped
  // that clear and the deleted entry reappeared on the next read.
  property bool _bookmarkPending: false
  property bool _pendingBookmark4: false
  property string _pendingBookmarkText: ""
  property string _pendingBookmark4Text: ""

  Component.onCompleted: {
    // With preload false, text triggers the first read and also reports
    // a missing file through loadFailed; seed both readers so either file
    // can be absent without stranding the bookmark list.
    bookmarkReader.path = root.bookmarkPath
    bookmarkReader.text()
    bookmarkReader4.path = root.bookmarkPath4
    bookmarkReader4.text()
  }

  property VbFileView _bookmarkReader: VbFileView {
    id: bookmarkReader
    printErrors: false
    preload: false
    watchChanges: true
    onLoaded: root._bookmarkSource("3", true)
    onLoadFailed: root._bookmarkSource("3", false)
    onFileChanged: {
      bookmarkReader.reload()
      bookmarkReader.text()
    }
  }

  property VbFileView _bookmarkReader4: VbFileView {
    id: bookmarkReader4
    printErrors: false
    preload: false
    watchChanges: true
    onLoaded: root._bookmarkSource("4", true)
    onLoadFailed: root._bookmarkSource("4", false)
    onFileChanged: {
      bookmarkReader4.reload()
      bookmarkReader4.text()
    }
  }

  property VbFileView _bookmarkWriter: VbFileView {
    id: bookmarkWriter
    printErrors: false
    preload: false
    atomicWrites: true
  }

  // GTK4 is optional, but when its file exists it must receive the same
  // removal: writing only GTK3 left the deleted entry in GTK4, where the
  // next merge (or restart) resurrected it.
  property VbFileView _bookmarkWriter4: VbFileView {
    id: bookmarkWriter4
    printErrors: false
    preload: false
    atomicWrites: true
  }

  function _bookmarkSource(which, ok) {
    const text = ok ? String(which === "4" ? bookmarkReader4.text() : bookmarkReader.text()) : ""
    if (which === "4") {
      root._bookmark4Text = text
      root._bookmark4Done = true
      root._bookmark4Exists = ok
    } else {
      root._bookmark3Text = text
      root._bookmark3Done = true
    }
    root._readBookmarks()
  }

  function _readBookmarks() {
    // text makes even a missing file report completion, so both sources
    // always settle. Publishing after only one source lets an add/remove
    // write a merged list before the other file is read, dropping its entries.
    if (!root._bookmark3Done || !root._bookmark4Done) return
    const raw = (root._bookmark3Done ? root._bookmark3Text : "")
      + "\n" + (root._bookmark4Done ? root._bookmark4Text : "")
    root.bookmarks = FilePickerModel.parseBookmarks(raw)
    root.bookmarksReady = true
  }

  function _writeBookmarks(text) {
    root._pendingBookmarkText = text
    // Snapshot the GTK4 decision at write time. If that file appears before
    // the queued flush, an empty snapshot must not overwrite it.
    root._pendingBookmark4 = root._bookmark4Exists
    root._pendingBookmark4Text = root._pendingBookmark4 ? text : ""
    root._bookmarkPending = true
    if (!root._bookmarkDirReady) {
      const made = VbHost.makeDirectory(root.configHome + "/gtk-3.0")
      if (!made || made.ok !== true) return
      root._bookmarkDirReady = true
    }
    root._flushBookmarks()
  }

  function _flushBookmarks() {
    if (!root._bookmarkPending) return
    root._bookmarkPending = false
    const text = root._pendingBookmarkText
    const text4 = root._pendingBookmark4Text
    const write4 = root._pendingBookmark4
    root._pendingBookmarkText = ""
    root._pendingBookmark4Text = ""
    root._pendingBookmark4 = false
    bookmarkWriter.path = root.bookmarkPath
    bookmarkWriter.setText(text)
    if (write4) {
      bookmarkWriter4.path = root.bookmarkPath4
      bookmarkWriter4.setText(text4)
    }
  }

  function isBookmarked(path) {
    const p = FilePickerModel.normalizePath(path)
    if (p === "") return false
    for (let i = 0; i < root.bookmarks.length; i++) {
      if (root.bookmarks[i].local === true && root.bookmarks[i].path === p) return true
    }
    return false
  }

  function addBookmark(path, label, insertAt) {
    if (!root.bookmarksReady) return false
    const entry = FilePickerModel.bookmarkFor(path, label)
    if (entry === null || root.isBookmarked(entry.path)) return false
    const next = root.bookmarks.slice()
    const at = Number(insertAt)
    if (Number.isFinite(at) && at >= 0 && at < next.length)
      next.splice(Math.floor(at), 0, entry)
    else
      next.push(entry)
    root.bookmarks = next
    root._writeBookmarks(FilePickerModel.serializeBookmarks(next))
    return true
  }

  // Rewrite one local bookmark in place. The path and its display name can
  // change together, but the edited row may not collide with another
  // bookmark. An empty label is filled with the new folder's name by
  // bookmarkFor, which is also what the sidebar shows for a label-less line.
  function updateBookmark(oldPath, path, label) {
    if (!root.bookmarksReady) return false
    const from = FilePickerModel.normalizePath(oldPath)
    const entry = FilePickerModel.bookmarkFor(path, label)
    if (from === "" || entry === null) return false
    let at = -1
    for (let i = 0; i < root.bookmarks.length; i++) {
      const row = root.bookmarks[i]
      if (row.local === true && row.path === from) {
        at = i
        break
      }
    }
    if (at < 0) return false
    for (let i = 0; i < root.bookmarks.length; i++) {
      const row = root.bookmarks[i]
      if (i !== at && row.local === true && row.path === entry.path) return false
    }
    const next = root.bookmarks.slice()
    next[at] = entry
    root.bookmarks = next
    root._writeBookmarks(FilePickerModel.serializeBookmarks(next))
    return true
  }

  // Reorder inside the existing GTK bookmark list. Indexes are positions in
  // the full bookmark array; callers map visible rows to them before calling.
  function moveBookmark(from, to) {
    if (!root.bookmarksReady) return false
    const start = Math.floor(Number(from))
    const end = Math.floor(Number(to))
    if (!Number.isFinite(start) || !Number.isFinite(end)
        || start < 0 || end < 0
        || start >= root.bookmarks.length || end >= root.bookmarks.length
        || start === end)
      return false
    const next = root.bookmarks.slice()
    const moved = next.splice(start, 1)[0]
    next.splice(end, 0, moved)
    root.bookmarks = next
    root._writeBookmarks(FilePickerModel.serializeBookmarks(next))
    return true
  }

  function removeBookmark(path) {
    if (!root.bookmarksReady) return false
    const p = FilePickerModel.normalizePath(path)
    if (p === "") return false
    let found = false
    const next = []
    for (let i = 0; i < root.bookmarks.length; i++) {
      const row = root.bookmarks[i]
      if (row.local === true && row.path === p) {
        found = true
        continue
      }
      next.push(row)
    }
    if (!found) return false
    root.bookmarks = next
    root._writeBookmarks(FilePickerModel.serializeBookmarks(next))
    return true
  }
}
