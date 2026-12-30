"""Verify create, rename and delete patches over the public backend protocol."""

import base64
import json
import os
import subprocess
import sys
import tempfile


def path_key(path):
    return base64.urlsafe_b64encode(path).rstrip(b"=").decode("ascii")


def check(binary, directory):
    base = os.fsencode(directory)
    source = os.path.join(base, b"source-\xff")
    target = os.path.join(base, b"target-\xfe")
    with subprocess.Popen([binary, "--vb-backend"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          text=True) as backend:
        def receive():
            while True:
                message = json.loads(backend.stdout.readline())
                if message.get("event") == "devicesChanged":
                    continue
                return message

        def expect_patch(entries, removed):
            change = receive()
            assert change.get("event") == "changed", change
            assert change.get("path") == directory, change
            assert [row["pathKey"] for row in change["entries"]] == entries, change
            assert change["removed"] == removed, change

        try:
            assert receive()["event"] == "ready"
            backend.stdin.write(json.dumps({"id": 1, "cmd": "list", "path": directory}) + "\n")
            backend.stdin.flush()
            listed = receive()
            assert listed["id"] == 1 and listed["ok"], listed

            with open(source, "wb"):
                pass
            expect_patch([path_key(source)], [])
            os.rename(source, target)
            expect_patch([path_key(target)], [path_key(source)])
            os.unlink(target)
            expect_patch([], [path_key(target)])
        finally:
            backend.stdin.close()
            try:
                backend.wait(timeout=5)
            except subprocess.TimeoutExpired:
                backend.kill()


with tempfile.TemporaryDirectory(prefix="vb-fm-membership-") as directory:
    check(sys.argv[1], directory)
