pragma Singleton
pragma ComponentBehavior: Bound

import QtQml
import Vibranium.Common.Context 1.0
import Vibranium.Host 1.0

// Standalone counterpart of the shell's ShellState: the same
// section API (section/setSection/updateSection/number/string,
// one JSON file namespaced by section) over this app's own
// state.json ($VIBRANIUM_STATE/apps/org.vibranium.MediaPlayer/),
// which the C++ entry seeds once from shell.jsonc at startup.
// Writes are debounced and atomic through VbFileView; `rev` is
// the property bindings subscribe to, exactly as the shell
// facade's AppState rev was.
QtObject {
  id: root

  property int rev: 0
  property var _data: ({})
  property bool _loaded: false

  function section(name) {
    const r = root.rev
    const v = root._data[name]
    return v !== null && typeof v === "object" && v !== undefined ? v : null
  }

  function setSection(name, obj) {
    if (typeof name !== "string" || name === "" || obj === null
        || typeof obj !== "object")
      return false
    root._data[name] = obj
    root._touch()
    return true
  }

  function updateSection(name, patch) {
    if (typeof name !== "string" || name === "")
      return false
    const cur = root._data[name]
    root._data[name] = Object.assign({}, cur !== null && typeof cur === "object" ? cur : {},
                                     patch ?? {})
    root._touch()
    return true
  }

  function number(sectionName, field, fallback) {
    const s = root.section(sectionName)
    const v = s !== null ? Number(s[field]) : NaN
    return Number.isFinite(v) ? v : fallback
  }

  function string(sectionName, field, fallback) {
    const s = root.section(sectionName)
    const v = s !== null ? String(s[field] ?? "") : ""
    const fb = typeof fallback === "string" ? fallback : ""
    return v !== "" ? v : fb
  }

  function _touch() {
    root.rev++
    flushTimer.restart()
  }

  function _flush() {
    view.setText(JSON.stringify(root._data))
  }

  Component.onDestruction: {
    if (flushTimer.running)
      root._flush()
  }

  property VbFileView view: VbFileView {
    id: view

    // VbContext.testHost is null in production; an injected statePath
    // redirects component tests to a private fixture without changing
    // the normal C++ path binding.
    path: VbContext.testHost && VbContext.testHost.statePath
      ? VbContext.testHost.statePath : mediaPlayerStatePath
    atomicWrites: true
    printErrors: false
    onLoaded: {
      let doc = null
      try { doc = JSON.parse(view.text()) } catch (e) { doc = null }
      root._data = doc !== null && typeof doc === "object" ? doc : ({})
      root._loaded = true
      root.rev++
    }
    onLoadFailed: {
      root._loaded = true
      root.rev++
    }
  }

  property Timer flushTimer: Timer {
    id: flushTimer

    interval: 250
    repeat: false
    onTriggered: root._flush()
  }
}
