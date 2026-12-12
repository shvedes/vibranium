pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import qs.common
import qs.features.apps.fileManager

Item {
  id: probe

  readonly property string fixture: Quickshell.env("VB_FM_START_DIR")
  readonly property var holder: FileManagerApp.controller?.window ?? null
  property var surface: null
  property var firstSurface: null
  property int phase: 0
  property bool coldOpened: false
  property bool warmFrame: false
  property int backendPid: 0
  property int firstBackendPid: 0
  property bool coldFadeSeen: false
  property bool firstContentFrame: false
  property int firstContentRows: -1
  property double coldOpenAt: 0
  property double warmOpenAt: 0

  function hasVisibleItem(item, name) {
    return probe.visibleItem(item, name) !== null
  }

  function visibleItem(item, name) {
    if (item.objectName === name && item.visible) return item
    for (const child of item.children) {
      const match = probe.visibleItem(child, name)
      if (match) return match
    }
    return null
  }

  function report(key, value) {
    console.log("##KV## " + key + "=" + value)
  }

  function openCold() {
    probe.coldOpened = true
    probe.coldOpenAt = Date.now()
    const reply = FileManagerApp.openPath(probe.fixture)
    probe.surface = FileManagerApp.controller?.surface ?? null
    probe.firstSurface = probe.surface
    probe.report("surfaceShownDuringCompile", reply.state === "accepted"
      && probe.surface?.visible === true && probe.holder === null)
    if (probe.surface) {
      probe.report("coldStatusBar", probe.hasVisibleItem(probe.surface.contentItem,
        "fileManagerLoadingStatusBar"))
      const spinner = probe.visibleItem(probe.surface.contentItem, "fileManagerStartupSpinner")
      probe.report("coldSpinner", spinner?.name === "update" && spinner.running && spinner.ready
        && spinner.size === 12 && spinner.anchors.leftMargin === Ui.m)
      const label = probe.visibleItem(probe.surface.contentItem, "fileManagerStartupLabel")
      probe.report("coldStatusLabel", label !== null
        && label.text === "Loading File Manager..." && label.x > spinner.x)
    }
  }

  Connections {
    target: FileManagerBackend
    function onEvent(frame) {
      if (frame.event === "ready") probe.backendPid = frame.pid
    }
  }

  Connections {
    target: FileManagerApp.controller?.surface ?? null
    function onFrameSwapped() {
      if (probe.phase === 0 && probe.holder && probe.surface.contentOpacity > 0
          && probe.surface.contentOpacity < 1)
        probe.coldFadeSeen = true
      if (probe.phase === 0 && probe.holder && probe.surface.contentOpacity > 0
          && !probe.firstContentFrame) {
        probe.firstContentFrame = true
        probe.firstContentRows = probe.holder.rows.length
        probe.report("coldContentMs", Date.now() - probe.coldOpenAt)
      }
      if (probe.phase !== 2 || probe.warmFrame) return
      probe.warmFrame = true
      probe.report("warmWindowMs", Date.now() - probe.warmOpenAt)
    }
  }

  Component.onCompleted: MotionPolicy.debugForceOn = true

  Timer {
    interval: 16
    repeat: true
    running: true

    onTriggered: {
      if (!probe.coldOpened) {
        if (FileManagerApp._statusIcons.warmerAt(0)?.status === Image.Ready) probe.openCold()
        return
      }
      if (probe.phase === 0) {
        if (probe.holder?.rows.length !== 1 || probe.holder.dir !== probe.fixture
            || FileManagerApp.placesLoading || probe.surface.contentOpacity < 1) return
        probe.report("coldContentFaded", probe.coldFadeSeen)
        probe.report("firstContentRows", probe.firstContentRows)
        probe.report("sameSurface", probe.holder.window === probe.surface)
        const view = probe.holder.surfaceContent
        probe.report("contentAttached", view.parent === probe.surface.contentItem)
        probe.report("coldSpinnerRetired", !probe.hasVisibleItem(probe.surface.contentItem,
          "fileManagerStartupSpinner"))
        probe.firstBackendPid = probe.backendPid
        probe.surface.close()
        probe.report("closeHidesSurface", !probe.surface.visible && !FileManagerApp.visible)
        probe.phase = 1
      } else if (probe.phase === 1) {
        if (FileManagerApp.controller !== null) return
        probe.report("componentRetained", FileManagerApp.windowComponent?.status === Component.Ready)
        probe.phase = 2
        probe.warmOpenAt = Date.now()
        FileManagerApp.openPath(probe.fixture)
        probe.surface = FileManagerApp.controller?.surface ?? null
        probe.report("warmRequestShowsWindow", probe.surface?.visible === true
          && probe.holder === null)
        probe.report("warmLoadingBar", probe.surface !== null
          && probe.hasVisibleItem(probe.surface.contentItem, "fileManagerLoadingStatusBar"))
      } else if (probe.phase === 2) {
        if (!probe.warmFrame || probe.holder?.rows.length !== 1
            || probe.holder.dir !== probe.fixture || FileManagerApp.placesLoading
            || probe.surface.contentOpacity < 1) return
        const warm = FileManagerApp.controller.surface
        probe.report("warmContentMs", Date.now() - probe.warmOpenAt)
        probe.report("warmContentFaded", warm.contentOpacity === 1)
        probe.report("warmStatusBar", probe.holder !== null
          && probe.hasVisibleItem(warm.contentItem, "fileManagerStatusBar"))
        probe.report("warmPlaces", probe.holder?.places.length > 0
          && probe.hasVisibleItem(warm.contentItem, "fileManagerPlaceRow"))
        probe.report("reopened", probe.holder.window.visible
          && probe.holder.window !== probe.firstSurface)
        probe.report("backendRestarted", probe.backendPid > 0 && probe.backendPid !== probe.firstBackendPid)
        FileManagerApp.close()
        probe.phase = 3
      } else {
        if (FileManagerBackend.stopping) return
        probe.report("backendStopped", !FileManagerBackend.ready && !FileManagerBackend._proc.running)
        console.log("##DONE##")
        stop()
      }
    }
  }
}
