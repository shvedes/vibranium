pragma ComponentBehavior: Bound

import QtQml
import Vibranium.Common.Io 1.0

import "PickerSelectionLogic.js" as SelectionLogic

// Selection, save-target probing and validated acceptance for the portal
// file picker.
//
// Extracted from FilePickerWindow.qml. One authoritative selected set lives
// here and is aliased back on the window root (so rubber-band, menu and
// delete paths share the same state). Every accept path stat-validates the
// final target/selection against current filesystem state before calling
// window._svc.finish, and generation-guards the asynchronous save probe
// against listing reloads and folder changes.
//
// Navigation, notices, preview/footer refresh and the backend request seam
// stay owned by the window; this controller only publishes selection state
// and calls those named edges.
QtObject {
  id: root

  required property var window

  signal reveal(int index)

  property string selectedPath: ""
  property var selectedPaths: []
  property int anchorIndex: -1
  property string anchorPath: ""
  property bool targetExists: false
  property bool _targetProbed: false
  property bool _kindProbed: false
  property bool replaceConfirmed: false
  property bool _validating: false
  property var _pendingSelect: null

  readonly property var _selectedLookup: {
    const map = Object.create(null)
    for (let i = 0; i < root.selectedPaths.length; i++)
      map[root.selectedPaths[i]] = true
    return map
  }

  function _clear() {
    root.selectedPath = ""
    root.selectedPaths = []
    root.anchorIndex = -1
    root.anchorPath = ""
    root._pendingSelect = null
    root.targetExists = false
    root._targetProbed = false
    root._kindProbed = false
    root.replaceConfirmed = false
    root._validating = false
  }

  function _selectIndex(index, modifiers, silent) {
    const plan = SelectionLogic.selectionForIndex(root.window.rows, index, modifiers, {
      multiple: root.window.multiple,
      selectedPaths: root.selectedPaths,
      anchorIndex: root.anchorIndex,
      anchorPath: root.anchorPath
    }, Qt)
    if (plan === null) return
    root.selectedPath = plan.selectedPath
    root.selectedPaths = plan.selectedPaths
    root.anchorIndex = plan.anchorIndex
    root.anchorPath = plan.anchorPath
    if (silent !== true) root.reveal(index)
    const row = root.window.rows[index]
    if (root.window.saveMode && row.isDir !== true) {
      root.window.fileName = row.name
      root.window.pathText = row.name
    }
  }

  function _clickRow(index, modifiers) {
    root.window._focusView()
    root._selectIndex(index, modifiers || 0, false)
  }

  function _activateRow(row) {
    if (!row) return
    if (row.isDir) {
      root.window._navigate(row.path, true)
      return
    }
    if (root.window.saveMode) {
      root.window.fileName = row.name
      root.window.pathText = row.name
      return
    }
    root._selectIndex(SelectionLogic.pendingIndex(root.window.rows, row.path), 0, true)
    root._acceptSelection()
  }

  function _step(delta) {
    if (root.window.rows.length === 0) return
    // Up/Down walk one visual row: in the icon grid that is a whole
    // row stride, in List (column flow) and Details it is one entry.
    const stride = root.window.prefs.view === "icons" ? root.window._gridColumns() : 1
    root._moveSelection(delta * stride)
  }

  // Left/Right walk one visual column: in List that is a whole
  // top-to-bottom column; elsewhere one entry.
  function _horizontalStep(delta) {
    if (root.window.rows.length === 0) return
    const stride = root.window.prefs.view === "list" ? root.window._listRowsPerColumn() : 1
    root._moveSelection(delta * stride)
  }

  function _moveSelection(delta) {
    if (root.window.rows.length === 0) return
    const at = SelectionLogic.moveIndex(root.window.rows, root.selectedPath, delta)
    if (at >= 0) root._selectIndex(at, 0, false)
  }

  function _selectedFiles() {
    return SelectionLogic.selectedFilePaths(root.window.rows, root.selectedPaths)
  }

  function _rowForPath(path) {
    return SelectionLogic.rowForPath(root.window.rows, path)
  }

  function _clearSelection() {
    root.selectedPath = ""
    root.selectedPaths = []
    root.anchorIndex = -1
    root.anchorPath = ""
    root.window.previewText = ""
  }

  function _saveTarget(raw) {
    return SelectionLogic.saveTarget(raw, root.window.dir,
      root.window._svc.home, FilePickerModel)
  }

  function _acceptSelection() {
    if (root._validating || root.window._svc.current === null) return
    if (root.window.folderMode) {
      const selected = root.window.selectedRow
      const target = selected !== null && selected.isDir ? selected : null
      const path = target !== null ? target.path : root.window.dir
      if (path === "") return
      root._validatePaths([target !== null ? target : { path: path, pathKey: "" }],
        [true], path)
      return
    }
    if (root.window.saveMode) {
      root._acceptTarget(root.window.pathText)
      return
    }
    const files = root._selectedFiles()
    if (files.length > 0) {
      const entries = files.map(function(p) { return root._rowForPath(p) })
      root._validatePaths(entries, files.map(function() { return false }), null)
      return
    }
    const selected = root.window.selectedRow
    if (selected !== null && selected.isDir)
      root.window._navigate(selected.path, true)
  }

  function _acceptTarget(raw) {
    const target = root._saveTarget(raw)
    if (target === "" || target === root.window.dir) {
      root.window._showNotice("Choose a file name")
      return
    }
    if (!root._kindProbed || !root._targetProbed) {
      root.window._showNotice("Checking the target...")
      return
    }
    if (root.window.pathIsDir) {
      root.window._showNotice("That is a folder. Choose a file name.")
      return
    }
    if (root.targetExists && !root.replaceConfirmed) {
      root.replaceConfirmed = true
      root.window._showNotice("Press Save again to replace the existing file")
      return
    }
    // Final stat gate: the parent must still be a folder and the target
    // must not have become one since the probe ran. Nothing is created,
    // truncated or overwritten here; the caller owns the write that the
    // portal grants it.
    root._validating = true
    const parent = FilePickerModel.parentPath(target)
    root.window._statEntry({ path: parent, pathKey: "" }, (parentFacts, parentError) => {
      if (root.window._svc.current === null) {
        root._validating = false
        return
      }
      if (parentError !== null || parentFacts?.isDir !== true) {
        root._validating = false
        root.window._showNotice("That folder is not available")
        root._probeTarget()
        return
      }
      const row = root._rowForPath(target)
      root.window._statEntry(row !== null ? row : { path: target, pathKey: "" },
        (facts, error) => {
          root._validating = false
          if (root.window._svc.current === null) return
          if (error === null && facts !== null && facts.isDir === true) {
            root.replaceConfirmed = false
            root.targetExists = true
            root.window.pathIsDir = true
            root.window._showNotice("That is a folder. Choose a file name.")
            return
          }
          if (error !== null && error.code !== "not-found") {
            // An inconclusive probe must not settle as a save.
            root._probeTarget()
            return
          }
          const key = row !== null ? String(row.pathKey ?? "") : ""
          root._finishPaths([target], [key])
        })
    })
  }

  function _validatePaths(entries, expectDirs, folderPath) {
    const plan = SelectionLogic.validatePaths(entries, expectDirs, folderPath)
    if (plan.paths.length === 0) return
    root._validating = true
    let pending = plan.paths.length
    let failed = false
    const settleOne = (facts, error, i) => {
      if (root.window._svc.current === null) {
        root._validating = false
        return
      }
      const wantDir = expectDirs[i] === true
      if (error !== null || facts === null || (facts.isDir === true) !== wantDir)
        failed = true
      if (--pending > 0) return
      root._validating = false
      if (failed) {
        root.window._showNotice("The selection changed. Choose again.")
        root.window._loadDir()
        return
      }
      root._finishPaths(plan.finishPaths, plan.finishKeys)
    }
    for (let i = 0; i < entries.length; i++)
      root.window._statEntry(entries[i], (facts, error) => settleOne(facts, error, i))
  }

  function _finishPaths(paths, pathKeys) {
    root.window._svc.finish(paths, {
      pathKeys: pathKeys ?? [],
      choices: Object.assign({}, root.window._choiceSelections),
      filterIndex: root.window.filterIndex,
      writable: true
    })
  }

  function _syncFooter() {
    if (root.window.request === null) return
    if (root.window.saveMode) {
      // The field holds the save name the user typed: folder, view,
      // filter and selection changes must not overwrite it. _begin seeds
      // it for a new visit and clicking a file row fills the picked name.
      return
    }
    // Read the row directly: selectedRow's binding can still be stale while
    // selectedPathChanged is being delivered.
    const row = root._rowForPath(root.selectedPath)
    root.window.pathText = row !== null ? String(row.name ?? "") : ""
    root.window.pathIsDir = row !== null ? row.isDir === true : true
    root._kindProbed = true
    root._targetProbed = true
  }

  function _resolvePendingSelect() {
    if (root._pendingSelect === null) return
    const wanted = root._pendingSelect
    root._pendingSelect = null
    const found = SelectionLogic.pendingIndex(root.window.rows, wanted)
    if (found >= 0) root._selectIndex(found, 0, true)
    else root.window._showNotice("Not found")
  }

  function _pathAccepted(raw) {
    const text = String(raw ?? "").trim()
    if (text === "") return
    if (root.window.saveMode) {
      root._acceptTarget(text)
      return
    }
    const expanded = FilePickerModel.expandHome(text, root.window._svc.home)
    const p = FilePickerModel.normalizePath(expanded, root.window.dir)
    if (p === "" || p === root.window.dir) return
    const selected = root.window.selectedRow
    if (selected !== null && selected.path === p) {
      root._activateRow(selected)
      return
    }
    const parent = FilePickerModel.parentPath(p)
    root._pendingSelect = p
    if (parent !== root.window.dir) root.window._navigate(parent, true)
    else root._resolvePendingSelect()
  }

  function _probeTarget() {
    if (!root.window.saveMode || root.window._svc.current === null) return
    const target = root._saveTarget(root.window.pathText)
    if (target === "" || target === root.window.dir) {
      root._targetProbed = true
      root._kindProbed = true
      root.window.pathIsDir = target === root.window.dir
      root.targetExists = false
      return
    }
    const generation = root.window._loadGen
    root.window._statEntry({ path: target, pathKey: "" }, (facts, error) => {
      if (root.window._svc.current === null) return
      if (generation !== root.window._loadGen) {
        // The listing reloaded while the probe ran (for example when the
        // saved preferences landed, or the folder changed). The reply is
        // stale: probe the current target again instead of leaving Save
        // disabled with no pending probe.
        root.window._scheduleProbe()
        return
      }
      // A name or folder change reset the probe state and rescheduled it.
      if (root._saveTarget(root.window.pathText) !== target) return
      root._targetProbed = true
      root._kindProbed = true
      if (error === null && facts !== null) {
        root.targetExists = true
        root.window.pathIsDir = facts.isDir === true
      } else {
        root.targetExists = false
        root.window.pathIsDir = false
      }
    })
  }

  function _selectAllRows() {
    if (!root.window.multiple) return
    if (root.window._page.hasMore && !root.window._page.loading) {
      root.window._pendingSelectAll = true
      root.window._loadAll = true
      root.window._loadMore()
      return
    }
    root._selectAllRowsNow()
  }

  function _selectAllRowsNow() {
    const plan = SelectionLogic.selectAll(root.window.rows)
    root.selectedPaths = plan.selectedPaths
    // Keep the focus and range anchor coherent with the new selection;
    // otherwise Shift-click after Ctrl+A extended from a stale row.
    root.selectedPath = plan.selectedPath
    root.anchorIndex = plan.anchorIndex
    root.anchorPath = plan.anchorPath
    root.window._refreshPreview()
    root.window._syncFooter()
  }
}
