import QtQuick
import Quickshell
import qs.features.apps.fileManager
import qs.common

// Responsive layout probe: a clamped narrow window must keep the configured
// panel preferences while removing both panels from the docked layout, reveal
// them only from the edge dwell, and restore the docked layout on resize.
Item {
  id: probe

  property var fm: null
  property int phase: 0
  property bool checkedPrefs: false
  property var entrySamples: []
  property var exitSamples: []
  property bool trackingEntry: false
  property bool trackingExit: false
  property bool glowReported: false
  readonly property string fixture: Quickshell.env("VB_FM_START_DIR")

  function report(key, value) {
    console.log("##KV## " + key + "=" + value)
  }

  property Connections compactProbe: Connections {
    target: probe.fm
    function onCompactRevealChanged() {
      if (probe.trackingEntry) probe.entrySamples.push(probe.fm.compactReveal)
      if (probe.trackingExit) probe.exitSamples.push(probe.fm.compactReveal)
    }
  }

  function findNamed(item, name) {
    if (item === null || item === undefined) return null
    if (item.objectName === name) return item
    const children = item.children ?? []
    for (let i = 0; i < children.length; ++i) {
      const hit = probe.findNamed(children[i], name)
      if (hit !== null) return hit
    }
    return null
  }

  Component {
    id: fmComp
    FileManagerWindow {}
  }

  Component.onCompleted: {
    MotionPolicy.debugForceOn = true
    FileManagerApp.setPref("zoom", 0)
    FileManagerApp.setPref("sidebarOpen", true)
    FileManagerApp.setPref("preview", true)
    FileManagerApp.setPref("startupMode", "path")
    FileManagerApp.setPref("startupPath", probe.fixture)
    try {
      probe.fm = fmComp.createObject(probe, {})
      probe.fm.window.width = 1180
      probe.fm.window.visible = true
      probe.phase = 0
    } catch (e) {
      probe.report("error", "construct: " + e)
      console.log("##DONE##")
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
      if (probe.phase >= 1 && probe.phase <= 8) probe.entrySamples.push(fm.compactReveal)
      if (probe.trackingExit) probe.exitSamples.push(fm.compactReveal)
      try {
        if (probe.phase === 0) {
          // Cross the threshold after the first painted frame, the way a real
          // resize does; boot itself starts directly in the correct layout.
          if (!fm._paneMotionReady || fm.compactLayout || fm.loading
              || fm.dir !== probe.fixture || !fm._placesLoaded) return
          probe.entrySamples = []
          probe.trackingEntry = true
          Qt.callLater(() => { fm.window.width = 828 })
          probe.phase = 1
          return
        }
        if (probe.phase === 1) {
          if (!fm.compactLayout || fm.compactReveal < 0.999) return
          probe.report("compactAtMinimum", fm.compactLayout
            && !fm.sidebarDocked && !fm.previewDocked
            && fm.prefs.sidebarOpen === true && fm.prefs.preview === true)
          probe.report("minimumFitsSevenColumns",
            fm.window.width >= fm.minimumGridWidth
            && Math.floor((fm.window.width - 2 * fm.leftMargin)
              / fm.cellWidth) >= 7)
          probe.trackingEntry = false
          probe.report("compactEntryAnimated", probe.entrySamples.some(value =>
            value > 0.02 && value < 0.98))
          const preview = probe.findNamed(fm.window.contentItem,
            "fileManagerPreview")
          probe.report("previewHiddenInCompact", preview === null
            || (preview.width < 0.5 && preview.visible === false))
          fm._leftEdgeHovered = true
          probe.phase = 2
          return
        }
        if (probe.phase === 2) {
          if (!probe.glowReported) {
            const glow = probe.findNamed(fm.window.contentItem,
              "fileManagerSidebarEdgeGlow")
            if (glow !== null && glow.opacity >= 0.5) {
              probe.glowReported = true
              probe.report("edgeGlowOnHover", true)
            }
          }
          if (!fm.sidebarOverlayOpen) return
          probe.report("leftEdgeRevealsSidebar", fm.sidebarOverlayReveal > 0.001
            && fm.sidebarOverlayOpen === true)
          fm._leftEdgeHovered = false
          fm._leftPanelHovered = false
          fm._reconcileOverlayHover()
          probe.phase = 3
          return
        }
        if (probe.phase === 3) {
          if (fm.sidebarOverlayOpen) return
          probe.report("leavingEdgeDismissesOverlay", fm.sidebarOverlayReveal < 1)
          // A context menu opened from the trigger cancels the pending reveal
          // and requires a fresh hover after it closes.
          fm._leftEdgeHovered = true
          fm.menuOpen = true
          probe.phase = 4
          return
        }
        if (probe.phase === 4) {
          if (fm.sidebarOverlayOpen) {
            probe.report("menuCancelsReveal", false)
            probe.phase = 5
            return
          }
          probe.report("menuCancelsReveal", fm._overlayHoverBlocked === true)
          fm.menuOpen = false
          probe.phase = 5
          return
        }
        if (probe.phase === 5) {
          // Still inside the same hover: no automatic re-open.
          if (fm.sidebarOverlayOpen) {
            probe.report("menuNeedsFreshHover", false)
            probe.phase = 6
            return
          }
          probe.report("menuNeedsFreshHover", fm._overlayHoverBlocked === true)
          fm._leftEdgeHovered = false
          fm._reconcileOverlayHover()
          probe.phase = 6
          return
        }
        if (probe.phase === 6) {
          fm._leftEdgeHovered = true
          probe.phase = 7
          return
        }
        if (probe.phase === 7) {
          if (!fm.sidebarOverlayOpen) return
          probe.report("freshHoverReopensOverlay", true)
          fm._leftEdgeHovered = false
          fm._leftPanelHovered = false
          fm._reconcileOverlayHover()
          probe.exitSamples = []
          probe.trackingExit = true
          fm.window.width = 1280
          probe.phase = 8
          return
        }
        if (probe.phase === 8) {
          if (fm.compactLayout) return
          probe.trackingExit = false
          probe.report("dockRestoredAboveThreshold", fm.sidebarDocked
            && fm.previewDocked && fm.prefs.sidebarOpen === true
            && fm.prefs.preview === true)
          probe.report("compactExitAnimated", probe.exitSamples.some(value =>
            value > 0.02 && value < 0.98))
          fm.window.width = 828
          probe.phase = 9
          return
        }
        if (probe.phase === 9) {
          if (!fm.compactLayout || fm.compactReveal < 0.999) return
          probe.report("rapidResizeReturnsToCompact", !fm.sidebarDocked
            && !fm.previewDocked && fm.sidebarOverlayOpen === false
            && fm.previewLayoutWidth < 0.5)
          // Ctrl+E is the same authoritative action as the settings switch.
          fm._keyPressed({ key: Qt.Key_E, modifiers: Qt.ControlModifier,
            accepted: false })
          probe.phase = 10
          return
        }
        if (probe.phase === 10) {
          if (fm.prefs.sidebarOpen !== false) return
          probe.report("ctrlETogglesSidebar", true)
          fm._keyPressed({ key: Qt.Key_E, modifiers: Qt.ControlModifier,
            accepted: false })
          probe.phase = 11
          return
        }
        if (probe.phase === 11) {
          if (fm.prefs.sidebarOpen !== true) return
          probe.report("ctrlERestoresSidebar", true)
          console.log("##DONE##")
          timer.stop()
        }
      } catch (e) {
        probe.report("error", "phase " + probe.phase + ": " + e)
        console.log("##DONE##")
        timer.stop()
      }
    }
  }
}
