pragma ComponentBehavior: Bound

import QtQml
import Vibranium.Common.Io 1.0

// Context-menu construction and activation for the portal file picker.
//
// Extracted from FilePickerWindow.qml. Menu entries, targets, choice state
// and the shared escape path live here and are aliased/forwarded on the
// window root. Menu geometry is emitted through signals handled by
// PickerContextMenus.qml; activation routes back through the window's
// navigation, selection, delete, properties and preference edges.
QtObject {
  id: root

  required property var window

  signal openFolderMenu(real x, real y)
  signal openChoiceMenu(var entries, var rect, real minWidth)
  signal openSortMenu(var entries, var rect)

  property var _menuEntries: []
  property var _menuTarget: null

  property string _choiceMenuId: ""

  function _openChoiceMenu(choiceId, fieldItem) {
    const choice = window.choices.find(function(c) { return String(c?.id ?? "") === choiceId })
    if (choice === undefined) return
    root._choiceMenuId = choiceId
    const entries = []
    const options = Array.isArray(choice.options) ? choice.options : []
    for (let i = 0; i < options.length; i++) {
      entries.push({
        label: String(options[i].label ?? options[i].id ?? ""),
        indicator: "radio",
        checked: String(options[i].id ?? "") === String(window._choiceSelections[choiceId] ?? ""),
        payload: choiceId + "|" + String(options[i].id ?? "")
      })
    }
    openChoiceMenu(entries, fieldItem.mapToItem(window.contentItem, 0, 0,
      fieldItem.width, fieldItem.height), fieldItem.width)
  }

  function _choiceMenuActivated(entry) {
    const payload = String(entry?.payload ?? "")
    const at = payload.indexOf("|")
    if (at < 0) return
    const next = Object.assign({}, window._choiceSelections)
    next[payload.substring(0, at)] = payload.substring(at + 1)
    window._choiceSelections = next
  }

  function _openKeyboardMenu() {
    if (window.newFolderOpen || window.propsOpen || window.unlockOpen || window.authOpen
        || window.driveOpen || window.deleteOpen) return
    const row = window.selectedRow
    const point = row !== null ? window._menuAnchorForRow(row) : null
    if (point === null) {
      const center = window._listingCenterPoint()
      if (row !== null) {
        window._openFolderMenu(row, center)
        return
      }
      window._openEmptyMenu(center)
      return
    }
    if (row !== null) window._openFolderMenu(row, point)
    else window._openEmptyMenu(point)
  }

  function _openFolderMenu(row, point) {
    if (!row) return
    window._focusView()
    if (window.selectedPaths.indexOf(row.path) === -1) {
      for (let i = 0; i < window.rows.length; i++) {
        if (window.rows[i].path === row.path) {
          window._selectIndex(i, 0, true)
          break
        }
      }
    }
    const bookmarkPath = row.isDir === true ? row.path : FilePickerModel.parentPath(row.path)
    if (bookmarkPath === "") return
    const bookmarkLabel = row.isDir === true ? row.name : FilePickerModel.basename(bookmarkPath)
    const prefix = row.isDir === true ? "" : "parent folder "
    const multiple = window.selectedPaths.length > 1
    const items = []
    if (row.isDir === true) {
      items.push({ label: "Open in This Window", icon: "file-folder", payload: "open" })
    } else {
      items.push({ label: "Open", icon: "file", payload: "openFile" })
    }
    items.push({ label: multiple ? "Copy All Paths" : "Copy Path",
      icon: "text-input", payload: "copyPath" })
    items.push({ label: "Properties", icon: "info", payload: "properties" })
    items.push({ separator: true })
    if (window._svc.isBookmarked(bookmarkPath)) {
      items.push({ label: "Remove " + prefix + "bookmark", icon: "book", payload: "remove" })
    } else {
      items.push({ label: "Add " + prefix + "to bookmarks", icon: "book", payload: "add" })
    }
    const canDelete = window._canCreateHere && !window._deleting
    const deleteTip = window._canCreateHere ? "" : "This folder is read-only"
    items.push({ separator: true })
    items.push({ label: "Move to Trash", icon: "trash", payload: "trash",
      enabled: canDelete, disabledTip: deleteTip })
    items.push({ label: "Delete Permanently", icon: "trash", iconColor: "red",
      payload: "delete", enabled: canDelete, disabledTip: deleteTip })
    root._menuEntries = items
    root._menuTarget = { kind: "row", path: bookmarkPath, label: bookmarkLabel,
      row: row, rows: window.selectedPaths.slice() }
    openFolderMenu(point.x, point.y)
  }

  function _openBookmarkMenu(bookmark, point) {
    root._menuEntries = [
      { label: "Open", icon: "file-folder", payload: "open" },
      { label: "Copy Path", icon: "text-input", payload: "copyPath" },
      { separator: true },
      { label: "Remove Bookmark", icon: "book", payload: "remove" }
    ]
    root._menuTarget = { kind: "bookmark", path: bookmark.path, label: bookmark.label }
    openFolderMenu(point.x, point.y)
  }

  function _openPlaceMenu(place, point) {
    root._menuEntries = [
      { label: "Open", icon: "file-folder", payload: "open" },
      { label: "Copy Path", icon: "text-input", payload: "copyPath" }
    ]
    root._menuTarget = { kind: "place", path: place.path, label: place.label }
    openFolderMenu(point.x, point.y)
  }

  function _openNetworkAdd() {
    if (!window._networkAvailable) return
    window._openDriveDialog("add", null)
  }

  function _openNetworkHeaderMenu(point) {
    root._menuTarget = { kind: "networksHeader" }
    root._menuEntries = [
      { label: "Add Network Drive...", icon: "link", payload: "driveAdd" }
    ]
    openFolderMenu(point.x, point.y)
  }

  function _openNetworkMenu(row, point) {
    if (!row) return
    const connected = row.mounted === true
    root._menuTarget = { kind: "network", device: row }
    root._menuEntries = [
      { label: connected ? "Open" : "Connect", icon: connected ? "file-folder" : "link",
        payload: "deviceOpen" },
      { label: "Copy Path", icon: "text-input", payload: "copyUri" },
      ...(row.pinned === true ? [
        { separator: true },
        { label: "Edit Drive...", icon: "edit", payload: "driveEdit" },
        { label: "Remove Drive", icon: "xmark", payload: "driveRemove" }
      ] : []),
      { separator: true },
      { label: "Properties", icon: "info", payload: "deviceProperties" }
    ]
    openFolderMenu(point.x, point.y)
  }

  function _openDeviceMenu(device, point) {
    if (!device) return
    if (window._devicePortable(device)) {
      window._openNetworkMenu(device, point)
      return
    }
    const mounted = device.mounted !== false
    const hidden = window._deviceHidden(device)
    const entries = []
    if (mounted) {
      entries.push({ label: "Open", icon: "file-folder", payload: "deviceOpen" })
      if (device.system !== true) {
        entries.push({ separator: true })
        entries.push({ label: "Unmount", icon: "hard-drive", payload: "deviceUnmount" })
      }
    } else if (device.locked === true) {
      entries.push({ label: "Unlock", icon: "lock", payload: "deviceUnlock" })
    } else {
      entries.push({ label: "Mount", icon: "hard-drive", payload: "deviceMount" })
    }
    entries.push({ separator: true })
    entries.push({ label: "Properties", icon: "info", payload: "deviceProperties" })
    entries.push({ label: "Refresh Disks", icon: "rotate-cw", payload: "refreshDevices" })
    // Removable media is transient, so it has no permanent sidebar slot to
    // hide; only fixed disks and the system row offer the hide entry.
    if (device.removable !== true) {
      entries.push({ separator: true })
      entries.push(hidden
        ? { label: "Unhide", icon: "eye", payload: "deviceUnhide" }
        : { label: "Hide from sidebar", icon: "eye-closed", payload: "deviceHide" })
    }
    root._menuTarget = { kind: "device", device: device }
    root._menuEntries = entries
    openFolderMenu(point.x, point.y)
  }

  function _openDeviceHeaderMenu(point) {
    root._menuTarget = { kind: "devicesHeader" }
    root._menuEntries = [
      { label: window.showHiddenDevices ? "Hide hidden disks" : "Show hidden disks",
        icon: window.showHiddenDevices ? "eye-closed" : "eye",
        indicator: "check", checked: window.showHiddenDevices === true,
        payload: "showHiddenDevices", enabled: window.hiddenDeviceCount > 0 },
      { separator: true },
      { label: "Refresh Disks", icon: "rotate-cw", payload: "refreshDevices" }
    ]
    openFolderMenu(point.x, point.y)
  }

  function _openEmptyMenu(point) {
    root._menuTarget = { kind: "empty" }
    root._menuEntries = [
      { label: "Create New Folder", icon: "file-folder", payload: "mkdir",
        enabled: window._canCreateHere },
      { separator: true },
      { label: "Copy Path", icon: "text-input", payload: "copyCurrentPath" },
      { label: "Select All", icon: "selection", payload: "selectAll",
        enabled: window.multiple },
      { label: "Show Hidden Files", icon: window.prefs.showHidden ? "eye" : "eye-closed",
        indicator: "check", checked: window.prefs.showHidden === true,
        payload: "toggleHidden" },
      { separator: true },
      { label: "Properties", icon: "info", payload: "folderProperties" }
    ]
    openFolderMenu(point.x, point.y)
  }

  readonly property bool _canCreateHere: window.dir !== "" && window.dirWritable

  function _copyPaths(paths) {
    const clean = (paths ?? []).filter(function(p) { return String(p ?? "") !== "" })
    if (clean.length === 0) return
    window._svc.setClipboard(clean.join("\n"))
    window._showNotice(clean.length === 1 ? "Copied path" : "Copied " + clean.length + " paths")
  }

  function _menuActivated(entry) {
    const target = root._menuTarget
    if (!entry || target === null) return
    if (String(entry.payload ?? "").startsWith("col:")) {
      window._toggleColumn(String(entry.payload).substring(4))
      return
    }
    switch (String(entry.payload ?? "")) {
    case "open":
      if (target.path) window._navigate(target.path, true)
      break
    case "openFile":
      if (target.row) window._activateRow(target.row)
      break
    case "add":
      window._svc.addBookmark(target.path, target.label)
      break
    case "remove":
      window._svc.removeBookmark(target.path)
      break
    case "copyPath":
      if (target.kind === "row")
        window._copyPaths(target.rows && target.rows.length > 0 ? target.rows : [target.row?.path])
      else if (target.path)
        window._copyPaths([target.path])
      break
    case "copyCurrentPath":
      window._copyPaths([window.dir])
      break
    case "selectAll":
      window._selectAllRows()
      break
    case "toggleHidden":
      window._toggleHidden()
      break
    case "mkdir":
      window._openNewFolder()
      break
    case "trash":
      window._trashSelection()
      break
    case "delete":
      window._confirmDelete()
      break
    case "properties":
      if (target.row) window._showRowProperties(target.row)
      break
    case "folderProperties":
      window._showFolderProperties()
      break
    case "deviceOpen":
      if (target.device) window._activateDevice(target.device)
      break
    case "driveAdd":
      window._openNetworkAdd()
      break
    case "driveEdit":
      if (target.device) window._openDriveDialog("edit", target.device)
      break
    case "driveRemove":
      if (target.device) window._removeDrive(target.device)
      break
    case "copyUri":
      if (target.device?.uri) window._copyPaths([String(target.device.uri)])
      else if (target.device?.path) window._copyPaths([String(target.device.path)])
      break
    case "deviceMount":
      if (target.device) window._mountDevice(target.device)
      break
    case "deviceUnlock":
      if (target.device) window._promptUnlock(target.device)
      break
    case "deviceUnmount":
      if (target.device) window._unmountDevice(target.device)
      break
    case "deviceProperties":
      if (target.device) window._showDeviceProperties(target.device)
      break
    case "refreshDevices":
      window._loadPlaces()
      break
    case "showHiddenDevices":
      window._toggleHiddenDrives()
      break
    case "deviceHide":
      if (target.device?.removable !== true)
        window._setDeviceHidden(target.device, true)
      break
    case "deviceUnhide":
      window._setDeviceHidden(target.device, false)
      break
    }
  }

  function _escape() {
    if (window.deleteOpen) {
      window._cancelDelete()
      return
    }
    if (window.driveOpen) {
      window.driveOpen = false
      return
    }
    if (window.authOpen) {
      window.authOpen = false
      return
    }
    if (window.unlockOpen) {
      window.unlockOpen = false
      return
    }
    if (window.propsOpen) {
      window.propsOpen = false
      return
    }
    if (window.newFolderOpen) {
      window.newFolderOpen = false
      return
    }
    if (window.pathPopupOpen) {
      window._closePathPopup()
      return
    }
    if (window.menusOpen) {
      window._closeMenus()
      return
    }
    window._svc.dismiss()
  }

  function _openColumnsMenu(point) {
    const entries = []
    for (let i = 0; i < window._allColumns.length; i++) {
      const col = window._allColumns[i]
      entries.push({
        label: col.label,
        indicator: "check",
        checked: window._svc.prefs.columnVisible?.[col.key] === true,
        payload: "col:" + col.key
      })
    }
    root._menuTarget = { kind: "columns" }
    root._menuEntries = entries
    openFolderMenu(point.x, point.y)
  }

  function _toggleColumn(key) {
    const next = Object.assign({}, window._svc.prefs.columnVisible)
    next[key] = next[key] !== true
    window._svc.setPref("columnVisible", next)
  }

  function _openSortMenu(rect) {
    const entries = [
      { label: "Name", icon: "text", indicator: "radio", checked: window.prefs.sortKey === "name", payload: "name" },
      { label: "Size", icon: "package", indicator: "radio", checked: window.prefs.sortKey === "size", payload: "size" },
      { label: "Modified", icon: "clock", indicator: "radio", checked: window.prefs.sortKey === "modified", payload: "modified" },
      { label: "Type", icon: "file", indicator: "radio", checked: window.prefs.sortKey === "type", payload: "type" },
      { separator: true },
      { label: "Hidden files last", icon: "eye-closed", indicator: "check",
        checked: window.prefs.hiddenLast === true, payload: "hiddenLast" },
      { label: "Folders first", icon: "file-folder", indicator: "check",
        checked: window.prefs.foldersFirst !== false, payload: "foldersFirst" },
      { separator: true },
      { label: window.prefs.sortDescending ? "Ascending" : "Descending",
        icon: "sort", payload: "direction" }
    ]
    openSortMenu(entries, rect)
  }
}
