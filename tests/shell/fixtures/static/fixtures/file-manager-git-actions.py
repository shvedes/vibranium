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


def check_edge_cases(binary):
    with tempfile.TemporaryDirectory(prefix="vb-fm-git-edge-") as directory:
        repo = os.path.realpath(directory)
        folder = os.path.join(repo, "app", "[id]")
        nested = os.path.join(folder, "nested")
        summary = os.path.join(repo, "summary")
        d1 = os.path.join(repo, "d1")
        d2 = os.path.join(repo, "d2")
        os.makedirs(nested)
        os.makedirs(summary)
        os.makedirs(d1)
        os.makedirs(d2)
        git(repo, "init", "-q")
        names = ["a[1].txt", "a1.txt", "s*.txt", "sX.txt", "q?.txt", "qX.txt",
                 "!bang.txt", "bang.txt", "back\\slash.txt", "backslash.txt",
                 "rename-old.txt"]
        for name in names:
            with open(os.path.join(repo, name), "w", encoding="utf-8") as handle:
                handle.write("base\n")
        with open(os.path.join(folder, "file.txt"), "w", encoding="utf-8") as handle:
            handle.write("folder base\n")
        with open(os.path.join(nested, "deep.txt"), "w", encoding="utf-8") as handle:
            handle.write("deep base\n")
        with open(os.path.join(repo, "replace.txt"), "w", encoding="utf-8") as handle:
            handle.write("replace base\n")
        with open(os.path.join(d1, "inside.txt"), "w", encoding="utf-8") as handle:
            handle.write("inside\n")
        with open(os.path.join(d2, "other.txt"), "w", encoding="utf-8") as handle:
            handle.write("other\n")
        os.symlink("d1", os.path.join(repo, "linkdir"))
        for name in ["visible.txt", ".hidden.txt", "deleted.txt"]:
            with open(os.path.join(summary, name), "w", encoding="utf-8") as handle:
                handle.write(name + "\n")
        git(repo, "add", ".")
        git(repo, "commit", "-qm", "initial")

        proc = subprocess.Popen(
            [binary, "--vb-backend"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            text=True)
        lines = queue.Queue()

        def collect():
            for line in proc.stdout:
                lines.put(json.loads(line))
            lines.put(None)

        threading.Thread(target=collect, daemon=True).start()
        serial = [0]

        def receive():
            try:
                message = lines.get(timeout=5)
            except queue.Empty:
                raise AssertionError("backend did not answer") from None
            assert message is not None, "backend exited early"
            return message

        def request(command, **fields):
            serial[0] += 1
            identifier = "e%d" % serial[0]
            proc.stdin.write(json.dumps({"id": identifier, "cmd": command, **fields}) + "\n")
            proc.stdin.flush()
            while True:
                message = receive()
                if message.get("id") == identifier:
                    return message

        def signs(root=repo):
            message = request("gitSigns", root=root)
            assert message["ok"], message
            return (message["result"],
                    {row["path"]: row for row in message["result"]["entries"].values()})

        def action(command, paths, root=repo):
            return request(command, root=root, paths=[{"path": path} for path in paths])

        try:
            assert receive().get("event") == "ready"
            targets = ["a[1].txt", "s*.txt", "q?.txt", "!bang.txt", "back\\slash.txt"]
            siblings = {
                "a[1].txt": "a1.txt",
                "s*.txt": "sX.txt",
                "q?.txt": "qX.txt",
                "!bang.txt": "bang.txt",
                "back\\slash.txt": "backslash.txt",
            }
            for name in targets + list(siblings.values()):
                with open(os.path.join(repo, name), "a", encoding="utf-8") as handle:
                    handle.write("edit\n")
            for name in targets:
                path = os.path.join(repo, name)
                sibling = os.path.join(repo, siblings[name])
                staged = action("gitStage", [path])
                assert staged["ok"] is True, (name, staged)
                _, state = signs()
                assert state[path]["gitStaged"] == 4, (name, state.get(path))
                assert state[sibling]["gitStaged"] == 0, (name, state.get(sibling))
                assert state[sibling]["gitUnstaged"] == 4, (name, state.get(sibling))
                unstaged = action("gitUnstage", [path])
                assert unstaged["ok"] is True, (name, unstaged)
                _, state = signs()
                assert state[path]["gitStaged"] == 0, (name, state.get(path))
                assert state[path]["gitUnstaged"] == 4, (name, state.get(path))

            # A literal directory with glob metacharacters stages and unstages
            # its children for selected and folder-wide actions.
            folder_file = os.path.join(folder, "file.txt")
            deep_file = os.path.join(nested, "deep.txt")
            for path in (folder_file, deep_file):
                with open(path, "a", encoding="utf-8") as handle:
                    handle.write("edit\n")
            staged_folder = action("gitStage", [folder])
            assert staged_folder["ok"] is True, staged_folder
            _, state = signs()
            assert state[folder_file]["gitStaged"] == 4, state.get(folder_file)
            assert state[deep_file]["gitStaged"] == 4, state.get(deep_file)
            unstaged_folder = action("gitUnstage", [folder])
            assert unstaged_folder["ok"] is True, unstaged_folder
            _, state = signs()
            assert state[folder_file]["gitStaged"] == 0, state.get(folder_file)
            assert state[deep_file]["gitStaged"] == 0, state.get(deep_file)
            staged_all = request("gitStageAll", root=folder)
            assert staged_all["ok"] is True, staged_all
            _, state = signs()
            assert state[folder_file]["gitStaged"] == 4, state.get(folder_file)
            assert state[deep_file]["gitStaged"] == 4, state.get(deep_file)
            unstaged_all = request("gitUnstageAll", root=folder)
            assert unstaged_all["ok"] is True, unstaged_all
            _, state = signs()
            assert state[folder_file]["gitStaged"] == 0, state.get(folder_file)
            assert state[deep_file]["gitStaged"] == 0, state.get(deep_file)
            with open(os.path.join(nested, "extra.txt"), "w", encoding="utf-8") as handle:
                handle.write("extra\n")
            discard_all = request("gitDiscardAll", root=folder)
            assert discard_all["ok"] is True, discard_all
            _, state = signs()
            assert state.get(folder_file, {}).get("gitStatus", 0) == 0, state.get(folder_file)
            assert state.get(deep_file, {}).get("gitStatus", 0) == 0, state.get(deep_file)
            assert not os.path.exists(os.path.join(nested, "extra.txt"))
            assert open(folder_file, encoding="utf-8").read() == "folder base\n"
            assert open(deep_file, encoding="utf-8").read() == "deep base\n"

            # Discarding a literal special-character path touches only it.
            for name in targets:
                path = os.path.join(repo, name)
                sibling = os.path.join(repo, siblings[name])
                discarded = action("gitDiscard", [path])
                assert discarded["ok"] is True, (name, discarded)
                _, state = signs()
                assert state.get(path, {}).get("gitStatus", 0) == 0, (name, state)
                assert state[sibling]["gitUnstaged"] == 4, (name, state.get(sibling))

            # Restoring the same literal paths leaves unrelated siblings alone.
            for name in targets:
                with open(os.path.join(repo, name), "a", encoding="utf-8") as handle:
                    handle.write("restore edit\n")
            restored = action("gitRestore", [os.path.join(repo, name) for name in targets])
            assert restored["ok"] is True, restored
            _, state = signs()
            for name in targets:
                assert state.get(os.path.join(repo, name), {}).get("gitStatus", 0) == 0, (name, state)
                assert state[os.path.join(repo, siblings[name])]["gitUnstaged"] == 4, (name, state)

            # Symlinks to folders and files replaced by folders still act on
            # the literal path, not just its children.
            git(repo, "reset", "--hard", "-q")
            linkdir = os.path.join(repo, "linkdir")
            os.unlink(linkdir)
            os.symlink("d2", linkdir)
            staged_link = action("gitStage", [linkdir])
            assert staged_link["ok"] is True, staged_link
            _, state = signs()
            assert state[linkdir]["gitStaged"] & 4, state.get(linkdir)
            unstaged_link = action("gitUnstage", [linkdir])
            assert unstaged_link["ok"] is True, unstaged_link
            _, state = signs()
            assert state[linkdir]["gitStaged"] == 0, state.get(linkdir)
            assert state[linkdir]["gitUnstaged"] & 4, state.get(linkdir)
            discarded_link = action("gitDiscard", [linkdir])
            assert discarded_link["ok"] is True, discarded_link
            assert os.readlink(linkdir) == "d1"
            os.unlink(linkdir)
            os.symlink("d2", linkdir)
            restored_link = action("gitRestore", [linkdir])
            assert restored_link["ok"] is True, restored_link
            assert os.readlink(linkdir) == "d1"
            newlink = os.path.join(repo, "newlink")
            os.symlink("d1", newlink)
            new_link = action("gitStage", [newlink])
            assert new_link["ok"] is True, new_link
            _, state = signs()
            assert state[newlink]["gitStaged"] & 16, state.get(newlink)
            assert action("gitUnstage", [newlink])["ok"] is True
            assert action("gitDiscard", [newlink])["ok"] is True
            assert not os.path.lexists(newlink)

            replace_path = os.path.join(repo, "replace.txt")
            os.unlink(replace_path)
            os.makedirs(replace_path)
            with open(os.path.join(replace_path, "new.txt"), "w", encoding="utf-8") as handle:
                handle.write("new\n")
            discarded_replace = action("gitDiscard", [replace_path])
            assert discarded_replace["ok"] is True, discarded_replace
            assert os.path.isfile(replace_path)
            assert open(replace_path, encoding="utf-8").read() == "replace base\n"

            # Renames report the new visible path, and discarding or restoring
            # one addresses both the old and new path so the old file returns.
            git(repo, "mv", "rename-old.txt", "rename-new.txt")
            _, state = signs()
            new_path = os.path.join(repo, "rename-new.txt")
            old_path = os.path.join(repo, "rename-old.txt")
            assert old_path not in state, state
            assert state[new_path]["gitStaged"] & 8, state.get(new_path)
            discarded_rename = action("gitDiscard", [new_path])
            assert discarded_rename["ok"] is True, discarded_rename
            assert os.path.isfile(old_path) and not os.path.exists(new_path)
            os.rename(old_path, new_path)
            restored_rename = action("gitRestore", [new_path])
            assert restored_rename["ok"] is True, restored_rename
            assert os.path.isfile(old_path)
            os.unlink(new_path)
            os.rename(old_path, new_path)
            discarded_move = action("gitDiscard", [new_path])
            assert discarded_move["ok"] is True, discarded_move
            assert os.path.isfile(old_path) and not os.path.exists(new_path)
            git(repo, "reset", "--hard", "-q")
            git(repo, "clean", "-fdq")

            # A new untracked file at the old name of a rename must survive
            # Discard on the new name.
            git(repo, "mv", "rename-old.txt", "rename-new.txt")
            with open(old_path, "w", encoding="utf-8") as handle:
                handle.write("NEWWORK\n")
            guarded_rename = action("gitDiscard", [new_path])
            assert guarded_rename["ok"] is True, guarded_rename
            assert not os.path.exists(new_path)
            assert open(old_path, encoding="utf-8").read() == "NEWWORK\n"
            git(repo, "reset", "--hard", "-q")
            git(repo, "clean", "-fdq")

            # Whole-folder summary counts hidden and deleted entries that have
            # no visible row in the listing.
            with open(os.path.join(summary, "visible.txt"), "a", encoding="utf-8") as handle:
                handle.write("edit\n")
            with open(os.path.join(summary, ".hidden.txt"), "a", encoding="utf-8") as handle:
                handle.write("edit\n")
            os.unlink(os.path.join(summary, "deleted.txt"))
            with open(os.path.join(summary, ".env"), "w", encoding="utf-8") as handle:
                handle.write("secret\n")
            result, state = signs(summary)
            expected = {"staged": 0, "unstaged": 3, "untracked": 1,
                        "conflicts": 0, "restorable": 3}
            actual = {key: result["summary"].get(key) for key in expected}
            assert actual == expected, (actual, result)

            # Search skips the Git probe when the signs preference is off.
            off = request("search", root=repo, query="visible", showHidden=True,
                          limit=100, gitSigns=False)
            assert off["ok"], off
            visible = next(row for row in off["result"]["entries"]
                           if row["name"] == "visible.txt")
            assert visible["gitStatus"] == 0, visible
            on = request("search", root=repo, query="visible", showHidden=True,
                         limit=100, gitSigns=True)
            assert on["ok"], on
            visible = next(row for row in on["result"]["entries"]
                           if row["name"] == "visible.txt")
            assert visible["gitStatus"] & 4, visible

            # A repository opened through a symlink keeps the visible path
            # identity the rows and selection already use.
            with tempfile.TemporaryDirectory(prefix="vb-fm-git-link-") as outer:
                link = os.path.join(outer, "link")
                os.symlink(repo, link)
                linked_result, linked_state = signs(link)
                linked_file = os.path.join(link, "summary", "visible.txt")
                assert linked_result["available"] is True, linked_result
                assert linked_file in linked_state, (linked_file, linked_state.keys())
                assert linked_state[linked_file]["gitUnstaged"] == 4, linked_state[linked_file]
        finally:
            proc.stdin.close()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()


check_edge_cases(sys.argv[1])
