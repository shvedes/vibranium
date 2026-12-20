import QtQml
import QtQuick
import Vibranium.Host 1.0

// Unknown top-level keys in the file survive a writeAdapter round
// trip; declared keys carry the new values.
Item {
  id: root
  property string dir: VbHost.env("HOST_TEST_DIR")
  function emit(k, v) { console.log("KV " + k + "=" + v) }

  VbFileView {
    id: fv
    path: root.dir + "/min.json"
    atomicWrites: true
    printErrors: false
    onLoaded: {
      emit("loaded_title", String(ad.title))
      ad.title = "local"
      fv.writeAdapter()
    }
    onSaved: {
      emit("saved", "1")
      Qt.quit()
    }
    onSaveFailed: (error) => { emit("saveFailed", String(error)); Qt.quit() }
    VbJsonAdapter {
      id: ad
      property var data: ({})
      property string title: "unset"
    }
  }
}
