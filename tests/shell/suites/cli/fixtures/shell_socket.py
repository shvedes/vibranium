#!/usr/bin/env python3
"""Fake shell.sock server for the vb-shell CLI suites.

The mode is read from a file before each request so one resident server can
answer every test case. Shell requests are delegated to the existing fake
`qs` fixture, which keeps the canned frames in one place; picker and log
requests are answered here because the socket pushes their final replies.
"""
import json
import os
import socket
import subprocess
import sys
import time
from pathlib import Path

SOCKET_PATH = sys.argv[1]
MODE_FILE = sys.argv[2]
LOG_FILE = sys.argv[3]
ROOT = sys.argv[4]
COUNTER_PATH_FILE = sys.argv[5] if len(sys.argv) > 5 else ""
QS_FIXTURE = Path(__file__).with_name("qs")
NO_QUICKSHELL = "couldn't find Quickshell PID. Is Quickshell running?"


def mode():
    try:
        return Path(MODE_FILE).read_text(encoding="utf-8").strip() or "ok"
    except OSError:
        return "ok"


def bump_counter():
    if not COUNTER_PATH_FILE:
        return 0
    try:
        path = Path(COUNTER_PATH_FILE).read_text(encoding="utf-8").strip()
    except OSError:
        return 0
    if not path:
        return 0
    n = 0
    try:
        n = int(Path(path).read_text(encoding="utf-8").strip() or "0")
    except (OSError, ValueError):
        n = 0
    try:
        Path(path).write_text(str(n + 1), encoding="utf-8")
    except OSError:
        pass
    return n + 1


def log_request(kind, request, socket_path):
    if not LOG_FILE:
        return
    if request.get("argv", [None])[0] == "log":
        argv = ["-p", ROOT, "ipc", "call", "log", request["argv"][1]]
    else:
        raw = "v1:" + json.dumps(request, ensure_ascii=True, separators=(",", ":"))
        argv = ["-p", ROOT, "ipc", "call", "shell", kind, raw]
    with open(LOG_FILE, "a", encoding="utf-8") as fh:
        fh.write(json.dumps({"argv": argv, "badenv": [], "socket": socket_path},
                            ensure_ascii=True, separators=(",", ":")) + "\n")


def frame(reply_id, body):
    out = {"id": reply_id}
    out.update(body)
    return "v1:" + json.dumps(out, ensure_ascii=True, separators=(",", ":"))


def error(reply_id, code, message=None):
    return frame(reply_id, {"v": 1, "ok": False,
                            "error": {"code": code, "message": message or code}})


def ok(reply_id, data, fmt=None):
    return frame(reply_id, {"v": 1, "ok": True, "data": data,
                            "format": fmt or {"kind": "text"}})


def page(reply_id, items, meta=None, cursor=None):
    payload = {"items": items}
    if meta is not None:
        payload["meta"] = meta
    body = {"v": 1, "ok": True, "data": payload}
    if cursor:
        body["next"] = {"cursor": cursor}
    return frame(reply_id, body)


def send_line(conn, line):
    conn.sendall((line + "\n").encode("utf-8"))


def read_line(conn, buffer):
    while b"\n" not in buffer:
        chunk = conn.recv(65536)
        if not chunk:
            return None, buffer
        buffer += chunk
    raw, buffer = buffer.split(b"\n", 1)
    return raw.decode("utf-8", "strict").rstrip("\r"), buffer


def log_reply(reply_id, verb, current_mode):
    if current_mode == "malformed":
        return "not-a-frame"
    if current_mode == "no-instance":
        return error(reply_id, "unavailable", NO_QUICKSHELL)
    if verb == "help":
        meta = {
            "path": ["log"], "usage": "vb-shell log",
            "summary": "Read the shell diagnostic log",
            "arguments": [], "options": [], "commands": [], "output": None,
            "notes": ["a scope is derived from the file the call was written in."],
            "examples": []
        }
        return page(reply_id, [], meta)
    if verb == "ping":
        return ok(reply_id, "pong", {"kind": "text"})
    return ok(reply_id, {"level": "info", "scopes": []}, {"kind": "record"})


def picker_reply(reply_id, request, current_mode):
    argv = request.get("argv") or []
    bump_counter()
    if current_mode == "tools-stop":
        return [frame(reply_id, {"v": 1, "ok": True})]
    if current_mode == "tools-picker-cancel":
        return ["{\"id\":%d,\"progress\":{\"state\":\"pending\"}}" % reply_id,
                error(reply_id, "cancelled", "the selection was discarded")]
    if current_mode == "tools-picker-window":
        return ["{\"id\":%d,\"progress\":{\"state\":\"pending\"}}" % reply_id,
                ok(reply_id, {"x": 10, "y": 20, "w": 300, "h": 200,
                              "address": "0x1234abcd"}, {"kind": "record"})]
    if current_mode == "tools-picker-output":
        chosen = "eDP-1"
        outputs_text = ""
        for i, word in enumerate(argv):
            if word.startswith("--outputs="):
                outputs_text = word[len("--outputs="):]
            elif word == "--outputs" and i + 1 < len(argv):
                outputs_text = argv[i + 1]
        try:
            entries = json.loads(outputs_text) if outputs_text else []
        except ValueError:
            entries = []
        names = [e.get("name") for e in entries if isinstance(e, dict) and e.get("name")]
        if names:
            chosen = "eDP-1" if "eDP-1" in names else names[0]
        return [ok(reply_id, {"name": chosen}, {"kind": "record"})]
    return ["{\"id\":%d,\"progress\":{\"state\":\"pending\"}}" % reply_id,
            ok(reply_id, {"x": 12, "y": 34, "w": 640, "h": 480}, {"kind": "record"})]


def delegate(reply_id, kind, request, current_mode):
    env = os.environ.copy()
    env["FAKE_QS_MODE"] = current_mode
    env["FAKE_QS_LOG"] = ""
    raw = "v1:" + json.dumps(request, ensure_ascii=True, separators=(",", ":"))
    verb = "invoke" if kind == "invoke" else "describe"
    proc = subprocess.run(
        [sys.executable, "-B", str(QS_FIXTURE), "-p", ROOT, "ipc", "call",
         "shell", verb, raw],
        env=env, capture_output=True, text=True, timeout=10, check=False)
    lines = [line for line in proc.stdout.splitlines() if line.strip()]
    if not lines:
        return error(reply_id, "internal", "fake transport failed")
    line = lines[-1]
    if not line.startswith("v1:"):
        return line
    try:
        body = json.loads(line[3:])
    except ValueError:
        return line
    return frame(reply_id, body)


def handle(conn, socket_path, counts):
    buffer = b""
    line, buffer = read_line(conn, buffer)
    if line is None:
        return
    try:
        hello = json.loads(line)
    except ValueError:
        return
    if not isinstance(hello, dict) or hello.get("hello") != 1:
        return
    send_line(conn, json.dumps({"hello": 1, "shell": "fake-shell"},
                               ensure_ascii=True, separators=(",", ":")))
    while True:
        line, buffer = read_line(conn, buffer)
        if line is None:
            return
        if not line.startswith("v1:"):
            return
        try:
            decoded = json.loads(line[3:])
        except ValueError:
            return
        if not isinstance(decoded, dict):
            return
        reply_id = decoded.get("id")
        request = {k: v for k, v in decoded.items() if k != "id"}
        kind = "invoke" if request.get("kind") == "call" else "describe"
        current_mode = mode()
        log_request(kind, request, socket_path)
        argv = request.get("argv") or []
        if argv[:1] == ["log"]:
            send_line(conn, log_reply(reply_id, argv[1] if len(argv) > 1 else "", current_mode))
            continue
        if current_mode in ("timeout",):
            time.sleep(4)
            return
        if current_mode in ("no-instance", "unavailable"):
            message = NO_QUICKSHELL if current_mode == "no-instance" else "unavailable"
            send_line(conn, error(reply_id, "unavailable", message))
            continue
        if current_mode in ("malformed", "sentinel"):
            send_line(conn, "not-a-frame")
            continue
        if current_mode == "invalid-utf8":
            conn.sendall(("v1:{\"id\":%d,\"v\":1,\"ok\":true,\"data\":\"\xff\"}\n"
                          % reply_id).encode("latin-1"))
            continue
        if current_mode in ("tools-picker", "tools-picker-cancel",
                            "tools-picker-window", "tools-picker-output",
                            "tools-stop"):
            for reply in picker_reply(reply_id, request, current_mode):
                send_line(conn, reply)
            continue
        if current_mode in ("time-lookup", "time-lookup-pending"):
            if current_mode == "time-lookup-pending":
                send_line(conn, ok(reply_id, {"state": "accepted",
                                              "timezone": "Europe/Moscow"},
                                   {"kind": "record"}))
                continue
            n = bump_counter()
            if n == 0:
                key = "time-lookup"
                counts[key] = counts.get(key, 0) + 1
                n = counts[key]
            if n == 1:
                send_line(conn, ok(reply_id, {"state": "accepted",
                                              "timezone": "Europe/Moscow"},
                                   {"kind": "record"}))
            else:
                send_line(conn, ok(reply_id, {"city": "Moscow",
                                              "timezone": "Europe/Moscow",
                                              "time": "00:49",
                                              "date": "Thu 26 Nov",
                                              "code": "MSK"}, {"kind": "record"}))
            continue
        send_line(conn, delegate(reply_id, kind, request, current_mode))


def main():
    try:
        os.unlink(SOCKET_PATH)
    except FileNotFoundError:
        pass
    server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    server.bind(SOCKET_PATH)
    server.listen(8)
    counts = {}
    try:
        while True:
            conn, _ = server.accept()
            try:
                handle(conn, SOCKET_PATH, counts)
            except (BrokenPipeError, ConnectionResetError, OSError):
                pass
            finally:
                conn.close()
    finally:
        server.close()
        try:
            os.unlink(SOCKET_PATH)
        except FileNotFoundError:
            pass


if __name__ == "__main__":
    main()
