pragma ComponentBehavior: Bound

import QtQml
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Io 1.0

import "PickerPlacesLogic.js" as PlacesLogic

// Places, devices and network-drive state for the portal file picker.
//
// Previously inline in FilePickerWindow.qml. The controller owns the backend
// inventory (locations, places, networks, networkUsage), the hidden/reveal
// preference transitions and the mount/unmount/unlock/connect request edges.
// The window stays the single writer of navigation and notices: this object
// calls window._navigate / window._showNotice / window._request and reads
// window._svc, so there is no parallel service or preference store.
//
// Async completions are generation-guarded by the window's backend request
// seam; timers belong here and stop on Component.onDestruction. Reveal and
// hide transitions drive the shared MotionPolicy progress instead of timers.
QtObject {
  id: root

  required property var window

  signal focusAuthPassword()
  signal focusUnlockSecret()

  // --- inventory -------------------------------------------------------
  property var _placesBackend: [{ label: "Home", path: window._svc.home, icon: "home" }]
  property var _devicesBackend: []
  property bool _devicesLoaded: false
  property bool showHiddenDevices: false
  property var _deviceRevealKeys: ({})
  property var _deviceRemoveKeys: ({})
  readonly property var hiddenDeviceKeys: Array.isArray(window.prefs.hiddenDevices)
    ? window.prefs.hiddenDevices : []

  property var _networkConnected: []
  property var _networkDiscovered: []
  property bool _networkAvailable: false
  property var _networkSchemes: []
  property bool _networkLoaded: false
  property var _networkUsage: ({})
  property string _networkUsageSignature: ""
  property bool _networkUsagePending: false
  property string _networkBusyKey: ""

  property bool authOpen: false
  property var _authRow: null
  property string _authUsername: ""
  property string _authSecret: ""
  property string _deviceBusyKey: ""
  property string _recentMountDevice: ""
  property bool unlockOpen: false
  property string _unlockSecret: ""
  property var _unlockTarget: null

  property Timer _recentMountTimer: Timer {
    interval: 1500
    onTriggered: root._recentMountDevice = ""
  }

  property Timer _deviceHideTimer: Timer {
    interval: Ui.normalMs
    onTriggered: {
      root._setShowHiddenDrives(false)
      root._deviceRemoveKeys = ({})
    }
  }

  property Timer _deviceRevealTimer: Timer {
    interval: Ui.normalMs
    onTriggered: root._deviceRevealKeys = ({})
  }

  readonly property bool deviceTimersRunning:
    root._deviceHideTimer.running || root._deviceRevealTimer.running

  Component.onDestruction: {
    root._recentMountTimer.stop()
    root._deviceHideTimer.stop()
    root._deviceRevealTimer.stop()
  }

  // --- derived rows ---------------------------------------------------
  readonly property var places: PlacesLogic.placesRows(
    root._placesBackend, p => FilePickerModel.normalizePath(p),
    p => FilePickerModel.basename(p))

  readonly property var bookmarkedRows: PlacesLogic.bookmarkedRows(
    root.places, window._svc.bookmarks, p => FilePickerModel.normalizePath(p))

  readonly property var allNetworkRows: NetworkDrives.mergeRows(
    PlacesLogic.listOf(window._svc.savedNetworks),
    root._networkConnected, root._networkDiscovered,
    function(uri) { return root._locationName(uri) })

  readonly property var networkRows: PlacesLogic.networkOnlyRows(
    root.allNetworkRows, row => root._portableRow(row))

  readonly property var portableDevices: PlacesLogic.portableRows(
    root.allNetworkRows, row => root._portableRow(row))

  readonly property var orderedDevices: PlacesLogic.orderedDevices(
    root._devicesBackend, window.prefs.deviceOrder,
    device => root._deviceKey(device))

  readonly property var fixedDevices: {
    const parts = PlacesLogic.partitionDevices(root.orderedDevices,
      device => root._portableRow(device),
      device => root._deviceHidden(device) && !root.showHiddenDevices)
    return parts.fixed
  }

  readonly property var removableDevices: {
    const parts = PlacesLogic.partitionDevices(root.orderedDevices,
      device => root._portableRow(device),
      device => root._deviceHidden(device) && !root.showHiddenDevices)
    const out = parts.removable
    const portable = root.portableDevices
    for (let i = 0; i < portable.length; i++) {
      if (root._deviceHidden(portable[i]) && !root.showHiddenDevices) continue
      out.push(portable[i])
    }
    return out
  }

  readonly property int hiddenDeviceCount: root.hiddenDeviceKeys.length

  // --- inventory loading ----------------------------------------------
  function _loadPlaces() {
    if (window._svc.current === null) return
    root._loadNetworks()
    window._request("locations", {}, result => {
      if (window._svc.current === null) return
      if (Array.isArray(result.places) && result.places.length > 0)
        root._placesBackend = result.places
    }, () => {})
    window._request("places", {}, result => {
      if (window._svc.current === null) return
      if (Array.isArray(result.devices)) {
        root._devicesBackend = result.devices
        root._devicesLoaded = true
      }
    }, () => {})
  }

  function _loadNetworks(onDone) {
    window._request("networks", {}, result => {
      root._networkAvailable = result.available === true
      root._networkConnected = Array.isArray(result.connected) ? result.connected : []
      root._networkDiscovered = Array.isArray(result.discovered) ? result.discovered : []
      root._networkSchemes = Array.isArray(result.schemes) ? result.schemes : []
      root._networkLoaded = true
      root._refreshNetworkUsage()
      if (typeof onDone === "function") onDone()
    }, () => {
      root._networkAvailable = false
      root._networkConnected = []
      root._networkDiscovered = []
      root._networkLoaded = true
      if (typeof onDone === "function") onDone()
    })
  }

  function _refreshNetworkUsage() {
    if (root._networkUsagePending) return
    const uris = []
    const mounted = {}
    const rows = root.allNetworkRows
    for (let i = 0; i < rows.length; i++) {
      if (rows[i].mounted !== true) continue
      const key = root._networkUriKey(rows[i].uri)
      if (key === "" || mounted[key] === true) continue
      mounted[key] = true
      uris.push(String(rows[i].uri))
    }
    const signature = uris.join("\n")
    if (signature === root._networkUsageSignature) return
    root._networkUsageSignature = signature
    if (uris.length === 0) {
      if (Object.keys(root._networkUsage).length > 0) root._networkUsage = ({})
      return
    }
    root._networkUsagePending = true
    window._request("networkUsage", { uris: uris }, result => {
      root._networkUsagePending = false
      const next = {}
      const usage = Array.isArray(result.usage) ? result.usage : []
      for (const item of usage) {
        const key = root._networkUriKey(item.uri)
        if (key !== "") next[key] = item
      }
      root._networkUsage = next
    }, () => {
      root._networkUsagePending = false
      root._networkUsage = ({})
    })
  }

  // --- identity and row facts -----------------------------------------
  function _listOf(value) { return PlacesLogic.listOf(value) }
  function _networkUriKey(uri) { return NetworkDrives.uriKey(uri) }
  function _networkScheme(uri) { return NetworkDrives.schemeOf(uri) }
  function _networkUsername(uri) { return NetworkDrives.usernameFromUri(uri) }
  function _locationName(uri) { return NetworkDrives.locationName(uri) }
  function _portableRow(row) { return NetworkDrives.portableRow(row) }

  function _deviceKey(device) { return PlacesLogic.deviceKey(device) }
  function _deviceIdentity(device) { return PlacesLogic.deviceIdentity(device) }
  function _deviceAliases(device) {
    return PlacesLogic.deviceAliases(device,
      root._deviceIdentity(device), root._deviceKey(device))
  }
  function _deviceHidden(device) {
    return PlacesLogic.deviceHidden(device, root.hiddenDeviceKeys,
      root._deviceIdentity(device), root._deviceKey(device))
  }
  function _reorderDeviceKeys(keys, from, to) {
    return PlacesLogic.reorderKeys(keys, from, to)
  }
  function _deviceLabel(device) {
    return PlacesLogic.deviceLabel(device, n => FilePickerModel.formatSize(n))
  }
  function _deviceUsageRatio(device) {
    return PlacesLogic.deviceUsageRatio(device,
      row => root._networkUsageRatio(row), row => root._portableRow(row))
  }
  function _deviceTipLines(device) {
    return PlacesLogic.deviceTipLines(device, n => FilePickerModel.formatSize(n))
  }
  function _devicePortable(device) {
    return device?.portable === true || root._portableRow(device)
  }
  function _networkUsageRatio(row) {
    return PlacesLogic.networkUsageRatio(
      root._networkUsage[root._networkUriKey(row?.uri)] ?? null)
  }
  function _networkRowIcon(row) { return PlacesLogic.networkRowIcon(row) }

  // --- visibility and ordering ----------------------------------------
  function _moveDevice(devices, from, to) {
    if (!Array.isArray(devices) || from < 0 || to < 0
        || from >= devices.length || to >= devices.length || from === to)
      return
    const keys = root.orderedDevices.map(device => root._deviceKey(device))
    const fromAt = keys.indexOf(root._deviceKey(devices[from]))
    const toAt = keys.indexOf(root._deviceKey(devices[to]))
    if (fromAt < 0 || toAt < 0) return
    const next = root._reorderDeviceKeys(keys, fromAt, toAt)
    window._svc.setPref("deviceOrder", next)
  }

  function _setShowHiddenDrives(value) {
    const shown = value === true
    root.showHiddenDevices = shown
    window._svc.setPref("showHiddenDevices", shown)
  }

  function _toggleHiddenDrives() {
    const show = !root.showHiddenDevices
    if (!MotionPolicy.enabled) {
      root._setShowHiddenDrives(show)
      return
    }
    const affected = {}
    for (let i = 0; i < root.orderedDevices.length; i++) {
      const device = root.orderedDevices[i]
      if (root._deviceHidden(device)) affected[root._deviceKey(device)] = true
    }
    root._deviceRevealTimer.stop()
    root._deviceHideTimer.stop()
    root._deviceRemoveKeys = ({})
    root._deviceRevealKeys = ({})
    if (show) {
      root._deviceRevealKeys = affected
      root._setShowHiddenDrives(true)
      root._deviceRevealTimer.restart()
    } else {
      root._deviceRemoveKeys = affected
      root._deviceHideTimer.restart()
    }
  }

  function _setDeviceHidden(device, hidden) {
    if (!device) return
    const identity = root._deviceIdentity(device)
    if (identity === "") return
    const aliases = root._deviceAliases(device)
    const before = root.hiddenDeviceKeys
    let next = before.filter(key => aliases.indexOf(key) < 0)
    if (hidden === true) next.push(identity)
    if (next.length === before.length && next.every((key, i) => key === before[i]))
      return
    window._svc.setPref("hiddenDevices", next)
  }

  // Visible bookmark indexes map onto the full GTK list (the picker hides
  // bookmarks that duplicate Places rows), mirroring the File Manager's
  // _moveBookmark mapping.
  function _moveVisibleBookmark(from, to) {
    const rows = root.bookmarkedRows
    if (!Number.isFinite(from) || !Number.isFinite(to)
        || from < 0 || to < 0 || from >= rows.length || to >= rows.length)
      return
    if (from === to) return
    const fromPath = FilePickerModel.normalizePath(String(rows[from]?.path ?? ""))
    const toPath = FilePickerModel.normalizePath(String(rows[to]?.path ?? ""))
    let fullFrom = -1
    let fullTo = -1
    for (let i = 0; i < window._svc.bookmarks.length; i++) {
      const bookmark = window._svc.bookmarks[i]
      if (bookmark.local !== true) continue
      const path = FilePickerModel.normalizePath(String(bookmark.path ?? ""))
      if (path === fromPath) fullFrom = i
      if (path === toPath) fullTo = i
    }
    if (fullFrom < 0 || fullTo < 0) return
    window._svc.moveBookmark(fullFrom, fullTo)
  }

  // --- activation and mounts ------------------------------------------
  function _activateNetwork(row) {
    if (!row || !root._networkAvailable) {
      if (!root._networkAvailable) window._showNotice("Networks are unavailable")
      return
    }
    const fuse = String(row.fusePath ?? "")
    if (row.mounted === true && fuse.startsWith("/")) {
      window._navigate(fuse, true)
      return
    }
    root._connectNetwork(row, String(row.username ?? ""), "")
  }

  function _connectNetwork(row, username, password) {
    const uri = String(row?.uri ?? "")
    if (uri === "") return
    const key = root._networkUriKey(uri)
    root._networkBusyKey = key
    window._request("list", {
      path: uri,
      username: String(username ?? ""),
      password: String(password ?? ""),
      showHidden: true,
      stream: false,
      limit: 5
    }, () => {
      root._loadNetworks(() => {
        root._networkBusyKey = ""
        root.authOpen = false
        let fuse = ""
        const rows = root.allNetworkRows
        for (let i = 0; i < rows.length; i++) {
          if (root._networkUriKey(rows[i].uri) === key && rows[i].mounted === true)
            fuse = String(rows[i].fusePath ?? "")
        }
        if (fuse.startsWith("/")) window._navigate(fuse, true)
        else window._showNotice("Connected, but its local mount did not appear")
      })
    }, error => {
      root._networkBusyKey = ""
      if (error?.code === "auth-required") {
        root._authRow = row
        root._authUsername = String(username ?? "") !== "" ? String(username)
          : (String(row.username ?? "") !== "" ? String(row.username) : root._networkUsername(uri))
        root._authSecret = String(password ?? "")
        root.authOpen = true
        Qt.callLater(root.focusAuthPassword)
      } else {
        window._showNotice(String(error?.message ?? "Could not connect"))
      }
    })
  }

  function _activateDevice(device) {
    if (!device) return
    if (root._devicePortable(device)) {
      root._activateNetwork(device)
      return
    }
    if (device.mounted === false) {
      if (device.locked === true) root._promptUnlock(device)
      else root._mountDevice(device)
      return
    }
    const path = String(device.path ?? device.mountPath ?? "")
    if (path !== "") window._navigate(path, true)
  }

  function _mountDevice(device) {
    if (!device || device.mounted !== false) return
    if (device.locked === true) {
      root._promptUnlock(device)
      return
    }
    if (root._deviceBusyKey !== "") return
    root._deviceBusyKey = root._deviceKey(device)
    window._request("mount", {
      device: String(device.device ?? ""),
      gvfs: device.gvfs === true
    }, result => {
      const path = String(result.path ?? result.mountPath ?? "")
      root._recentMountDevice = String(device.device ?? "")
      root._recentMountTimer.restart()
      root._deviceBusyKey = ""
      root._loadPlaces()
      if (path !== "") window._navigate(path, true)
    }, error => {
      root._deviceBusyKey = ""
      window._showNotice(String(error.message ?? "Could not mount the volume"))
    })
  }

  function _unmountDevice(device) {
    if (!device || device.mounted === false || device.system === true) return
    if (root._deviceBusyKey !== "") return
    const mountPath = String(device.path ?? "")
    const inside = mountPath !== ""
      && (window.dir === mountPath || window.dir.startsWith(mountPath + "/"))
    root._deviceBusyKey = root._deviceKey(device)
    window._request("unmount", {
      device: String(device.device ?? ""),
      gvfs: device.gvfs === true
    }, () => {
      root._deviceBusyKey = ""
      root._loadPlaces()
      if (inside) window._navigate(window._svc.home, true)
    }, error => {
      root._deviceBusyKey = ""
      window._showNotice(String(error.message ?? "Could not unmount the volume"))
    })
  }

  function _promptUnlock(device) {
    root._unlockTarget = device
    root._unlockSecret = ""
    root.unlockOpen = true
    Qt.callLater(root.focusUnlockSecret)
  }

  function _submitUnlock(secret) {
    const device = root._unlockTarget
    const value = String(secret ?? "")
    if (!device || value === "") return
    root._deviceBusyKey = root._deviceKey(device)
    window._request("unlock", {
      device: String(device.device ?? ""),
      secret: value
    }, result => {
      const path = String(result.path ?? result.mountPath ?? "")
      root._recentMountDevice = String(device.device ?? "")
      root._recentMountTimer.restart()
      root._deviceBusyKey = ""
      root.unlockOpen = false
      root._unlockTarget = null
      root._loadPlaces()
      if (path !== "") window._navigate(path, true)
    }, error => {
      root._deviceBusyKey = ""
      window._showNotice(String(error.message ?? "Could not unlock the volume"))
    })
  }
}
