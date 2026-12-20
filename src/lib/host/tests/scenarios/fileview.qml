import QtQml
import QtQuick
import Vibranium.Host 1.0

Item {
  id: root
  property string dir: VbHost.env("HOST_TEST_DIR") || "/tmp/opencode/hostlibs/probe/fv"
  function emit(k, v) { console.log("KV " + k + "=" + v) }
  property int fileChangedCount: 0
  property int adapterUpdatedCount: 0
  property bool watchExternalDone: false
  property bool bwDone: false
  function _maybeQuit() {
    if (bwDone && watchExternalDone)
      Qt.quit()
  }

  // Missing file -> loadFailed(2), then blockWrites defer check.
  VbFileView {
    id: missing
    path: root.dir + "/missing.json"
    printErrors: false
    onLoadFailed: (error) => {
      emit("missing_code", String(error))
      root._phase2()
    }
    VbJsonAdapter {
      property var data: ({})
    }
  }

  function _phase2() {
    // Directory path -> NotAFile (4).
    // (Created by the suite before the run.)
  }

  VbFileView {
    id: dirView
    path: root.dir
    printErrors: false
    onLoadFailed: (error) => emit("dir_code", String(error))
  }

  // Watch + echo suppression + unknown keys + adapterUpdated.
  VbFileView {
    id: watch
    objectName: "watch"
    path: root.dir + "/watch.json"
    atomicWrites: true
    watchChanges: true
    printErrors: false
    onFileChanged: root.fileChangedCount++
    onAdapterUpdated: root.adapterUpdatedCount++
    onLoadFailed: (error) => emit("watch_loadFailed", String(error))
    property bool firstLoadDone: false
    onLoaded: {
      emit("watch_loaded_data", JSON.stringify(wad.data))
      if (firstLoadDone) {
        emit("watch_reloaded_data", JSON.stringify(wad.data))
        root.watchExternalDone = true
        root._maybeQuit()
        return
      }
      firstLoadDone = true
      // Local write must fire adapterUpdated, own echo must not fire fileChanged.
      wad.title = "local"
      watch.writeAdapter()
    }
    onSaved: {
      if (!firstLoadDone) return
      emit("watch_saved", "1")
      emit("watch_fileChanged_after_own", String(root.fileChangedCount))
      emit("watch_adapterUpdated_count", String(root.adapterUpdatedCount))
      onceExt.start()
    }
    VbJsonAdapter {
      id: wad
      property var data: ({})
      property string title: "unset"
    }
  }

  Timer {
    id: onceExt
    interval: 50
    onTriggered: { if (!extProc.running) extProc.running = true }
  }

  // External atomic rewrite after a short delay.
  VbProcess {
    id: extProc
    command: ["/bin/sh", "-c", "sleep 0.3; printf '%s' '{\"data\":{\"a\":9},\"extra\":43,\"title\":\"external\"}' > " + root.dir + "/.tmp-watch && mv " + root.dir + "/.tmp-watch " + root.dir + "/watch.json"]
    onExited: (code, status) => {
      emit("ext_exited", code + "/" + status)
      // Give the watcher a beat, then report and reload.
      settleTimer.start()
    }
  }

  Timer {
    id: settleTimer
    interval: 400
    onTriggered: {
      emit("watch_fileChanged_after_external", String(root.fileChangedCount))
      watch.reload()
    }
  }

  // blockWrites: defer, then flush on unblock (bwDone lives at the top).
  property bool bwStarted: false
  function _bwStart() {
    if (bwStarted || bwDone) return
    bwStarted = true
    bw.setText("deferred-body")
    emit("bw_deferred_no_error", "1")
    bwUnblock.start()
  }
  VbFileView {
    id: bw
    path: root.dir + "/bw.json"
    atomicWrites: true
    blockWrites: true
    printErrors: false
    onSaved: {
      if (!root.bwDone) {
        root.bwDone = true
        emit("bw_saved_after_unblock", "1")
        emit("bw_text", JSON.stringify(bw.text()))
        root._maybeQuit()
      }
    }
    // A missing bw.json load-fails instead of loading; the deferred
    // write sequence runs from either outcome exactly once.
    onLoadFailed: (error) => root._bwStart()
    onLoaded: root._bwStart()
    VbJsonAdapter {
      property var data: ({})
    }
  }
  Timer {
    id: bwUnblock
    interval: 300
    onTriggered: {
      emit("bw_file_during_block", JSON.stringify(bw.text()))
      bw.blockWrites = false
    }
  }

  // After the external reload completes, kick the bw view so its
  // loaded path runs even if watch finished first.
  Timer {
    interval: 2500
    running: true
    onTriggered: {
      if (!root.bwDone) bw.reload()
    }
  }
}
