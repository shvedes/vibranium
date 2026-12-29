"""Verify staged/unstaged status fields and the Git stage/unstage/discard actions."""

import json
import os
import queue
import subprocess
import sys
import tempfile
import threading


def git(repo, *args):
    return subprocess.run(
        ["git", "-C", repo, "-c", "user.name=Test", "-c", "user.email=test@example.com", *args],
        check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)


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
                raise AssertionError("backend did not answer") from None
            assert message is not None, "backend exited early"
            if message.get("event") == "devicesChanged":
                continue
            return message

    def send(identifier, **fields):
        proc.stdin.write(json.dumps({"id": identifier, **fields}) + "\n")
        proc.stdin.flush()

    def listing(identifier, path=repo):
        send(identifier, cmd="list", path=path)
        while True:
            message = receive()
            if message.get("id") == identifier:
                assert message["ok"], message
                return message["result"]

    def rows(identifier, path=repo):
        result = listing(identifier, path)
        return {row["name"]: row for row in result["entries"]}

    def signs(identifier, path=repo):
        send(identifier, cmd="gitSigns", root=path)
        while True:
            message = receive()
            if message.get("id") == identifier:
                assert message["ok"], message
                return {row["name"]: row for row in message["result"]["entries"].values()}

    def action(identifier, command, paths, root=repo):
        send(identifier, cmd=command, root=root,
             paths=[{"path": path} for path in paths])
        while True:
            message = receive()
            if message.get("id") == identifier:
                return message

    try:
        assert receive().get("event") == "ready"
        initial = listing("list-initial")
        assert initial.get("inGitRepo") is True, initial

        initial_rows = signs("signs-initial")
        assert initial_rows["a.txt"]["gitStatus"] == 4, initial_rows["a.txt"]
        assert initial_rows["a.txt"]["gitUnstaged"] == 4, initial_rows["a.txt"]
        assert initial_rows["a.txt"]["gitStaged"] == 0, initial_rows["a.txt"]
        assert initial_rows["u.txt"]["gitUnstaged"] == 32, initial_rows["u.txt"]
        assert initial_rows["sub"]["gitUnstaged"] == 38, initial_rows["sub"]
        assert initial_rows["sub"].get("gitStagedCounts", "") == "", initial_rows["sub"]
        assert initial_rows["a.txt"]["gitUnstagedCounts"] == "0,0,1,0,0,0", initial_rows["a.txt"]

        staged = action("stage-1", "gitStage",
                        [os.path.join(repo, "a.txt"), os.path.join(repo, "sub")])
        assert staged["ok"] is True, staged
        after_stage = signs("signs-staged")
        assert after_stage["a.txt"]["gitStaged"] == 4, after_stage["a.txt"]
        assert after_stage["a.txt"]["gitUnstaged"] == 0, after_stage["a.txt"]
        assert after_stage["sub"]["gitStaged"] == 22, after_stage["sub"]
        assert after_stage["sub"]["gitUnstaged"] == 0, after_stage["sub"]
        assert after_stage["sub"]["gitStagedCounts"] == "0,1,1,0,1,0", after_stage["sub"]
        status = git(repo, "status", "--porcelain").stdout
        assert "M  a.txt" in status and "D  sub/d.txt" in status and "A  sub/new.txt" in status, status

        unstaged = action("unstage-1", "gitUnstage",
                          [os.path.join(repo, "a.txt"), os.path.join(repo, "sub")])
        assert unstaged["ok"] is True, unstaged
        after_unstage = signs("signs-unstaged")
        assert after_unstage["a.txt"]["gitStaged"] == 0, after_unstage["a.txt"]
        assert after_unstage["a.txt"]["gitUnstaged"] == 4, after_unstage["a.txt"]
        assert after_unstage["sub"]["gitStaged"] == 0, after_unstage["sub"]
        assert after_unstage["sub"]["gitUnstaged"] == 38, after_unstage["sub"]

        discarded = action("discard-1", "gitDiscard",
                           [os.path.join(repo, "a.txt"), os.path.join(repo, "sub"),
                            os.path.join(repo, "u.txt")])
        assert discarded["ok"] is True, discarded
        listed_after = rows("list-discarded")
        assert "u.txt" not in listed_after, listed_after
        after_discard = signs("signs-discarded")
        assert after_discard.get("a.txt", {}).get("gitStatus", 0) == 0, after_discard
        assert after_discard.get("sub", {}).get("gitStatus", 0) == 0, after_discard
        assert open(os.path.join(repo, "sub/c.txt"), encoding="utf-8").read() == "c\n"
        assert open(os.path.join(repo, "sub/d.txt"), encoding="utf-8").read() == "d\n"
        assert os.path.exists(os.path.join(repo, "sub/ignored.log"))
        assert not os.path.exists(os.path.join(repo, "sub/new.txt"))
        assert not os.path.exists(os.path.join(repo, "u.txt"))
        assert git(repo, "status", "--porcelain").stdout.strip() == ""

        # Folder-wide actions cover all staged/unstaged/untracked changes and
        # preserve ignored files.
        with open(os.path.join(repo, "a.txt"), "a", encoding="utf-8") as handle:
            handle.write("again\n")
        with open(os.path.join(sub, "c.txt"), "a", encoding="utf-8") as handle:
            handle.write("again\n")
        with open(os.path.join(repo, "u2.txt"), "w", encoding="utf-8") as handle:
            handle.write("untracked\n")
        with open(os.path.join(sub, "ignored.log"), "w", encoding="utf-8") as handle:
            handle.write("ignored again\n")
        staged_all = action("stage-all", "gitStageAll", [], root=repo)
        assert staged_all["ok"] is True, staged_all
        all_staged = signs("signs-all-staged")
        assert all_staged["a.txt"]["gitStaged"] == 4, all_staged
        assert all_staged["u2.txt"]["gitStaged"] == 16, all_staged
        unstaged_all = action("unstage-all", "gitUnstageAll", [], root=repo)
        assert unstaged_all["ok"] is True, unstaged_all
        all_unstaged = signs("signs-all-unstaged")
        assert all_unstaged["a.txt"]["gitUnstaged"] == 4, all_unstaged
        assert all_unstaged["u2.txt"]["gitUnstaged"] == 32, all_unstaged
        discard_all = action("discard-all", "gitDiscardAll", [], root=repo)
        assert discard_all["ok"] is True, discard_all
        all_discarded = signs("signs-all-discarded")
        assert all_discarded.get("a.txt", {}).get("gitStatus", 0) == 0, all_discarded
        assert all_discarded.get("u2.txt", {}).get("gitStatus", 0) == 0, all_discarded
        assert not os.path.exists(os.path.join(repo, "u2.txt"))
        assert os.path.exists(os.path.join(sub, "ignored.log"))
        assert git(repo, "status", "--porcelain").stdout.strip() == ""

        # git restore restores tracked worktree changes from the index and
        # leaves staged content and untracked files alone.
        with open(os.path.join(repo, "a.txt"), "a", encoding="utf-8") as handle:
            handle.write("restore me\n")
        with open(os.path.join(sub, "c.txt"), "a", encoding="utf-8") as handle:
            handle.write("staged part\n")
        git(repo, "add", "sub/c.txt")
        with open(os.path.join(sub, "c.txt"), "a", encoding="utf-8") as handle:
            handle.write("unstaged part\n")
        os.unlink(os.path.join(sub, "d.txt"))
        with open(os.path.join(repo, "u3.txt"), "w", encoding="utf-8") as handle:
            handle.write("still untracked\n")
        restored = action("restore-1", "gitRestore",
                          [os.path.join(repo, "a.txt"), os.path.join(sub, "c.txt"),
                           os.path.join(sub, "d.txt")])
        assert restored["ok"] is True, restored
        after_restore = signs("signs-restored")
        assert after_restore.get("a.txt", {}).get("gitStatus", 0) == 0, after_restore
        assert after_restore["sub"]["gitStaged"] == 4, after_restore
        assert after_restore["sub"]["gitUnstaged"] == 0, after_restore
        assert open(os.path.join(repo, "a.txt"), encoding="utf-8").read() == "a\n"
        assert open(os.path.join(sub, "c.txt"), encoding="utf-8").read() == "c\nstaged part\n"
        assert open(os.path.join(sub, "d.txt"), encoding="utf-8").read() == "d\n"
        assert os.path.exists(os.path.join(repo, "u3.txt"))

        with open(os.path.join(repo, "a.txt"), "a", encoding="utf-8") as handle:
            handle.write("restore all\n")
        restore_all = action("restore-all", "gitRestoreAll", [], root=repo)
        assert restore_all["ok"] is True, restore_all
        after_restore_all = signs("signs-restored-all")
        assert after_restore_all.get("a.txt", {}).get("gitStatus", 0) == 0, after_restore_all
        assert after_restore_all["sub"]["gitStaged"] == 4, after_restore_all
        assert os.path.exists(os.path.join(repo, "u3.txt"))

        with tempfile.TemporaryDirectory(prefix="vb-fm-plain-") as outside:
            non_repo = listing("list-plain", outside)
            assert non_repo.get("inGitRepo") is False, non_repo
            refused = action("discard-plain", "gitDiscard", [outside], root=outside)
            assert refused["ok"] is False, refused
    finally:
        proc.stdin.close()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()


with tempfile.TemporaryDirectory(prefix="vb-fm-git-actions-") as directory:
    repo = os.path.realpath(directory)
    sub = os.path.join(repo, "sub")
    os.mkdir(sub)
    git(repo, "init", "-q")
    with open(os.path.join(repo, ".gitignore"), "w", encoding="utf-8") as handle:
        handle.write("*.log\n")
    with open(os.path.join(repo, "a.txt"), "w", encoding="utf-8") as handle:
        handle.write("a\n")
    with open(os.path.join(sub, "c.txt"), "w", encoding="utf-8") as handle:
        handle.write("c\n")
    with open(os.path.join(sub, "d.txt"), "w", encoding="utf-8") as handle:
        handle.write("d\n")
    git(repo, "add", ".")
    git(repo, "commit", "-qm", "initial")
    with open(os.path.join(repo, "a.txt"), "a", encoding="utf-8") as handle:
        handle.write("changed\n")
    with open(os.path.join(repo, "sub/c.txt"), "a", encoding="utf-8") as handle:
        handle.write("changed\n")
    os.unlink(os.path.join(sub, "d.txt"))
    with open(os.path.join(sub, "new.txt"), "w", encoding="utf-8") as handle:
        handle.write("new\n")
    with open(os.path.join(repo, "u.txt"), "w", encoding="utf-8") as handle:
        handle.write("untracked\n")
    with open(os.path.join(sub, "ignored.log"), "w", encoding="utf-8") as handle:
        handle.write("ignored\n")
    check(sys.argv[1], repo)
