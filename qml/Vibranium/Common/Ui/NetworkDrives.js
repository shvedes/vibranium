.pragma library

// Shared network-drive inventory logic for the File Manager and the File
// Picker: URI identity, saved-drive merging with the live GVfs inventory,
// and the saved-list mutations behind pin/unpin/save. Pure data in/out;
// the backend (`networks`/`networkUsage` commands) and the persisted
// `fileManager.networks` section stay the authorities for facts and
// storage. Rows produced here carry `fusePath` (the local GVfs mount path
// when mounted) alongside the FM-shaped `path`/`uri` fields.

function uriKey(uri) {
  return String(uri ?? "").trim().replace(/\/+$/, "")
}

function isRemoteUri(value) {
  const text = String(value ?? "")
  return /^[A-Za-z][A-Za-z0-9+.-]*:\/\//.test(text) && !/^file:\/\//i.test(text)
}

function schemeOf(uri) {
  const match = String(uri ?? "").match(/^([A-Za-z][A-Za-z0-9+.-]*):\/\//)
  return match ? match[1].toLowerCase() : ""
}

function decodePart(value) {
  try {
    return decodeURIComponent(String(value ?? ""))
  } catch (error) {
    return String(value ?? "")
  }
}

function usernameFromUri(uri) {
  const match = String(uri ?? "").match(/^[A-Za-z][A-Za-z0-9+.-]*:\/\/(?:([^@/]+)@)?/)
  if (!match || !match[1]) return ""
  // A URI may carry user:password; dialogs never echo the password.
  return decodePart(match[1].split(":")[0])
}

function locationName(uri) {
  const clean = String(uri ?? "").replace(/\/+$/, "")
  const at = clean.lastIndexOf("/")
  return at >= 0 && at < clean.length - 1 ? decodePart(clean.substring(at + 1)) : clean
}

// Portable classification comes from backend protocol facts, never labels.
function portableRow(row) {
  if (!row) return false
  if (row.smartphone === true) return true
  if (String(row.icon ?? "") === "camera") return true
  return ["mtp", "ptp", "gphoto2", "afc"].includes(
    String(row.scheme ?? "").toLowerCase())
}

// Merge saved drives with the live connected/discovered inventory into
// the row list both sidebars render. Saved drives keep their configured
// label/username and pin first; live state (mounted, icon, fuse path)
// wins where it exists. `nameFor(uri)` supplies the label fallback.
function mergeRows(saved, connected, discovered, nameFor) {
  const savedList = Array.isArray(saved) ? saved : []
  const available = (Array.isArray(connected) ? connected : [])
    .concat(Array.isArray(discovered) ? discovered : [])
  const live = {}
  for (const item of available) {
    const key = uriKey(item.uri)
    if (live[key] === undefined) live[key] = item
  }
  const nameOf = function(uri) {
    return typeof nameFor === "function" ? String(nameFor(uri) ?? "") : locationName(uri)
  }
  const out = []
  const seen = {}
  for (let i = 0; i < savedList.length; i++) {
    const item = savedList[i]
    const key = uriKey(item.uri)
    if (key === "" || seen[key] === true) continue
    seen[key] = true
    const current = live[key]
    out.push(Object.assign({}, current ?? {}, item, {
      label: String(item.label ?? "") !== "" ? String(item.label) : nameOf(item.uri),
      uri: String(item.uri ?? ""),
      path: String(item.uri ?? ""),
      fusePath: String(current?.path ?? ""),
      icon: String(current?.icon ?? "file-network"),
      smartphone: current?.smartphone === true,
      pinned: true,
      mounted: current?.mounted === true,
      network: true
    }))
  }
  for (const item of available) {
    const key = uriKey(item.uri)
    if (key === "" || seen[key] === true) continue
    seen[key] = true
    out.push(Object.assign({}, item, {
      label: String(item.label ?? "") !== "" ? String(item.label) : nameOf(item.uri),
      path: String(item.uri ?? item.path ?? ""),
      fusePath: String(item.path ?? ""),
      icon: String(item.icon ?? "file-network"),
      smartphone: item.smartphone === true,
      pinned: false,
      mounted: item.mounted === true,
      network: true
    }))
  }
  return out
}

function upsertDrive(saved, entry) {
  const list = Array.isArray(saved) ? saved.slice() : []
  const key = uriKey(entry?.uri)
  if (key === "") return list
  for (let i = 0; i < list.length; i++) {
    if (String(list[i].id ?? "") === String(entry.id ?? "")
        || uriKey(list[i].uri) === key) {
      list[i] = entry
      return list
    }
  }
  list.push(entry)
  return list
}

function removeDrive(saved, uri) {
  const key = uriKey(uri)
  const list = Array.isArray(saved) ? saved : []
  return list.filter(function(item) { return uriKey(item.uri) !== key })
}

function pinEntry(row, nameFor) {
  const uri = String(row?.uri ?? "")
  const key = uriKey(uri)
  return {
    id: key,
    label: String(row?.label ?? "") !== "" ? String(row.label)
      : (typeof nameFor === "function" ? String(nameFor(uri) ?? "") : locationName(uri)),
    uri: uri,
    username: String(row?.username ?? usernameFromUri(uri))
  }
}

if (typeof module !== "undefined") {
  module.exports = {
    uriKey, isRemoteUri, schemeOf, decodePart, usernameFromUri,
    locationName, portableRow, mergeRows, upsertDrive, removeDrive, pinEntry
  }
}
