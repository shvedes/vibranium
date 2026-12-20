import QtQml
import QtQuick
import Quickshell
import Quickshell.Io
import qs.common
import "../text/IpcProtocol.js" as Protocol

// Vibranium-owned shell command socket. One JSON-lines protocol:
//   {"hello":1,"client":"<name>"}  -> {"hello":1,"shell":"<boot id>"}
//   v1:{"id":N,...}                -> v1:{"id":N,...} or {"id":N,"progress":...}
//
// Quickshell 0.3.2 SocketServer removes the path before bind and does not set
// a mode. A pre-bind Socket probe refuses a live owner; the runtime directory
// is created 0700, the socket is chmod 0600 after bind, and the shell unit
// sets UMask=0077 so the bind-to-chmod window is also 0600.
Item {
  id: root

  visible: false
  width: 0
  height: 0

  readonly property string runtimeDir: {
    const rt = Paths.vibraniumRuntime
    if (rt && rt !== "") return rt
    const xdg = Quickshell.env("XDG_RUNTIME_DIR") || ""
    return xdg !== "" ? xdg + "/vibranium" : ""
  }
  readonly property string socketPath: root.runtimeDir !== "" ? root.runtimeDir + "/shell.sock" : ""

  property bool _probeStarted: false
  property bool _probeDone: false
  property bool _liveOwner: false
  property bool _ready: false
  property bool _destroying: false
  property bool _loggedLive: false
  property bool _loggedBindFail: false
  property int _connections: 0
  property int _nextConnId: 0
  property var _conns: []

  Component.onCompleted: root._start()
  Component.onDestruction: {
    root._destroying = true
    server.active = false
    probe.connected = false
    for (let i = 0; i < root._conns.length; i++) IpcRouter.cancelConnection(root._conns[i])
    root._conns = []
  }

  function _start() {
    if (root.socketPath === "") {
      Log.warn("shell.socket", "no runtime directory; shell socket disabled")
      return
    }
    const proc = Exec.run(["mkdir", "-p", "-m", "700", root.runtimeDir])
    if (!proc) {
      root._probe()
      return
    }
    proc.exited.connect(function () { root._probe() })
  }

  function _probe() {
    if (root.socketPath === "" || root._probeStarted) return
    root._probeStarted = true
    probe.connected = true
  }

  function _bind() {
    if (root.socketPath === "") return
    server.path = root.socketPath
    server.active = true
  }

  function _onProbeConnected() {
    if (!probe.connected) return
    root._probeDone = true
    root._liveOwner = true
    probe.connected = false
    if (!root._loggedLive) {
      root._loggedLive = true
      Log.warn("shell.socket", "another shell owns " + root.socketPath)
    }
  }

  function _onProbeError() {
    if (!root._probeStarted || root._probeDone) return
    root._probeDone = true
    root._bind()
  }

  function _onServerActive() {
    if (!server.active) {
      if (!root._destroying && root._probeDone && !root._liveOwner && !root._loggedBindFail) {
        root._loggedBindFail = true
        Log.warn("shell.socket", "could not bind " + root.socketPath)
      }
      return
    }
    root._ready = true
    const proc = Exec.run(["chmod", "0600", root.socketPath])
    if (proc) proc.exited.connect(function () {})
  }

  function _onConnect(conn) {
    if (conn.connId === 0) conn.connId = ++root._nextConnId
    conn.closed = false
    root._connections++
    root._conns.push(conn)
    if (root._connections > 16) {
      conn.write(JSON.stringify({ error: "busy", message: "too many connections" }) + "\n")
      conn.flush()
      conn.connected = false
    }
  }

  function _onClose(conn) {
    if (conn.closed) return
    conn.closed = true
    if (conn.connId !== 0) root._connections = Math.max(0, root._connections - 1)
    const at = root._conns.indexOf(conn)
    if (at >= 0) root._conns.splice(at, 1)
    IpcRouter.cancelConnection(conn)
    conn.outstanding = 0
  }

  function _sendFrame(conn, id, frame) {
    if (!conn.connected) return
    const out = { id: id }
    const keys = Object.keys(frame)
    for (let i = 0; i < keys.length; i++) out[keys[i]] = frame[keys[i]]
    conn.write(Protocol.encode(out) + "\n")
    conn.flush()
  }

  function _sendError(conn, id, code, message) {
    root._sendFrame(conn, id, Protocol.error(code, message))
  }

  function _onLine(conn, raw) {
    if (!conn.connected) return
    const line = String(raw).replace(/\r$/, "")
    if (line === "") return
    if (!conn.hello) {
      let hello = null
      try { hello = JSON.parse(line) } catch (e) { hello = null }
      if (!hello || typeof hello !== "object" || Array.isArray(hello)) {
        conn.connected = false
        return
      }
      const keys = Object.keys(hello)
      if (keys.length !== 2 || hello.hello !== 1 || typeof hello.client !== "string"
          || hello.client === "") {
        conn.connected = false
        return
      }
      conn.hello = true
      conn.write(JSON.stringify({ hello: 1, shell: IpcRouter.incarnation }) + "\n")
      conn.flush()
      return
    }

    const decoded = Protocol.decode(line)
    if (!decoded) {
      conn.connected = false
      return
    }
    const id = decoded.id
    if (typeof id !== "number" || id % 1 !== 0 || id < 0) {
      conn.connected = false
      return
    }
    if (conn.outstanding >= 64) {
      root._sendError(conn, id, "busy", "too many outstanding requests")
      return
    }
    const request = {}
    const keys = Object.keys(decoded)
    for (let i = 0; i < keys.length; i++) {
      if (keys[i] !== "id") request[keys[i]] = decoded[keys[i]]
    }
    const requestText = Protocol.encode(request)
    const kind = request.kind === "call" ? "invoke" : "describe"
    conn.outstanding++
    const sink = {
      progress: function (value) {
        if (!conn.connected) return
        conn.write(Protocol.asciiJson({ id: id, progress: value }) + "\n")
        conn.flush()
      },
      final: function (text) {
        if (!conn.connected) return
        const frame = Protocol.decode(text)
        if (!frame) {
          conn.connected = false
          return
        }
        root._sendFrame(conn, id, frame)
        conn.outstanding = Math.max(0, conn.outstanding - 1)
      }
    }
    IpcRouter.handle(kind, requestText, sink, {
      maxReplyBytes: Protocol.MAX_SOCKET_REPLY_BYTES,
      connection: conn
    })
  }

  Socket {
    id: probe
    path: root.socketPath
    onConnectedChanged: root._onProbeConnected()
    onError: function (error) { root._onProbeError() }
  }

  SocketServer {
    id: server
    path: root.socketPath
    active: false
    onActiveStatusChanged: root._onServerActive()

    handler: Component {
      Socket {
        id: conn
        property int connId: 0
        property bool hello: false
        property bool closed: false
        property int outstanding: 0

        onConnectedChanged: {
          if (connected) root._onConnect(conn)
          else root._onClose(conn)
        }

        parser: SplitParser {
          onRead: function (message) { root._onLine(conn, message) }
        }
      }
    }
  }
}
