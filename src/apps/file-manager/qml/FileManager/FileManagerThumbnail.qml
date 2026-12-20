pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// The File Manager's thumbnail, bound to its backend engine and its
// thumbnail settings. The implementation is the shared FileThumbnail; this
// wrapper only supplies the application policy (engine, budgets, kind
// enablement) so existing delegates keep their exact public surface.
FileThumbnail {
  engine: FileManagerBackend
  remoteMaxBytes: remote ? vbFileManager.app.remoteThumbnailBudget() : 0
  localMaxBytes: remote ? 0 : vbFileManager.app.localThumbnailBudget()
  kindEnabled: vbFileManager.app.thumbnailsEnabled(kind, viewMode)
}
