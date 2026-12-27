pragma Singleton

import QtQml
import QtCore
import Vibranium.Host 1.0
import "../Vibranium/Common/Core/text/FileUri.js" as FileUri

// Resolved XDG/Vibranium paths shared by the Document Viewer window.
QtObject {
  id: root

  readonly property string home: VbPaths.home
  readonly property string configHome: VbPaths.configHome
  readonly property string cacheHome: VbPaths.cacheHome
  readonly property string vibraniumState: VbPaths.vibraniumState
  readonly property string vibraniumRuntime: VbPaths.vibraniumRuntime
  readonly property string picturesDir: {
    const xdg = (VbHost.env("XDG_PICTURES_DIR") ?? "")
    return (xdg !== null && xdg !== "" ? xdg : root.home)
  }

  function toFileUrl(path) {
    return FileUri.toUri(path, { blankNull: true, bareRoot: true })
  }

  function normalizeFileUrl(url) {
    return root.toFileUrl(FileUri.fromUri(url))
  }
}
