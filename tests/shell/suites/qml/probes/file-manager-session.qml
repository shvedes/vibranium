// Probe: reopening the window restores the previous tab session, and only
// when the Restore tabs switch allows it. Two real windows are created in one
// process so the first one's session is what the second one sees.
import QtQuick
import Quickshell
import qs.features.apps.fileManager
import qs.common

Item {
  id: probe

  width: 1180
  height: 760

  readonly property string fixture: String(Quickshell.env("VB_FM_SESSION_DIR") ?? "")
  property var fm: null
  property int ticks: 0
  property int phase: 0
  property string firstIds: ""
  property string firstActive: ""

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value).replace(/\n/g, "\\n"))
  }

  function fail(where, error) {
    probe.kv("probe.error", where + ": " + (error && error.message ? error.message : error))
  }

  function done() {
    console.log("##DONE##")
    tickTimer.stop()
  }

  Component {
    id: fmComp
    FileManagerWindow {}
  }

  function openWindow() {
    const window = fmComp.createObject(probe, {})
    window.window.visible = true
    return window
  }

  Component.onCompleted: {
    probe.kv("probe.error", "")
    MotionPolicy.debugForceOn = true
    try {
      FileManagerApp.setPref("restoreTabs", true)
      FileManagerApp.setPref("startupMode", "last")
      probe.fm = probe.openWindow()
    } catch (e) {
      probe.fail("construct", e)
      probe.done()
      return
    }
    tickTimer.start()
  }

  Timer {
    id: tickTimer
    interval: 50
    repeat: true
    running: false

    onTriggered: {
      probe.ticks++
      try {
        if (probe.phase === 0) {
          const fm = probe.fm
          if (fm.loading || fm.tabs.length === 0 || fm.dir === "") return
          // Build a session: beta is the first tab, alpha is selected, and a
          // split tab opens alpha on the right.
          fm._navigate(probe.fixture + "/beta", false)
          fm._syncTabLocation()
          fm._newTab(probe.fixture + "/alpha", true)
          fm._syncTabLocation()
          fm.splitOpen = true
          fm._ensureSplitView()
          fm._newSplitTab(probe.fixture + "/alpha", true)
          fm._syncSplitTabLocation()
          probe.firstIds = fm.tabs.map(tab => tab.id).join(",")
          probe.firstActive = fm.activeTabId
          fm.persistSession()
          probe.phase = 1
          probe.ticks = 0
          return
        }
        if (probe.phase === 1) {
          if (probe.ticks < 4) return
          probe.kv("sessionStored", (FileManagerApp.session?.windows?.[0]?.snapshot?.tabs ?? []).length === 2)
          probe.fm.destroy()
          probe.fm = null
          probe.phase = 2
          probe.ticks = 0
          return
        }
        if (probe.phase === 2) {
          if (probe.ticks < 2) return
          probe.fm = probe.openWindow()
          probe.phase = 3
          probe.ticks = 0
          return
        }
        if (probe.phase === 3) {
          const fm = probe.fm
          if (fm.tabs.length === 0) return
          if (probe.ticks < 8) return
          const dirs = fm.tabs.map(tab => String(tab.dir)).join("|")
          probe.kv("sessionTabCount", fm.tabs.length)
          probe.kv("sessionTabOrder", dirs)
          const active = fm.tabs.find(tab => tab.id === fm.activeTabId)
          probe.kv("sessionActiveTab", active !== undefined
            && active.dir === probe.fixture + "/alpha" && fm.dir === probe.fixture + "/alpha")
          probe.kv("sessionIds", fm.tabs.map(tab => tab.id).join(",") === probe.firstIds)
          const storedSplit = (FileManagerApp.session?.windows?.[0]?.snapshot?.splitTabs ?? []).length
          probe.kv("sessionSplitRestored", storedSplit > 0
            && fm.splitOpen && fm.splitDir === probe.fixture + "/alpha"
            && fm.splitTabs.length === storedSplit)
          FileManagerApp.setPref("restoreTabs", false)
          probe.fm.destroy()
          probe.fm = null
          probe.phase = 4
          probe.ticks = 0
          return
        }
        if (probe.phase === 4) {
          if (probe.ticks < 2) return
          probe.fm = probe.openWindow()
          probe.phase = 5
          probe.ticks = 0
          return
        }
        if (probe.phase === 5) {
          const fm = probe.fm
          if (fm.tabs.length === 0) return
          if (probe.ticks < 8) return
          probe.kv("sessionDisabled", fm.tabs.length === 1)
          probe.done()
        }
      } catch (e) {
        probe.fail("step" + probe.phase, e)
        probe.done()
      }
    }
  }
}
