pragma ComponentBehavior: Bound

import QtQuick
import QtQml
import Vibranium.Common.Io 1.0
import Vibranium.Common.Ui 1.0

// Modal dialog state and actions for the portal file picker.
//
// Extracted from FilePickerWindow.qml. The open flags, draft fields and
// delete/new-folder/drive/properties state live here and are aliased on the
// window root, where the one shared appear progress reacts to open changes.
// All backend requests, notices, navigation, focus handoff and network
// actions go through `window`; PickerDialogs.qml renders the cards from the
// aliased state.
QtObject {
  id: root

  required property var window

  property bool newFolderOpen: false
  property string newFolderName: ""

  function _openNewFolder() {
    if (window.dir === "") return
    root.newFolderName = ""
    root.newFolderOpen = true
    window._focusNewFolderField()
  }

  function _createFolder() {
    const name = FilePickerModel.cleanName(root.newFolderName)
    if (name === "") {
      window._showNotice("Choose a folder name")
      return
    }
    const target = FilePickerModel.joinPath(window.dir, name)
    window._request("mkdir", { path: target }, result => {
      root.newFolderOpen = false
      const created = String(result.entry?.path ?? target)
      window._navigate(created, true)
    }, error => {
      window._showNotice(String(error.message ?? "Could not create the folder"))
    })
  }

  property bool deleteOpen: false
  property var _deleteTargets: []
  property bool _deleting: false

  readonly property string _deleteMessage: {
    const rows = Array.isArray(root._deleteTargets) ? root._deleteTargets : []
    if (rows.length === 1) {
      return "Delete \"" + String(rows[0]?.name ?? "")
        + "\" permanently? This cannot be undone."
    }
    if (rows.length > 1)
      return "Delete " + rows.length + " selected items permanently? This cannot be undone."
    return ""
  }

  function _deleteTarget(row) {
    return {
      name: String(row?.name ?? ""),
      path: String(row?.path ?? ""),
      pathKey: String(row?.pathKey ?? ""),
      isDir: row?.isDir === true
    }
  }

  function _deleteArg(row) {
    const key = String(row?.pathKey ?? "")
    if (key !== "") {
      return { path: String(row?.path ?? ""), pathKey: key }
    }
    return String(row?.path ?? "")
  }

  function _selectedDeleteRows() {
    const out = []
    for (let i = 0; i < window.selectedPaths.length; i++) {
      const row = window._rowForPath(window.selectedPaths[i])
      if (row !== null) out.push(window._deleteTarget(row))
    }
    if (out.length === 0 && window.selectedRow !== null && window.selectedRow !== undefined)
      out.push(window._deleteTarget(window.selectedRow))
    return out
  }

  function _trashSelection(rows) {
    const targets = Array.isArray(rows) ? rows : root._selectedDeleteRows()
    root._removeRows(targets, "trash")
  }

  function _confirmDelete(rows) {
    const targets = Array.isArray(rows) ? rows : root._selectedDeleteRows()
    if (targets.length === 0) return
    root._deleteTargets = targets
    root.deleteOpen = true
  }

  function _cancelDelete() {
    root.deleteOpen = false
  }

  function _deleteConfirmed() {
    const targets = root._deleteTargets
    root.deleteOpen = false
    root._removeRows(targets, "delete")
  }

  function _forgetDeleted(rows) {
    if (!Array.isArray(rows) || rows.length === 0) return
    const gone = Object.create(null)
    for (let i = 0; i < rows.length; i++) {
      const path = String(rows[i]?.path ?? "")
      if (path !== "") gone[path] = true
    }
    const kept = window.selectedPaths.filter(function(p) { return gone[p] !== true })
    const wasSelected = window.selectedPath !== "" && gone[window.selectedPath] === true
    window.selectedPaths = kept
    if (wasSelected)
      window.selectedPath = kept.length > 0 ? kept[kept.length - 1] : ""
    if (window.anchorPath !== "" && gone[window.anchorPath] === true) {
      window.anchorIndex = -1
      window.anchorPath = ""
    }
    window._loadDir()
  }

  function _removeRows(rows, command) {
    if (root._deleting) return
    const targets = Array.isArray(rows)
      ? rows.filter(function(row) { return String(row?.path ?? "") !== "" }) : []
    if (targets.length === 0) return
    if (!window._canCreateHere) {
      window._showNotice(window.dir === "" ? "No folder is open" : "This folder is read-only")
      return
    }
    const trash = command === "trash"
    const visit = window._svc.current
    const paths = targets.map(function(row) { return root._deleteArg(row) })
    root._deleting = true
    window._request(command, { paths: paths }, function(result) {
      root._deleting = false
      if (visit === null || window._svc.current !== visit) return
      const failed = Array.isArray(result?.failed) ? result.failed : []
      const failedPaths = Object.create(null)
      const failedKeys = Object.create(null)
      for (let i = 0; i < failed.length; i++) {
        const path = String(failed[i]?.path ?? "")
        const key = String(failed[i]?.pathKey ?? "")
        if (path !== "") failedPaths[path] = true
        if (key !== "") failedKeys[key] = true
      }
      const gone = targets.filter(function(row) {
        return failedPaths[String(row.path ?? "")] !== true
          && (String(row.pathKey ?? "") === "" || failedKeys[String(row.pathKey)] !== true)
      })
      if (gone.length > 0) root._forgetDeleted(gone)
      if (failed.length > 0) {
        const message = String(failed[0]?.message ?? "")
        const prefix = failed.length === 1
          ? (trash ? "Could not move to the Trash" : "Could not delete")
          : failed.length + (trash ? " items could not be moved to the Trash"
            : " items could not be deleted")
        window._showNotice(message !== "" ? prefix + ": " + message : prefix)
      } else if (gone.length === 1) {
        window._showNotice(trash
          ? "Moved " + String(gone[0].name ?? "") + " to the Trash"
          : "Deleted " + String(gone[0].name ?? ""))
      } else if (gone.length > 1) {
        window._showNotice(trash
          ? "Moved " + gone.length + " items to the Trash"
          : "Deleted " + gone.length + " items")
      }
    }, function(error) {
      root._deleting = false
      if (visit === null || window._svc.current !== visit) return
      window._showNotice(String(error?.message
        ?? (trash ? "Could not move to the Trash" : "Could not delete")))
    })
  }

  function _openDriveDialog(mode, row) {
    root._driveMode = mode === "edit" ? "edit" : "add"
    root._driveEditId = mode === "edit" ? String(row?.id ?? "") : ""
    root._driveLabel = mode === "edit" ? String(row?.label ?? "") : ""
    root._driveUri = String(row?.uri ?? "")
    root._driveUsername = mode === "edit" && String(row?.username ?? "") !== ""
      ? String(row.username) : window._networkUsername(row?.uri)
    root._driveSecret = ""
    root._driveError = ""
    root.driveOpen = true
    window._focusDriveUriField()
  }

  function _savedDrives() {
    return window._listOf(window._svc.savedNetworks)
  }

  function _submitDrive() {
    const uri = String(root._driveUri ?? "").trim()
    const username = String(root._driveUsername ?? "").trim()
    if (!NetworkDrives.isRemoteUri(uri)) {
      root._driveError = "Enter a network address such as smb://server/share"
      return
    }
    const scheme = NetworkDrives.schemeOf(uri)
    const rest = uri.substring(uri.indexOf("://") + 3)
    const authority = rest.split(/[/?#]/)[0]
    if (scheme === "" || authority === "") {
      root._driveError = "This address is incomplete"
      return
    }
    if (window._networkSchemes.length > 0 && !window._networkSchemes.includes(scheme)) {
      root._driveError = "This protocol is not available on this system"
      return
    }
    const entry = {
      id: root._driveEditId !== "" ? root._driveEditId : NetworkDrives.uriKey(uri),
      label: String(root._driveLabel ?? "").trim() !== ""
        ? String(root._driveLabel).trim() : window._locationName(uri),
      uri: uri,
      username: username
    }
    const wasAdd = root._driveMode === "add"
    const secret = String(root._driveSecret ?? "")
    // Saved drives are read-only in the picker (the File Manager owns
    // the list); connecting still works for a fresh entry.
    const saved = window._svc.saveNetworkDrive(entry)
    root.driveOpen = false
    window._loadNetworks()
    if (!saved)
      window._showNotice("Saved drives are managed in the File Manager")
    if (wasAdd)
      window._connectNetwork(entry, username, secret)
  }

  function _removeDrive(row) {
    const uri = String(row?.uri ?? "")
    if (uri === "") return
    // Read-only here: removal happens in the File Manager.
    if (!window._svc.removeNetworkDrive(uri)) {
      window._showNotice("Saved drives are managed in the File Manager")
      return
    }
    window._loadNetworks()
    window._showNotice("Removed " + String(row.label ?? window._locationName(uri)))
  }

  property bool driveOpen: false
  property string _driveMode: "add"
  property string _driveEditId: ""
  property string _driveLabel: ""
  property string _driveUri: ""
  property string _driveUsername: ""
  property string _driveSecret: ""
  property string _driveError: ""

  function _showProperties(title, rows) {
    root._propsTitle = String(title ?? "")
    root._propsRows = rows ?? []
    root.propsOpen = true
  }

  function _showRowProperties(row) {
    const apply = facts => {
      const isDir = facts?.isDir === true || row.isDir === true
      root._showProperties(row.name, [
        { label: "Path", value: row.path },
        { label: "Type", value: String(facts?.typeLabel ?? row.typeLabel ?? "") },
        { label: "MIME Type", value: String(facts?.mime ?? row.mime ?? "") },
        ...(isDir ? [] : [{ label: "Size", value: FilePickerModel.formatSize(Number(facts?.size ?? row.size)) }]),
        { label: "Modified", value: facts?.modified ? window._modifiedLabel(Number(facts.modified)) : "" },
        { label: "Created", value: facts?.created ? window._modifiedLabel(Number(facts.created)) : "" },
        { label: "Permissions", value: String(facts?.permissions ?? row.permissions ?? "") },
        { label: "Owner", value: String(facts?.owner ?? row.owner ?? "") },
        { label: "Group", value: String(facts?.group ?? row.group ?? "") },
        ...(facts?.isSymlink === true || row.isSymlink === true
          ? [{ label: "Link Target", value: String(facts?.target ?? row.target ?? "") }] : [])
      ].filter(function(r) { return String(r.value ?? "") !== "" }))
    }
    if (String(row.pathKey ?? "") !== "" || String(row.path ?? "") !== "")
      window._statEntry(row, (facts, error) => apply(error === null ? facts : row))
    else
      apply(row)
  }

  function _showFolderProperties() {
    window._statEntry({ path: window.dir, pathKey: "" }, (facts, error) => {
      if (error !== null || facts === null) {
        window._showNotice(String(error?.message ?? "Could not read this folder"))
        return
      }
      window._showRowProperties(Object.assign({}, facts, { name: FilePickerModel.basename(window.dir) || window.dir }))
    })
  }

  function _showDeviceProperties(device) {
    const total = Number(device.totalBytes)
    const free = Number(device.freeBytes)
    root._showProperties(window._deviceLabel(device), [
      { label: "Device", value: String(device.device ?? "") },
      { label: "File System", value: String(device.fstype ?? "") },
      { label: "Mount Point", value: String(device.mountPath ?? device.path ?? "") },
      { label: "State", value: device.mounted === false ? "Not mounted" : "Mounted" },
      ...(total > 0 ? [{ label: "Capacity", value: FilePickerModel.formatSize(total) }] : []),
      ...(free >= 0 && total > 0 ? [{ label: "Free Space", value: FilePickerModel.formatSize(free) }] : [])
    ].filter(function(r) { return String(r.value ?? "") !== "" }))
  }

  property bool propsOpen: false
  property string _propsTitle: ""
  property var _propsRows: []
}
