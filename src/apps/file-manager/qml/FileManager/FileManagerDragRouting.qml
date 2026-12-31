pragma ComponentBehavior: Bound

// Drag and drop routing for the File Manager window. The window owns every
// drag fact (_dragPaths, _dragDropFolder, _dragTab*, _externalDragActive,
// _bookmarkDragHot, ...) and every operation action; this component resolves
// pointer positions, tab hovers, drop destinations and native drag payloads,
// then routes the outcome back through `window`. Pure geometry, path validity
// and URI payload rules live in FileManagerDragDrop.js.
import QtQml
import Vibranium.Common.Io 1.0
import "../Vibranium/Common/Core/text/FileUri.js" as FileUri
import "FileManagerDragDrop.js" as DragDrop

QtObject {
  id: root

  required property var window
  required property var content
  required property var listingArea
  required property var splitPane
  required property var tabStrip
  required property var splitTabStrip
  required property var splitRootStrip
  required property var rubberBand
  required property var splitRubberBand
  required property var externalFileDrag

  property Timer tabTimer: Timer {
    interval: 300
    onTriggered: root._openDragTab()
  }

  function _nestsIn(path, folder) {
    return DragDrop.pathNestsIn(path, folder, FilePickerModel.normalizePath)
  }

  function _contentRect(item) {
    return DragDrop.contentRect(item, root.content)
  }

  function _pointInRect(rect, x, y) {
    return DragDrop.pointInRect(rect, x, y)
  }

  // Ends the drag interaction. The card's last identity and destination stay
  // published so its fade-out keeps showing the drag that just ended; every
  // consumer outside the card gates on `_dragActive`, and the next activation
  // overwrites them before the card maps again.
  function _dragReset() {
    root.window._dragCandidatePaths = []
    root.window._dragSourcePane = ""
    root._clearDragTab()
    root.window._dragActive = false
    root.window._bookmarkDragHot = false
    root.window._bookmarkDropIndex = -1
    root.window._bookmarkDropLineY = -1
  }

  function _dragPathsForPane(pane, index) {
    const row = root.window._hitRow(index, pane === "split")
    if (!row) return []
    const path = String(row.path ?? "")
    const selected = pane === "split"
      ? root.window.splitSelectedPaths : root.window.selectedPaths
    if (selected.indexOf(path) >= 0) return selected.slice()
    return path !== "" ? [path] : []
  }

  function _dragCanStart(pane) {
    return pane === "split" ? root.window.splitOpen && root.window.splitDir !== ""
        && !root.window.splitRootBrowseActive
      : !root.window.trashOpen && !root.window.rootBrowseActive
        && root.window.dir !== ""
  }

  function _externalFileUris(paths) {
    return DragDrop.externalFileUris(paths, {
      toUri: (path) => FileUri.toUri(path),
      isRemote: (value) => root.window._isRemoteUri(value)
    })
  }

  function _updateFileDrag(source, mouse) {
    // No publishing from the originating grab while the native drag
    // runs: outside this window its reported position is clamped to
    // the window, which teleported the card away from the pointer.
    // DropAreas own FM territory; the compositor cursor feed owns
    // everything else (one publisher at a time, see FileDragPreview).
    if (root.window._externalDragActive && source.pressed) return true
    if (root.window._dragCandidatePaths.length === 0 || !source.pressed) return false
    if (!root.window._dragActive) {
      const dx = mouse.x - root.window._dragPressX
      const dy = mouse.y - root.window._dragPressY
      if (dx * dx + dy * dy <= 49) return false
      root.window._dragActive = true
      root.window._dragPaths = root.window._dragCandidatePaths.slice()
      root.window._dragPath = root.window._dragPaths.length === 1
        ? root.window._dragPaths[0] : ""
      root.window._dragName = root.window._dragPath !== ""
        ? FilePickerModel.basename(root.window._dragPath)
        : root.window._dragPaths.length + " items"
      const row = root.window._rowForPathIn(root.window._dragPath,
        root.window._dragSourcePane === "split")
      root.window._dragIcon = row ? root.window._iconOf(row) : "selection"
      root.window._dragIsDir = row?.isDir === true
    }
    const at = source.mapToItem(root.content, mouse.x, mouse.y)
    if (!root.content.contains(at)) {
      const payload = root._externalFileUris(root.window._dragPaths)
      if (payload !== "") {
        // Hand the existing pointer gesture to the platform once it leaves
        // the window. Pane and bookmark targets use the local gesture.
        // The in-window preview cannot paint out here, so the shared
        // preview card takes over from the boundary point; the native
        // drag's own lifecycle ends it on drop or cancel.
        const globalAt = root.content.mapToGlobal(at.x, at.y)
        FileDragPreview.begin(root.window._windowKey, root.window._dragName,
          root.window._dragIcon, root.window._dragIsDir,
          root.window._dragPaths.length, globalAt.x, globalAt.y)
        root.window._externalDragActive = true
        root._dragReset()
        root.externalFileDrag.Drag.mimeData = { "text/uri-list": payload }
        root.externalFileDrag.Drag.active = true
        return true
      }
    }
    root.window._dragContentX = at.x
    root.window._dragContentY = at.y
    root._updateDragDropTarget(at.x, at.y)
    root.window._dragCopyMode = DragDrop.isCopyModifiers(
      mouse.modifiers, Qt.ControlModifier)
    root.window._bookmarkDragHot = root.window._dragDropPane === ""
      && root.window._dragPath !== ""
      && root.window._bookmarkDropAt(at.x, at.y)
    return true
  }

  function _dragDropPaneAt(x, y) {
    if (!root.window.splitOpen || root.window.splitVisibleWidth < 1) return ""
    return DragDrop.dropPaneAt(x, y, {
      sourcePane: root.window._dragSourcePane,
      splitOpen: root.window.splitOpen,
      splitVisibleWidth: root.window.splitVisibleWidth,
      mainRect: root._contentRect(root.listingArea),
      splitRect: root._contentRect(root.splitPane),
      splitTop: root.splitTabStrip.height + root.splitRootStrip.height,
      pointInRect: DragDrop.pointInRect
    })
  }

  function _dragTabAt(x, y) {
    if (!root.window.splitOpen) return null
    const mainHit = root.tabStrip.tabAtContentPoint(x, y)
    const splitHit = root.splitTabStrip.tabAtContentPoint(x, y)
    const hit = mainHit !== null ? mainHit : splitHit
    if (hit === null || hit.trash === true) return null
    if (hit.pane === root.window._dragSourcePane) return null
    return hit
  }

  function _clearDragTab() {
    root.tabTimer.stop()
    root.window._dragTabPane = ""
    root.window._dragTabId = ""
    root.window._dragTabDir = ""
  }

  function _updateDragTab(x, y) {
    const hit = root._dragTabAt(x, y)
    if (hit === null) {
      root._clearDragTab()
      return false
    }
    const changed = hit.id !== root.window._dragTabId
    root.window._dragTabPane = hit.pane
    root.window._dragTabId = hit.id
    root.window._dragTabDir = hit.dir
    if (hit.current) root.tabTimer.stop()
    else if (changed || !root.tabTimer.running) root.tabTimer.restart()
    return true
  }

  function _openDragTab() {
    if (!root.window._dragActive || root.window._dragTabId === "") return
    if (root.window._dragTabPane === "split")
      root.window._activateSplitTab(root.window._dragTabId)
    else root.window._activateTab(root.window._dragTabId)
  }

  // Whether a path can be the destination of the current drag. It must not be
  // one of the dragged folders or inside one, and at least one dragged entry
  // must actually leave its current folder; a folder already holding every
  // entry is not a move.
  function _dragDropFolderValid(path) {
    return DragDrop.dropFolderValid(root.window._dragPaths, path, {
      nestsIn: (source, folder) => root._nestsIn(source, folder),
      parentPath: (source) => FilePickerModel.parentPath(source)
    })
  }

  // The directory row under the pointer, as a drop destination. A folder the
  // entry already sits in, and a folder that holds any dragged entry, are not
  // destinations: the first is not a move and the second would move a folder
  // into itself or one of its descendants.
  function _dragFolderAt(x, y) {
    const panes = ["main", "split"]
    for (let i = 0; i < panes.length; i++) {
      const pane = panes[i]
      if (pane === "split"
          && (!root.window.splitOpen || root.window.splitVisibleWidth < 1))
        continue
      const local = pane === "split"
        ? root.splitRubberBand.mapFromItem(root.content, x, y)
        : root.rubberBand.mapFromItem(root.content, x, y)
      const index = pane === "split"
        ? root.window._splitRowIndexAt(local.x, local.y)
        : root.window._rowIndexAt(local.x, local.y)
      if (index === null || index < 0) continue
      const row = root.window._hitRow(index, pane === "split")
      if (row?.isDir !== true) continue
      // A folder that refuses creation is not a drop destination; the
      // row's own write fact is exactly the create-inside capability.
      if (row.writable === false) continue
      const path = String(row.path ?? "")
      if (!root._dragDropFolderValid(path)) return null
      return { path: path, pane: pane }
    }
    return null
  }

  function _updateDragDropTarget(x, y) {
    if (root._updateDragTab(x, y)) {
      root.window._dragDropPane = root.window._dragTabPane
      root.window._dragDropFolder = ""
      root.window._dragDropFolderPane = ""
      return
    }
    const folder = root._dragFolderAt(x, y)
    root.window._dragDropFolder = folder === null ? "" : folder.path
    root.window._dragDropFolderPane = folder === null ? "" : folder.pane
    root.window._dragDropPane = root._dragDropPaneAt(x, y)
  }

  // Resolve the dragged entries onto a destination folder. A row under the
  // pointer wins over the containing pane's directory, so a same-pane drop
  // and a cross-pane drop land where the pointer points. Conflict checking,
  // the transfer and the error notices are Paste's own path.
  function _dropOnOtherPane(modifiers) {
    if (root.window._dragPaths.length === 0) return false
    const folder = root.window._dragDropFolder
    const pane = folder !== "" ? root.window._dragDropFolderPane
      : root.window._dragDropPane
    if (pane === "") return false
    if (pane === "main" && (root.window.trashOpen || root.window.rootBrowseActive)) {
      root.window._showNotice("Open a normal folder in the left pane first", true)
      return true
    }
    if (folder === "" && pane === "split" && root.window._dragTabDir === ""
        && !root.window.splitDirWritable) {
      root.window._showNotice(root.window.splitCreateBlockReason, true)
      return true
    }
    if (folder === "" && pane === "main" && root.window._dragTabDir === ""
        && !root.window.canCreateHere) {
      root.window._showNotice(root.window.createBlockReason, true)
      return true
    }
    if (root.window.operationBusy) {
      root.window._showNotice("Wait for the current operation to finish")
      return true
    }
    const destination = folder !== "" ? folder
      : (root.window._dragTabDir !== "" ? root.window._dragTabDir
        : (pane === "split" ? root.window.splitDir : root.window.dir))
    if (destination === "" || destination === "trash:") return false
    for (let i = 0; i < root.window._dragPaths.length; i++) {
      if (root._nestsIn(root.window._dragPaths[i], destination)) {
        root.window._showNotice("A folder cannot be moved into itself", true)
        return true
      }
    }
    // An entry already in the destination has nothing to do; the rest of the
    // selection still moves. Without this a drop on the entry's own folder
    // would ask the backend to move a path onto itself.
    const sources = DragDrop.sourcesNotInDestination(root.window._dragPaths,
      destination, (path) => FilePickerModel.parentPath(path))
    if (sources.length === 0) return true
    // Dragging between panes moves by default, the conventional two-pane
    // workflow. Holding Ctrl copies instead; the pointer label follows the
    // modifier before the drop.
    root._transferDropped(sources, destination, modifiers)
    return true
  }

  // The one conflict-checked transfer every drop lands through (pane
  // drops and native drops alike). Conflict checking is the same pass
  // Paste uses, so an existing name opens the rename/overwrite prompt
  // instead of being silently replaced or skipped.
  function _transferDropped(sources, destination, modifiers, cutOverride) {
    const cut = cutOverride !== undefined
      ? cutOverride === true : !DragDrop.isCopyModifiers(modifiers, Qt.ControlModifier)
    root.window._request("conflicts", {
      sources: sources,
      destination: destination
    }, result => {
      const conflicts = Array.isArray(result.conflicts) ? result.conflicts : []
      if (conflicts.length === 0) {
        root.window._runTransfer(sources, destination, cut)
        return
      }
      root.window._showPasteConflict(sources, destination, cut, conflicts)
    }, error => {
      root.window._showNotice(error.message ?? "Could not check the destination", true)
    })
  }

  // A native drop (another application, or a sibling File Manager
  // window's external drag) resolves its destination under the pointer:
  // a writable folder row wins, otherwise the pane directory, judged by
  // the same creation capability as every other write. External drops
  // copy, never move: the source application keeps its files.
  function _dropExternalUrls(urls, x, y, modifiers) {
    const paths = []
    for (const url of (urls ?? [])) {
      const text = String(url ?? "")
      if (FileUri.isFileUri(text)) {
        const local = FileUri.fromUri(text)
        if (local !== "") paths.push(local)
      } else if (root.window._isRemoteUri(text)) {
        paths.push(text)
      }
    }
    if (paths.length === 0) return false
    if (root.window.trashOpen || root.window.dir === "") return false
    if (root.window.operationBusy) {
      root.window._showNotice("Wait for the current operation to finish")
      return true
    }
    const folderOpts = {
      nestsIn: (source, folder) => root._nestsIn(source, folder),
      parentPath: (source) => root.window._parentLocation(source)
    }
    const candidates = []
    const panes = ["main", "split"]
    for (const candidate of panes) {
      if (candidate === "split"
          && (!root.window.splitOpen || root.window.splitVisibleWidth < 1))
        continue
      const local = candidate === "split"
        ? root.splitRubberBand.mapFromItem(root.content, x, y)
        : root.rubberBand.mapFromItem(root.content, x, y)
      const index = candidate === "split"
        ? root.window._splitRowIndexAt(local.x, local.y)
        : root.window._rowIndexAt(local.x, local.y)
      if (index === null || index < 0) continue
      const row = root.window._hitRow(index, candidate === "split")
      if (row?.isDir !== true || row.writable === false) continue
      candidates.push({ path: String(row.path ?? ""), pane: candidate })
    }
    const folder = DragDrop.chooseDropFolder(paths, candidates, folderOpts)
    let destination = folder === null ? "" : folder.path
    let pane = folder === null ? "main" : folder.pane
    if (destination === "") {
      const splitRect = root.window.splitOpen
        ? root._contentRect(root.splitPane) : null
      const inSplit = splitRect !== null && x >= splitRect.x
        && x <= splitRect.x + splitRect.width && y >= splitRect.y
        && y <= splitRect.y + splitRect.height
      pane = inSplit ? "split" : "main"
      destination = pane === "split" ? root.window.splitDir : root.window.dir
    }
    if (pane === "main" && root.window.rootBrowseActive) return false
    if (pane === "main" && destination === root.window.dir
        && !root.window.canCreateHere) {
      root.window._showNotice(root.window.createBlockReason, true)
      return true
    }
    if (pane === "split" && destination === root.window.splitDir
        && !root.window.splitDirWritable) {
      root.window._showNotice(root.window.splitCreateBlockReason, true)
      return true
    }
    if (destination === "" || destination === "trash:") return false
    for (const source of paths) {
      if (root._nestsIn(source, destination)) {
        root.window._showNotice("A folder cannot be moved into itself", true)
        return true
      }
    }
    const sources = DragDrop.sourcesNotInDestination(paths, destination,
      (path) => root.window._parentLocation(path))
    if (sources.length === 0) return true
    root._transferDropped(sources, destination, modifiers, false)
    return true
  }
}
