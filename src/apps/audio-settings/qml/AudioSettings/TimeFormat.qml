pragma Singleton
pragma ComponentBehavior: Bound

import QtQml
import Vibranium.Host 1.0

// Standalone stand-in for the shell's TimeFormat singleton: the
// same one-boolean verdict over the daemon's settings
// publication (`shell.time.format`), read from the pub file the
// daemon maintains. Unset/unreadable reads as 24-hour.
QtObject {
  id: root

  property bool use12h: false

  function _refresh() {
    let doc = null
    try { doc = JSON.parse(pubView.text()) } catch (e) { doc = null }
    const values = doc !== null && typeof doc === "object"
      && doc.values !== null && typeof doc.values === "object"
      ? doc.values : doc
    root.use12h = values !== null && typeof values === "object"
      && values["shell.time.format"] === "12"
  }

  property VbFileView pubView: VbFileView {
    id: pubView

    path: VbPaths.vibraniumRuntime !== ""
      ? VbPaths.vibraniumRuntime + "/pub/settings.pub.json" : ""
    watchChanges: true
    printErrors: false
    onFileChanged: pubView.reload()
    onLoaded: root._refresh()
  }
}
