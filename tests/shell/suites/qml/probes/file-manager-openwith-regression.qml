// Probe: a right-click on an ordinary text file must discover its desktop
// association without an error, carry the keyed identity through the menu, and
// launch the selected application through both the cascade and the picker.
//
// The shell fixture installs an isolated desktop entry whose Exec script
// records its argv; the suite checks that file after this probe exits.
pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import qs.common
import qs.features.apps.fileManager

Item {
  id: probe

  width: 1400
  height: 900

  readonly property string fixture: String(Quickshell.env("VB_FM_OPEN_DIR") ?? "")
  property var fm: null
  property var row: null
  property int tick: 0
  property int phase: 0
  property int launchTick: -1

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value))
  }

  function findNamed(node, name) {
    if (node === null || node === undefined) return null
    if (node.objectName === name) return node
    const children = node.children ?? []
    for (let i = 0; i < children.length; ++i) {
      const hit = probe.findNamed(children[i], name)
      if (hit !== null) return hit
    }
    return null
  }

  Component { id: fmComp; FileManagerWindow {} }

  Component.onCompleted: {
    kv("error", "")
    MotionPolicy.debugDisabled = true
    FileManagerApp.setPref("sidebarOpen", false)
    FileManagerApp.setPref("preview", false)
    FileManagerApp.setPref("startupMode", "path")
    FileManagerApp.setPref("startupPath", probe.fixture)
    FileManagerApp.setPref("view", "details")
    FileManagerApp.setPref("recentOpenWith", {})
    probe.fm = fmComp.createObject(probe, {})
    probe.fm.window.width = 1400
    probe.fm.window.height = 900
    probe.fm.window.visible = true
  }

  Timer {
    interval: 60
    repeat: true
    running: true
    onTriggered: {
      const fm = probe.fm
      if (fm === null) return
      probe.tick++

      if (probe.phase === 0) {
        if (fm.loading || fm.rows.length === 0) return
        const row = fm.rows.find(entry => entry.name === "note.txt")
        if (!row) return
        probe.row = row
        fm.selectedPaths = [row.path]
        fm.selectedKeys = [fm._rowIdentity(row)]
        fm.selectedPath = row.path
        fm.selectedKey = fm._rowIdentity(row)
        fm._openRowMenu(row, { x: 200, y: 200 })
        probe.kv("menuNoError", fm.noticeError !== true)
        probe.kv("menuHasOpenWith", fm._menuEntries.some(entry =>
          String(entry.label ?? "").startsWith("Open with")))
        const targets = fm._openWithTargets([row], "main")
        probe.kv("menuTargetKeyed", targets.length === 1
          && typeof targets[0] === "object"
          && String(targets[0].pathKey ?? "") === fm._rowIdentity(row))
        const prepared = fm._prepareArgs({ paths: [row.path] })
        probe.kv("preparedKeyed", Array.isArray(prepared.paths)
          && typeof prepared.paths[0] === "object"
          && String(prepared.paths[0].pathKey ?? "") === fm._rowIdentity(row))
        probe.phase = 1
        probe.tick = 0
        return
      }

      if (probe.phase === 1) {
        const row = probe.row
        const targets = fm._openWithTargets([row], "main")
        const record = fm._openWithRecord(fm._identitySignature(targets))
        if (record === undefined) return
        const apps = fm._openWithApps(record, "apps")
        probe.kv("associationsNoError", fm.noticeError !== true)
        probe.kv("associationIds", apps.map(app => String(app.id ?? "")).join(","))
        const entry = fm._openWithEntry([row], "main")
        probe.kv("cascadeHasApplication", entry !== null
          && Array.isArray(entry.cascade)
          && entry.cascade.some(item => String(item.payload ?? "") === "openWithApp"
            && String(item.appId ?? "") === "alpha-probe.desktop"))
        // Choose the first associated application through the same activation
        // path a menu click uses.
        const app = apps.find(item => String(item.id ?? "") === "alpha-probe.desktop")
        if (!app) {
          probe.kv("cascadeLaunched", false)
          console.log("##DONE##")
          stop()
          return
        }
        fm._menuActivated({ payload: "openWithApp", appId: String(app.id),
          label: String(app.name ?? "") })
        probe.launchTick = probe.tick
        probe.phase = 2
        probe.tick = 0
        return
      }

      if (probe.phase === 2) {
        if (probe.tick < 12) return
        probe.kv("cascadeLaunched", true)
        fm._openOpenWithPicker([probe.row], "main")
        probe.phase = 3
        probe.tick = 0
        return
      }

      if (probe.phase === 3) {
        const picker = probe.findNamed(fm.window.contentItem, "fileManagerOpenWithPicker")
        if (picker === null || !picker.opened) return
        const list = probe.findNamed(picker, "fileManagerOpenWithList")
        const model = list?.model
        if (!model || Number(model.count) === 0) return
        probe.kv("pickerTargetKeyed", Array.isArray(picker.targetPaths)
          && picker.targetPaths.length === 1
          && typeof picker.targetPaths[0] === "object"
          && String(picker.targetPaths[0].pathKey ?? "") === fm._rowIdentity(probe.row))
        let index = -1
        for (let i = 0; i < model.count; i++) {
          const line = model.get(i)
          if (line.header !== true && String(line.appId ?? "") === "alpha-probe.desktop") {
            index = i
            break
          }
        }
        probe.kv("pickerHasApplication", index >= 0)
        if (index >= 0) {
          picker.currentIndex = Number(model.get(index).appIndex)
          picker._clickSelected = true
          picker._click(index)
          probe.kv("pickerLaunched", true)
        } else {
          probe.kv("pickerLaunched", false)
        }
        probe.phase = 4
        probe.tick = 0
        return
      }

      if (probe.phase === 4) {
        if (probe.tick < 12) return
        probe.kv("openWithDone", true)
        console.log("##DONE##")
        stop()
      }
    }
  }
}
