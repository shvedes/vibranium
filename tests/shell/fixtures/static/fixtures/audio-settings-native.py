#!/usr/bin/env python3
"""Drive vb-app-audio-settings over its JSON-lines protocol with isolated state.

No PipeWire daemon is required (or contacted): the runtime dir is empty, so
the graph reports unavailable while every equalizer/persistence command is
exercised against a temporary config tree. This pins the protocol contract
the QML client depends on: handshake, eqGet/eqUpdate round-trip, preset
save/list/load/export/import/delete, malformed input, unknown commands and
a clean shutdown. Graph behaviour against a real daemon is covered by the
isolated manual verification recorded in module documentation, not here.
"""

import fcntl
import json
import os
import subprocess
import sys
import tempfile
import threading
import time

BIN = sys.argv[1]


def main():
    tmp = tempfile.mkdtemp(prefix="vb-app-audio-settings-test-")
    runtime = os.path.join(tmp, "runtime")
    state = os.path.join(tmp, "config", "vibranium", "equalizer")
    os.makedirs(runtime)
    env = dict(os.environ)
    env["XDG_RUNTIME_DIR"] = runtime
    env["XDG_CONFIG_HOME"] = os.path.join(tmp, "config")
    env.pop("DBUS_SESSION_BUS_ADDRESS", None)
    env["DBUS_SESSION_BUS_ADDRESS"] = "unix:path=" + os.path.join(runtime, "bus")

    proc = subprocess.Popen(
        [BIN, "--vb-backend", "--state-dir", state, "--runtime-dir", os.path.join(runtime, "vibranium")],
        env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
        stderr=subprocess.PIPE, text=True, bufsize=1,
    )
    lines = []

    def reader():
        for line in proc.stdout:
            lines.append(line.strip())

    threading.Thread(target=reader, daemon=True).start()

    def send_raw(text):
        proc.stdin.write(text + "\n")
        proc.stdin.flush()

    def send(obj):
        send_raw(json.dumps(obj))

    def wait_for(pred, timeout=10):
        end = time.time() + timeout
        while time.time() < end:
            for line in list(lines):
                try:
                    msg = json.loads(line)
                except Exception:
                    continue
                result = pred(msg)
                if result:
                    return result
            time.sleep(0.05)
        return None

    failures = []

    def check(name, cond):
        print(("PASS " if cond else "FAIL ") + name)
        if not cond:
            failures.append(name)

    def reply(id_):
        return wait_for(lambda m: m if m.get("id") == id_ else None)

    ready = wait_for(lambda m: m if m.get("event") == "ready" else None)
    check("ready handshake is protocol 1", ready is not None and ready.get("protocol") == 1)

    send({"id": 1, "cmd": "ping"})
    r = reply(1)
    check("ping answers pong", r is not None and r.get("ok") is True
          and r["result"].get("pong") is True)

    send({"id": 2, "cmd": "no-such-command"})
    r = reply(2)
    check("unknown command is refused by name", r is not None and r.get("ok") is False
          and r["error"]["code"] == "unknown-command")

    send_raw("this is not json")
    err = wait_for(lambda m: m if m.get("event") == "error" else None)
    check("malformed line gets an error event", err is not None)

    send({"id": 3, "cmd": "eqGet"})
    r = reply(3)
    check("eqGet starts flat with no output",
          r is not None and r.get("ok") is True
          and r["result"]["desired"]["bands"] == [0] * 32
          and r["result"]["desired"]["output"] == "")

    bands = [0.0] * 32
    bands[4] = 3.5
    send({"id": 4, "cmd": "eqUpdate", "bands": bands, "limiter": -3.0, "preamp": 1.5})
    r = reply(4)
    check("eqUpdate echoes the normalized curve",
          r is not None and r.get("ok") is True
          and r["result"]["desired"]["bands"][4] == 3.5
          and r["result"]["desired"]["limiter"] == -3.0
          and r["result"]["desired"]["preamp"] == 1.5)

    send({"id": 5, "cmd": "eqPresetSave", "name": "Test Curve"})
    r = reply(5)
    check("preset save reports its entry",
          r is not None and r.get("ok") is True
          and r["result"]["entry"]["name"] == "Test Curve"
          and r["result"]["entry"]["valid"] is True)
    check("preset file was written", os.path.exists(os.path.join(state, "Test Curve.json")))

    send({"id": 6, "cmd": "eqPresetList"})
    r = reply(6)
    names = [p["name"] for p in r["result"]["presets"]] if r and r.get("ok") else []
    check("preset list contains the saved curve", names == ["Test Curve"])

    send({"id": 7, "cmd": "eqUpdate", "bands": [0.0] * 32})
    reply(7)
    send({"id": 8, "cmd": "eqPresetLoad", "name": "Test Curve"})
    r = reply(8)
    check("preset load restores the saved band",
          r is not None and r.get("ok") is True
          and r["result"]["desired"]["bands"][4] == 3.5)

    send({"id": 9, "cmd": "eqPresetExport", "name": "Test Curve"})
    r = reply(9)
    exported = json.loads(r["result"]["text"]) if r and r.get("ok") else {}
    check("preset export is a version-1 document",
          exported.get("version") == 1 and exported.get("bands", [0] * 32)[4] == 3.5)

    send({"id": 10, "cmd": "eqPresetImport", "name": "Bad", "text": "{\"version\":9}"})
    r = reply(10)
    check("preset import refuses an unsupported version",
          r is not None and r.get("ok") is False and r["error"]["code"] == "invalid-preset")

    send({"id": 11, "cmd": "eqPresetSave", "name": "../evil"})
    r = reply(11)
    check("preset save refuses a path name",
          r is not None and r.get("ok") is False and r["error"]["code"] == "invalid-argument")

    send({"id": 12, "cmd": "eqPresetDelete", "name": "Test Curve"})
    r = reply(12)
    check("preset delete removes the file",
          r is not None and r.get("ok") is True
          and not os.path.exists(os.path.join(state, "Test Curve.json")))

    send({"id": 13, "cmd": "snapshot"})
    r = reply(13)
    check("snapshot without a daemon is an honest unavailable",
          r is not None and r.get("ok") is False and r["error"]["code"] == "unavailable")

    check("state document persisted flat-after-delete curve",
          os.path.exists(os.path.join(state, ".state.json")))

    send({"id": 99, "cmd": "shutdown"})
    r = reply(99)
    check("shutdown is answered", r is not None and r.get("ok") is True)
    proc.stdin.close()
    try:
        proc.wait(timeout=10)
    except Exception:
        proc.kill()
        failures.append("backend did not exit")
    check("backend exits cleanly", proc.returncode == 0)

    # Lock contention: with another process holding .writer.lock the stdio
    # backend is EQ client-only. It refuses EQ mutations as read-only, still
    # answers graph/ping commands and leaves the state document unchanged.
    state_path = os.path.join(state, ".state.json")
    before_lock = open(state_path, "rb").read() if os.path.exists(state_path) else b""
    lock_handle = open(os.path.join(state, ".writer.lock"), "a+", encoding="utf-8")
    fcntl.flock(lock_handle.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
    proc2 = subprocess.Popen(
        [BIN, "--vb-backend", "--state-dir", state, "--runtime-dir", os.path.join(runtime, "vibranium")],
        env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
        stderr=subprocess.PIPE, text=True, bufsize=1,
    )
    lines2 = []

    def reader2():
        for line in proc2.stdout:
            lines2.append(line.strip())

    threading.Thread(target=reader2, daemon=True).start()

    def wait2(pred, timeout=10):
        end = time.time() + timeout
        while time.time() < end:
            for line in list(lines2):
                try:
                    msg = json.loads(line)
                except Exception:
                    continue
                result = pred(msg)
                if result:
                    return result
            time.sleep(0.05)
        return None

    def send2(obj):
        proc2.stdin.write(json.dumps(obj) + "\n")
        proc2.stdin.flush()

    ready2 = wait2(lambda m: m if m.get("event") == "ready" else None)
    check("lockless stdio backend starts", ready2 is not None and ready2.get("protocol") == 1)
    send2({"id": 1, "cmd": "eqUpdate", "bands": [0.0] * 32, "preamp": -2.0})
    r = wait2(lambda m: m if m.get("id") == 1 else None)
    check("lockless stdio backend refuses EQ mutations as read-only",
          r is not None and r.get("ok") is False and r["error"]["code"] == "read-only")
    send2({"id": 2, "cmd": "ping"})
    r = wait2(lambda m: m if m.get("id") == 2 else None)
    check("lockless stdio backend still answers ping",
          r is not None and r.get("ok") is True and r["result"].get("pong") is True)
    send2({"id": 3, "cmd": "shutdown"})
    r = wait2(lambda m: m if m.get("id") == 3 else None)
    check("lockless stdio backend shuts down", r is not None and r.get("ok") is True)
    proc2.stdin.close()
    try:
        proc2.wait(timeout=10)
    except Exception:
        proc2.kill()
        failures.append("lockless backend did not exit")
    check("lockless stdio backend exits cleanly", proc2.returncode == 0)
    after_lock = open(state_path, "rb").read() if os.path.exists(state_path) else b""
    check("lockless stdio backend leaves state unchanged", after_lock == before_lock)
    lock_handle.close()

    if failures:
        print("FAILURES:", failures)
        print("backend stderr:", proc.stderr.read()[-2000:])
        return 1
    print("audio-settings protocol fixture passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
