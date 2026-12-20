import QtQml
import QtQuick
import Vibranium.Common.Io 1.0

Item {
  id: root
  property int aCount: 0
  property int bCount: 0
  property int aRid: 0
  property int bRid: 0
  function emit(k, v) { console.log("KV " + k + "=" + v) }

  // Two independent generic Chooser instances, standing in for two
  // windows: A busy must not block B, and cancelling A must not
  // disturb B. Both requests hang in the fake portal ("hangme")
  // until Close, after which the fake sends a late Response each
  // client must drop (exactly one finished per instance).
  Chooser {
    id: chooserA
    onFinished: (requestId, result) => {
      root.aCount++
      emit("a_finished_id", String(requestId))
      emit("a_finished_response", String(result.response))
      emit("a_finished_error", String(result.error || ""))
      emit("a_finished_keys", Object.keys(result).sort().join(","))
      emit("a_count_after", String(root.aCount))
    }
  }
  Chooser {
    id: chooserB
    onFinished: (requestId, result) => {
      root.bCount++
      emit("b_finished_id", String(requestId))
      emit("b_finished_response", String(result.response))
      emit("b_finished_error", String(result.error || ""))
      emit("b_finished_keys", Object.keys(result).sort().join(","))
      emit("b_count_after", String(root.bCount))
    }
  }

  Timer {
    id: settleTimer
    interval: 300
    onTriggered: {
      emit("a_busy_before_cancel", String(chooserA.busy))
      emit("b_busy_before_cancel", String(chooserB.busy))
      chooserA.cancel(root.aRid)
      emit("a_busy_after_cancel", String(chooserA.busy))
      emit("b_busy_after_a_cancel", String(chooserB.busy))
      emit("a_count_after_cancel_call", String(root.aCount))
      chooserB.cancel(root.bRid)
      emit("b_busy_after_cancel", String(chooserB.busy))
      emit("b_count_after_cancel_call", String(root.bCount))
      finalTimer.start()
    }
  }

  Timer {
    id: finalTimer
    interval: 900
    onTriggered: {
      emit("a_finished_total", String(root.aCount))
      emit("b_finished_total", String(root.bCount))
      emit("DONE", "chooser-instances")
      Qt.quit()
    }
  }

  Timer {
    interval: 600
    running: true
    onTriggered: {
      emit("a_available_at_open", String(chooserA.available))
      emit("b_available_at_open", String(chooserB.available))
      root.aRid = chooserA.open({ mode: "open", title: "hangme" })
      emit("a_rid", String(root.aRid))
      emit("a_rid_nonzero", String(root.aRid !== 0))
      emit("a_busy_after_open", String(chooserA.busy))
      const a2 = chooserA.open({ mode: "open", title: "second" })
      emit("a_second_open_rid", String(a2))
      root.bRid = chooserB.open({ mode: "open", title: "hangme" })
      emit("b_rid", String(root.bRid))
      emit("b_rid_nonzero", String(root.bRid !== 0))
      emit("b_busy_after_open", String(chooserB.busy))
      emit("a_busy_after_b_open", String(chooserA.busy))
      const b2 = chooserB.open({ mode: "open", title: "second" })
      emit("b_second_open_rid", String(b2))
      settleTimer.start()
    }
  }
}
