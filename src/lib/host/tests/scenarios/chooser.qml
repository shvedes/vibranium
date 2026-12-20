import QtQml
import QtQuick
import Vibranium.Host 1.0

Item {
  id: root
  property int phase: 0
  property int finishedCount: 0
  property var cancelId: 0

  function emit(k, v) { console.log("KV " + k + "=" + v) }

  VbChooser {
    id: chooser
    parentWindowHandle: "wayland:fakeparent"
    onAvailableChanged: emit("available_now", String(chooser.available))
    onFinished: (requestId, result) => {
      root.finishedCount++
      emit("finished_id", String(requestId))
      emit("finished_response", String(result.response))
      emit("finished_paths", JSON.stringify(result.paths))
      emit("finished_uris", JSON.stringify(result.uris))
      emit("finished_writable", String(result.writable))
      emit("finished_filter_name", result.filter && result.filter.name ? result.filter.name : "")
      emit("finished_choices_fmt", result.choices && result.choices.fmt ? result.choices.fmt : "")
      emit("finished_error", String(result.error || ""))
      emit("busy_after_finished", String(chooser.busy))
      if (root.phase === 1) {
        root.phase = 2
        root._startCancel()
      } else if (root.phase === 2) {
        root.phase = 3
        emit("cancel_finished_count", String(root.finishedCount))
        finalTimer.start()
      }
    }
  }

  function _startCancel() {
    const rid = chooser.open({ mode: "open", title: "hangme" })
    root.cancelId = rid
    emit("cancel_rid_nonzero", String(rid !== 0))
    cancelTimer.start()
  }

  Timer {
    id: cancelTimer
    interval: 300
    onTriggered: {
      chooser.cancel(root.cancelId)
      emit("cancel_called_busy", String(chooser.busy))
    }
  }

  Timer {
    id: finalTimer
    interval: 900
    onTriggered: {
      emit("finished_total", String(root.finishedCount))
      emit("DONE", "chooser")
      Qt.quit()
    }
  }

  Timer {
    id: openTimer
    interval: 600
    running: true
    onTriggered: {
      emit("available_at_open", String(chooser.available))
      const rid = chooser.open({
        mode: "save",
        title: "Save it",
        acceptLabel: "Save",
        currentName: "x.png",
        filters: [{ name: "Images", globs: ["*.png"], mimes: ["image/png"] }],
        choices: [{
          id: "fmt",
          label: "Format",
          options: [{ id: "png", label: "PNG" }, { id: "jpg", label: "JPEG" }],
          selected: "png"
        }]
      })
      root.phase = 1
      emit("save_rid_nonzero", String(rid !== 0))
      emit("save_rid", String(rid))
      emit("busy_after_open", String(chooser.busy))
      const rid2 = chooser.open({ mode: "open", title: "second" })
      emit("second_open_rid", String(rid2))
    }
  }
}
