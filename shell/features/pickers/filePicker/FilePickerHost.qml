pragma ComponentBehavior: Bound

import QtQuick
import qs.common

// Resident home for the picker window, built on the shared
// AppWindowLoader: the loader retains the compiled content component
// between visits and presents the FilePickerSurface (with its loading
// status bar) as soon as a request is accepted, while the content
// compiles/attaches and the dedicated backend spawns in parallel.
// Presentation is driven by FilePicker's own state — `presented` is
// exactly "a request is on screen" — so cancellation, queueing and
// reconnect re-presentation keep the service's lifecycle untouched:
// unpresenting destroys the surface (and with it the content), so a
// request cancelled during load can never resurrect a window, and a
// re-presented request builds a fresh content tree from the retained
// component. The backend session is owned here: started on the
// presentation edge (request acceptance), ended once the surface is
// gone. No filesystem process exists while the picker is closed.
Item {
  id: root

  visible: false
  width: 0
  height: 0

  // The attached content item (FilePickerWindow), for probes and hosts
  // that need the live tree; null while nothing is presented/attached.
  readonly property var pickerWindow: loader.surface !== null
    && loader.surface !== undefined ? loader.surface.contentView : null
  readonly property var surface: loader.surface
  readonly property var contentComponent: loader.contentComponent

  property FilePickerBackend _backend: FilePickerBackend {}

  function prepare() {
    loader.prepare()
  }

  AppWindowLoader {
    id: loader

    presented: FilePicker.isOpen
    contentSource: Qt.resolvedUrl("FilePickerWindow.qml")
    surfaceComponent: FilePickerSurface {
      contentComponent: loader.contentComponent
      contentProperties: ({ backend: root._backend })
      onCloseRequested: FilePicker.dismiss()
      onContentFailed: (message) => root._loadFailed(message)
    }
    onLoadFailed: (message) => root._loadFailed(message)
    onPresentedChanged: {
      if (loader.presented) {
        // Spawn overlaps surface creation and content compilation;
        // listings queue in the backend client until the handshake.
        root._backend.startSession()
      }
    }
    onSurfaceChanged: {
      // The surface is gone only after an unpresent unload; that edge
      // ends the backend session (a queued follow-up request keeps
      // `presented` true throughout and never reaches it).
      if (!loader.presented && loader.surface === null)
        root._backend.endSession()
    }
  }

  // A load failure retires the request instead of leaving a visible
  // flag with no surface behind it (the previous Loader.Error rule).
  function _loadFailed(message) {
    Log.warn("filePicker", message)
    FilePicker.dismiss()
  }
}
