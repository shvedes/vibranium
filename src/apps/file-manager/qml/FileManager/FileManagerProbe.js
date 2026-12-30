.pragma library

// Test-only probe helpers for the File Manager's --probe-drive mode.
// Kept out of FileManagerApp.qml so the facade stays under its size cap.

function findItem(item, name) {
  if (!item || !item.children)
    return null
  for (let i = 0; i < item.children.length; i++) {
    const child = item.children[i]
    if (!child)
      continue
    if (child.objectName === name)
      return child
    const nested = findItem(child, name)
    if (nested)
      return nested
  }
  return null
}

function settingsStep(root, action, step) {
  const win = root._activeWindow()
  const content = win?.window?.contentItem ?? null
  const find = name => content ? findItem(content, name) : null
  if (action === "settingsOpen") {
    if (win && typeof win._openSettings === "function")
      win._openSettings()
    console.log("KV step" + root._driveIndex + "_settings_open="
      + String(!!(win && win.settingsOpen === true)))
  } else if (action === "settingsChoose") {
    const mode = String(step.mode ?? "")
    const item = find("fileManagerStartupChoice_" + mode)
    if (item && typeof item.activate === "function")
      item.activate()
    console.log("KV step" + root._driveIndex + "_settings_choice="
      + String(!!item))
  } else if (action === "settingsToggle") {
    const pref = String(step.preference ?? "")
    const toggle = find("fileManagerSettingsToggle_" + pref)
    if (toggle && typeof toggle.toggled === "function")
      toggle.toggled(step.checked === true)
    console.log("KV step" + root._driveIndex + "_settings_toggle="
      + String(!!toggle))
  } else if (action === "settingsState") {
    const mode = String(step.mode ?? "")
    const pref = String(step.preference ?? "")
    const choice = find("fileManagerStartupChoice_" + mode)
    const toggle = find("fileManagerSettingsToggle_" + pref)
    console.log("KV step" + root._driveIndex + "_settings_state="
      + JSON.stringify({
        open: win?.settingsOpen === true,
        startupMode: String(win?.prefs?.startupMode ?? ""),
        thumbnailImages: win?.prefs?.thumbnailImages === true,
        choiceSelected: choice?.selected === true,
        toggleChecked: toggle?.checked === true
      }))
  }
}
