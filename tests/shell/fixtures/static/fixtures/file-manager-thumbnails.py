"""Exercise both optional codecs, cache invalidation, and decoder concurrency."""

from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import queue
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import time
import zlib


def png(path, width=512, height=256, color=b"\x00\x80\xff"):
    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data))

    scanlines = (b"\x00" + color * width) * height
    path.write_bytes(b"\x89PNG\r\n\x1a\n"
                     + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
                     + chunk(b"IDAT", zlib.compress(scanlines)) + chunk(b"IEND", b""))


@contextmanager
def backend(binary, cache, **settings):
    env = dict(os.environ, VIBRANIUM_CACHE=str(cache),
               GIO_USE_VFS="local", GIO_USE_VOLUME_MONITOR="unix", **settings)
    with subprocess.Popen([binary, "--vb-backend"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, text=True, env=env) as process:
        lines = queue.Queue()

        def collect():
            for line in process.stdout:
                lines.put(json.loads(line))
            lines.put(None)

        threading.Thread(target=collect, daemon=True).start()

        def send(identifier, cmd, **fields):
            message = dict(id=identifier, cmd=cmd, interactive=True, **fields)
            process.stdin.write(json.dumps(message) + "\n")
            process.stdin.flush()

        def receive(timeout=5):
            while True:
                result = lines.get(timeout=timeout)
                assert result is not None, f"backend stopped ({process.poll()})"
                # The device monitor follows the host mount table; unrelated
                # mount activity must not break the request/reply stream.
                if result.get("event") == "devicesChanged":
                    continue
                return result

        try:
            ready = receive()
            assert ready["event"] == "ready"
            pages = os.sysconf("SC_PHYS_PAGES")
            page_size = os.sysconf("SC_PAGE_SIZE")
            cpu_slots = max(1, len(os.sched_getaffinity(0)) // 4)
            memory_slots = pages * page_size // (4 * 768 * 1024 * 1024)
            slots = max(1, min(cpu_slots, memory_slots))
            assert ready["thumbnailWorkers"] == slots, ready
            yield send, receive, slots, process
            process.stdin.close()
            assert process.wait(timeout=3) == 0
            assert not process.stderr.read()
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()


def exercise_codecs(binary, folder):
    cache = folder / "cache"
    image = folder / "image %20 [brackets].png"
    png(image)
    video = folder / "video.mp4"
    have_ffmpeg = shutil.which("ffmpeg") is not None
    album = folder / "album"
    album.mkdir()
    cover = album / "cover.png"
    png(cover, color=b"\xd0\x80\x20")
    track = album / "embedded.flac"
    plain = album / "plain.flac"
    another = album / "another.flac"
    if have_ffmpeg:
        subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "testsrc2=s=320x160:r=15",
                        "-t", "1", "-c:v", "mpeg4", str(video)], check=True)
        tone = ["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "sine=duration=1"]
        subprocess.run(tone + ["-i", str(image), "-map", "0:a", "-map", "1:v",
                               "-c:a", "flac", "-c:v", "png", "-disposition:v", "attached_pic",
                               str(track)], check=True)
        subprocess.run(tone + ["-c:a", "flac", str(plain)], check=True)
        shutil.copyfile(plain, another)
    else:
        video.touch()

    with backend(binary, cache) as (send, receive, _, _):
        def request(identifier, cmd, **fields):
            send(identifier, cmd, **fields)
            reply = receive()
            assert reply["id"] == identifier and reply.get("ok"), reply
            return reply["result"]

        diagnostic = request("diagnostics", "diagnostics")
        states = {row["name"]: row["state"] for row in diagnostic["daemons"]}
        if states["libvips"] == "healthy" and shutil.which("cjpeg"):
            pixels = folder / "progressive.ppm"
            jpeg = folder / "progressive.jpg"
            with pixels.open("wb") as stream:
                stream.write(b"P6\n4000 2828\n255\n")
                row = b"\x00\x80\xff" * 4000
                for _ in range(2828):
                    stream.write(row)
            subprocess.run(["cjpeg", "-sample", "1x1", "-progressive", "-outfile",
                            str(jpeg), str(pixels)], check=True)
            result = request("progressive", "thumbnail", path=str(jpeg), kind="image", edge=116)
            assert result["path"] and Path(result["path"]).is_file(), result
        cases = [("libvips", image, "image")]
        if have_ffmpeg or states["libffmpegthumbnailer"] == "missing":
            cases.append(("libffmpegthumbnailer", video, "video"))

        for library, source, kind in cases:
            assert states[library] in {"healthy", "missing"}, states
            args = dict(path=str(source), kind=kind, edge=96)
            result = request("first", "thumbnail", zoom=0, **args)
            if states[library] == "missing":
                assert result["path"] == "", result
                continue
            first = Path(result["path"])
            assert first.is_relative_to(cache / "file-manager" / "thumbs-v1")
            data = first.read_bytes()
            if kind == "image":
                assert data[:8] == b"\x89PNG\r\n\x1a\n"
                assert struct.unpack_from(">II", data, 16) == (96, 48)
            else:
                assert data.startswith(b"\xff\xd8") and data.endswith(b"\xff\xd9")
            saved = first.stat().st_mtime_ns
            assert request("hit", "thumbnail", zoom=0, **args)["path"] == str(first)
            assert first.stat().st_mtime_ns == saved
            assert request("zoom", "thumbnail", zoom=1, **args)["path"] == str(first)
            second = Path(request("larger", "thumbnail", zoom=1, **dict(args, edge=97))["path"])
            assert first != second and second.is_file()
            if kind == "image":
                before = source.stat()
                png(source, color=b"\xff\x80\x00")
                os.utime(source, ns=(before.st_atime_ns, before.st_mtime_ns))
                updated = Path(request("edited", "thumbnail", zoom=0, **args)["path"])
                assert updated != first and updated.read_bytes() != data

        if have_ffmpeg and states["libffmpegthumbnailer"] == "healthy":
            def art(identifier, source):
                result = request(identifier, "thumbnail", path=str(source), kind="audio", edge=96)
                assert result["path"], result
                return Path(result["path"])

            embedded = art("embedded", track)
            fallback = art("sidecar", plain)
            assert fallback == art("shared-sidecar", another)
            assert embedded.read_bytes() != fallback.read_bytes()
            png(cover, color=b"\x00\x90\x60")
            assert art("edited-sidecar", plain) != fallback

        if states["libvips"] == "healthy":
            # The threshold is inclusive, and the check runs before the cache
            # is consulted: a cached thumbnail is not a bypass for a lowered
            # limit. Zero and the ceiling both mean unlimited; above the
            # ceiling normalizes to the same choice.
            limit = image.stat().st_size
            assert request("local-equal", "thumbnail", path=str(image), kind="image",
                           edge=96, localMaxBytes=limit)["path"]
            send("local-too-large", "thumbnail", path=str(image), kind="image",
                 edge=96, localMaxBytes=limit - 1)
            rejected = receive()
            assert rejected["id"] == "local-too-large" and not rejected.get("ok") \
                and rejected["error"]["code"] == "too-large", rejected
            for identifier, budget in (("local-zero", 0),
                                       ("local-ceiling", 250 * 1024 * 1024),
                                       ("local-above-ceiling", 250 * 1024 * 1024 + 1)):
                assert request(identifier, "thumbnail", path=str(image), kind="image",
                               edge=96, localMaxBytes=budget)["path"], identifier
            print("thumbnail local limit: inclusive boundary, cache bypass and unlimited budgets")

        cache.mkdir(exist_ok=True)
        other = cache / "unrelated.txt"
        other.touch()
        size = sum(path.stat().st_size for path in (cache / "file-manager").rglob("*")
                   if path.is_file())
        assert request("size", "thumbnailCacheInfo")["bytes"] == size
        assert request("clear", "clearThumbnailCache")["bytes"] == 0
        assert request("empty", "thumbnailCacheInfo")["bytes"] == 0
        assert other.exists() and not list((cache / "file-manager").rglob("*.png"))
        assert not list((cache / "file-manager").rglob("*.jpg"))
        print("thumbnail decoder states:", states["libvips"], states["libffmpegthumbnailer"])
        return states


def exercise_delete_cleanup(binary, folder, states):
    """A permanent delete retires only the deleted path's cached variants."""
    if states["libvips"] != "healthy":
        print("thumbnail delete cleanup skipped: libvips missing")
        return
    cache = folder / "delete-cache"
    files = folder / "delete-files"
    files.mkdir()
    kept = files / "keep.png"
    png(kept)
    doomed = files / "doomed.png"
    png(doomed)
    tree = files / "tree"
    (tree / "nested").mkdir(parents=True)
    nested = tree / "nested.png"
    png(nested)
    with backend(binary, cache, XDG_DATA_HOME=str(folder / "delete-data")) as (send, receive, _, _):
        def request(identifier, cmd, **fields):
            send(identifier, cmd, **fields)
            while True:
                reply = receive()
                # Mutations publish progress before their terminal reply.
                if reply.get("event") == "progress":
                    continue
                assert reply["id"] == identifier and reply.get("ok"), reply
                return reply["result"]

        keep = Path(request("keep", "thumbnail", path=str(kept), kind="image", edge=96)["path"])
        assert keep.is_file()
        doomed_paths = [Path(request(f"doomed-{zoom}", "thumbnail", path=str(doomed),
                                    kind="image", zoom=zoom, edge=96 + zoom)["path"])
                        for zoom in (0, 1)]
        assert all(path.is_file() for path in doomed_paths), doomed_paths
        # Moving to the trash is reversible, so it must not touch the cache.
        request("trash", "trash", paths=[str(doomed)])
        assert all(path.is_file() for path in doomed_paths), "trash retired thumbnails"
        nested_thumb = Path(request("nested", "thumbnail", path=str(nested),
                                    kind="image", edge=96)["path"])
        assert nested_thumb.is_file()
        deleted = files / "deleted.png"
        png(deleted)
        deleted_thumbs = [Path(request(f"deleted-{zoom}", "thumbnail", path=str(deleted),
                                       kind="image", zoom=zoom, edge=96 + zoom)["path"])
                          for zoom in (0, 1)]
        # A cache entry that already vanished must not break the delete.
        deleted_thumbs[0].unlink()
        assert request("delete", "delete", paths=[str(deleted)])["deleted"] == [str(deleted)]
        assert not deleted_thumbs[1].exists(), "permanent delete kept a variant"
        assert keep.is_file(), "another file's thumbnail was removed"
        request("delete-tree", "delete", paths=[str(tree)])
        assert not nested_thumb.exists(), "a folder delete kept a child thumbnail"
        print("thumbnail delete cleanup: variants, trash, recursion and missing entries")


def exercise_shared_cache(binary, folder):
    """Media Player cache entries are served verbatim (read-only sharing)."""
    cache = folder / "shared-cache"
    image = folder / "image %20 [brackets].png"
    video = folder / "video.mp4"

    def planted(source, params, subdirectory, suffix):
        st = source.stat()
        digest = hashlib.sha256()
        digest.update(str(source).encode())
        digest.update(params)
        for value in [st.st_dev, st.st_ino, st.st_size,
                      st.st_mtime_ns // 10**9, st.st_mtime_ns % 10**9,
                      st.st_ctime_ns // 10**9, st.st_ctime_ns % 10**9]:
            digest.update(struct.pack("<q", value))
        hexver = digest.hexdigest()
        target = (cache / "media-player" / subdirectory / hexver[:2]
                  / f"{hexver}{suffix}")
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(b"\xff\xd8shared\xff\xd9")
        return target

    thumb = planted(image, b"thumb:e96", "image-thumbs-v1", ".jpg")
    poster = planted(video, b"still:-1", "previews-v1", ".jpg") \
        if video.stat().st_size else None
    with backend(binary, cache) as (send, receive, _, _):
        def request(identifier, cmd, **fields):
            send(identifier, cmd, **fields)
            reply = receive()
            assert reply["id"] == identifier and reply.get("ok"), reply
            return reply["result"]
        result = request("shared-image", "thumbnail", path=str(image),
                         kind="image", edge=96)
        assert result["path"] == str(thumb), result
        if poster is not None:
            result = request("shared-poster", "thumbnail", path=str(video),
                             kind="video", edge=192)
            assert result["path"] == str(poster), result
            # The 192px poster must not be upscaled into a larger bucket.
            result = request("shared-poster-large", "thumbnail", path=str(video),
                             kind="video", edge=256)
            assert result["path"] != str(poster), result
    print("thumbnail shared cache: media-player image and poster cross-read")


def exercise_remote_cache(binary, folder, states):
    if states["libvips"] != "healthy" or subprocess.run(
            ["pkg-config", "--exists", "gio-2.0", "gio-unix-2.0"]).returncode:
        return
    shim = folder / "gio.so"
    source = Path(__file__).with_name("file-manager-gio.c")
    flags = subprocess.check_output(["pkg-config", "--cflags", "--libs", "gio-2.0"], text=True)
    subprocess.run(["cc", "-shared", "-fPIC", "-o", str(shim), str(source),
                    *flags.split(), "-ldl"], check=True)
    cache = folder / "remote-cache"
    root = cache / "file-manager" / "thumbs-v1"
    local = root / "e96" / "local.png"
    local.parent.mkdir(parents=True)
    with local.open("wb") as stream:
        stream.truncate(150 * 1024 * 1024)
    image = folder / "network.png"
    png(image)
    with backend(binary, cache, LD_PRELOAD=str(shim),
                 VB_FM_REMOTE_FIXTURE=str(folder)) as (send, receive, _, _):
        args = dict(path="sftp://vb-fixture.invalid/network.png", kind="image", edge=96)
        send("remote", "thumbnail", remoteMaxBytes=-1, **args)
        rendered = Path(receive()["result"]["path"])
        assert local.is_file() and rendered.is_file()
        downloaded, = (root / "remote").rglob("*.png")
        assert downloaded.stat().st_mode & 0o777 == 0o600
        send("info", "thumbnailCacheInfo")
        assert receive()["result"]["bytes"] == local.stat().st_size + rendered.stat().st_size
        with downloaded.open("ab") as stream:
            stream.write(b"x")
        send("limited", "thumbnail", remoteMaxBytes=image.stat().st_size, **args)
        assert receive()["error"]["code"] == "too-large"


def exercise_parallel_clear(binary, folder, states):
    kinds = []
    if states["libvips"] == "healthy":
        kinds.append("image")
    video = folder / "video.mp4"
    if states["libffmpegthumbnailer"] == "healthy" and video.stat().st_size:
        kinds.append("video")
    if not kinds:
        return

    shim = folder / "stall.so"
    source = Path(__file__).with_name("file-manager-thumbnail-stall.c")
    subprocess.run(["cc", "-shared", "-fPIC", "-o", str(shim), str(source), "-ldl"], check=True)
    binary_copy = folder / "vb-app-file-manager"
    shutil.copy2(binary, binary_copy)

    def media_file(directory, name, kind):
        if kind == "image":
            path = directory / (name + ".png")
            png(path, 96, 48)
        else:
            path = directory / (name + ".mp4")
            shutil.copyfile(video, path)
        return path

    kind = kinds[0]
    slow = media_file(folder, "slow", kind)
    fast = media_file(folder, "fast", kind)
    with backend(binary_copy, folder / "race-cache", LD_PRELOAD=str(shim)) as (send, receive, slots, process):
        # A rebuild can replace the path of a still-running backend.
        binary_copy.unlink()
        send("slow", "thumbnail", path=str(slow), kind=kind, edge=96)
        deadline = time.monotonic() + 3
        while not Path(str(slow) + ".started").exists():
            assert time.monotonic() < deadline, "first decoder did not start"
            time.sleep(.005)
        if slots > 1:
            send("fast", "thumbnail", path=str(fast), kind=kind, edge=96)
        send("ping", "ping")
        replies = {reply["id"]: reply["result"] for reply in
                   (receive(1) for _ in range(2 if slots > 1 else 1))}
        assert replies["ping"]["pong"]
        if slots > 1:
            assert Path(replies["fast"]["path"]).exists()
        send("clear", "clearThumbnailCache")
        assert receive(1)["result"]["bytes"] == 0
        (folder / "release").touch()
        assert receive(1)["result"]["path"] == ""
        send("size", "thumbnailCacheInfo")
        assert receive(1)["result"]["bytes"] == 0
        # Codec failure is in-process now: a bad raster is a cached empty
        # answer (retry false), not a crashed worker that must be restarted.
        broken = folder / "broken.png"
        broken.write_bytes(b"not a png image\n")
        send("broken", "thumbnail", path=str(broken), kind="image", edge=96)
        assert receive(1)["result"] == {"path": "", "retry": False}

        stalled = folder / "stalled"
        stalled.mkdir()
        timeout = media_file(stalled, "slow", kind)
        send("timeout", "thumbnail", path=str(timeout), kind=kind, edge=96)
        reply = receive(8)
        assert Path(str(timeout) + ".started").is_file()
        assert reply["id"] == "timeout" and reply["result"] == {"path": "", "retry": True}, reply
        (stalled / "release").touch()
        # Expiry abandons the result; the pool thread may linger until the
        # codec returns. The next request lands once the gate releases it.
        landed = None
        retry_deadline = time.monotonic() + 15
        while landed is None and time.monotonic() < retry_deadline:
            send("after-timeout", "thumbnail", path=str(timeout), kind=kind, edge=96)
            candidate = Path(receive(3)["result"]["path"])
            if candidate.is_file():
                landed = candidate
            else:
                time.sleep(.35)
        assert landed is not None, "thumbnail never landed after the decode deadline"

        for case in kinds + (["mixed"] if len(kinds) > 1 else []):
            batch = folder / case
            batch.mkdir()
            for index in range(slots + 1):
                kind = kinds[index % len(kinds)] if case == "mixed" else case
                source = media_file(batch, f"held-{index:02}", kind)
                send(index, "thumbnail", path=str(source), kind=kind, edge=96)
            deadline = time.monotonic() + 3
            while len(list(batch.glob("*.started"))) < slots:
                assert time.monotonic() < deadline, f"{case} did not fill the pool"
                time.sleep(.005)
            assert not list(batch.glob(f"held-{slots:02}.*.started")), case
            (batch / "release").touch()
            for _ in range(slots + 1):
                reply = receive()
                assert reply.get("result", {}).get("path"), reply

        shutdown_folder = folder / "shutdown"
        shutdown_folder.mkdir()
        source = media_file(shutdown_folder, "slow", kind)
        marker = Path(str(source) + ".started")
        send("closing-thumbnail", "thumbnail", path=str(source), kind=kind, edge=96)
        deadline = time.monotonic() + 3
        while not marker.exists() or not marker.read_text().strip():
            assert time.monotonic() < deadline, "thumbnail decoder did not reach the gate"
            time.sleep(.005)
        decoder_pid = int(marker.read_text().strip())
        assert decoder_pid == process.pid, (decoder_pid, process.pid)
        send("shutdown", "shutdown")
        replies = {reply["id"]: reply for reply in (receive(2), receive(2))}
        assert replies["shutdown"]["ok"], replies
        assert replies["closing-thumbnail"]["error"]["code"] == "superseded", replies
        (shutdown_folder / "release").touch()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="vb-fm-thumbs-") as directory:
        folder = Path(directory)
        states = exercise_codecs(sys.argv[1], folder)
        exercise_shared_cache(sys.argv[1], folder)
        exercise_delete_cleanup(sys.argv[1], folder, states)
        exercise_remote_cache(sys.argv[1], folder, states)
        # The pool test only needs a few slots. Each now runs a real codec.
        os.sched_setaffinity(0, sorted(os.sched_getaffinity(0))[:12])
        exercise_parallel_clear(sys.argv[1], folder, states)
