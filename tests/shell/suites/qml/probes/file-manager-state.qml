// Probe: the File Manager's persisted device preferences. Qt's state store
// returns JSON arrays as list-like wrappers, so this covers both the cold load
// and the write-back path rather than only the in-memory prefs object.
import QtQuick
import qs.features.apps.fileManager
import qs.common

Item {
  id: probe

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value).replace(/\n/g, "\\n"))
  }

  Component.onCompleted: {
    kv("probe.error", "")
    probe.kv("loadedHidden", JSON.stringify(FileManagerApp.prefs.hiddenDevices))
    probe.kv("loadedOrder", JSON.stringify(FileManagerApp.prefs.deviceOrder))
    probe.kv("loadedPathWidth", FileManagerApp.prefs.columns.path)
    probe.kv("loadedShowHidden", FileManagerApp.prefs.showHiddenDevices)
    probe.kv("loadedSplit", FileManagerApp.prefs.splitOpen)
    probe.kv("loadedSplitWidth", FileManagerApp.prefs.splitWidth)
    probe.kv("loadedSplitView", FileManagerApp.prefs.splitView)
    probe.kv("loadedSplitSort", FileManagerApp.prefs.splitSortKey)
    probe.kv("loadedSplitSortDescending", FileManagerApp.prefs.splitSortDescending)
    probe.kv("loadedSplitShowHidden", FileManagerApp.prefs.splitShowHidden)
    probe.kv("loadedSplitZoom", FileManagerApp.prefs.splitZoom)
    probe.kv("loadedPreviewWidth", FileManagerApp.prefs.previewWidth)
    probe.kv("loadedColumnOrder", JSON.stringify(FileManagerApp.prefs.columnOrder))
    probe.kv("loadedNetworks", JSON.stringify(FileManagerApp.prefs.networks))
    probe.kv("setHidden", FileManagerApp.setPref("hiddenDevices",
      ["state-written", "legacy-alias"]))
    probe.kv("setOrder", FileManagerApp.setPref("deviceOrder", ["order-written"]))
    probe.kv("setShowHidden", FileManagerApp.setPref("showHiddenDevices", false))
    probe.kv("setSplit", FileManagerApp.setPref("splitOpen", false))
    probe.kv("setSplitWidth", FileManagerApp.setPref("splitWidth", 333))
    probe.kv("setSplitView", FileManagerApp.setPref("splitView", "icons"))
    probe.kv("setSplitSort", FileManagerApp.setPref("splitSortKey", "size"))
    probe.kv("setSplitSortDescending", FileManagerApp.setPref("splitSortDescending", true))
    probe.kv("setSplitShowHidden", FileManagerApp.setPref("splitShowHidden", false))
    probe.kv("setSplitZoom", FileManagerApp.setPref("splitZoom", 5))
    probe.kv("setPreviewWidth", FileManagerApp.setPref("previewWidth", 310))
    probe.kv("setColumnOrder", FileManagerApp.setPref("columnOrder", ["path", "type"]))
    probe.kv("setNetworks", FileManagerApp.setPref("networks", [
      { id: "files", uri: "sftp://files.example.test/", username: "bob" },
      { id: "duplicate", uri: "sftp://files.example.test", username: "bob" },
      { id: "bad", uri: "relative/path" }
    ]))
    flushTimer.start()
  }

  Timer {
    id: flushTimer
    interval: 700
    running: false
    onTriggered: {
      probe.kv("writtenHidden", JSON.stringify(FileManagerApp.prefs.hiddenDevices))
      probe.kv("writtenOrder", JSON.stringify(FileManagerApp.prefs.deviceOrder))
      probe.kv("writtenShowHidden", FileManagerApp.prefs.showHiddenDevices)
      probe.kv("writtenSplit", FileManagerApp.prefs.splitOpen)
      probe.kv("writtenSplitWidth", FileManagerApp.prefs.splitWidth)
      probe.kv("writtenSplitView", FileManagerApp.prefs.splitView)
      probe.kv("writtenSplitSort", FileManagerApp.prefs.splitSortKey)
      probe.kv("writtenSplitSortDescending", FileManagerApp.prefs.splitSortDescending)
      probe.kv("writtenSplitShowHidden", FileManagerApp.prefs.splitShowHidden)
      probe.kv("writtenSplitZoom", FileManagerApp.prefs.splitZoom)
      probe.kv("writtenPreviewWidth", FileManagerApp.prefs.previewWidth)
      probe.kv("writtenColumnOrder", JSON.stringify(FileManagerApp.prefs.columnOrder))
      probe.kv("writtenNetworks", JSON.stringify(FileManagerApp.prefs.networks))
      const section = ShellState.section("fileManager")
      probe.kv("sectionHidden", JSON.stringify(section ? section.hiddenDevices : []))
      probe.kv("sectionNetworks", JSON.stringify(section ? section.networks : []))
      console.log("##DONE##")
    }
  }
}
