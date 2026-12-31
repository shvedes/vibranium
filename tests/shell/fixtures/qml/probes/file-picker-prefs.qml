// Probe: picker preference persistence across shell restarts (fresh
// process, same VIBRANIUM_STATE), corrupt-state normalization, request
// hygiene and File Manager section independence. VB_PREFS_MODE selects
// the phase: "set" writes distinctive prefs, "check" runs in a fresh
// process against the same state and asserts restoration + first-paint
// application, "corrupt" runs against a hand-seeded invalid section.
import QtQuick
import Quickshell
import Quickshell.Io
import qs.features.pickers.filePicker
import qs.common
import Vibranium.Common.Ui 1.0

Item {
  id: probe

  width: 1180
  height: 760
  readonly property string mode: String(Quickshell.env("VB_PREFS_MODE") ?? "check")
  readonly property string prefsDir: String(Quickshell.env("VB_PREFS_DIR") ?? "")
  readonly property string otherDir: String(Quickshell.env("VB_PREFS_OTHER") ?? "")
  property var winHost: null
  property var win: null
  property int phase: 0
  property int ticks: 0
  property string snapshot: ""
  property int flushWaits: 0

  property bool flushSaved: false
  property bool flushHooked: false

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value).replace(/\n/g, "\\n"))
  }

  function done() {
    console.log("##DONE##")
    stateTimer.stop()
  }

  function settled() {
    return probe.win !== null && !probe.win.loading && probe.win._streamRows === null
      && FilePicker.current !== null
  }

  Component {
    id: hostComp
    FilePickerHost {}
  }

  Component.onCompleted: {
    probe.kv("probe.error", "")
    MotionPolicy.debugForceOn = true
    probe.winHost = hostComp.createObject(probe, {})
    stateTimer.start()
    if (probe.mode === "set") probe.phase = 10
    else if (probe.mode === "corrupt") probe.phase = 20
    else probe.phase = 30
  }

  Timer {
    id: stateTimer
    interval: 80
    repeat: true
    running: false

    onTriggered: {
      try {
        probe.win = probe.winHost !== null ? (probe.winHost.pickerWindow ?? null) : null
      } catch (e) {
        probe.win = null
      }
      const win = probe.win
      try {
        if (++probe.ticks > 600) {
          probe.kv("probe.error", "timeout phase " + probe.phase)
          probe.done()
          return
        }
        switch (probe.phase) {
        // ---------------------------------------------------------- set
        case 10:
          FilePicker.ask({ mode: "open", path: probe.prefsDir }, "probe")
          probe.phase = 11
          return
        case 11: {
          if (!probe.settled()) return
          const p = FilePicker.prefs
          probe.kv("setView", FilePicker.setPref("view", "icons"))
          probe.kv("setSortKey", FilePicker.setPref("sortKey", "size"))
          probe.kv("setSortDesc", FilePicker.setPref("sortDescending", true))
          probe.kv("setShowHidden", FilePicker.setPref("showHidden", true))
          probe.kv("setHiddenLast", FilePicker.setPref("hiddenLast", true))
          probe.kv("setFoldersFirst", FilePicker.setPref("foldersFirst", false))
          probe.kv("setPreview", FilePicker.setPref("preview", false))
          probe.kv("setBookmarksOpen", FilePicker.setPref("bookmarksOpen", false))
          probe.kv("setSidebarWidth", FilePicker.setPref("sidebarWidth", 333))
          probe.kv("setZoom", FilePicker.setPref("zoom", 3))
          const cols = Object.assign({}, p.columns, { size: 200, type: 180 })
          probe.kv("setColumns", FilePicker.setPref("columns", cols))
          probe.kv("setColumnVisible", FilePicker.setPref("columnVisible",
            { size: true, type: false, path: true, modified: false }))
          probe.kv("setLastDirs", FilePicker.setPref("lastDirs",
            { probe: probe.prefsDir + "/sub" }))
          probe.kv("rejectZoomNull", FilePicker.setPref("zoom", null) === false)
          probe.kv("rejectWidthBool", FilePicker.setPref("sidebarWidth", true) === false)
          probe.kv("rejectBadView", FilePicker.setPref("view", "tree") === false)
          FilePicker.dismiss()
          // Persistence is a Qt.callLater-coalesced FileView write:
          // DONE on this tick races the flush, and under load the
          // harness kill lands first and the check process reads
          // defaults. Wait for the observable boundary instead:
          // the state file on disk carrying the written value.
          probe.phase = 12
          return
        }
        case 12: {
          if (++probe.flushWaits > 150) {
            probe.kv("flushPersisted", false)
            probe.done()
            return
          }
          // The slot view emits `saved` when the coalesced write
          // lands; its own text also reflects the written bytes.
          // Either is the flush completion boundary (the write may
          // already have landed before this phase connected).
          const slot = AppState._slots ? AppState._slots["shell"] : null
          if (slot && slot.view) {
            if (!probe.flushHooked) {
              probe.flushHooked = true
              slot.view.saved.connect(() => { probe.flushSaved = true })
            }
            let text = ""
            try { text = String(slot.view.text() ?? "") } catch (e) { text = "" }
            probe.kv("flushStateText", text.slice(0, 160).replace(/\n/g, " "))
            if (probe.flushSaved || /"sidebarWidth"\s*:\s*333/.test(text)) {
              probe.kv("flushPersisted", true)
              probe.done()
            }
          }
          return
        }
        // ------------------------------------------------------- corrupt
        case 20: {
          const p = FilePicker.prefs
          probe.kv("corruptView", p.view)
          probe.kv("corruptSortKey", p.sortKey)
          probe.kv("corruptSortDescending", p.sortDescending)
          probe.kv("corruptShowHidden", p.showHidden)
          probe.kv("corruptSidebarWidth", p.sidebarWidth)
          probe.kv("corruptZoom", p.zoom)
          probe.kv("corruptColSize", p.columns.size)
          probe.kv("corruptColType", p.columns.type)
          probe.kv("corruptColPath", p.columns.path)
          probe.kv("corruptColVisibleSize", p.columnVisible.size)
          probe.kv("corruptColVisibleType", p.columnVisible.type)
          probe.kv("corruptLastDirsGood", p.lastDirs.good ?? "")
          probe.kv("corruptLastDirsProto", Object.prototype.hasOwnProperty.call(p.lastDirs, "__proto__") ? "present" : "absent")
          probe.kv("corruptLastDirsNumeric", p.lastDirs.ok ?? "absent")
          // Picker prefs must not read the FM section (seeded 111).
          probe.kv("independentOfFmSection", p.sidebarWidth !== 111)
          FilePicker.ask({ mode: "open", path: probe.prefsDir }, "probe")
          probe.phase = 21
          return
        }
        case 21:
          if (!probe.settled()) return
          probe.kv("corruptUsable", win.rows.length > 0)
          FilePicker.dismiss()
          probe.done()
          return
        // --------------------------------------------------------- check
        case 30: {
          const p = FilePicker.prefs
          probe.kv("restoredView", p.view)
          probe.kv("restoredSortKey", p.sortKey)
          probe.kv("restoredSortDescending", p.sortDescending)
          probe.kv("restoredShowHidden", p.showHidden)
          probe.kv("restoredHiddenLast", p.hiddenLast)
          probe.kv("restoredFoldersFirst", p.foldersFirst)
          probe.kv("restoredPreview", p.preview)
          probe.kv("restoredBookmarksOpen", p.bookmarksOpen)
          probe.kv("restoredSidebarWidth", p.sidebarWidth)
          probe.kv("restoredZoom", p.zoom)
          probe.kv("restoredColSize", p.columns.size)
          probe.kv("restoredColType", p.columns.type)
          probe.kv("restoredColVisibleType", p.columnVisible.type)
          probe.kv("restoredColVisibleModified", p.columnVisible.modified)
          probe.kv("restoredLastDirsProbe", p.lastDirs.probe ?? "")
          // Independence: writing the FM section must not move picker prefs.
          ShellState.updateSection("fileManager", { sidebarWidth: 111 })
          probe.kv("pickerUnaffectedByFmWrite", FilePicker.prefs.sidebarWidth === 333)
          // Bare internal ask first: lastDirs["probe"] from the set phase
          // supplies the default before any explicit visit overwrites it.
          FilePicker.ask({ mode: "open" }, "probe")
          probe.phase = 31
          return
        }
        case 31: {
          if (!probe.settled()) return
          probe.kv("lastDirsDefaultDir", win.dir)
          probe.kv("appliedSidebarWidth", win.sidebarWidth)
          probe.kv("appliedColSize", win._colWidths.size)
          probe.kv("appliedZoom", win.zoom)
          probe.kv("appliedView", win.prefs.view)
          FilePicker.dismiss()
          probe.phase = 32
          return
        }
        case 32:
          if (FilePicker.current !== null) return
          FilePicker.ask({ mode: "open", path: probe.prefsDir }, "probe")
          probe.phase = 33
          return
        case 33: {
          if (!probe.settled()) return
          const names = win.rows.map(function(r) { return r.name })
          probe.kv("appliedShowHiddenListsHidden", names.indexOf(".hidden") >= 0)
          probe.kv("appliedSortLargestFirst", names[0] === "a.txt")
          probe.kv("appliedHiddenLast", names.indexOf(".hidden") === names.length - 1)
          // Consecutive invocation in the same session: change a pref,
          // close, reopen — the new construction must seed from it.
          FilePicker.setPref("sidebarWidth", 222)
          FilePicker.dismiss()
          probe.phase = 34
          return
        }
        case 34:
          if (FilePicker.current !== null) return
          FilePicker.ask({ mode: "open", path: probe.prefsDir }, "probe")
          probe.phase = 35
          return
        case 35:
          if (!probe.settled()) return
          probe.kv("reappliedSidebarWidth", win.sidebarWidth)
          FilePicker.dismiss()
          probe.phase = 36
          return
        case 36: {
          if (FilePicker.current !== null) return
          const snap = Object.assign({}, FilePicker.prefs)
          snap.lastDirs = {}
          probe.snapshot = JSON.stringify(snap)
          probe.phase = 38
          return
        }
        case 38: {
          if (FilePicker.current !== null) return
          // Portal-shaped request: explicit currentFolder wins, filter is
          // request-scoped, and only lastDirs[appId] may be recorded.
          FilePicker._portalLine(JSON.stringify({
            type: "request", id: 91, method: "OpenFile", appId: "org.example.Prefs",
            parentWindow: "", title: "Prefs pick", acceptLabel: "_Open",
            modal: true, multiple: false, directory: false,
            currentFolder: probe.otherDir, currentName: "",
            filters: [{ name: "Text", patterns: [{ type: 0, pattern: "*.txt" }] }],
            currentFilterIndex: 0, choices: [], files: []
          }))
          probe.phase = 39
          return
        }
        case 39:
          if (FilePicker.current === null || !probe.settled()) return
          probe.kv("portalFolderWins", win.dir)
          FilePicker.dismiss()
          probe.phase = 40
          return
        case 40: {
          if (FilePicker.current !== null) return
          const snap = Object.assign({}, FilePicker.prefs)
          const recorded = snap.lastDirs["org.example.Prefs"] ?? ""
          snap.lastDirs = {}
          probe.kv("prefsUnchangedByRequests", JSON.stringify(snap) === probe.snapshot)
          probe.kv("portalLastDirRecorded", recorded)
          probe.kv("internalLastDirKept", FilePicker.prefs.lastDirs.probe ?? "")
          const fm = ShellState.section("fileManager") ?? {}
          probe.kv("fmSectionUntouchedByPicker", fm.sidebarWidth === 111)
          probe.done()
          return
        }
        }
      } catch (e) {
        probe.kv("probe.error", "phase " + probe.phase + ": " + e)
        probe.done()
      }
    }
  }
}
