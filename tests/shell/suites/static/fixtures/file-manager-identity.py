#!/usr/bin/env python3
"""Lossless local identity and bounded listing continuation.

Linux names are arbitrary bytes. Two names that render identically (`a\\xff.bin`
and `a\\xef\\xbf\\xbd.bin`) must stay distinct, and a mutation must address the
entry the user selected by its key rather than by its display text.
"""

import base64
import json
import os
import queue
import shutil
import subprocess
import sys
import tempfile
import threading


def decode_key(key):
    return base64.urlsafe_b64decode(key + "=" * (-len(key) % 4))


class Backend:
    def __init__(self, binary, env):
        self.proc = subprocess.Popen([binary, "--vb-backend"], stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE, env=env)
        self.queue = queue.Queue()
        threading.Thread(target=self._read, daemon=True).start()
        first = self.queue.get(timeout=10)
        assert first.get("event") == "ready", first
        self.next_id = 1

    def _read(self):
        for line in self.proc.stdout:
            try:
                self.queue.put(json.loads(line))
            except ValueError:
                pass

    def request(self, command, **args):
        ident = self.next_id
        self.next_id += 1
        message = dict(args, id=ident, cmd=command)
        self.proc.stdin.write((json.dumps(message) + "\n").encode())
        self.proc.stdin.flush()
        while True:
            reply = self.queue.get(timeout=60)
            if reply.get("id") == ident and "event" not in reply:
                return reply

    def close(self):
        self.proc.stdin.close()
        self.proc.wait(timeout=10)
        assert self.proc.returncode == 0, self.proc.returncode


def main():
    binary = sys.argv[1]
    root = tempfile.mkdtemp(prefix="vb-identity.")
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
    backend = Backend(binary, env)
    try:
        names = os.path.join(root, "names")
        os.makedirs(names)
        literal = os.path.join(names.encode(), b"a\xef\xbf\xbd.bin")
        invalid = os.path.join(names.encode(), b"a\xff.bin")
        quoted = os.path.join(names.encode(), b'q"uo\nte.txt')
        compound = os.path.join(names.encode(), b"bundle.tar.gz")
        trailing = os.path.join(names.encode(), b"trailing space ")
        newline = os.path.join(names.encode(), b"trailing newline\n")
        for path in (literal, invalid, quoted, compound, trailing, newline):
            with open(path, "wb") as handle:
                handle.write(b"x")

        listing = backend.request("list", path=names, showHidden=True)
        assert listing["ok"], listing
        entries = listing["result"]["entries"]
        by_bytes = {decode_key(entry["pathKey"]): entry for entry in entries}
        assert literal in by_bytes, list(by_bytes)
        assert invalid in by_bytes, list(by_bytes)
        assert by_bytes[literal]["pathKey"] != by_bytes[invalid]["pathKey"]
        assert compound in by_bytes
        assert quoted in by_bytes
        assert trailing in by_bytes and newline in by_bytes
        assert by_bytes[trailing]["pathKey"] != by_bytes[newline]["pathKey"]
        assert listing["result"]["truncated"] is False

        # A trailing space or newline is part of the name, not input noise.
        renamed = backend.request("rename", pathKey=by_bytes[trailing]["pathKey"],
                                  name="renamed with space ")
        assert renamed["ok"], renamed
        assert os.path.exists(os.path.join(names.encode(), b"renamed with space "))
        assert not os.path.exists(trailing)
        removed_newline = backend.request("delete", paths=[
            {"path": "trailing newline\ufffd", "pathKey": by_bytes[newline]["pathKey"]}])
        assert removed_newline["ok"], removed_newline
        assert not os.path.exists(newline)

        # A present-but-invalid key is a failure, never a display-path lookup.
        fallback = backend.request("delete", paths=[{"path": names + "/bundle.tar.gz",
                                                     "pathKey": None}])
        assert fallback["ok"], fallback
        failed = fallback["result"]["failed"]
        assert failed and "malformed" in failed[0]["message"], fallback
        assert os.path.exists(compound), "an invalid key fell back to the display path"

        # Scalar requests use a sibling key field. A present null key is still
        # authoritative, and a valid key outranks a contradictory display path.
        scalar_bad = backend.request("stat", path=os.fsdecode(compound), pathKey=None)
        assert not scalar_bad["ok"], scalar_bad
        assert scalar_bad["error"]["code"] == "invalid-path", scalar_bad
        scalar_keyed = backend.request("stat", path="/missing/display/path",
                                       pathKey=by_bytes[compound]["pathKey"])
        assert scalar_keyed["ok"], scalar_keyed
        assert scalar_keyed["result"]["path"] == os.fsdecode(compound), scalar_keyed

        # Neither text nor a replacement leaf can be truncated by a C API.
        bad = backend.request("delete", paths=[os.fsdecode(compound) + "\0extra"])
        assert bad["result"]["failed"] and os.path.exists(compound), bad
        bad = backend.request("copy", sources=[os.fsdecode(compound)], destination=root,
                              renames={os.fsdecode(compound): "bad\0extra"})
        assert bad["result"]["failed"] and not os.path.exists(os.path.join(root, "bad")), bad

        # A link's mode must never be applied to its target.
        link = os.path.join(root, "link")
        os.symlink(names, link)
        mode = os.stat(names).st_mode
        assert not backend.request("stat", path=link)["result"]["executableEditable"]
        assert not backend.request("setExecutable", path=link, executable=False)["ok"]
        assert os.stat(names).st_mode == mode
        for enabled in (True, False):
            action = backend.request("setExecutable", path=os.fsdecode(compound), executable=enabled)
            assert action["ok"] and bool(os.stat(compound).st_mode & 0o111) == enabled, action

        copy = backend.request("copy", sources=[{"pathKey": by_bytes[invalid]["pathKey"]}],
                               destination=names)
        assert decode_key(copy["result"]["targetKeys"][0]) == os.path.join(names.encode(), b"a\xff (2).bin")

        # A separate writer may have reserved the record and not moved its payload yet.
        info = os.path.join(env["XDG_DATA_HOME"], "Trash", "info")
        os.makedirs(info, exist_ok=True)
        reserved = os.path.join(info, "bundle.tar.gz.trashinfo")
        with open(reserved, "w") as handle:
            handle.write("reserved")
        result = backend.request("trash", paths=[os.fsdecode(compound)])["result"]
        assert result["trashed"] and not result["failed"], result
        with open(reserved) as handle:
            assert handle.read() == "reserved"
        restored = backend.request("restoreTrash", paths=result["trashed"])
        assert os.path.exists(compound), restored

        removed = backend.request("delete", paths=[{"pathKey": by_bytes[invalid]["pathKey"]}])
        assert removed["ok"], removed
        assert not os.path.exists(invalid), "the keyed entry was not deleted"
        assert os.path.exists(literal), "the colliding entry was deleted instead"

        # An encoded NUL can never name a filesystem object. It must be
        # rejected, never silently converted into a display-path lookup.
        nul_key = base64.urlsafe_b64encode(os.fsencode(names) + b"/x\x00y").decode().rstrip("=")
        malformed = backend.request("stat", pathKey=nul_key)
        assert not malformed["ok"], malformed
        assert malformed["error"]["code"] == "invalid-path", malformed

        missing_key = base64.urlsafe_b64encode(os.fsencode(names) + b"/absent").decode().rstrip("=")
        missing = backend.request("stat", pathKey=missing_key)
        assert not missing["ok"], missing
        assert missing["error"]["code"] == "not-found", missing

        # A listing larger than one page stays reachable, without duplicates,
        # and refuses to continue after the directory changed underneath it.
        many = os.path.join(root, "many")
        os.makedirs(many)
        for index in range(30):
            open(os.path.join(many, "file%02d.txt" % index), "w").close()
        seen = []
        cursor = None
        snapshot = None
        pages = 0
        while True:
            args = {"path": many, "showHidden": True, "limit": 7}
            if cursor:
                args["cursor"] = cursor
                args["snapshot"] = snapshot
            reply = backend.request("list", **args)
            assert reply["ok"], reply
            result = reply["result"]
            seen.extend(entry["name"] for entry in result["entries"])
            pages += 1
            assert pages <= 10, "continuation did not terminate"
            if not result.get("hasMore"):
                break
            cursor, snapshot = result["cursor"], result["snapshot"]
        assert len(seen) == 30, (pages, len(seen))
        assert len(set(seen)) == 30, "continuation duplicated entries"

        first = backend.request("list", path=many, showHidden=True, limit=5)["result"]
        open(os.path.join(many, "late.txt"), "w").close()
        stale = backend.request("list", path=many, showHidden=True, limit=5,
                                cursor=first["cursor"], snapshot=first["snapshot"])
        assert not stale["ok"], stale
        assert stale["error"]["code"] == "stale-listing", stale
    finally:
        backend.close()
        shutil.rmtree(root, ignore_errors=True)


if __name__ == "__main__":
    main()
