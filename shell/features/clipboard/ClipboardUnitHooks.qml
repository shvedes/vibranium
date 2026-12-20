import QtQml
import qs.features.clipboard

// Authored hooks for the "clipboard" unit. Inert at construction: the
// Clipboard singleton is instantiated on first resolve, when boot
// reaches the clipboard unit, and its onCompleted registers the IPC
// verbs. The singleton file is never createObject'd directly — a
// pragma Singleton component cannot be instantiated that way.
QtObject {
  id: root

  property var boot: null

  function resolve() {
    void Clipboard.tag
  }

  function ready() {
    return Clipboard.ready()
  }
}
