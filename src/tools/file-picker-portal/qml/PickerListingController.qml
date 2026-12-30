pragma ComponentBehavior: Bound

import QtQuick
import QtQml.Models
import Vibranium.Common.Core 1.0
import Vibranium.Common.Io 1.0

import "PickerListingLogic.js" as ListingLogic

// Folder loading and listing projection for the portal file picker.
//
// Extracted from FilePickerWindow.qml. One `list` request stream owns the
// current folder: generation-guarded (`_loadGen`) against navigation, reload
// and close, with a cursor/snapshot continuation for lazy paging. The native
// backend applies sort and filter before paging; this controller projects
// loaded batches into `viewModel` with structural path identity so delegates
// survive reorder/unrelated patches, and stat-probes selection/accept targets.
//
// All filesystem work goes through window._request (the backend session);
// navigation, notices, selection and settlement stay owned by the window.
// Every probe-visible property/function is aliased or forwarded on the window
// root, so the window is still the single surface contract.
QtObject {
  id: root

  required property var window

  signal resetScroll()

  property ListModel viewModel: ListModel {}
  property var rows: []
  property var _baseRows: []
  property var _streamRows: null
  property int _projectedCount: 0
  property bool _paging: false
  property bool _loadAll: false
  property bool _loadServerSorted: false
  property bool _pendingSelectAll: false
  property var _page: ({ cursor: "", snapshot: "", hasMore: false, truncated: false, loading: false })
  property bool loading: false
  property string loadError: ""
  property bool truncated: false
  property int _loadGen: 0
  property string _loadSortKey: ""

  function _sortOptions() {
    return ListingLogic.sortOptions(root.window.prefs)
  }

  function _rowOptions() {
    return {
      folderMode: root.window.folderMode,
      loadServerSorted: root._loadServerSorted,
      portalFilters: root.window.portalFilters,
      activeFilter: root.window.activeFilter,
      request: root.window.request,
      model: FilePickerModel,
      fileIcons: FileIcons
    }
  }

  function _sortStamp() {
    return ListingLogic.sortStamp(root.window.prefs)
  }

  function _isNativeOrder() {
    return ListingLogic.isNativeOrder(root.window.prefs)
  }

  function _iconOf(row) {
    return ListingLogic.iconOf(row, FileIcons)
  }

  function _makeRow(entry) {
    return ListingLogic.makeRow(entry, FileIcons)
  }

  function _rowAllowed(row) {
    return ListingLogic.rowAllowed(row, root._rowOptions())
  }

  function _serverParams() {
    return ListingLogic.serverParams({
      prefs: root.window.prefs,
      portalFilters: root.window.portalFilters,
      activeFilter: root.window.activeFilter,
      request: root.window.request,
      model: FilePickerModel
    })
  }

  // Clear all in-flight projection state at visit teardown or start.
  function _reset(clearRows) {
    root._loadGen++
    root._streamRows = null
    root._paging = false
    root._projectedCount = 0
    root._pendingSelectAll = false
    root._loadAll = false
    root._page = { cursor: "", snapshot: "", hasMore: false, truncated: false, loading: false }
    root.loading = false
    root.loadError = ""
    root.truncated = false
    if (clearRows === true) {
      root.rows = []
      root._baseRows = []
      root._syncRowModel([], true, 0)
    }
  }

  function _loadDir() {
    if (root.window.dir === "") return
    const requested = root.window.dir
    const generation = ++root._loadGen
    const live = () => generation === root._loadGen && root.window.dir === requested
      && root.window._svc.current !== null
    root._page = { cursor: "", snapshot: "", hasMore: false, truncated: false, loading: true }
    root._streamRows = []
    root._paging = false
    root._projectedCount = 0
    root._pendingSelectAll = false
    root._loadAll = false
    root.rows = []
    root._syncRowModel([], true, 0)
    root.loading = true
    root.loadError = ""
    if (root.window._scrollReset) root.resetScroll()
    const serverParams = root._serverParams()
    root._loadServerSorted = Object.keys(serverParams).length > 0
    const stream = { entries: [] }
    root._loadSortKey = root._sortStamp()
    const applyFinal = result => {
      if (!live()) return
      root._baseRows = result.streamed === true ? stream.entries
        : ListingLogic.mapEntries(result.entries, FileIcons)
      if (result.sorted !== true
          && (!root._isNativeOrder() || root._loadSortKey !== root._sortStamp()))
        root._baseRows = FilePickerModel.sortRows(root._baseRows, root.window.prefs.sortKey,
          root.window.prefs.sortDescending, root._sortOptions())
      const projectedBeforeFinal = root._projectedCount
      root._streamRows = null
      root._page = {
        cursor: String(result.cursor ?? ""), snapshot: String(result.snapshot ?? ""),
        hasMore: result.hasMore === true, truncated: result.truncated === true,
        loading: false
      }
      root.truncated = root._page.truncated
      if (typeof result.freeBytes === "number" && result.freeBytes >= 0)
        root.window.freeBytes = Number(result.freeBytes)
      root.window.dirWritable = result.writable === true
      root.loading = false
      root.window._firstPageSettled = true
      root.window._scrollReset = false
      root._project(true, projectedBeforeFinal)
      root.window._resolvePendingSelect()
      root.window.viewOpacity = 1
      if (root._page.hasMore && root._loadAll) root._loadMore()
    }
    root.window._request("list", Object.assign({
      replaceKey: "pickerDirectory",
      path: requested,
      showHidden: root.window.prefs.showHidden === true,
      stream: true,
      // Measured: a 5,000-entry first page presents ~3x faster than
      // 20,000 at 100k entries (202 ms vs 592 ms ask-to-settled in the
      // perf probe) with no loss once scrolling pages the rest in.
      limit: 5000
    }, serverParams), applyFinal, error => {
      if (!live()) return
      if (error.code === "backend-stopping") {
        // The previous visit's backend is still shutting down; the
        // restart is already requested and onReadyChanged re-runs this
        // listing against the new process instead of stranding it.
        root.window._loadRetry = true
        return
      }
      root._streamRows = null
      root._page.loading = false
      root.loading = false
      root.window.viewOpacity = 1
      if (error.code === "stale-listing") {
        root._loadDir()
        return
      }
      root.window._firstPageSettled = true
      root.loadError = String(error.message ?? "Could not read this folder")
      root.window._showNotice(root.loadError)
      // A start folder that does not exist (a portal caller can propose one)
      // must not strand the dialog: fall back to Home once.
      if (requested !== root.window._svc.home
          && (error.code === "not-found" || error.code === "not-directory")) {
        root.window._navigate(root.window._svc.home, false)
      }
    }, message => {
      if (!live() || !Array.isArray(message.entries)) return
      const batch = ListingLogic.mapEntries(message.entries, FileIcons)
      // Batches arrive in backend order (folders first, then name). Under
      // the matching prefs that is already the sort order, so appending
      // is the whole merge; anything else goes through the shared merge.
      stream.entries = (root._loadServerSorted
        || (root._isNativeOrder() && root._loadSortKey === root._sortStamp()))
        ? stream.entries.concat(batch)
        : FilePickerModel.mergeRows(stream.entries, batch, root.window.prefs.sortKey,
          root.window.prefs.sortDescending, root._sortOptions())
      root._project(false)
    })
  }

  function _loadMore() {
    const page = root._page
    if (!page.cursor || page.loading || root.window.dir === "") return
    const requested = root.window.dir
    const generation = root._loadGen
    const live = () => generation === root._loadGen && root.window.dir === requested
      && root.window._svc.current !== null
    root._page = Object.assign({}, page, { loading: true })
    root._paging = true
    const batch = { entries: [] }
    root.window._request("list", Object.assign({
      replaceKey: "pickerDirectory",
      path: requested,
      showHidden: root.window.prefs.showHidden === true,
      stream: true,
      limit: 5000,
      cursor: page.cursor,
      snapshot: page.snapshot
    }, root._serverParams()), result => {
      if (!live()) return
      root._page = {
        cursor: String(result.cursor ?? ""), snapshot: String(result.snapshot ?? ""),
        hasMore: result.hasMore === true, truncated: result.truncated === true,
        loading: false
      }
      root.truncated = root._page.truncated
      if (result.streamed !== true && Array.isArray(result.entries)) {
        const rows = ListingLogic.mapEntries(result.entries, FileIcons)
        root._baseRows = FilePickerModel.mergeRows(root._baseRows, rows, root.window.prefs.sortKey,
          root.window.prefs.sortDescending, root._sortOptions())
      }
      root._project(false)
      root._paging = false
      root._pruneSelection(root.rows)
      if (root._page.hasMore && root._loadAll) root._loadMore()
      else if (!root._page.hasMore && root._pendingSelectAll) {
        root._pendingSelectAll = false
        root._loadAll = false
        root.window._selectAllRowsNow()
      }
    }, error => {
      if (!live()) return
      root._paging = false
      root._page = Object.assign({}, root._page, { loading: false })
      if (error.code === "stale-listing") {
        root._loadDir()
        return
      }
      root.window._showNotice(String(error.message ?? "Could not load more entries"))
    }, message => {
      if (!live() || !Array.isArray(message.entries)) return
      const rows = ListingLogic.mapEntries(message.entries, FileIcons)
      root._baseRows = ListingLogic.mergeBatch(root._baseRows, message.entries, {
        fileIcons: FileIcons,
        prefs: root.window.prefs,
        sortKey: root._loadSortKey,
        loadServerSorted: root._loadServerSorted,
        model: FilePickerModel
      })
      root._project(false)
    })
  }

  // Refresh picker membership from the listing, including its paging and
  // projection. In-place patches update facts on existing rows.
  function _directoryChanged(payload) {
    if (payload.path !== root.window.dir || root.window._svc.current === null) return
    if (root._streamRows !== null || !Array.isArray(payload.entries)
        || (payload.removed?.length ?? 0) > 0) {
      root.window._scheduleReload(root._loadGen)
      return
    }
    const plan = ListingLogic.patchDirectory(payload, root._baseRows,
      e => root._makeRow(e))
    if (plan.reload) {
      root.window._scheduleReload(root._loadGen)
      return
    }
    for (const patch of plan.patches) root._baseRows[patch.index] = patch.row
    root._baseRows = FilePickerModel.sortRows(root._baseRows, root.window.prefs.sortKey,
      root.window.prefs.sortDescending, root._sortOptions())
    root._project(true)
    root.window._refreshPreview()
  }

  function _project(updateRoles, hintOverride) {
    const source = root._streamRows !== null ? root._streamRows : root._baseRows
    const plan = ListingLogic.project(source, {
      streaming: (root._streamRows !== null || root._paging) && updateRoles !== true,
      updateRoles: updateRoles,
      hintOverride: hintOverride,
      projectedCount: root._projectedCount,
      rows: root.rows,
      rowOptions: root._rowOptions()
    })
    if (plan === null) return
    root._projectedCount = plan.projectedCount
    root.rows = plan.rows
    root._syncRowModel(plan.rows, plan.updateRoles, plan.hint)
    if (plan.prune) root._pruneSelection(plan.rows)
  }

  function _pruneSelection(rows) {
    if (root.window.selectedPaths.length === 0) return
    const alive = Object.create(null)
    for (let i = 0; i < rows.length; i++) alive[rows[i].path] = true
    const kept = root.window.selectedPaths.filter(function(p) { return alive[p] === true })
    if (kept.length !== root.window.selectedPaths.length) {
      root.window.selectedPaths = kept
      if (!alive[root.window.selectedPath])
        root.window.selectedPath = kept.length > 0 ? kept[kept.length - 1] : ""
    }
  }

  // Diff `rows` against the view model and apply only the changed slice.
  // Paths are the structural identity, so surviving rows keep their
  // delegates. Role updates run only on settled projections: streamed
  // batches append rows whose roles were minted with the row, and comparing
  // every role of every painted row per batch is the cost the streaming
  // merge exists to avoid.
  function _syncRowModel(next, updateRoles, knownPrefix) {
    const out = Array.isArray(next) ? next : []
    const paths = []
    for (let i = 0; i < out.length; i++) paths.push(String(out[i].path ?? ""))
    const current = []
    for (let i = 0; i < root.viewModel.count; i++)
      current.push(String(root.viewModel.get(i).path ?? ""))
    const diff = ListingLogic.modelDiff(current, paths, knownPrefix)
    if (diff.removeCount > 0) root.viewModel.remove(diff.prefix, diff.removeCount)
    if (diff.insertCount > 0)
      root.viewModel.insert(diff.prefix, out.slice(diff.prefix, diff.prefix + diff.insertCount))
    if (!updateRoles) return
    const keys = ["name", "path", "pathKey", "isDir", "size", "modified", "mime",
      "kind", "typeLabel", "created", "permissions", "octal", "owner", "group",
      "isSymlink", "target", "icon", "hidden", "stripe"]
    // Rows before the structural prefix kept their path and index; their
    // roles only change when the caller forces a full pass (watcher
    // patches, sort/filter rebuilds), which passes hint 0.
    for (let i = diff.roleStart; i < root.viewModel.count; i++) {
      const row = out[i]
      const item = root.viewModel.get(i)
      if (row === undefined || item === undefined) continue
      for (let k = 0; k < keys.length; k++) {
        const key = keys[k]
        if (item[key] !== row[key]) root.viewModel.setProperty(i, key, row[key])
      }
    }
  }

  function _pathSelected(path) {
    if (path === undefined || path === null || path === "") return false
    return root.window._selectedLookup[path] === true
  }

  function _viewPathAt(index) {
    if (index < 0 || index >= root.viewModel.count) return ""
    const row = root.viewModel.get(index)
    return row ? String(row.path ?? "") : ""
  }

  function _statEntry(entry, onDone) {
    const args = {}
    if (entry !== null && typeof entry === "object") {
      if (String(entry.pathKey ?? "") !== "") args.pathKey = String(entry.pathKey)
      else args.path = String(entry.path ?? "")
    } else {
      args.path = String(entry ?? "")
    }
    if (String(args.path ?? "") === "" && String(args.pathKey ?? "") === "") {
      onDone(null, { code: "not-found", message: "This path does not exist" })
      return
    }
    root.window._request("stat", Object.assign({ countChildren: false }, args),
      result => onDone(result, null),
      error => onDone(null, error))
  }
}
