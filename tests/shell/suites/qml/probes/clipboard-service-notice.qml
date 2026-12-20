// Probe: the clipboard proxy's service-link verdict against a broken or
// absent service, and the panel's notice for it. Waits for a verdict
// edge (state leaves "connecting"), bounded for a run that never gets
// one. Prints ##KV## records, ends with ##DONE##.
import QtQuick
import Quickshell
import qs.features.clipboard

Item {
  id: probe

  function kv(key, value) { console.log("##KV## " + key + "=" + value) }

  Loader {
    id: panelLoader
    active: true
    sourceComponent: Component { ClipboardPanel { } }
  }

  Timer {
    interval: 100
    repeat: true
    running: true
    property int ticks: 0
    onTriggered: {
      ticks++
      if (Clipboard.serviceState === "connecting" && ticks < 80) return
      stop()
      Clipboard.showPanel()
      const n = Clipboard.serviceNotice
      kv("state", Clipboard.serviceState)
      kv("code", Clipboard.serviceErrorCode)
      kv("available", Clipboard.serviceAvailable)
      kv("title", n ? n.title : "none")
      kv("icon", n ? n.icon : "none")
      kv("panelServiceDown", panelLoader.item ? panelLoader.item.serviceDown : "noitem")
      kv("statusService", Clipboard.ipcStatus().data.service)
      Clipboard.hidePanel()
      if (Quickshell.env("CLIP_NOTICE_RECOVER") === "1") {
        // Tell the suite to start the service, then wait for the link to
        // heal on its own (reconnect backoff, no shell action).
        kv("wantService", "1")
        recover.start()
        return
      }
      console.log("##DONE##")
    }
  }

  Timer {
    id: recover
    interval: 100
    repeat: true
    property int ticks: 0
    onTriggered: {
      ticks++
      if (Clipboard.serviceState !== "ok" && ticks < 200) return
      stop()
      kv("recoveredState", Clipboard.serviceState)
      kv("recoveredRows", Clipboard.history.length)
      kv("recoveredPanelServiceDown", panelLoader.item ? panelLoader.item.serviceDown : "noitem")
      console.log("##DONE##")
    }
  }
}
