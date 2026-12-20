import QtQml
import QtQuick
import Vibranium.Host 1.0

Item {
  id: root
  property string out: VbHost.env("HOST_TEST_FILE") || "/tmp/opencode/hostlibs/probe/twin.json"

  function emit(k, v) { console.log("KV " + k + "=" + v) }

  VbFileView {
    id: fv
    path: root.out
    atomicWrites: true
    printErrors: false
    onSaved: {
      emit("saved", "1")
      emit("final_text", JSON.stringify(fv.text()))
      Qt.quit()
    }
    onSaveFailed: (error) => { emit("saveFailed", String(error)); Qt.quit() }
    onLoadFailed: (error) => emit("loadFailed", String(error))
    onLoaded: {
      emit("loaded_data", JSON.stringify(ad.data))
      emit("loaded_nested", String(ad.nested ? ad.nested.inner : "none"))
      ad.data = { a: 2, b: [1, 2.5, true, null, "s"], z: { deep: [3] } }
      ad.title = "world"
      ad.nested.inner = "changed"
      fv.writeAdapter()
    }
    VbJsonAdapter {
      id: ad
      property var data: ({})
      property string title: "unset"
      property VbJsonObject nested: VbJsonObject {
        property string inner: "default"
      }
    }
  }
}
