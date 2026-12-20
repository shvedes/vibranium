import QtQml
import QtQuick
import Vibranium.Host 1.0

Item {
  id: root
  property string sock: VbHost.env("HOST_TEST_SOCKET") || "/tmp/opencode/hostlibs/probe/test.sock"
  function emit(k, v) { console.log("KV " + k + "=" + v) }
  property var lines: []

  VbSocket {
    id: sock
    path: root.sock
    onLineRead: (line) => {
      root.lines.push(String(line))
      emit("line", String(line))
      if (String(line) === "pong") {
        emit("socket_lines", JSON.stringify(root.lines))
        emit("DONE", "socket")
        Qt.quit()
      }
    }
    onError: (code) => emit("socket_error", String(code))
  }

  Timer {
    interval: 200
    running: true
    onTriggered: {
      sock.connected = true
    }
  }
  Timer {
    interval: 900
    running: true
    onTriggered: {
      emit("socket_connected", String(sock.connected))
      sock.write("ping\n")
      sock.flush()
    }
  }
}
