pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import qs.common
import qs.features.apps
import qs.features.apps.fileManager

// Invocation regression probe: every keybind/launcher invocation must
// add exactly one window (preference off) or one tab in the active
// window (preference on), including rapid repeats while windows are
// still initializing and the AppHost toggle path.

Item {
  id: probe

  readonly property string dirA: Quickshell.env("VB_FM_WIN_A")
  property bool opened: false
  property int phase: 0
  property int tabsBefore: 0
  property int _ticks: 0

  function report(key, value) {
    console.log("##KV## " + key + "=" + value)
  }

  function count() {
    return FileManagerApp.windowIds.length
  }

  function settled() {
    const win = FileManagerApp.controller?.window
    return win !== null && win !== undefined && !win.loading
  }

  Component.onCompleted: {
    report("probe.error", "")
    MotionPolicy.debugForceOn = true
  }

  Timer {
    interval: 16
    repeat: true
    running: true

    onTriggered: {
      if (!probe.opened) {
        if (FileManagerApp._statusIcons.warmerAt(0)?.status === Image.Ready)
          probe.opened = true
        return
      }
      if (probe.phase === 0) {
        FileManagerApp.present()
        probe.report("present1", probe.count())
        probe.phase = 1
      } else if (probe.phase === 1) {
        if (!probe.settled()) return
        FileManagerApp.present()
        probe.report("present2", probe.count())
        probe.phase = 2
      } else if (probe.phase === 2) {
        if (!probe.settled()) return
        FileManagerApp.present()
        probe.report("present3", probe.count())
        probe.phase = 3
      } else if (probe.phase === 3) {
        // Rapid consecutive invocations while windows initialize:
        // each still adds exactly one.
        FileManagerApp.present()
        FileManagerApp.present()
        probe.report("rapidTwo", probe.count())
        probe.phase = 4
      } else if (probe.phase === 4) {
        if (!probe.settled()) return
        const before = probe.count()
        AppHost._toggle("fileManager")
        probe.report("toggleLaunches", probe.count() === before + 1)
        probe.phase = 5
      } else if (probe.phase === 5) {
        const win = FileManagerApp._activeWindow()
        if (win === null || win === undefined || win.loading) return
        probe.tabsBefore = win.tabs.length
        FileManagerApp.setPref("openNewTabInstead", true)
        FileManagerApp.present()
        probe.report("prefTabNoWindow", probe.count() === 6)
        probe.report("prefTabAdded", win.tabs.length === probe.tabsBefore + 1)
        probe.phase = 6
      } else if (probe.phase === 6) {
        // Explicit New Window stays a window even under the preference.
        FileManagerApp.newWindow(probe.dirA, true)
        probe.report("explicitWindowUnderPref", probe.count() === 7)
        FileManagerApp.setPref("openNewTabInstead", false)
        probe.phase = 7
      } else if (probe.phase === 7) {
        FileManagerApp.close()
        probe.phase = 8
      } else if (probe.phase === 8) {
        if (probe.count() !== 0) return
        // Drain pending saves from the just-closed windows first, so
        // they cannot write between seeding and launch.
        if ((++probe._ticks) < 20) return
        probe._ticks = 0
        // Simulate a cold shell boot whose stored section accumulated
        // stale snapshots from earlier processes: one invocation must
        // create exactly one window, restoring the most recent entry.
        const tab = { id: "tab-1", dir: probe.dirA, trashOpen: false, rootPath: "",
          back: [], forward: [], selectedPath: "", selectedPaths: [],
          selectedKeys: [], selectedKey: "", anchorIndex: -1, anchorPath: "" }
        const snap = () => ({ tabs: [Object.assign({}, tab)],
          activeTabId: "tab-1", splitTabs: [], activeSplitTabId: "",
          splitOpen: false, splitDir: "" })
        FileManagerApp.saveWindowSession("win-stale1", snap())
        FileManagerApp.saveWindowSession("win-stale2", snap())
        FileManagerApp.saveWindowSession("win-stale3", snap())
        // Simulate the cold process: live state empty, section seeded.
        FileManagerApp._liveSessions = ({})
        FileManagerApp._sessionTaken = ({})
        FileManagerApp._restoreClaimed = false
        FileManagerApp._legacySessionTaken = false
        probe.report("seededNow", FileManagerApp._storedSessions().length
          + "/" + String(FileManagerApp.session?.windows?.length ?? "?"))
        probe.phase = 81
      } else if (probe.phase === 81) {
        // Let the section binding publish the seeded entries first.
        if (FileManagerApp._storedSessions().length !== 3) {
          if ((++probe._ticks) < 60) return
        }
        probe.report("seededStored", FileManagerApp._storedSessions().length
          + "/" + String(FileManagerApp.session?.windows?.length ?? "?"))
        FileManagerApp.present()
        probe.report("coldLaunchOneWindow", probe.count() === 1)
        probe.phase = 9
        probe._ticks = 0
      } else if (probe.phase === 9) {
        const win = FileManagerApp.controller?.window
        if (win === null || win === undefined || win.loading) return
        // Restore + listing settle within a few ticks normally; wait
        // for the restored directory itself, bounded.
        if (win.dir !== probe.dirA && (++probe._ticks) < 60) return
        probe._ticks = 0
        probe.report("coldLaunchRestoredDir", win.dir === probe.dirA)
        probe.report("coldLaunchDir", String(win.dir ?? "?") + " tabs=" + win.tabs.length
          + " err=" + String(win.loadError ?? "?") + " rows=" + win.rows.length
          + " tabDir=" + String(win.tabs[0]?.dir ?? "?")
          + " restored=" + String(win._sessionRestored)
          + " claimed=" + String(FileManagerApp._restoreClaimed)
          + " stored=" + String(FileManagerApp._storedSessions().length)
          + " lastDir=" + String(FileManagerApp.lastDir ?? "?"))
        const stored = FileManagerApp.session?.windows
        probe.report("staleSessionsPruned",
          stored !== null && stored !== undefined && Number(stored.length) === 1)
        probe.phase = 10
      } else {
        FileManagerApp.close()
        console.log("##DONE##")
        stop()
      }
    }
  }
}
