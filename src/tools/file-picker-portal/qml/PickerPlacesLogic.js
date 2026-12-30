// Pure places, devices and network-row helpers for the portal file picker.
//
// Extracted from FilePickerWindow.qml so row derivation and hidden-device
// identity stay pure and testable. All filesystem and preference reads happen
// in PickerPlacesController; nothing here imports Qt or mutates its inputs.
.pragma library

function listOf(value) {
  const out = []
  if (value === null || value === undefined || typeof value !== "object") return out
  const count = Number(value.length)
  if (!Number.isFinite(count) || count < 0) return out
  for (let i = 0; i < count; i++) out.push(value[i])
  return out
}

function deviceKey(device) {
  return String(device?.device ?? device?.path ?? "")
}

// Hidden devices are remembered across visits, so they need an identity
// that survives /dev/sdX renaming and the different row facts after a
// mount. The backend publishes a stable id for block devices and the URI
// for GVfs devices; the old path remains an alias for older preferences.
function deviceIdentity(device) {
  const id = String(device?.id ?? "").trim()
  return id !== "" ? id : deviceKey(device)
}

function deviceAliases(device, identity, key) {
  const out = []
  const add = value => {
    const text = String(value ?? "").trim()
    if (text !== "" && out.indexOf(text) < 0) out.push(text)
  }
  add(identity)
  add(key)
  add(device?.uri)
  add(device?.path)
  return out
}

function deviceHidden(device, hiddenKeys, identity, key) {
  const aliases = deviceAliases(device, identity, key)
  for (let i = 0; i < aliases.length; i++) {
    if (hiddenKeys.indexOf(aliases[i]) >= 0) return true
  }
  return false
}

function reorderKeys(keys, from, to) {
  if (!Array.isArray(keys) || from < 0 || to < 0
      || from >= keys.length || to >= keys.length || from === to)
    return keys
  const next = keys.slice()
  const moved = next.splice(from, 1)[0]
  next.splice(to, 0, moved)
  return next
}

function orderedDevices(devices, deviceOrder, keyOf) {
  const order = Array.isArray(deviceOrder) ? deviceOrder : []
  const rank = {}
  for (let i = 0; i < order.length; i++) rank[order[i]] = i
  const source = Array.isArray(devices) ? devices : []
  const indexed = source.map((device, index) => ({
    device: device,
    index: index,
    key: keyOf(device)
  }))
  indexed.sort((a, b) => {
    const ra = rank[a.key] === undefined ? 1000000 : rank[a.key]
    const rb = rank[b.key] === undefined ? 1000000 : rank[b.key]
    return ra === rb ? a.index - b.index : ra - rb
  })
  return indexed.map(entry => entry.device)
}

function partitionDevices(ordered, portableRow, isHidden) {
  const fixed = []
  const removable = []
  for (let i = 0; i < ordered.length; i++) {
    const device = ordered[i]
    if (!device) continue
    const portable = portableRow(device)
    if (isHidden(device)) continue
    if (portable) continue
    if (device.removable === true) removable.push(device)
    else fixed.push(device)
  }
  return { fixed: fixed, removable: removable }
}

// Places are normalized and deduplicated by path; bookmark rows that
// duplicate a Place or another bookmark are suppressed.
function placesRows(placesBackend, normalizePath, basename) {
  const out = []
  const seen = {}
  const source = Array.isArray(placesBackend) ? placesBackend : []
  for (let i = 0; i < source.length; i++) {
    const row = source[i]
    const path = normalizePath(String(row?.path ?? ""))
    if (path === "" || seen[path] === true) continue
    seen[path] = true
    out.push({ label: String(row.label ?? basename(path)), path: path,
      icon: String(row.icon ?? "file-folder") })
  }
  return out
}

function bookmarkedRows(places, bookmarks, normalizePath) {
  const out = []
  const placePaths = {}
  for (let p = 0; p < places.length; p++)
    placePaths[normalizePath(places[p].path)] = true
  const seen = {}
  const list = Array.isArray(bookmarks) ? bookmarks : []
  for (let i = 0; i < list.length; i++) {
    if (list[i].local !== true || list[i].path === "") continue
    const p = normalizePath(list[i].path)
    if (placePaths[p] === true || seen[p] === true) continue
    seen[p] = true
    out.push(list[i])
  }
  return out
}

function deviceLabel(device, formatSize) {
  if (device?.portable === true) return String(device.label ?? "")
  const label = String(device?.label ?? "")
  const name = String(device?.name ?? "")
  const fs = String(device?.fstype ?? "")
  const size = Number(device?.sizeBytes) > 0 ? formatSize(Number(device.sizeBytes)) : ""
  if (device?.mounted === false && name !== "" && label === name && fs !== "")
    return [size, fs, "volume"].filter(function(part) { return part !== "" }).join(" ")
  return label !== "" ? label : name
}

function deviceUsageRatio(device, networkUsageRatio, portableRow) {
  if (!device) return -1
  // A portable transport is a mount with a URI, not a block device: its
  // capacity arrives through the same GIO query as a network mount.
  if (device.portable === true || portableRow(device))
    return networkUsageRatio(device)
  if (device.mounted === false) return -1
  const free = Number(device.freeBytes)
  const total = Number(device.totalBytes)
  if (!(total > 0) || free < 0) return -1
  return Math.max(0, Math.min(1, 1 - free / total))
}

function deviceTipLines(device, formatSize) {
  if (!device) return []
  if (device.portable === true) {
    const lines = [{
      icon: device.smartphone === true ? "smartphone" : "camera",
      text: String(device.fstype ?? "").toUpperCase() !== ""
        ? String(device.fstype).toUpperCase() + " portable device"
        : "Portable device"
    }]
    if (String(device.uri ?? "") !== "")
      lines.push({ icon: "file-network", text: String(device.uri) })
    return lines
  }
  if (device.mounted === false)
    return [device.locked === true
      ? { icon: "lock", text: "Click to unlock" }
      : { icon: "hard-drive", text: "Click to mount" }]
  const lines = [{
    icon: "hard-drive",
    text: String(device.path ?? device.mountPath ?? "")
  }]
  const free = Number(device.freeBytes)
  const total = Number(device.totalBytes)
  if (free >= 0 && total > 0)
    lines.push({ icon: "chart", text: formatSize(free) + " / "
      + formatSize(total) + " free" })
  return lines
}

function networkUsageRatio(usage) {
  if (usage === null || usage === undefined) return -1
  const total = Number(usage.totalBytes)
  const free = Number(usage.freeBytes)
  if (!(total > 0) || !(free >= 0) || free > total) return -1
  return (total - free) / total
}

function networkRowIcon(row) {
  if (row?.smartphone === true) return "smartphone"
  if (String(row?.icon ?? "") === "camera") return "camera"
  return "link"
}

function portableRows(allRows, portableRow) {
  return allRows.filter(function(row) { return Boolean(portableRow(row)) }).map(function(row) {
    return Object.assign({}, row, { removable: true, portable: true,
      path: String(row.uri ?? row.path ?? ""), device: String(row.uri ?? "") })
  })
}

function networkOnlyRows(allRows, portableRow) {
  return allRows.filter(function(row) { return !portableRow(row) })
}

if (typeof module !== "undefined") {
  module.exports = {
    listOf: listOf,
    deviceKey: deviceKey,
    deviceIdentity: deviceIdentity,
    deviceAliases: deviceAliases,
    deviceHidden: deviceHidden,
    reorderKeys: reorderKeys,
    orderedDevices: orderedDevices,
    partitionDevices: partitionDevices,
    placesRows: placesRows,
    bookmarkedRows: bookmarkedRows,
    deviceLabel: deviceLabel,
    deviceUsageRatio: deviceUsageRatio,
    deviceTipLines: deviceTipLines,
    networkUsageRatio: networkUsageRatio,
    networkRowIcon: networkRowIcon,
    portableRows: portableRows,
    networkOnlyRows: networkOnlyRows
  }
}
