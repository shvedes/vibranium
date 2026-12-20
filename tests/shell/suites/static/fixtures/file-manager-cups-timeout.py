#!/usr/bin/env python3
"""A non-responsive CUPS endpoint must not block the backend.

The mock server accepts a connection and never answers. `printStatus` has to
reach a terminal `timeout` within five seconds, browsing must stay responsive
meanwhile, and SIGTERM must not wait for the print lane. The service runs
libcups in process on the Print lane; there is no worker child to reap.
"""

import json
import os
import select
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time


class SilentCups(threading.Thread):
    def __init__(self):
        super().__init__(daemon=True)
        self.sock = socket.socket()
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(8)
        self.port = self.sock.getsockname()[1]
        self.accepted = 0

    def run(self):
        while True:
            try:
                connection, _ = self.sock.accept()
            except OSError:
                return
            self.accepted += 1
            threading.Thread(target=self._hold, args=(connection,), daemon=True).start()

    def _hold(self, connection):
        try:
            connection.recv(65536)
            time.sleep(600)
        except OSError:
            pass


def child_processes(pid):
    try:
        with open(f"/proc/{pid}/task/{pid}/children") as handle:
            return [value for value in handle.read().split() if value]
    except OSError:
        return []


def main():
    binary = sys.argv[1]
    root = tempfile.mkdtemp(prefix="vb-cups.")
    env = dict(os.environ)
    env.update({
        "HOME": os.path.join(root, "home"),
        "XDG_DATA_HOME": os.path.join(root, "data"),
        "XDG_CACHE_HOME": os.path.join(root, "cache"),
        "VIBRANIUM_CACHE": os.path.join(root, "thumbnails"),
        "VIBRANIUM_RUNTIME": os.path.join(root, "run"),
    })
    for key in ("HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME", "VIBRANIUM_CACHE", "VIBRANIUM_RUNTIME"):
        os.makedirs(env[key], exist_ok=True)
    server = SilentCups()
    server.start()
    env["CUPS_SERVER"] = f"127.0.0.1:{server.port}"
    proc = subprocess.Popen([binary, "--vb-backend"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env)

    def read_until(ident, limit):
        deadline = time.monotonic() + limit
        buffer = b""
        while time.monotonic() < deadline:
            ready, _, _ = select.select([proc.stdout], [], [],
                                        max(0.0, deadline - time.monotonic()))
            if not ready:
                return None
            chunk = os.read(proc.stdout.fileno(), 65536)
            if not chunk:
                return None
            buffer += chunk
            while b"\n" in buffer:
                line, buffer = buffer.split(b"\n", 1)
                try:
                    reply = json.loads(line)
                except ValueError:
                    continue
                if reply.get("id") == ident and "event" not in reply:
                    return reply
        return None

    try:
        assert json.loads(proc.stdout.readline()).get("event") == "ready"
        request = {"id": "status", "cmd": "printStatus", "interactive": True}
        proc.stdin.write((json.dumps(request) + "\n").encode())
        proc.stdin.flush()
        time.sleep(0.2)
        started = time.monotonic()
        browse = {"id": "browse", "cmd": "list", "path": root, "interactive": True}
        proc.stdin.write((json.dumps(browse) + "\n").encode())
        proc.stdin.flush()
        listing = read_until("browse", 10)
        assert listing is not None and listing["ok"], listing
        assert (time.monotonic() - started) < 1.0, "browsing waited for the Print lane"

        status = read_until("status", 6)
        assert status is not None, "printStatus never reached a terminal reply"
        elapsed = time.monotonic() - started
        assert not status["ok"], status
        assert status["error"]["code"] == "timeout", status
        assert elapsed < 5.0, elapsed
        assert server.accepted > 0, "the mock endpoint was never contacted"
        assert not child_processes(proc.pid), "the timeout left a child process behind"

        started = time.monotonic()
        proc.send_signal(signal.SIGTERM)
        assert proc.wait(timeout=2.0) == 0, "SIGTERM did not terminate the backend"
        assert (time.monotonic() - started) < 2.0
        assert not child_processes(proc.pid), "a child process outlived the backend"
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=10)
        shutil.rmtree(root, ignore_errors=True)


if __name__ == "__main__":
    main()
