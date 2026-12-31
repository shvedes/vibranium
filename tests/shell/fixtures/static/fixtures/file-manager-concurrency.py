"""Drive one backend over its public JSON-lines protocol while a mount is held."""

import json
import os
from pathlib import Path
import queue
import signal
import subprocess
import sys
import tempfile
import threading
import time


def exercise(binary, fixture):
    before = fixture / "first"
    after = fixture / "second"
    before.mkdir()
    after.mkdir()
    gate = fixture / "release-mount"
    os.mkfifo(gate)
    config = fixture / "config"
    config.mkdir()
    (config / "user-dirs.dirs").write_text('XDG_DOCUMENTS_DIR="$HOME/second"\n')

    # Own private buses and a UDisks2 fake. The fake logs Mount and blocks on
    # the gate FIFO, which keeps the Devices lane occupied without a helper
    # process or a real block device.
    bus = subprocess.Popen(
        ["dbus-daemon", "--session", "--nofork",
         "--address=unix:path=" + str(fixture / "bus.sock"),
         "--print-address=1"], stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL, text=True)
    address = bus.stdout.readline().strip()
    assert address, "private bus did not start"
    fake_script = Path(__file__).resolve().parents[2] / "cli" / "fixtures" / "udisks2-fake.py"
    udisks_root = fixture / "udisks-root"
    udisks_root.mkdir()
    log = fixture / "udisks.log"
    ready = fixture / "udisks.ready"
    fake_env = dict(os.environ, DBUS_SYSTEM_BUS_ADDRESS=address,
                    VB_UDISKS2_ROOT=str(udisks_root), VB_UDISKS2_LOG=str(log),
                    VB_UDISKS2_READY=str(ready), VB_UDISKS2_MOUNT_GATE=str(gate))
    fake = subprocess.Popen([sys.executable, str(fake_script)], env=fake_env,
                            stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    until = time.monotonic() + 5
    while not ready.exists():
        if fake.poll() is not None:
            raise AssertionError("UDisks2 fake exited: " + fake.stderr.read())
        assert time.monotonic() < until, "UDisks2 fake did not start"
        time.sleep(.02)
    env = dict(os.environ, HOME=str(fixture), XDG_CONFIG_HOME=str(config),
               XDG_DATA_HOME=str(fixture / "data"),
               DBUS_SYSTEM_BUS_ADDRESS=address, DBUS_SESSION_BUS_ADDRESS=address)
    proc = subprocess.Popen([binary, "--vb-backend"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            text=True, env=env, start_new_session=True)
    lines = queue.Queue()

    def collect():
        for line in proc.stdout:
            lines.put(json.loads(line))
        lines.put(None)

    reader = threading.Thread(target=collect, daemon=True)
    reader.start()

    def receive():
        while True:
            try:
                message = lines.get(timeout=5)
            except queue.Empty:
                raise AssertionError("backend stopped responding with a mount in flight") from None
            assert message is not None, f"backend exited early ({proc.poll()})"
            # The device monitor listens to the host mount table, so a
            # concurrent mount elsewhere can inject an unrelated event while
            # this fixture is waiting on a specific reply or watch change.
            if message.get("event") == "devicesChanged":
                continue
            return message

    def send(identifier, cmd, **fields):
        request = dict(id=identifier, cmd=cmd, interactive=True, **fields)
        proc.stdin.write(json.dumps(request) + "\n")
        proc.stdin.flush()

    try:
        assert receive().get("event") == "ready"
        send("watch-first", "list", path=str(before))
        assert receive()["result"]["path"] == str(before)
        send("held", "mount", device="/dev/fake0")
        until = time.monotonic() + 5
        while True:
            text = log.read_text(encoding="utf-8") if log.exists() else ""
            if '"method": "Mount"' in text:
                break
            assert fake.poll() is None, "UDisks2 fake exited before Mount"
            assert time.monotonic() < until, "backend never started the test mount"
            time.sleep(.01)

        send("ping", "ping")
        send("watch-second", "list", path=str(after))
        send("locations", "locations")
        replies = {}
        while len(replies) < 3:
            message = receive()
            if "id" in message:
                replies[message["id"]] = message
        assert replies["ping"]["result"]["pong"]
        assert replies["watch-second"]["result"]["path"] == str(after)
        locations = replies["locations"]["result"]
        assert {place["path"] for place in locations["places"]} >= {str(fixture), str(after)}
        assert "devices" not in locations, locations
        (before / "old").touch()
        (after / "new").touch()
        change = receive()
        assert change.get("event") == "changed" and change["path"] == str(after), change

        send("watch-split", "list", path=str(before), watchSlot="split")
        assert receive()["id"] == "watch-split"
        (before / "split change").touch()
        (after / "main change").touch()
        changes = [receive(), receive()]
        assert all(change["event"] == "changed" for change in changes), changes
        assert {change["path"] for change in changes} == {str(before), str(after)}, changes

        # Both directories report metadata for an already-listed file while
        # the writer still holds it open, including a later truncate.
        with (after / "main change").open("ab", buffering=0) as main_file, \
                (before / "split change").open("ab", buffering=0) as split_file:
            main_file.write(b"a" * 4096)
            split_file.write(b"b" * 1024)
            updates = {change["path"]: change for change in (receive(), receive())}
            for path, name, size in [(after, "main change", 4096),
                                     (before, "split change", 1024)]:
                change = updates[str(path)]
                assert change["event"] == "changed", change
                assert [(row["name"], row["size"]) for row in change["entries"]] == [
                    (name, size)], change
            main_file.truncate(128)
            change = receive()
            assert change["path"] == str(after) and change["entries"][0]["size"] == 128, change

        # Two path aliases can share an inotify descriptor. Releasing one
        # pane must leave the other subscribed.
        alias = fixture / "second alias"
        alias.symlink_to(after, target_is_directory=True)
        send("watch-alias", "list", path=str(alias), watchSlot="split")
        assert receive()["id"] == "watch-alias"
        send("release-split", "unwatch", watchSlot="split")
        assert receive()["id"] == "release-split"
        with (after / "main change").open("ab", buffering=0) as main_file:
            main_file.write(b"c")
            change = receive()
            assert change["path"] == str(after) and change["entries"][0]["size"] == 129, change

        # A large folder streams in name-ordered batches. The final reply is
        # the only one without `event`, carries the stats, and must not repeat
        # the rows the window already merged.
        streamed = fixture / "streamed"
        streamed.mkdir()
        for index in range(2500):
            (streamed / f"bulk-{index:04d}").touch()
        send("stream", "list", path=str(streamed), stream=True)
        names = []
        batches = 0
        while True:
            message = receive()
            if message.get("id") == "stream" and "ok" in message:
                final = message
                break
            assert message.get("id") == "stream", message
            assert message.get("event") == "entries", message
            batches += 1
            names.extend(entry["name"] for entry in message["entries"])
        assert final["ok"], final
        assert final["result"].get("streamed") is True, final
        assert "entries" not in final["result"], final
        assert batches >= 3, batches
        assert len(names) == 2500 and len(set(names)) == 2500, len(names)
        assert names == sorted(names, key=lambda name: (name.lower(), name)), "unordered batches"
        assert final["result"]["stats"]["files"] == 2500, final

        # A newer directory read supersedes the streaming one on the same
        # key. The old request settles as superseded and no batch from it may
        # arrive after that final reply.
        send("stream-old", "list", path=str(streamed), stream=True, replaceKey="stream")
        send("stream-new", "list", path=str(after), stream=True, replaceKey="stream")
        old_final = None
        new_names = []
        while True:
            message = receive()
            identifier = message.get("id")
            if identifier == "stream-old":
                assert old_final is None, message
                if "ok" in message:
                    old_final = message
            elif identifier == "stream-new":
                if message.get("event") == "entries":
                    new_names.extend(entry["name"] for entry in message["entries"])
                elif "ok" in message:
                    new_final = message
                    break
        assert old_final["error"]["code"] == "superseded", old_final
        assert new_final["ok"] and new_final["result"]["streamed"] is True, new_final
        assert new_names == ["main change", "new"], new_names

        # Invalid devices occupy the held lane and finish without invoking a
        # helper once released. Only an admission response can arrive early.
        requests = set(range(256))
        for identifier in range(256):
            send(identifier, "mount", device="")
        declined = receive()
        assert declined.get("id") in requests and declined["error"]["code"] == "busy", declined
        requests.remove(declined["id"])
        send("control", "ping")
        while True:
            message = receive()
            if message.get("id") == "control":
                assert message["result"]["pong"]
                break
            requests.remove(message["id"])
            assert message["error"]["code"] == "busy", message

        proc.stdin.close()
        with gate.open("w") as stream:
            stream.write("done\n")
        requests.add("held")
        while requests:
            message = receive()
            requests.remove(message["id"])
            if message["id"] == "held":
                assert message["ok"] and message["result"]["mountPath"].endswith(
                    "/mounts/Backup"), message
            else:
                assert not message["ok"], message
        assert proc.wait(timeout=5) == 0
        reader.join(timeout=5)
        assert not reader.is_alive()
        assert lines.get_nowait() is None, "duplicate response after EOF"
    finally:
        if proc.poll() is None:
            os.killpg(proc.pid, signal.SIGKILL)
            proc.wait()
        for child in (fake, bus):
            if child.poll() is None:
                child.terminate()
            try:
                child.wait(timeout=5)
            except subprocess.TimeoutExpired:
                child.kill()
                child.wait()


def exercise_replacement(binary, fixture):
    source = fixture / "source"
    destination = fixture / "destination"
    source.mkdir()
    destination.mkdir()
    target = destination / "entry"
    target.write_text("original")
    (source / "entry").mkdir()
    os.mkfifo(source / "entry" / "unsupported")
    (source / "move").write_text("new")
    (destination / "move").mkdir()
    alias = fixture / "alias"
    alias.symlink_to(destination, target_is_directory=True)

    def request(cmd, entry, folder):
        return dict(cmd=cmd, sources=[str(entry)], destination=str(folder), overwrite=True)

    messages = [
        request("copy", source / "entry", destination),
        request("copy", target, alias),
        request("move", source / "move", destination),
    ]
    env = dict(os.environ, HOME=str(fixture), XDG_DATA_HOME=str(fixture / "data"))
    completed = subprocess.run(
        [binary, "--vb-backend"], input="".join(json.dumps(dict(id=i, **message)) + "\n"
                                for i, message in enumerate(messages)),
        capture_output=True, text=True, env=env, check=True, timeout=5,
    )
    replies = [json.loads(line) for line in completed.stdout.splitlines()]
    results = {reply["id"]: reply["result"] for reply in replies if "ok" in reply}
    assert results[0]["failed"] and not results[0]["targets"], replies
    assert results[1]["skipped"] == [str(target)], replies
    assert results[2]["targets"] == [str(destination / "move")], replies
    assert target.read_text() == "original"
    assert (destination / "move").read_text() == "new" and not (source / "move").exists()
    assert not list(destination.glob(".vb-replace-*"))


def exercise_stalled_reader(binary, fixture):
    fixture.mkdir()
    count = 12000
    for i in range(count):
        (fixture / f"{i:05d}-{'long-' * 32}.txt").touch()
    env = dict(os.environ, HOME=str(fixture), XDG_DATA_HOME=str(fixture / "data"))
    with subprocess.Popen([binary, "--vb-backend"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          text=True, env=env) as proc:
        try:
            assert json.loads(proc.stdout.readline())["event"] == "ready"
            request = json.dumps(dict(id="large", cmd="list", path=str(fixture), stream=True))
            proc.stdin.write(request + "\n")
            proc.stdin.flush()
            first = json.loads(proc.stdout.readline())
            assert first["event"] == "entries"
            time.sleep(.15)
            received = len(first["entries"])
            while True:
                reply = json.loads(proc.stdout.readline())
                if reply.get("event") == "entries":
                    received += len(reply["entries"])
                else:
                    assert reply["ok"] and reply["result"]["stats"]["files"] == count, reply
                    assert received == count, received
                    break

            proc.stdin.write(request + "\n")
            proc.stdin.flush()
            assert json.loads(proc.stdout.readline())["event"] == "entries"
            time.sleep(.15)
            proc.terminate()
            assert proc.wait(timeout=5) == 0
        finally:
            if proc.poll() is None:
                proc.kill()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        main = root / "concurrent"
        replacement = root / "replace"
        main.mkdir()
        replacement.mkdir()
        exercise(sys.argv[1], main)
        exercise_replacement(sys.argv[1], replacement)
        exercise_stalled_reader(sys.argv[1], root / "stalled")
