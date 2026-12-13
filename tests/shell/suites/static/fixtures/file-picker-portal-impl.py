#!/usr/bin/env python3
"""Impl-level lifecycle tests for vb-file-picker-portal: delayed shell
handshake, queued-request cancellation, URI encoding (spaces, percent,
reserved chars, non-UTF-8 via pathKey) and backend termination. Spawns
the backend directly; the suite wraps us in dbus-run-session. The
frontend-level protocol is covered by file-picker-portal.py."""

import base64
import json
import os
import socket
import subprocess
import threading
import time

import gi

gi.require_version("Gio", "2.0")
from gi.repository import Gio, GLib

BIN = os.environ["VB_PICKER_PORTAL_BIN"]
SOCK = os.environ["VB_FILE_PICKER_PORTAL_SOCKET"]
FIXTURE = os.environ["VB_PICKER_FIXTURE"]
BUS_NAME = "org.freedesktop.impl.portal.desktop.vibranium"
OBJ = "/org/freedesktop/portal/desktop"


def kv(key, value):
    print(f"##KV## {key}={value}", flush=True)


class FakeShell:
    def __init__(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        deadline = time.time() + 15
        while True:
            try:
                self.sock.connect(SOCK)
                break
            except (FileNotFoundError, ConnectionRefusedError):
                if time.time() > deadline:
                    raise
                time.sleep(0.05)
        self.buf = b""
        self.requests = []
        self.cancels = []
        self.lock = threading.Lock()
        threading.Thread(target=self._run, daemon=True).start()

    def hello(self):
        self.send({"type": "hello", "protocol": 1})

    def send(self, obj):
        self.sock.sendall((json.dumps(obj) + "\n").encode())

    def _run(self):
        self.sock.settimeout(60)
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

    def request_count(self):
        with self.lock:
            return len(self.requests)


class ImplCall(threading.Thread):
    def __init__(self, bus, method, handle, options=None):
        super().__init__(daemon=True)
        self.bus = bus
        self.method = method
        self.handle = handle
        self.options = options or {}
        self.result = None
        self.error = None

    def run(self):
        params = GLib.Variant("(osssa{sv})", (self.handle, "org.example.Test", "", "Title", self.options))
        try:
            reply = self.bus.call_sync(
                BUS_NAME, OBJ, "org.freedesktop.impl.portal.FileChooser",
                self.method, params, GLib.VariantType("(ua{sv})"),
                Gio.DBusCallFlags.NONE, 30000, None)
            self.result = reply.unpack()
        except Exception as error:  # noqa: BLE001
            self.error = str(error)


def spawn_backend():
    env = dict(os.environ, VB_FILE_PICKER_PORTAL_IDLE_MS=os.environ.get("VB_PICKER_IDLE_MS", "0"))
    return subprocess.Popen([BIN], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def main():
    proc = spawn_backend()
    bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)

    # S1: request before the shell connects; the 20s handshake wait must
    # bridge the gap and present once the shell says hello.
    call_a = ImplCall(bus, "OpenFile", "/org/freedesktop/portal/desktop/request/s/a1")
    call_a.start()
    time.sleep(0.8)
    shell = FakeShell()
    shell.hello()
    req_a = shell.wait_request(0)
    kv("delayedShellPresented", req_a is not None)
    if req_a:
        shell.send({"type": "result", "id": req_a["id"], "response": 1})
    call_a.join(15)
    kv("delayedShellCompleted", call_a.result == (1, {}))

    # S2: queued cancellation. B waits behind C; closing B completes it
    # locally without ever presenting it to the shell.
    call_c = ImplCall(bus, "OpenFile", "/org/freedesktop/portal/desktop/request/s/c1")
    call_c.start()
    req_c = shell.wait_request(1)
    kv("secondPresented", req_c is not None)
    call_b = ImplCall(bus, "OpenFile", "/org/freedesktop/portal/desktop/request/s/b1")
    call_b.start()
    time.sleep(0.4)
    kv("queuedNotPresented", shell.request_count() == 2)
    bus.call_sync(
        BUS_NAME, "/org/freedesktop/portal/desktop/request/s/b1",
        "org.freedesktop.impl.portal.Request", "Close",
        None, GLib.VariantType("()"), Gio.DBusCallFlags.NONE, 5000, None)
    call_b.join(10)
    kv("queuedCancelCompleted", call_b.result == (2, {}))
    kv("queuedCancelNotPresented", shell.request_count() == 2)
    if req_c:
        shell.send({"type": "result", "id": req_c["id"], "response": 1})
    call_c.join(10)
    kv("presentedCompletedAfterQueuedCancel", call_c.result == (1, {}))

    # S3: URI encoding for reserved characters and non-UTF-8 names.
    def roundtrip(handle, reply_payload):
        idx = shell.request_count()
        call = ImplCall(bus, "OpenFile", handle)
        call.start()
        req = shell.wait_request(idx, timeout=10)
        if req:
            payload = dict(reply_payload)
            payload["type"] = "result"
            payload["id"] = req["id"]
            shell.send(payload)
        call.join(15)
        return call.result

    reserved = os.path.join(FIXTURE, "a b%c#.txt")
    result = roundtrip(
        "/org/freedesktop/portal/desktop/request/s/e1",
        {"response": 0, "uris": [reserved], "pathKeys": []})
    uris = (result or (None, {}))[1].get("uris", []) if result else []
    kv("reservedUri", uris[0] if uris else "")

    raw_name = os.fsencode(FIXTURE) + b"/bad\xffname.txt"
    key = base64.urlsafe_b64encode(raw_name).rstrip(b"=").decode()
    result = roundtrip(
        "/org/freedesktop/portal/desktop/request/s/e2",
        {"response": 0, "uris": [os.fsdecode(raw_name)], "pathKeys": [key]})
    uris = (result or (None, {}))[1].get("uris", []) if result else []
    kv("nonUtf8Uri", uris[0] if uris else "")

    # S4b: malformed caller input (interior NUL in current_folder) is
    # rejected deterministically and never reaches the shell.
    before = shell.request_count()
    bad = ImplCall(bus, "OpenFile", "/org/freedesktop/portal/desktop/request/s/bad1",
                   {"current_folder": GLib.Variant("ay", b"/tmp/bad\x00junk\x00")})
    bad.start()
    bad.join(10)
    kv("malformedRejected", bad.result == (2, {}))
    kv("malformedNeverPresented", shell.request_count() == before)

    # S4c: a broken symlink is a selectable leaf and round-trips.
    broken = roundtrip(
        "/org/freedesktop/portal/desktop/request/s/e3",
        {"response": 0, "uris": [os.path.join(FIXTURE, "broken-link")], "pathKeys": []})
    kv("brokenLinkAccepted", bool(broken) and broken[0] == 0
       and broken[1].get("uris", [""])[0].endswith("broken-link"))

    # S7: shell reconnects within the handshake budget: the presented
    # request is re-presented to the new connection, not completed.
    idx = shell.request_count()
    call_r = ImplCall(bus, "OpenFile", "/org/freedesktop/portal/desktop/request/s/r1")
    call_r.start()
    req_r = shell.wait_request(idx)
    kv("reconnectPresented", req_r is not None)
    shell.sock.shutdown(socket.SHUT_RDWR)
    shell.sock.close()
    time.sleep(0.4)
    shell = FakeShell()
    shell.hello()
    idx2 = shell.request_count()
    req_r2 = shell.wait_request(0)
    kv("reconnectRePresented", req_r2 is not None and req_r2.get("id") == req_r.get("id"))
    kv("reconnectNotCompletedEarly", call_r.result is None and call_r.error is None)
    if req_r2:
        shell.send({"type": "result", "id": req_r2["id"], "response": 1})
    call_r.join(10)
    kv("reconnectCompletes", call_r.result == (1, {}))

    # S8: a competing hello must not displace the registered shell or
    # complete its presented request.
    idx = shell.request_count()
    call_f = ImplCall(bus, "OpenFile", "/org/freedesktop/portal/desktop/request/s/f1")
    call_f.start()
    req_f = shell.wait_request(idx)
    kv("ownerPresented", req_f is not None)
    rival = FakeShell()
    rival.hello()
    time.sleep(0.6)
    kv("rivalGotNothing", rival.request_count() == 0)
    kv("ownerKeptRequest", call_f.result is None and call_f.error is None)
    if req_f:
        shell.send({"type": "result", "id": req_f["id"], "response": 1})
    call_f.join(10)
    kv("ownerCompletesNormally", call_f.result == (1, {}))
    rival.sock.shutdown(socket.SHUT_RDWR)
    rival.sock.close()

    # S5: idle boundary. A presented request must survive past the idle
    # timeout untouched; with the shell connected the service stays
    # resident; once the shell goes away it exits on its own.
    idx = shell.request_count()
    call_e = ImplCall(bus, "OpenFile", "/org/freedesktop/portal/desktop/request/s/e5")
    call_e.start()
    req_e = shell.wait_request(idx)
    kv("idlePresented", req_e is not None)
    time.sleep(2.2)
    kv("idleKeptAliveWhilePresented", proc.poll() is None)
    kv("idleKeptAliveWhilePresentedDetail", proc.poll())
    kv("idleDidNotCompleteEarly", call_e.result is None and call_e.error is None)
    if req_e:
        shell.send({"type": "result", "id": req_e["id"], "response": 1})
    call_e.join(10)
    kv("idleRequestStillCompletes", call_e.result == (1, {}))
    time.sleep(1.2)
    kv("idleResidentWhileShellConnected", proc.poll() is None)
    kv("idleResidentWhileShellConnectedDetail", proc.poll())
    shell.sock.shutdown(socket.SHUT_RDWR)
    shell.sock.close()
    exited = proc.wait(timeout=6) is not None
    kv("idleExitsAfterShellLoss", exited)

    # S6: a fresh service with no shell and no requests exits by itself.
    proc2 = spawn_backend()
    try:
        proc2.wait(timeout=6)
        kv("idleExitsUntouched", True)
    except subprocess.TimeoutExpired:
        kv("idleExitsUntouched", False)
        proc2.terminate()

    # S4: backend termination mid-request surfaces as a prompt call
    # error, never a hang.
    proc = spawn_backend()
    shell = FakeShell()
    shell.hello()
    idx = shell.request_count()
    call_d = ImplCall(bus, "OpenFile", "/org/freedesktop/portal/desktop/request/s/d1")
    call_d.start()
    req_d = shell.wait_request(idx)
    kv("killPresented", req_d is not None)
    proc.terminate()
    call_d.join(15)
    # SIGTERM runs our teardown fail-all, so the caller sees either a
    # clean (2, {}) reply or a transport error - both are terminal and
    # prompt, unlike a hang.
    kv("killSurfacedError", call_d.result == (2, {}) or call_d.error is not None)
    kv("killSurfacedDetail", f"result={call_d.result!r} error={call_d.error!r} poll={proc.poll()}")
    kv("killDidNotHang", not call_d.is_alive())

    print("##DONE##", flush=True)


main()
