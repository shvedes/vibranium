pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import qs.features.apps.fileManager

// A fresh process against the previous session's state: preview playback is
// always muted and nothing about its audio was stored.
Item {
  id: probe

  readonly property string fixture: Quickshell.env("VB_FM_VIDEO_DIR")
  readonly property var holder: FileManagerApp.controller?.window ?? null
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

  Component.onCompleted: {
    FileManagerApp.setPref("preview", true)
    FileManagerApp.openPath(probe.fixture)
  }

  Timer {
    running: true
    repeat: true
    interval: 40

    onTriggered: {
      const fm = probe.holder
      if (!fm || fm.loading) return
      if (probe.phase === 0) {
        if (fm.dir !== probe.fixture || fm.rows.length !== 3) return
        const index = fm.rows.findIndex(row => row.name === "clip.mp4")
        if (index < 0) return
        fm._selectIndex(index, 0, true)
        probe.phase = 1
        probe.retries = 0
        return
      }
      const loader = probe.findNamed(fm.window.contentItem, "fileManagerPreviewVideo")
      const item = loader?.item ?? null
      if (item === null || !item.hasVideo) {
        if (++probe.retries > 250) {
          probe.report("relaunchMuted", false)
          console.log("##DONE##")
          stop()
        }
        return
      }
      probe.report("relaunchMuted", item.audioOutput.muted === true
        && item.audioOutput.volume === 0)
      console.log("##DONE##")
      stop()
    }
  }
}
