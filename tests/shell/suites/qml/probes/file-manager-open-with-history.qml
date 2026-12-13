// Probe: the recent "Open with" history survived the previous process.
//
// The open-with probe launches applications through the picker and the menu;
// this second Quickshell process reads the same VIBRANIUM_STATE and prints
// what the preference store kept.
import QtQuick
import Quickshell
import qs.features.apps.fileManager
import qs.common

Item {
  id: probe

  width: 200
  height: 100
  property int ticks: 0

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value))
  }

  Timer {
    interval: 100
    repeat: true
    running: true

    onTriggered: {
      // The state file loads after the singleton is constructed. Wait until
      // the section carries the key the first process wrote.
      probe.ticks++
      const stored = FileManagerApp.prefs.recentOpenWith ?? {}
      if (probe.ticks < 40 && stored["text/plain"] === undefined) return
      probe.kv("history", String(stored["text/plain"] ?? ""))
      probe.kv("mimeKeys", Object.keys(stored).join(","))
      console.log("##DONE##")
      stop()
    }
  }
  Component.onCompleted: kv("probe.error", "")
}
