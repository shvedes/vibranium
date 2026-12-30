// Probe: qs.common.AppIcons - an icon installed mid-session must resolve
// without a shell restart. Qt builds its icon theme's file list once, so a
// Quickshell.iconPath checked lookup keeps missing an icon file written
// after startup; AppIcons' filesystem leg is what settles it live. The
// probe creates the .desktop entry AND its icon after startup (the package
// install shape), then polls the public url() answers: the memoised miss
// must be invalidated by the applicationsChanged edge and the rescan must
// publish a file:// URL that decodes. A name with no icon anywhere must
// answer "" - never the unchecked image://icon URL that paints Qt's
// purple checkerboard.
import QtQuick
import Quickshell
import qs.common

Item {
  id: root

  property int step: 0
  property string iconName: "vb-live-probe-icon"
  property string foundUrl: ""
  property bool installed: false

  // The LauncherEntry shape: a binding over url(), not an imperative poll.
  // This is the path the cache-poisoning race lived on - a binding created
  // while the rescan runs must still pick the icon up when the map swaps.
  property string boundUrl: AppIcons.url(root.iconName)
  property string boundFallbackUrl: AppIcons.url(root.iconName, "folder")

  function kv(key, value) { console.log("##KV## " + key + "=" + String(value)) }

  Component.onCompleted: kv("probe.error", "")

  Image {
    id: img
    asynchronous: true
  }

  Timer {
    interval: 100
    repeat: true
    running: true
    onTriggered: {
      root.step++
      if (root.step === 1) {
        // Ask before anything exists: this memoises the miss and builds
        // Qt's theme list, which is the stale state the install then has
        // to overcome.
        kv("before.url", AppIcons.url(root.iconName))
        kv("before.qtChecked", Quickshell.iconPath(root.iconName, true))
        const dataHome = Quickshell.env("XDG_DATA_HOME")
        // Entry FIRST, icon a second later: the installer ordering that
        // needs the one delayed retry, since the first walk can pass
        // before the icon file exists.
        Quickshell.execDetached(["/bin/bash", "-c",
          "d=" + JSON.stringify(dataHome) + "; "
          + "printf '[Desktop Entry]\\nType=Application\\nName=VB Live Probe\\nExec=true\\nIcon=" + root.iconName + "\\nCategories=Utility;\\n' > \"$d/applications/vb-live-probe.desktop\"; "
          + "sleep 1; "
          + "printf '<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"48\" height=\"48\"><rect width=\"48\" height=\"48\" fill=\"red\"/></svg>'"
          + " > \"$d/icons/hicolor/scalable/apps/" + root.iconName + ".svg\""])
        root.installed = true
        return
      }
      if (!root.installed) return
      if (root.foundUrl === "") {
        // The binding is the assertion: it re-evaluates on the map swap
        // exactly as LauncherEntry.iconSource does in the real shell.
        const u = root.boundUrl
        if (u.startsWith("file://")) {
          root.foundUrl = u
          kv("after.urlIsFile", true)
          kv("after.boundIsFile", root.boundUrl.startsWith("file://"))
          kv("after.fallbackIsFile", root.boundFallbackUrl.startsWith("file://"))
          kv("after.qtChecked", Quickshell.iconPath(root.iconName, true))
          kv("missing.url", AppIcons.url("vb-definitely-missing-icon-xyz"))
          img.source = u
          return
        }
        if (root.step > 600) {
          kv("after.urlIsFile", false)
          kv("after.url", u)
          console.log("##DONE##")
          stop()
        }
        return
      }
      if (img.status === Image.Ready) {
        kv("image.ready", true)
        kv("image.width", Math.round(img.implicitWidth))
        console.log("##DONE##")
        stop()
      } else if (root.step > 800) {
        kv("image.ready", false)
        kv("image.status", img.status)
        console.log("##DONE##")
        stop()
      }
    }
  }
}
