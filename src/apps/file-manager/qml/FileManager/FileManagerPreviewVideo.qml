pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// The File Manager's preview video, bound to the shared implementation in
// shell/common/file/FilePreviewVideo.qml (also used by the File Picker).
// The shared component's objectName defaults are neutral; the File
// Manager's probes address these surfaces by their FM names.
FilePreviewVideo {
  surfaceObjectName: "fileManagerPreviewVideoSurface"
  transportObjectName: "fileManagerPreviewTransport"
  seekObjectName: "fileManagerPreviewSeek"
  durationObjectName: "fileManagerPreviewDuration"
}
