#!/usr/bin/env python3
"""Stand-in vb-core-clipboard for the offscreen overlay suite.

Speaks the shell stream protocol on <work>/run/clipboard.sock:
  - every line gets {"t":"ack","ok":true}
  - `sub ...`        -> a full sync of four rows
  - `copy ...`       -> a DELTA that adds rows 15/16 and resends none of
                        the old ones (the proxy must reuse them)
  - `probe 16`       -> a text preview tagged t1
  - `probe 16 t1`    -> {"same":true}
Every received line is appended to <work>/svc.log; <work>/svc.ready
appears once the socket listens.

argv[2] (optional) picks a failure mode instead of the stream:
  stale  - leave a socket node nobody listens on, then exit
  mute   - accept connections and never answer
  legacy - answer like the pre-stream service ({"ok":true}, no "t")
  noaccess - listen behind a socket node with mode 000
"""

import json
import os
import socket
import sys
import threading

WORK = sys.argv[1]
PATH = os.path.join(WORK, "run", "clipboard.sock")
LOG = open(os.path.join(WORK, "svc.log"), "a", buffering=1)
PNG = os.path.join(WORK, "preview.png")
EPOCH = "00000000cafef00d"

ROWS = [
    {"id": 11, "ts": 1700000003000, "type": "text", "mime": "text/plain", "pinned": True,
     "preview": "pinned needle"},
    {"id": 12, "ts": 1700000002000, "type": "text", "mime": "text/plain", "preview": "plain needle"},
    {"id": 13, "ts": 1700000001000, "type": "image", "mime": "image/png", "imageFile": PNG,
     "imageDataFile": PNG, "imageSha": "0123456789abcdef0123456789abcdef01234567",
     "fileSize": 68, "imageW": 1, "imageH": 1},
    {"id": 14, "ts": 1700000000500, "type": "secret", "mime": "text/plain"},
]
NEW = [
    {"id": 15, "ts": 1700000009000, "type": "text", "mime": "text/plain;charset=utf-8",
     "preview": "✓"},
    {"id": 16, "ts": 1700000008000, "type": "file", "mime": "text/uri-list",
     "filePaths": ["/x/notes.txt"], "preview": "/x/notes.txt", "fileSize": 12,
     "fileMeta": {"modified": 1700000000}},
]


def send(conn, obj):
    conn.sendall((json.dumps(obj, ensure_ascii=False) + "\n").encode())


def serve(conn):
    buf = b""
    while True:
        data = conn.recv(65536)
        if not data:
            return
        buf += data
        while b"\n" in buf:
            line, buf = buf.split(b"\n", 1)
            text = line.decode()
            LOG.write(text + "\n")
            send(conn, {"t": "ack", "ok": True})
            if text.startswith("sub "):
                send(conn, {"t": "sync", "epoch": EPOCH, "rev": 4, "full": True,
                            "order": [r["id"] for r in ROWS], "rows": ROWS})
            elif text.startswith("copy "):
                send(conn, {"t": "sync", "epoch": EPOCH, "rev": 5, "full": False,
                            "order": [11, 15, 16, 12, 13, 14], "rows": NEW})
            elif text == "probe 16":
                send(conn, {"t": "preview", "id": 16, "tag": "t1",
                            "data": {"kind": "textfile", "content": "notes body"}})
            elif text == "probe 16 t1":
                send(conn, {"t": "preview", "id": 16, "tag": "t1", "same": True})


def mute(conn):
    while conn.recv(65536):
        pass


def legacy(conn):
    buf = b""
    while True:
        data = conn.recv(65536)
        if not data:
            return
        buf += data
        while b"\n" in buf:
            _, buf = buf.split(b"\n", 1)
            conn.sendall(b'{"ok":true}\n')


def main():
    mode = sys.argv[2] if len(sys.argv) > 2 else "stream"
    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    srv.bind(PATH)
    os.chmod(PATH, 0o600)
    if mode == "stale":
        srv.close()  # the node stays; nobody listens behind it
        open(os.path.join(WORK, "svc.ready"), "w").close()
        return
    srv.listen(4)
    if mode == "noaccess":
        os.chmod(PATH, 0)
    open(os.path.join(WORK, "svc.ready"), "w").close()
    handler = {"mute": mute, "legacy": legacy}.get(mode, serve)
    while True:
        conn, _ = srv.accept()
        threading.Thread(target=handler, args=(conn,), daemon=True).start()


if __name__ == "__main__":
    main()
