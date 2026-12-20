import QtQml
import QtQuick
import Vibranium.Host 1.0

VbAppWindow {
  id: win
  width: 320
  height: 200
  title: "HostTestWindow"
  appId: "org.vibranium.HostTestApp"
  visible: true

  property bool vetoFirst: true

  function emit(k, v) { console.log("KV " + k + "=" + v) }

  onCloseRequested: {
    emit("closeRequested", win.vetoFirst ? "veto" : "allow")
    if (win.vetoFirst) {
      win.vetoFirst = false
      win.vetoClose()
    }
  }

  Timer {
    interval: 250
    running: true
    onTriggered: {
      emit("window_title", win.title)
      emit("window_appid", win.appId)
      emit("before_first_close_visible", String(win.visible))
      win.close()
    }
  }
  Timer {
    interval: 650
    running: true
    onTriggered: {
      emit("after_veto_visible", String(win.visible))
      win.close()
    }
  }
}
