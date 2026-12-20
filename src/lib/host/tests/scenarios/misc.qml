import QtQml
import QtQuick
import Vibranium.Host 1.0

Item {
  id: root
  function emit(k, v) { console.log("KV " + k + "=" + v) }

  VbElapsedTimer {
    id: timer
  }

  Component.onCompleted: {
    emit("host_pid", String(VbHost.processId))
    emit("host_env_present", String(VbHost.env("HOST_TEST_DIR") !== undefined))
    emit("host_env_missing", String(VbHost.env("VB_HOST_DEFINITELY_UNSET_XYZ") === undefined))
    emit("host_screens_count", String(VbHost.screens.length))
    emit("host_font_family_nonempty", String(String(VbHost.fontFamily).trim() !== ""))
    emit("host_icon_found", String(VbHost.iconPath("folder") !== ""))
    emit("host_icon_miss_empty", String(VbHost.iconPath("vb-definitely-missing-icon-xyz") === ""))
    emit("timer_first_nonneg", String(timer.elapsedMs() >= 0))
    // Detached exec writes a marker the suite checks after exit.
    const dir = String(VbHost.env("HOST_TEST_DIR"))
    emit("execDetached_ret", String(VbHost.execDetached(["/bin/sh", "-c", "sleep 0.2; printf detached-ok > " + dir + "/detached.txt"])))
    checkTimer.start()
  }

  Timer {
    id: checkTimer
    interval: 300
    onTriggered: {
      emit("timer_elapsed_ge_250", String(timer.elapsedMs() >= 250))
      emit("timer_restart_ms_positive", String(timer.restartMs() >= 0))
      emit("timer_after_restart_small", String(timer.elapsedMs() < 250))
      Qt.quit()
    }
  }
}
