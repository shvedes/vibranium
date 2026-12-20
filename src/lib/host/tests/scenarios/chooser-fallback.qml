import QtQml
import QtQuick
import Vibranium.Common.Io 1.0

Item {
  id: root
  property int finishedCount: 0
  property int rid: 0
  property bool didCancel: false
  property bool seenVisible: false
  property string seenTitle: ""
  property string seenFileMode: ""
  property bool seenBusy: false
  function emit(k, v) { console.log("KV " + k + "=" + v) }

  // No-portal fallback: the backend finishes the request with
  // error "portal-unavailable" (absent service at open time, or the
  // fake portal's mid-open ServiceUnknown for title "vanishme") and
  // Chooser intercepts it, engages its local FileDialog fallback
  // (_fallbackLive) and withholds finished. This scenario waits for
  // the fallback dialog to actually present, then cancels through
  // the public cancel API: exactly one finished (response 1, full
  // result shape) must come out, never a second one from the
  // dialog's rejected re-entry (_finishFallback guard).
  //
  // Presentation is observed two ways, both deterministic here: a
  // visibleChanged connection records the dialog the moment it
  // presents (title/fileMode at that instant), and the poll then
  // snapshots the still-presented dialog before cancelling. The
  // dialog stayed presented until cancel in both flavours (no
  // offscreen auto-reject raced the poll); if a spontaneous finish
  // ever won that race, the poll stops instead of cancelling and
  // finished_before_cancel records the already-settled count, so
  // the suite fails that assertion with evidence rather than
  // hanging. The Chooser is parented to a host window because an
  // unparented FileDialog never becomes visible under the offscreen
  // generic theme (no visibleChanged ever fires), while the
  // parented dialog presents (visible=true, title from the open
  // options, fileMode SaveFile for mode "save").
  //
  // The dialog accepted path (response 0 via dialog accept) remains
  // unverified offscreen: this scenario only ever cancels.
  Window {
    id: hostWin
    visible: true
    width: 320
    height: 200
    title: "chooser-fallback-host"
  }

  Chooser {
    id: chooser
    parentWindow: hostWin
    onFinished: (requestId, result) => {
      root.finishedCount++
      emit("finished_id", String(requestId))
      emit("finished_response", String(result.response))
      emit("finished_error", String(result.error || ""))
      emit("finished_keys", Object.keys(result).sort().join(","))
      emit("finished_uris", JSON.stringify(result.uris))
      emit("finished_paths", JSON.stringify(result.paths))
      emit("finished_writable", String(result.writable))
      emit("finished_filter", JSON.stringify(result.filter))
      emit("finished_choices", JSON.stringify(result.choices))
      emit("count_after", String(root.finishedCount))
    }
  }

  function onFallbackVisible() {
    if (chooser._fallback.visible && !root.seenVisible) {
      root.seenVisible = true
      root.seenTitle = String(chooser._fallback.title)
      root.seenFileMode = String(chooser._fallback.fileMode)
      root.seenBusy = chooser.busy
      emit("fallback_seen_visible", "true")
    }
  }

  Component.onCompleted: chooser._fallback.visibleChanged.connect(root.onFallbackVisible)

  Timer {
    id: pollTimer
    interval: 100
    repeat: true
    property int ticks: 0
    onTriggered: {
      ticks++
      if (!root.didCancel && root.finishedCount > 0) {
        // Spontaneous finish before we could cancel (never observed
        // here; the dialog stays presented until cancel). Stop
        // without cancelling and record the presentation snapshot
        // from the visibleChanged capture.
        root.didCancel = true
        emit("fallback_engaged", String(root.seenVisible))
        emit("fallback_visible", String(root.seenVisible))
        emit("fallback_title", root.seenTitle)
        emit("fallback_fileMode", root.seenFileMode)
        emit("busy_while_fallback", String(root.seenBusy))
        emit("finished_before_cancel", String(root.finishedCount))
        pollTimer.stop()
        finalTimer.start()
      } else if (!root.didCancel && chooser._fallbackLive && root.seenVisible) {
        root.didCancel = true
        emit("fallback_engaged", "true")
        emit("fallback_visible", String(chooser._fallback.visible))
        emit("fallback_title", String(chooser._fallback.title))
        emit("fallback_fileMode", String(chooser._fallback.fileMode))
        emit("busy_while_fallback", String(chooser.busy))
        emit("finished_before_cancel", String(root.finishedCount))
        chooser.cancel(root.rid)
        emit("busy_after_cancel", String(chooser.busy))
        emit("fallbackLive_after_cancel", String(chooser._fallbackLive))
        emit("count_after_cancel_call", String(root.finishedCount))
        pollTimer.stop()
        finalTimer.start()
      } else if (ticks >= 40) {
        emit("fallback_engaged", "false")
        emit("fallback_seen_visible", "false")
        emit("fallback_visible", "false")
        emit("fallback_title", "")
        emit("fallback_fileMode", "")
        emit("busy_while_fallback", String(chooser.busy))
        emit("finished_before_cancel", String(root.finishedCount))
        pollTimer.stop()
        finalTimer.start()
      }
    }
  }

  Timer {
    id: finalTimer
    interval: 700
    onTriggered: {
      emit("finished_total", String(root.finishedCount))
      emit("busy_final", String(chooser.busy))
      emit("fallbackLive_final", String(chooser._fallbackLive))
      emit("DONE", "chooser-fallback")
      Qt.quit()
    }
  }

  Timer {
    interval: 600
    running: true
    onTriggered: {
      emit("available_at_open", String(chooser.available))
      emit("fallbackLive_before", String(chooser._fallbackLive))
      root.rid = chooser.open({
        mode: "save", title: "vanishme", currentName: "x.png",
        filters: [{ name: "Images", globs: ["*.png"] }]
      })
      emit("rid", String(root.rid))
      emit("rid_nonzero", String(root.rid !== 0))
      emit("busy_after_open", String(chooser.busy))
      pollTimer.start()
    }
  }
}
