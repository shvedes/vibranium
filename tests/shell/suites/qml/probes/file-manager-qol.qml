pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import qs.features.apps.fileManager
import qs.common

// Focused coverage for the File Manager quality-of-life pass: portable-device
// placement, Filter's normal row presentation, and the settings polish around
// the remote thumbnail controls.
Item {
  id: probe

  property var fm: null
  property int phase: 0
  property int retries: 0

  function report(key, value) {
    console.log("##KV## " + key + "=" + value)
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

  function findAllNamed(item, name, out) {
    const found = out ?? []
    if (item === null || item === undefined) return found
    if (item.objectName === name) found.push(item)
    const children = item.children ?? []
    for (let i = 0; i < children.length; ++i)
      probe.findAllNamed(children[i], name, found)
    return found
  }

  Component { id: fmComp; FileManagerWindow {} }

  Component.onCompleted: {
    MotionPolicy.debugDisabled = true
    probe.report("error", "")
    try {
      FileManagerApp.setPref("view", "details")
      probe.fm = fmComp.createObject(probe, {})
      // Open the driver's fixture directory. Without a path the window
      // lists "" and rows never arrive (the old 16s "listing never
      // loaded" timeout) — a probe bug, not a backend delay: the
      // driver exports VB_FM_START_DIR with example.txt in it.
      const startDir = String(Quickshell.env("VB_FM_START_DIR") ?? "")
      if (startDir !== "") probe.fm._openPath(startDir)
      probe.fm.window.visible = true
      FileManagerApp.setPref("sidebarOpen", true)
      FileManagerApp.setPref("preview", true)
    } catch (e) {
      probe.report("error", "construct: " + e)
      console.log("##DONE##")
    }
  }

  Timer {
    interval: 40
    repeat: true
    running: true

    onTriggered: {
      const fm = probe.fm
      if (!fm) return
      try {
        if (probe.phase === 0) {
          if (fm.loading || fm.rows.length === 0) {
            if (++probe.retries > 400) {
              probe.report("error", "listing never loaded")
              console.log("##DONE##")
              stop()
            }
            return
          }
          fm.networkAvailable = true
          fm.networkLoaded = true
          fm.networkSchemes = ["afc", "ftp", "gphoto2", "mtp", "sftp", "smb"]
          fm.networkConnected = [{
            label: "Pixel phone", uri: "mtp://[usb:001,002]/",
            scheme: "mtp", mounted: true, smartphone: true,
            icon: "smartphone", fstype: "MTP"
          }, {
            label: "Camera", uri: "gphoto2://[usb:001,003]/",
            scheme: "gphoto2", mounted: true, icon: "camera", fstype: "PTP"
          }, {
            label: "Office share", uri: "sftp://files.example.test/office",
            scheme: "sftp", mounted: true, icon: "file-network", fstype: "SFTP"
          }]
          fm.networkDiscovered = []
          probe.phase = 1
          return
        }
        if (probe.phase === 1) {
          // Re-inject immediately before reading: the backend may have sent its
          // own network inventory since phase 0 (this host has a real phone).
          fm.networkConnected = [{
            label: "Pixel phone", uri: "mtp://[usb:001,002]/",
            scheme: "mtp", mounted: true, smartphone: true,
            icon: "smartphone", fstype: "MTP"
          }, {
            label: "Camera", uri: "gphoto2://[usb:001,003]/",
            scheme: "gphoto2", mounted: true, icon: "camera", fstype: "PTP"
          }, {
            label: "Office share", uri: "sftp://files.example.test/office",
            scheme: "sftp", mounted: true, icon: "file-network", fstype: "SFTP"
          }]
          fm.networkDiscovered = []
          const content = fm.window.contentItem
          const networks = probe.findAllNamed(content, "fileManagerNetworkRow")
          const devices = probe.findAllNamed(content, "fileManagerDeviceRow")
          probe.report("portableNotInNetworks", fm.networkRows.length === 1
            && networks.every(row => row.path.indexOf("mtp://") !== 0
              && row.path.indexOf("gphoto2://") !== 0))
          probe.report("portableInRemovableDisks", fm.portableDevices.length === 2
            && fm.removableDevices.length === 2
            && devices.some(row => row.path.indexOf("mtp://") === 0)
            && devices.some(row => row.path.indexOf("gphoto2://") === 0))
          probe.report("portableKeepsProtocolGlyph",
            fm._remotePathIcon("mtp://[usb:001,002]/") === "smartphone"
              && fm._remotePathIcon("gphoto2://[usb:001,003]/") === "camera")
          probe.report("portableTipsNameTransport",
            fm._deviceTipLines(fm.portableDevices[0]).some(line =>
              line.text.indexOf("MTP") >= 0))
          // Filter shows ordinary rows; only Search paints the parent path.
          const sample = String(fm.rows[0]?.name ?? "")
          fm.searchOpen = true
          fm.queryMode = "filter"
          fm.searchQuery = sample
          fm._runSearch()
          probe.phase = 2
          return
        }
        if (probe.phase === 2) {
          const content = fm.window.contentItem
          const fileRows = probe.findAllNamed(content, "fileManagerFileRow")
          probe.report("filterKeepsRows", fm.rows.length > 0 && fileRows.length > 0)
          probe.report("filterShowsNoPathSubtext",
            fileRows.every(row => row.searchMode === false)
              && fileRows.every(row => row.pathHighlighted === false))
          fm._closeSearch(false)
          fm._openSettings()
          probe.phase = 3
          return
        }
        if (probe.phase === 3) {
          const content = fm.window.contentItem
          const field = probe.findNamed(content, "fileManagerRemoteThumbnailMax")
          const notice = probe.findNamed(content, "fileManagerRemoteThumbnailNotice")
          const gap = probe.findNamed(content, "fileManagerSettingsGeneralGap")
          const titles = probe.findAllNamed(content, "fileManagerSettingsSectionHeader")
          // The box is measured from the field's own type size and the edges
          // it already reserves, so it is narrower than the old fixed 88 px
          // and still leaves room for the three digits beside the suffix.
          probe.report("remoteFieldGeometry", field !== null
            && field.clearable === false
            && field.trailingInset >= 16
            && field.width >= 40 && field.width < 80)
          probe.report("remoteNoticeUsesSharedCard", notice !== null
            && notice.height > 24 && notice.children.length > 0)
          probe.report("settingsSectionAir", titles.length > 0
            && titles.every(title => title.height >= 20) && gap !== null
            && gap.height >= 8)
          probe.report("settingsDiagnosticsSpacing", gap !== null
            && gap.objectName === "fileManagerSettingsGeneralGap")
          fm._closeSettings()
          console.log("##DONE##")
          stop()
        }
      } catch (e) {
        probe.report("error", "phase " + probe.phase + ": " + e)
        console.log("##DONE##")
        stop()
      }
    }
  }
}
