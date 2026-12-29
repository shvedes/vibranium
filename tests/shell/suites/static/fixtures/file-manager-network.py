"""Exercise remote routing with a deterministic stall and transfer failure."""

import json
import os
from pathlib import Path
import queue
import subprocess
import sys
import tempfile
import threading
import time

URI = "sftp://vb-fixture.invalid"


def exercise(binary, shim, root):
    share = root / "remote"
    share.mkdir()
    folder = share / "large"
    folder.mkdir()
    for i in range(2500):
        (folder / f"entry-{i:04d}").touch()

    local = root / "local"
    local.mkdir()
    (local / "fail-copy").write_text("replacement")
    (share / "fail-copy").write_text("original")
    (local / "fail-publish").write_text("replacement")
    (share / "fail-publish").write_text("original")
    (local / "tree %20").mkdir()
    (local / "tree %20" / "literal %20.txt").write_text("new")
    (share / "tree %20").mkdir()
    (share / "tree %20" / "old").touch()

    env = dict(os.environ, LD_PRELOAD=shim, GIO_USE_VFS="local",
               GIO_USE_VOLUME_MONITOR="unix", VB_FM_REMOTE_FIXTURE=str(share))
    with subprocess.Popen([binary, "--vb-backend"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, text=True, env=env) as process:
        lines = queue.Queue()

        def collect():
            for line in process.stdout:
                lines.put(json.loads(line))
            lines.put(None)

        threading.Thread(target=collect, daemon=True).start()

        def send(identifier, cmd, **fields):
            process.stdin.write(json.dumps(dict(id=identifier, cmd=cmd, interactive=True,
                                                **fields)) + "\n")
            process.stdin.flush()

        def receive(timeout=5):
            while True:
                message = lines.get(timeout=timeout)
                assert message is not None, f"backend stopped ({process.poll()})"
                if message.get("event") == "devicesChanged":
                    continue
                return message

        def request(identifier, cmd, **fields):
            send(identifier, cmd, **fields)
            while True:
                reply = receive()
                if reply.get("event") == "progress" and reply.get("id") == identifier:
                    continue
                assert reply.get("id") == identifier and reply.get("ok"), reply
                return reply["result"]

        def await_stall():
            marker = share / "probe-started"
            deadline = time.monotonic() + 5
            while not marker.exists():
                assert time.monotonic() < deadline, "network probe did not start"
                time.sleep(.005)
            marker.unlink()

        try:
            assert receive()["event"] == "ready"
            inventory = request("phone", "networks")
            phone = next(row for row in inventory["discovered"] if row["label"] == "Fixture Android")
            assert phone["uri"] == "mtp://[usb:001,042]/" and phone["mounted"] is False, phone
            assert all(row["uri"] != phone["uri"] for row in inventory["connected"]), inventory
            mounted_uri = "mtp://fixture-phone-serial"
            mounted_phone = next(row for row in inventory["connected"]
                                 if row["uri"].rstrip("/") == mounted_uri)
            assert mounted_phone["label"] == "Mounted Android", mounted_phone
            assert mounted_phone["mounted"] is True, mounted_phone
            assert all(row["uri"].rstrip("/") != mounted_uri
                       for row in inventory["discovered"]), inventory
            send("stalled", "list", path=URI + "/stall-remote-probe", replaceKey="remote")
            await_stall()
            started = time.monotonic()
            assert request("local", "list", path=str(local))["stats"]["files"] == 2
            local_ms = (time.monotonic() - started) * 1000
            started = time.monotonic()
            send("cancel", "cancelRead", replaceKey="remote")
            replies = {reply["id"]: reply for reply in (receive(.75), receive(.75))}
            assert replies["cancel"]["ok"], replies
            assert replies["stalled"]["error"]["code"] == "superseded", replies
            cancel_ms = (time.monotonic() - started) * 1000
            assert local_ms < 750, local_ms

            send("large", "list", path=URI + "/large", stream=True)
            names = set()
            count = 0
            started = time.monotonic()
            first_ms = None
            while True:
                message = receive()
                assert message["id"] == "large", message
                if "ok" in message:
                    break
                assert message["event"] == "entries", message
                if first_ms is None:
                    first_ms = (time.monotonic() - started) * 1000
                count += len(message["entries"])
                assert all("pathKey" not in entry for entry in message["entries"]), message["entries"][:1]
                names.update(entry["name"] for entry in message["entries"])
            result = message["result"]
            assert result["streamed"] and not result["truncated"], result
            assert "entries" not in result and result["stats"]["files"] == count == len(names) == 2500

            result = request("failed-copy", "copy", sources=[str(local / "fail-copy")],
                             destination=URI + "/", overwrite=True)
            assert result["failed"] and not result["targets"], result
            assert (share / "fail-copy").read_text() == "original"

            result = request("failed-publish", "copy", sources=[str(local / "fail-publish")],
                             destination=URI + "/", overwrite=True)
            assert result["failed"] and not result["targets"], result
            assert (share / "fail-publish").read_text() == "original"

            result = request("replace", "copy", sources=[str(local / "tree %20")],
                             destination=URI + "/", overwrite=True)
            assert not result["failed"] and result["targets"] == [URI + "/tree%20%2520"], result
            assert result["summary"]["files"] == 1 and result["summary"]["folders"] == 1
            assert not (share / "tree %20" / "old").exists()
            assert not list(share.glob(".vb-copy-*"))
            child = URI + "/tree%20%2520/literal%20%2520.txt"
            entry = request("stat", "stat", path=child)
            assert entry["name"] == "literal %20.txt" and entry["parent"] == URI + "/tree%20%2520"
            renamed = request("rename", "rename", path=child, name="renamed %20.txt")
            assert renamed["entry"]["path"] == URI + "/tree%20%2520/renamed%20%2520.txt"
            assert (share / "tree %20" / "renamed %20.txt").read_text() == "new"

            send("shutdown", "list", path=URI + "/stall-remote-probe")
            await_stall()
            started = time.monotonic()
            process.terminate()
            exit_code = process.wait(timeout=.75)
            stop_ms = (time.monotonic() - started) * 1000
            errors = process.stderr.read()
            assert exit_code == 0 and not errors, (exit_code, errors)
            print(f"local list during stall {local_ms:.1f} ms, cancelled {cancel_ms:.1f} ms, "
                  f"first remote batch {first_ms:.1f} ms, stopped {stop_ms:.1f} ms")
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="vb-fm-network-") as directory:
        exercise(sys.argv[1], sys.argv[2], Path(directory))
