// Probe: the sidebar's requested/available/effective split. A window that
// starts narrower than the compact threshold must hide the requested sidebar
// on the first frame, without replaying that layout as a slide. Toggling it
// there keeps the requested preference, paints nothing, and reports why.
// Resizing wide restores it; wide toggles stay silent.
import QtQuick
import Quickshell
import qs.features.apps.fileManager
import qs.common

Item {
  id: probe

  width: 1280
  height: 820
  property var fm: null
  property int phase: 0
  property var compactSamples: []
  property bool peekSeen: false
  property bool sampledSlide: false
  property bool slideAligned: true
  readonly property string expectedNotice: "Not enough space to show the sidebar"
  readonly property string fixture: Quickshell.env("VB_FM_START_DIR")

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value).replace(/\n/g, "\\n"))
  }

  function fail(where, error) {
    probe.kv("probe.error", where + ": " + error)
    console.log("##DONE##")
    timer.stop()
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

  property Connections compactProbe: Connections {
    target: probe.fm

    function onCompactRevealChanged() {
      probe.compactSamples.push(probe.fm.compactReveal)
    }
  }

  Component {
    id: fmComp
    FileManagerWindow {}
  }

  Component.onCompleted: {
    MotionPolicy.debugForceOn = true
    FileManagerApp.setPref("view", "icons")
    FileManagerApp.setPref("zoom", 0)
    FileManagerApp.setPref("preview", false)
    FileManagerApp.setPref("sidebarOpen", true)
    FileManagerApp.setPref("sidebarWidth", 320)
    FileManagerApp.setPref("startupMode", "path")
    FileManagerApp.setPref("startupPath", probe.fixture)
    try {
      probe.fm = fmComp.createObject(probe, {})
      probe.fm.window.width = 828
      probe.fm.window.visible = true
      probe.phase = 0
    } catch (e) {
      probe.fail("construct", e)
    }
    timer.start()
  }

  Timer {
    id: timer
    interval: 16
    repeat: true

    onTriggered: {
      const fm = probe.fm
      if (!fm) return
      const sidebar = probe.findNamed(fm.window?.contentItem, "fileManagerSidebar")
      try {
        if (probe.phase >= 3 && sidebar?.visible
            && fm.sidebarLayoutWidth > 1 && fm.sidebarLayoutWidth < fm.sidebarWidth - 1) {
          const right = sidebar.mapToItem(sidebar.parent, sidebar.width, 0).x
          const resizer = probe.findNamed(fm.window.contentItem, "fileManagerSidebarResizer")
          probe.sampledSlide = true
          probe.slideAligned = probe.slideAligned
            && Math.abs(right - fm.sidebarLayoutWidth) < 0.5
            && Math.abs(resizer.x + resizer.width / 2 - right) < 0.5
        }
        if (probe.phase === 0) {
          if (!fm._paneMotionReady || !fm.compactLayout
              || fm.compactReveal < 0.999 || fm.loading || fm.dir !== probe.fixture) return
          probe.kv("startupCompact", fm.compactLayout)
          probe.kv("startupNoCompactMotion",
            !probe.compactSamples.some(value => value > 0.001 && value < 0.999))
          probe.kv("startupSidebarHidden", sidebar !== null && !sidebar.visible
            && fm.sidebarLayoutWidth < 0.5 && fm.notice === "")
          probe.kv("startupFileViewFull",
            Math.abs(fm.fileViewWidth - fm.layoutWidth) < 1)
          fm.notice = ""
          fm._keyPressed({ key: Qt.Key_E, modifiers: Qt.ControlModifier,
            accepted: false })
          probe.phase = 1
          return
        }
        if (probe.phase === 1) {
          if (fm.prefs.sidebarOpen !== false || fm.sidebarLayoutWidth > 0.5) return
          probe.kv("hideHasNoNotice", fm.notice === "")
          fm._keyPressed({ key: Qt.Key_E, modifiers: Qt.ControlModifier,
            accepted: false })
          probe.peekSeen = false
          probe.phase = 2
          return
        }
        if (probe.phase === 2) {
          if (sidebar !== null && sidebar.visible && !fm.sidebarEffective
              && fm.sidebarOverlayReveal < 0.001)
            probe.peekSeen = true
          // Widen while the requested panel is still constrained by compact mode.
          if (fm.prefs.sidebarOpen !== true || !fm.compactLayout) return
          probe.kv("compactShowNotifies", fm.notice === probe.expectedNotice)
          probe.kv("compactShowNoPeek", !probe.peekSeen)
          probe.kv("compactShowStaysRequested",
            fm.prefs.sidebarOpen === true && !fm.sidebarEffective)
          fm.window.width = 1280
          probe.phase = 3
          return
        }
        if (probe.phase === 3) {
          if (fm.compactLayout || fm.compactReveal > 0.001
              || fm.sidebarLayoutWidth < fm.sidebarWidth - 0.5) return
          probe.kv("resizeRestoresSidebar", fm.sidebarEffective && fm.sidebarDocked
            && sidebar !== null && sidebar.visible
            && fm.sidebarLayoutWidth >= fm.sidebarWidth - 0.5)
          fm.notice = ""
          fm._keyPressed({ key: Qt.Key_E, modifiers: Qt.ControlModifier,
            accepted: false })
          probe.phase = 4
          return
        }
        if (probe.phase === 4) {
          if (fm.prefs.sidebarOpen !== false || fm.sidebarLayoutWidth > 0.5) return
          probe.kv("wideHideHasNoNotice", fm.notice === "")
          fm._keyPressed({ key: Qt.Key_E, modifiers: Qt.ControlModifier,
            accepted: false })
          probe.phase = 5
          return
        }
        if (probe.phase === 5) {
          if (fm.prefs.sidebarOpen !== true
              || fm.sidebarLayoutWidth < fm.sidebarWidth - 0.5) return
          probe.kv("wideShowRestores", fm.sidebarEffective && sidebar !== null
            && sidebar.visible && fm.notice === "")
          probe.kv("sidebarSlideAlignsWithListing", probe.sampledSlide && probe.slideAligned)
          console.log("##DONE##")
          timer.stop()
        }
      } catch (e) {
        probe.fail("phase " + probe.phase, e)
      }
    }
  }
}
