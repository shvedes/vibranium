import QtQml
import QtQuick
import Quickshell
import Quickshell.Io

Item {
  id: root
  property string out: Quickshell.env("HOST_TEST_FILE") || "/tmp/opencode/hostlibs/probe/twin.json"

  // qp_run parses the ##KV## record shape (tests/shell/lib/qmlprobe.sh).
  function emit(k, v) { console.log("##KV## " + k + "=" + v) }

  FileView {
    id: fv
    path: root.out
    atomicWrites: true
    printErrors: false
    onSaved: {
      emit("saved", "1")
      emit("final_text", JSON.stringify(fv.text()))
    }
    onSaveFailed: (error) => emit("saveFailed", String(error))
    onLoadFailed: (error) => emit("loadFailed", String(error))
    onLoaded: {
      emit("loaded_data", JSON.stringify(ad.data))
      emit("loaded_nested", String(ad.nested ? ad.nested.inner : "none"))
      ad.data = { a: 2, b: [1, 2.5, true, null, "s"], z: { deep: [3] } }
      ad.title = "world"
      ad.nested.inner = "changed"
      fv.writeAdapter()
    }
    JsonAdapter {
      id: ad
      property var data: ({})
      property string title: "unset"
      property JsonObject nested: JsonObject {
        property string inner: "default"
      }
    }
  }
  Timer {
    id: fin
    interval: 2500
    running: true
    onTriggered: { emit("FIN", "end"); console.log("##DONE##") }
  }
}
