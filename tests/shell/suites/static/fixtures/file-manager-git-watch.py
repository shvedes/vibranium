"""Verify git signs refresh live on worktree edits and repository metadata changes."""

import json
import os
import queue
import subprocess
import sys
import tempfile
import threading


def git(repo, *args):
    subprocess.run(
        ["git", "-C", repo, "-c", "user.name=Test", "-c", "user.email=test@example.com", *args],
        check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def check(binary, repo):
    proc = subprocess.Popen(
        [binary, "--vb-backend"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
        text=True)
    lines = queue.Queue()

    def collect():
        for line in proc.stdout:
            lines.put(json.loads(line))
        lines.put(None)

    threading.Thread(target=collect, daemon=True).start()

    def receive():
        while True:
            try:
                message = lines.get(timeout=5)
            except queue.Empty:
                raise AssertionError("backend did not publish a watcher update") from None
            assert message is not None, "backend exited early"
            if message.get("event") == "devicesChanged":
                continue
            return message

    def send(identifier, **fields):
        proc.stdin.write(json.dumps({"id": identifier, **fields}) + "\n")
        proc.stdin.flush()

    def listing(identifier="list"):
        send(identifier, cmd="list", path=repo)
        while True:
            message = receive()
            if message.get("id") == identifier:
                assert message["ok"], message
                return {row["name"]: row for row in message["result"]["entries"]}

    def signs(identifier):
        send(identifier, cmd="gitSigns", root=repo)
        while True:
            message = receive()
            if message.get("id") == identifier:
                assert message["ok"], message
                return {row["path"]: row for row in message["result"]["entries"].values()}

    def changed_event():
        while True:
            message = receive()
            if message.get("event") == "changed" and message.get("path") == repo:
                return message

    def relist_event():
        while True:
            message = changed_event()
            if "entries" not in message:
                return message

    try:
        assert receive().get("event") == "ready"
        initial = listing()
        assert initial["a.txt"]["gitStatus"] == 0, initial["a.txt"]
        a_path = os.path.join(repo, "a.txt")
        u_path = os.path.join(repo, "u.txt")

        with open(a_path, "a", encoding="utf-8") as handle:
            handle.write("worktree edit\n")
        patch = changed_event()
        assert any(row["name"] == "a.txt" for row in patch.get("entries", [])), patch
        edited = signs("signs-edit")
        assert edited[a_path]["gitStatus"] == 4, edited
        assert edited[a_path]["gitCounts"] == "0,0,1,0,0,0", edited

        with open(u_path, "w", encoding="utf-8") as handle:
            handle.write("new\n")
        patch = changed_event()
        assert any(row["name"] == "u.txt" for row in patch.get("entries", [])), patch
        created = signs("signs-create")
        assert created[u_path]["gitStatus"] == 32, created

        git(repo, "add", "a.txt", "u.txt")
        relist_event()
        staged = signs("signs-staged")
        assert staged[a_path]["gitStatus"] == 4, staged
        assert staged[u_path]["gitStatus"] == 16, staged

        git(repo, "commit", "-qm", "commit changes")
        relist_event()
        committed = signs("signs-committed")
        assert committed.get(a_path, {}).get("gitStatus", 0) == 0, committed
        assert committed.get(u_path, {}).get("gitStatus", 0) == 0, committed
    finally:
        proc.stdin.close()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()


with tempfile.TemporaryDirectory(prefix="vb-fm-git-watch-") as directory:
    git(directory, "init", "-q")
    repo = os.path.realpath(directory)
    with open(os.path.join(repo, "a.txt"), "w", encoding="utf-8") as handle:
        handle.write("base\n")
    git(repo, "add", "a.txt")
    git(repo, "commit", "-qm", "initial")
    check(sys.argv[1], repo)
