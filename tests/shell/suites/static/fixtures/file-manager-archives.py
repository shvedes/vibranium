"""Exercise the native archive commands with a private filesystem fixture."""

import gzip
import io
import json
import lzma
import os
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import time
import zipfile


class Backend:
    def __init__(self, binary, env=None):
        self.process = subprocess.Popen(
            [binary, "--vb-backend"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL, text=True, env=env,
        )
        self.sequence = 0

    def send(self, command, **args):
        self.sequence += 1
        self.process.stdin.write(json.dumps({
            "cmd": command, "id": self.sequence, "interactive": True, **args,
        }) + "\n")
        self.process.stdin.flush()
        return self.sequence

    def next_message(self):
        line = self.process.stdout.readline()
        assert line, "backend closed its output"
        return json.loads(line)

    def call(self, command, **args):
        request = self.send(command, **args)
        events = []
        while True:
            frame = self.next_message()
            if frame.get("id") != request:
                continue
            if frame.get("event") == "progress":
                events.append(frame)
            elif "ok" in frame:
                return frame, events


def success(reply):
    assert reply["ok"], reply
    return reply["result"]


def error(reply, code):
    assert not reply["ok"] and reply["error"]["code"] == code, reply
    assert reply["error"]["message"], reply


def replies_while_held(backend, ids, active):
    remaining = set(ids)
    replies = {}
    while remaining:
        frame = backend.next_message()
        if "ok" not in frame:
            continue
        request = frame["id"]
        assert request != active, "the archive completed before an independent request replied"
        if request in remaining:
            replies[request] = frame
            remaining.remove(request)
    return replies


def assert_isolation(binary, stall_library, root):
    gate = root / "hold-codec"
    entered = root / "entered-codec"
    env = dict(os.environ, LD_PRELOAD=stall_library, VB_FM_ARCHIVE_GATE=str(gate),
               VB_FM_ARCHIVE_ENTERED=str(entered))
    backend = Backend(binary, env)
    try:
        caps = success(backend.call("archiveCapabilities")[0])
        tar = next(fmt for fmt in caps["formats"] if fmt["id"] == "tar")
        if not tar["enabled"]:
            return
        source = root / "source.bin"
        source.write_bytes(b"%PDF-1.7\n" + b"fixture" * 32768)
        destination = root / "extracted"
        destination.mkdir()
        archive = root / "fixture.tar"
        with tarfile.open(archive, "w") as fixture:
            fixture.add(source, arcname=source.name)
        for mode, args in (
            ("archiveCompress", dict(sources=[str(source)], destination=str(root),
                                     name="cancelled", format="tar")),
            ("archiveExtract", dict(path=str(archive), destination=str(destination))),
        ):
            target = Path(args["destination"])
            name = "cancelled.tar" if mode == "archiveCompress" else source.name
            mime = "application/x-tar" if mode == "archiveCompress" else "application/pdf"
            success(backend.call("list", path=str(target))[0])
            entered.unlink(missing_ok=True)
            gate.touch()
            active = backend.send(mode, **args)
            deadline = time.monotonic() + 2
            while not entered.exists() and time.monotonic() < deadline:
                time.sleep(0.005)
            assert entered.exists(), f"{mode} did not reach the codec"

            while True:
                frame = backend.next_message()
                assert not (frame.get("id") == active and "ok" in frame), frame
                if frame.get("event") == "stagedOutputs" and frame.get("path") == str(target):
                    row = next((row for row in frame["entries"] if row["name"] == name), None)
                    if row and row["size"] > 0:
                        assert row["pending"] and row["mime"] == mime, row
                        assert row["typeLabel"] and row["permissions"] and row["modified"] > 0, row
                        break
            assert not (target / name).exists()

            folder = root / f"created-during-{mode}"
            start = time.monotonic()
            listing = backend.send("list", path=str(root))
            mkdir = backend.send("mkdir", path=str(folder))
            stat = backend.send("stat", path=str(source))
            check = backend.send("archiveAccess", destination=str(destination))
            ping = backend.send("ping")
            replies = replies_while_held(backend, [listing, mkdir, stat, check, ping], active)
            for frame in replies.values():
                success(frame)
            assert folder.is_dir()
            elapsed = (time.monotonic() - start) * 1000
            print(f"{mode}: navigation, mkdir, stat, destination check and ping replied in {elapsed:.1f} ms while the codec was held")

            queued = backend.send(mode, **args)
            cancel_foreground = backend.send("cancel", foreground=True)
            cancel_all = backend.send("cancel", targets=[active, queued])
            replies = replies_while_held(backend, [queued, cancel_foreground, cancel_all], active)
            error(replies[queued], "cancelled")
            assert not success(replies[cancel_foreground])["cancelled"]
            assert success(replies[cancel_all])["cancelledTargets"] == [active, queued]
            gate.unlink()
            while True:
                frame = backend.next_message()
                if frame.get("id") == active and "ok" in frame:
                    error(frame, "cancelled")
                    break
            assert not list(destination.iterdir())
            assert not (root / "cancelled.tar").exists()
            assert not list(root.rglob(".vb-compress-*"))
            assert not list(root.rglob(".vb-extract-*"))

        entered.unlink(missing_ok=True)
        gate.touch()
        active = backend.send("archiveCompress", sources=[str(source)], destination=str(root),
                              name="at-shutdown", format="tar")
        deadline = time.monotonic() + 2
        while not entered.exists() and time.monotonic() < deadline:
            time.sleep(0.005)
        assert entered.exists(), "compression did not reach the shutdown gate"
        shutdown = backend.send("shutdown")
        success(replies_while_held(backend, [shutdown], active)[shutdown])
        assert backend.process.poll() is None
        assert not (root / "at-shutdown.tar").exists()
        gate.unlink()
        while True:
            frame = backend.next_message()
            if frame.get("id") == active and "ok" in frame:
                success(frame)
                break
        assert (root / "at-shutdown.tar").is_file()
        assert backend.process.wait(timeout=5) == 0
    finally:
        gate.unlink(missing_ok=True)
        backend.process.stdin.close()
        backend.process.wait(timeout=5)


def exercise_conflict_dialog(backend, root):
    root.mkdir()
    payload = b"new archive contents"
    source = root / "member.txt"
    source.write_bytes(payload)
    target = root / "bundle.tar"
    target.write_bytes(b"old archive")
    compress = dict(sources=[str(source)], destination=str(root), format="tar",
                    name="bundle", resolveConflicts=True)
    first = success(backend.call("archiveCompress", **compress)[0])["conflict"]["entries"][0]
    assert first["name"] == "bundle.tar" and first["overwriteAllowed"]
    assert target.read_bytes() == b"old archive"

    target.write_bytes(b"edited while the confirmation was open")
    changed = success(backend.call("archiveCompress", **compress, overwriteVersion=first["version"])[0])
    assert "conflict" in changed and target.read_bytes() == b"edited while the confirmation was open"
    second = changed["conflict"]["entries"][0]
    success(backend.call("archiveCompress", **compress, overwriteVersion=second["version"])[0])
    with tarfile.open(target) as archive:
        assert archive.extractfile(source.name).read() == payload

    second_archive = Path(success(backend.call("archiveCompress", **compress, keepBoth=True)[0])["targets"][0])
    assert second_archive.name == "bundle (2).tar"
    assert target.exists() and second_archive.exists()
    same = success(backend.call("archiveCompress", **dict(compress, sources=[str(target)]))[0])
    assert not same["conflict"]["entries"][0]["overwriteAllowed"]

    output = root / "output"
    output.mkdir()
    existing = output / source.name
    existing.write_bytes(b"original")
    extract = dict(path=str(target), destination=str(output), resolveConflicts=True)
    waiting = success(backend.call("archiveExtract", **extract)[0])["conflict"]
    assert waiting["token"] and existing.read_bytes() == b"original"
    assert list(output.glob(".vb-extract-*")), "extraction was discarded while the prompt was pending"
    existing.write_bytes(b"edited before approval")
    changed = success(backend.call("archiveResolve", token=waiting["token"], overwrite=True)[0])
    assert changed["conflict"]["token"] == waiting["token"]
    assert existing.read_bytes() == b"edited before approval"
    target.unlink()
    success(backend.call("archiveResolve", token=waiting["token"], overwrite=True)[0])
    assert existing.read_bytes() == payload, "overwrite should publish the already staged contents"
    assert not list(output.glob(".vb-extract-*"))

    extract["path"] = str(second_archive)
    waiting = success(backend.call("archiveExtract", **extract)[0])["conflict"]
    success(backend.call("archiveResolve", token=waiting["token"], name=source.name)[0])
    assert (output / "member (2).txt").read_bytes() == payload
    waiting = success(backend.call("archiveExtract", **extract)[0])["conflict"]
    success(backend.call("archiveDiscard", token=waiting["token"])[0])
    assert not list(output.glob(".vb-extract-*"))
    assert sorted(path.name for path in output.iterdir()) == ["member (2).txt", source.name]

    directory_source = root / "folder"
    directory_source.mkdir()
    (directory_source / "new.txt").write_bytes(payload)
    directory_target = output / directory_source.name
    directory_target.mkdir()
    (directory_target / "old.txt").write_text("old folder contents")
    directory_archive = root / "folder.tar"
    with tarfile.open(directory_archive, "w") as archive:
        archive.add(directory_source, arcname=directory_source.name)
    waiting = success(backend.call("archiveExtract", **dict(extract, path=str(directory_archive)))[0])["conflict"]
    assert waiting["entries"][0]["isDir"] and waiting["entries"][0]["overwriteAllowed"]
    assert (directory_target / "old.txt").is_file()
    success(backend.call("archiveResolve", token=waiting["token"], overwrite=True)[0])
    assert [path.name for path in directory_target.iterdir()] == ["new.txt"]
    assert (directory_target / "new.txt").read_bytes() == payload


def exercise(backend, root):
    capabilities = success(backend.call("archiveCapabilities")[0])
    diagnostics = success(backend.call("diagnostics")[0])["daemons"]
    dependencies = {row["name"]: row for row in diagnostics}
    assert {"libarchive", "liblzma", "libzip"}.issubset(dependencies)
    if dependencies["libarchive"]["state"] == "missing":
        assert not capabilities["extract"]
        assert not any(fmt["enabled"] for fmt in capabilities["formats"])
        error(backend.call("archiveExtract")[0], "archive-unavailable")
        return

    assert capabilities["extract"]
    assert any(fmt["enabled"] for fmt in capabilities["formats"])
    formats = {fmt["id"]: fmt for fmt in capabilities["formats"]}
    assert not formats["rar"]["enabled"] and formats["rar"]["reason"]

    original = root / "tree"
    original.mkdir()
    (original / "empty").mkdir()
    data = b"sample content\0" * 4000
    name = "café notes.txt"
    (original / name).write_bytes(data)
    (original / "relative").symlink_to(name)
    password = "archive fixture 🟠"
    for fmt in formats.values():
        if not fmt["enabled"]:
            continue
        level = fmt["defaultLevel"]
        secret = password if fmt["password"] else ""
        reply, progress = backend.call(
            "archiveCompress", sources=[str(original)], destination=str(root),
            name="sample", format=fmt["id"], level=level, password=secret,
        )
        compressed = success(reply)
        assert compressed["summary"]["bytes"] == len(data), compressed
        assert progress[0]["phase"] == "preparing" and progress[0]["done"] == 0, progress
        assert set(frame["phase"] for frame in progress[1:]) == {"running"}, progress
        assert progress[-1]["done"] == progress[-1]["total"] > 0, progress
        path = Path(compressed["targets"][0])
        assert path.name == "sample" + fmt["suffix"] and path.stat().st_size
        unpacked = root / fmt["id"]
        unpacked.mkdir()
        if secret:
            error(backend.call("archiveExtract", path=str(path), destination=str(unpacked))[0],
                  "password-required")
            error(backend.call("archiveExtract", path=str(path), destination=str(unpacked),
                               password="incorrect")[0], "wrong-password")
            assert not list(unpacked.iterdir())
        reply, progress = backend.call(
            "archiveExtract", path=str(path), destination=str(unpacked), password=secret,
        )
        assert success(reply)["summary"]["files"] == 2, reply
        assert progress[-1]["done"] == path.stat().st_size, progress
        assert (unpacked / "tree" / name).read_bytes() == data
        assert (unpacked / "tree" / "empty").is_dir()
        assert (unpacked / "tree" / "relative").readlink() == Path(name)
        error(backend.call("archiveExtract", path=str(path), destination=str(unpacked),
                           password=secret)[0], "archive-conflict")
        assert list(unpacked.iterdir()) == [unpacked / "tree"]

    output = root / "output"
    output.mkdir()
    for extension, encode in (("gz", gzip.compress), ("xz", lzma.compress)):
        if not formats["tar." + extension]["enabled"]:
            continue
        path = root / f"stream-{extension}.{extension}"
        path.write_bytes(encode(data))
        reply, _ = backend.call("archiveExtract", path=str(path), destination=str(output))
        success(reply)
        assert (output / path.stem).read_bytes() == data

    os.mkfifo(root / "pipe")
    listing = success(backend.call("list", path=str(root))[0])
    pipe = next(row for row in listing["entries"] if row["name"] == "pipe")
    assert not pipe["isRegular"] and not pipe["isDir"], pipe
    error(backend.call("archiveCompress", sources=[str(root / "pipe")], destination=str(root),
                       name="fifo", format="tar")[0], "archive-special-file")
    error(backend.call("archiveAccess", destination=str(root / "missing"))[0], "not-found")
    if os.getuid() != 0:
        locked = root / "locked"
        locked.mkdir(mode=0o500)
        error(backend.call("archiveAccess", destination=str(locked))[0], "permission")

    protected = root / "protected"
    protected.mkdir()
    preserved = protected / "exists.txt"
    preserved.write_text("untouched")
    with tarfile.open(root / "conflict.tar", "w") as archive:
        for member in ("new.txt", "exists.txt"):
            info = tarfile.TarInfo(member)
            info.size = len(data)
            archive.addfile(info, io.BytesIO(data))
    error(backend.call("archiveExtract", path=str(root / "conflict.tar"),
                       destination=str(protected))[0], "archive-conflict")
    assert list(protected.iterdir()) == [preserved] and preserved.read_text() == "untouched"

    for entry, link in (("../outside.txt", None), ("symlink", "../outside.txt")):
        path = root / "invalid.tar"
        with tarfile.open(path, "w") as archive:
            info = tarfile.TarInfo(entry)
            if link:
                info.type = tarfile.SYMTYPE
                info.linkname = link
            archive.addfile(info)
        error(backend.call("archiveExtract", path=str(path), destination=str(protected))[0],
              "unsafe-archive")
    assert not (root / "outside.txt").exists()
    assert list(protected.iterdir()) == [preserved]

    if dependencies["libzip"]["state"] == "healthy" and len(os.sched_getaffinity(0)) >= 3:
        path = root / "multi.zip"
        payload = data * 80
        with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as archive:
            archive.writestr("a.txt", payload)
            archive.writestr("nested/b.txt", payload)
        reply, events = backend.call("archiveExtract", path=str(path), destination=str(output))
        assert success(reply)["summary"]["files"] == 2
        assert events[0]["total"] == len(payload) * 2, events
        assert (output / "a.txt").read_bytes() == (output / "nested/b.txt").read_bytes() == payload

    if formats["tar.gz"]["enabled"]:
        source = root / "large"
        with source.open("wb") as file:
            file.truncate(128 * 1024 * 1024)
        request = backend.send("archiveCompress", sources=[str(source)], destination=str(root),
                               name="cancelled", format="tar.gz")
        while True:
            frame = backend.next_message()
            if frame.get("id") == request:
                assert frame.get("event") == "progress", frame
                break
        cancellation = backend.send("cancel", target=request)
        replies = {}
        while len(replies) < 2:
            frame = backend.next_message()
            if frame.get("id") in (request, cancellation) and "ok" in frame:
                replies[frame["id"]] = frame
        assert success(replies[cancellation])["cancelled"]
        error(replies[request], "cancelled")
        assert not (root / "cancelled.tar.gz").exists()
    assert not list(root.rglob(".vb-compress-*"))
    assert not list(root.rglob(".vb-extract-*"))

    if formats["tar"]["enabled"]:
        exercise_conflict_dialog(backend, root / "conflict-dialog")


def main():
    if len(sys.argv) == 3:
        with tempfile.TemporaryDirectory(prefix="vb-archive-isolation-") as fixture:
            assert_isolation(sys.argv[1], sys.argv[2], Path(fixture))
        return
    backend = Backend(sys.argv[1])
    try:
        with tempfile.TemporaryDirectory(prefix="vb-archives-") as fixture:
            exercise(backend, Path(fixture))
    finally:
        backend.process.stdin.close()
        backend.process.wait(timeout=5)


if __name__ == "__main__":
    main()
