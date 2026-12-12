#!/usr/bin/env python3
"""End-to-end FileChooser portal test through the real xdg-desktop-portal
frontend, in a private D-Bus session (the suite wraps us in
dbus-run-session). The Vibranium backend is D-Bus activated from the
shipped service template; the shell is replaced by a fake socket client
implementing the bridge protocol, so this layer proves frontend<->backend
protocol fidelity (handle paths, Response mapping, Close forwarding,
shell-loss failure) without a display. The Quickshell window itself is
covered by suites/qml/file-picker-test.sh."""

import json
import os
import socket
import subprocess
import sys
import threading
import time

gi_available = True
try:
    import gi

    gi.require_version("Gio", "2.0")
    from gi.repository import Gio, GLib
except Exception as error:  # pragma: no cover
    print(f"##KV## noGio={error}")
    print("##DONE##")
    sys.exit(0)

SOCK = os.environ["VB_FILE_PICKER_PORTAL_SOCKET"]
FIXTURE = os.environ["VB_PICKER_FIXTURE"]
FRONTEND = os.environ.get("VB_XDG_PORTAL", "/usr/lib/xdg-desktop-portal")

results = {}


def kv(key, value):
    results[key] = str(value)
    print(f"##KV## {key}={value}", flush=True)


# ---------------------------------------------------------------- fake shell
class FakeShell:
    def __init__(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        # The backend is D-Bus activated by the first portal call (or the
        # frontend's startup probe), so its socket may not exist yet.
        deadline = time.time() + 20
        while True:
            try:
                self.sock.connect(SOCK)
                break
            except (FileNotFoundError, ConnectionRefusedError):
                if time.time() > deadline:
                    raise
                time.sleep(0.1)
        self.buf = b""
        self.requests = []
        self.cancels = []
        self.lock = threading.Lock()
        self.thread = threading.Thread(target=self._run, daemon=True)
        self.thread.start()
        self.send({"type": "hello", "protocol": 1})

    def send(self, obj):
        self.sock.sendall((json.dumps(obj) + "\n").encode())

    def _run(self):
        self.sock.settimeout(30)
        try:
            while True:
                chunk = self.sock.recv(65536)
                if not chunk:
                    return
                self.buf += chunk
                while b"\n" in self.buf:
                    line, self.buf = self.buf.split(b"\n", 1)
                    if not line.strip():
                        continue
                    msg = json.loads(line)
                    with self.lock:
                        if msg.get("type") == "request":
                            self.requests.append(msg)
                        elif msg.get("type") == "cancel":
                            self.cancels.append(msg)
        except (OSError, ValueError):
            return

    def wait_request(self, index, timeout=15):
        deadline = time.time() + timeout
        while time.time() < deadline:
            with self.lock:
                if len(self.requests) > index:
                    return self.requests[index]
            time.sleep(0.05)
        return None

    def wait_cancel(self, timeout=10):
        deadline = time.time() + timeout
        while time.time() < deadline:
            with self.lock:
                if self.cancels:
                    return self.cancels[0]
            time.sleep(0.05)
        return None

    def close(self):
        try:
            # shutdown wakes the reader thread's blocked recv; a plain
            # close would leave the descriptor alive until it returns.
            self.sock.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        try:
            self.sock.close()
        except OSError:
            pass


# ------------------------------------------------------------------- client
class PortalCall:
    """One frontend call plus its Response signal."""

    def __init__(self, bus, method, title, options, token):
        self.response = None
        self.results = None
        self.handle = None
        self.token = token
        handle_path = f"/org/freedesktop/portal/desktop/request/test_{token}"
        # The frontend derives the sender segment from our unique name; we
        # instead use handle_token and learn the path from the reply.
        opts = dict(options)
        opts["handle_token"] = GLib.Variant("s", token)
        params = GLib.Variant("(ssa{sv})", ("", title, opts))
        self.loop = GLib.MainLoop()
        self._sub = bus.signal_subscribe(
            "org.freedesktop.portal.Desktop", "org.freedesktop.portal.Request",
            "Response", None, None, Gio.DBusSignalFlags.NONE, self._on_response)
        bus.call(
            "org.freedesktop.portal.Desktop", "/org/freedesktop/portal/desktop",
            "org.freedesktop.portal.FileChooser", method, params,
            GLib.VariantType("(o)"), Gio.DBusCallFlags.NONE, 20000, None,
            self._on_reply, None)
        self._thread = threading.Thread(target=self.loop.run, daemon=True)
        self._thread.start()
        self.bus = bus

    def _on_reply(self, conn, res, _data):
        try:
            handle_variant = conn.call_finish(res)
            self.handle = handle_variant.get_child_value(0).get_string()
        except Exception as error:  # noqa: BLE001
            self.response = -1
            self.results = {"error": str(error)}
            self.loop.quit()

    def _on_response(self, _conn, _sender, path, _iface, _signal, params):
        if self.handle is None and path.endswith(self.token):
            self.handle = path
        if self.handle is not None and path == self.handle:
            self.response = params.get_child_value(0).get_uint32()
            rv = params.get_child_value(1).unpack()
            self.results = rv
            self.loop.quit()

    def wait(self, timeout=20):
        deadline = time.time() + timeout
        while time.time() < deadline:
            if self.response is not None:
                return True
            time.sleep(0.05)
        return False

    def close(self):
        deadline = time.time() + 10
        while self.handle is None and time.time() < deadline:
            time.sleep(0.05)
        if self.handle:
            try:
                # Synchronous on purpose: the main thread polls with
                # time.sleep and never iterates the default main context
                # an async call would be dispatched from.
                self.bus.call_sync(
                    "org.freedesktop.portal.Desktop", self.handle,
                    "org.freedesktop.portal.Request", "Close",
                    None, GLib.VariantType("()"),
                    Gio.DBusCallFlags.NONE, 10000, None)
            except Exception:  # noqa: BLE001
                pass


def main():
    frontend = subprocess.Popen(
        [FRONTEND], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)
    # Wait for the frontend name.
    def name_owned(name):
        try:
            reply = bus.call_sync(
                "org.freedesktop.DBus", "/org/freedesktop/DBus",
                "org.freedesktop.DBus", "NameHasOwner",
                GLib.Variant("(s)", (name,)), GLib.VariantType("(b)"),
                Gio.DBusCallFlags.NONE, 3000, None)
            return reply.get_child_value(0).get_boolean()
        except Exception:  # noqa: BLE001
            return False

    deadline = time.time() + 15
    owned = False
    while time.time() < deadline:
        owned = name_owned("org.freedesktop.portal.Desktop")
        if owned:
            break
        time.sleep(0.1)
    kv("frontendOwned", owned)
    if not owned:
        frontend.terminate()
        print("##DONE##")
        return

    shell = FakeShell()
    target = os.path.join(FIXTURE, "hello.txt")

    # -- OpenFile through the frontend; the shell answers with one file.
    call = PortalCall(bus, "OpenFile", "Pick a file", {
        "multiple": GLib.Variant("b", False),
        "current_folder": GLib.Variant("ay", (FIXTURE + "\x00").encode()),
        "filters": GLib.Variant("a(sa(us))", [
            ("Text", [(0, "*.txt")]), ("Images", [(1, "image/*")])]),
        "current_filter": GLib.Variant("(sa(us))", ("Text", [(0, "*.txt")])),
        "choices": GLib.Variant("a(ssa(ss)s)", [
            ("encoding", "Encoding", [("utf8", "Unicode"), ("latin", "Western")], "latin")]),
    }, "open1")
    req = shell.wait_request(0)
    kv("backendGotOpen", req is not None and req.get("method") == "OpenFile")
    kv("backendSawFilter", bool(req) and len(req.get("filters", [])) == 2)
    if req:
        shell.send({
            "type": "result", "id": req["id"], "response": 0,
            "uris": [target], "pathKeys": [], "writable": True,
            "choices": {"encoding": "utf8"}, "currentFilterIndex": 0})
    kv("openResponded", call.wait())
    kv("openResponseCode", call.response)
    uris = (call.results or {}).get("uris") or []
    kv("openUris", ",".join(uris))
    kv("openChoices", str((call.results or {}).get("choices")))
    kv("openFilterName", str(((call.results or {}).get("current_filter") or [""])[0]))

    # -- Close forwarding: the app closes; the shell must be told.
    call2 = PortalCall(bus, "SaveFile", "Save it", {
        "current_name": GLib.Variant("s", "out.txt"),
        "current_folder": GLib.Variant("ay", (FIXTURE + "\x00").encode()),
    }, "save1")
    req2 = shell.wait_request(1)
    kv("backendGotSave", req2 is not None and req2.get("method") == "SaveFile")
    call2.close()
    cancel = shell.wait_cancel()
    kv("closeForwarded", cancel is not None and cancel.get("id") == (req2 or {}).get("id"))

    # -- Shell loss: disconnect mid-request; the caller must not hang.
    call3 = PortalCall(bus, "OpenFile", "Pick again", {}, "open2")
    req3 = shell.wait_request(2)
    kv("backendGotThird", req3 is not None)
    shell.close()
    kv("shellLossResponded", call3.wait(15))
    kv("shellLossResponseCode", call3.response)

    frontend.terminate()
    print("##DONE##", flush=True)


main()
