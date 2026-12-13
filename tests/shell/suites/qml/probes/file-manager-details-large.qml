pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import qs.features.apps.fileManager
import qs.common

// Details View on a large directory: the scroll range, the last delegate and
// the Home/End jump must agree after a row-pitch change (zoom). This is the
// regression where contentHeight used a new pitch while live delegates kept
// the old one, leaving an unpainted band at the end.
Item {
  id: probe

  readonly property string dir: Quickshell.env("VB_FM_BIG_DIR")
  property var fm: null
  property var list: null
  property int phase: 0
  property int retries: 0
  property int tick: 0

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

  function gaps(view) {
    const spans = []
    const items = view.contentItem.children
    for (let i = 0; i < items.length; i++) {
      const item = items[i]
      if (item.height <= 0) continue
      const top = item.y - view.contentY
      const bottom = top + item.height
      if (bottom <= 0 || top >= view.height) continue
      spans.push([Math.max(0, top), Math.min(view.height, bottom)])
    }
    spans.sort((a, b) => a[0] - b[0])
    const bands = []
    let cursor = 0
    for (let i = 0; i < spans.length; i++) {
      if (spans[i][0] > cursor + 1)
        bands.push(Math.round(cursor) + "-" + Math.round(spans[i][0]))
      cursor = Math.max(cursor, spans[i][1])
    }
    if (cursor < view.height - 1)
      bands.push(Math.round(cursor) + "-" + Math.round(view.height))
    return bands.join(",")
  }

  function key(code) {
    const event = { key: code, modifiers: 0, accepted: false }
    probe.fm._keyPressed(event)
    return event.accepted
  }

  Component { id: fmComp; FileManagerWindow {} }

  Component.onCompleted: {
    probe.report("error", "")
    MotionPolicy.debugForceOn = false
    FileManagerApp.setPref("view", "details")
    probe.fm = fmComp.createObject(probe, {})
    probe.fm.window.visible = true
    probe.fm._navigate(probe.dir, false)
  }

  Timer {
    interval: 25
    repeat: true
    running: true

    onTriggered: {
      const fm = probe.fm
      if (!fm) return
      if (probe.phase === 0) {
        if (fm.loading || fm.dir !== probe.dir || fm.rows.length < 100) {
          if (++probe.retries > 900) {
            probe.report("error", "large listing never loaded")
            console.log("##DONE##")
            stop()
          }
          return
        }
        probe.list = probe.findNamed(fm.window.contentItem, "fileManagerList")
        if (probe.list === null) {
          if (++probe.retries > 100) {
            probe.report("error", "no details list")
            console.log("##DONE##")
            stop()
          }
          return
        }
        probe.report("initialRowCount", fm.rows.length)
        probe.report("initialPitchAligned",
          Math.abs(probe.list.contentHeight - fm.rows.length * fm.rowHeight) < 2)
        // A row-pitch change is the condition that used to leave live
        // delegates at the old pitch while the scroll range moved.
        FileManagerApp.setPref("zoom", 6)
        probe.tick = 0
        probe.phase = 1
        return
      }
      const list = probe.list
      if (probe.phase === 1) {
        if (++probe.tick < 6) return
        probe.report("zoomedPitchAligned",
          Math.abs(list.contentHeight - fm.rows.length * fm.rowHeight) < 2)
        list.contentY = 1e7
        probe.tick = 0
        probe.phase = 2
        return
      }
      if (probe.phase === 2) {
        if (++probe.tick < 4) return
        probe.report("endAtEdge",
          list.contentY >= Math.max(0, list.contentHeight - list.height) - 1)
        probe.report("endGaps", probe.gaps(list) || "none")
        probe.report("endLastItem", list.itemAtIndex(fm.rows.length - 1) !== null)
        probe.report("homeAccepted", probe.key(Qt.Key_Home))
        probe.tick = 0
        probe.phase = 3
        return
      }
      if (probe.phase === 3) {
        if (++probe.tick < 20) return
        probe.report("homeAtTop", list.contentY <= 1)
        probe.report("endAccepted", probe.key(Qt.Key_End))
        probe.tick = 0
        probe.phase = 4
        return
      }
      if (probe.phase === 4) {
        if (++probe.tick < 20) return
        probe.report("endKeyAtEdge",
          list.contentY >= Math.max(0, list.contentHeight - list.height) - 1)
        probe.report("endKeyGaps", probe.gaps(list) || "none")
        console.log("##DONE##")
        stop()
      }
    }
  }
}
