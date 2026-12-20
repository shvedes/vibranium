import QtQml
import QtQuick
import Vibranium.Host 1.0

Item {
  id: root
  property int phase: 0
  property bool committedSeen: false

  function emit(k, v) { console.log("KV " + k + "=" + v) }

  VbDaemonClient {
    id: dc
    onReadyChanged: {
      if (!dc.ready || root.phase !== 0)
        return
      emit("ready", "1")
      emit("source", dc.source)
      emit("available", String(dc.available))
      emit("revision", String(dc.revision))
      emit("revision_capital", String(dc.Revision))
      emit("lower_eq_capital", String(dc.revision === dc.Revision && dc.settings === dc.Settings))
      emit("epoch_nonempty", String(dc.Epoch.length > 0))
      emit("settings_has_fps", String(dc.Settings.indexOf("RECORDING_FPS") >= 0))
      emit("faults_has_settings", String(dc.Faults.indexOf("settings") >= 0))
      if (VbHost.env("DAEMON_MODE") === "files") {
        emit("DONE", "daemon-files")
        Qt.quit()
        return
      }
      root.phase = 1
      dc.transact(999999, "settings", '[{"op":"set","key":"BRIGHTNESS_STEP","value":9}]')
    }
    onCommitted: (rev, domains) => {
      root.committedSeen = true
      emit("committed_rev", String(rev))
      emit("committed_domains", JSON.stringify(domains))
    }
    onTransactFinished: (ok, rev, resultJson, code, msg) => {
      emit("transact_ok", String(ok))
      emit("transact_code", String(code))
      emit("transact_rev", String(rev))
      if (root.phase === 1) {
        root.phase = 2
        dc.transact(dc.revision, "settings", '[{"op":"set","key":"BRIGHTNESS_STEP","value":9}]')
      } else if (root.phase === 2) {
        root.phase = 3
        emit("transact_result_has_key", String(resultJson.indexOf("BRIGHTNESS_STEP") >= 0))
        settleTimer.start()
      }
    }
  }

  Timer {
    id: settleTimer
    interval: 800
    onTriggered: {
      emit("final_revision", String(dc.revision))
      emit("final_settings_step9",
           String(dc.Settings.indexOf('"BRIGHTNESS_STEP": 9') >= 0
                  || dc.Settings.indexOf('"BRIGHTNESS_STEP":9') >= 0))
      emit("committed_seen", String(root.committedSeen))
      emit("DONE", "daemon")
      Qt.quit()
    }
  }
}
