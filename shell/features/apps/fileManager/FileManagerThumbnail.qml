pragma ComponentBehavior: Bound

import QtQuick
import qs.common

// The File Manager's thumbnail, bound to its backend engine and its
// thumbnail settings. The implementation is the shared FileThumbnail; this
// wrapper only supplies the application policy (engine, budgets, kind
// enablement) so existing delegates keep their exact public surface.
FileThumbnail {
  engine: FileManagerBackend
  remoteMaxBytes: remote ? FileManagerApp.remoteThumbnailBudget() : 0
  localMaxBytes: remote ? 0 : FileManagerApp.localThumbnailBudget()
  kindEnabled: FileManagerApp.thumbnailsEnabled(kind, viewMode)
}
