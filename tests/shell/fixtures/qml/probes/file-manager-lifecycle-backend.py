#!/usr/bin/env python3
"""Hold mutation replies until the File Manager lifecycle probe releases them."""

import json
import os
import sys


OPERATIONS = {
    name: True for name in (
        "copy", "move", "delete", "trash", "restoreTrash", "emptyTrash",
        "archiveCompress", "archiveExtract", "archiveResolve",
    )
}
OPERATIONS.update(dict.fromkeys(("mkdir", "newFile", "rename", "mount", "unmount", "unlock"), False))


def send(**message):
    print(json.dumps(message), flush=True)


pending = {}
cancelled = set()
send(event="ready", protocol=1, pid=os.getpid(), thumbnailWorkers=1, operations=OPERATIONS,
     batchCancel=True)
for line in sys.stdin:
    request = json.loads(line)
    command = request["cmd"]
    identifier = request["id"]
    target = request.get("target")
    result = {}
    if command in OPERATIONS:
        pending[identifier] = command
        continue
    if command == "cancel":
        targets = request.get("targets", [target])
        allowed = [op for op in targets if op in pending and OPERATIONS[pending[op]]]
        cancelled.update(allowed)
        result = {"cancelledTargets": allowed} if "targets" in request else {"cancelled": bool(allowed)}
    elif command == "releaseMutation":
        assert target in pending
        assert (target in cancelled) == request.get("expectedCancelled", False)
        del pending[target]
        if target in cancelled:
            cancelled.remove(target)
            send(id=target, ok=False, error={"code": "cancelled"})
        else:
            send(id=target, ok=True, result={"summary": {"files": 1}})
    elif command == "runMutation":
        assert target in pending
        send(id=target, event="progress", phase="running", done=3, total=9,
             filesDone=0, filesTotal=1)
    elif command == "shutdown":
        assert not pending, pending
        send(id=identifier, ok=True)
        break
    elif command == "list":
        result = {"path": request.get("path"), "entries": [], "writable": True}
    elif command == "printStatus":
        result = {
            "available": True, "compiled": True, "library": True,
            "server": True, "defaultPrinter": "P1", "error": "",
            "printers": [{
                "name": "P1", "displayName": "P1", "accepting": True,
                "default": True, "state": "idle",
                "formats": ["application/pdf", "text/plain"],
            }],
            "mimeTypes": [], "printable": False, "printAs": False,
            "unsupported": [], "unsupportedForDefault": [],
        }
    send(id=identifier, ok=True, result=result)
