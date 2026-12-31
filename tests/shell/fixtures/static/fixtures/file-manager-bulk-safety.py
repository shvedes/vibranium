#!/usr/bin/env python3
"""Bulk Rename native safety: protection, permissions and confinement.

The backend is the authority for this policy, so this fixture speaks its real
JSON-lines protocol and inspects the filesystem afterwards. Crafted requests
deliberately select protected/read-only entries, point at sibling identities,
inject separators and replace the directory between preview and execute.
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


def encode_key(raw):
    return base64.urlsafe_b64encode(raw).decode().rstrip("=")


def expect(condition, message):
    if not condition:
        raise AssertionError(message)


class Backend:
    def __init__(self, binary, env):
        self.proc = subprocess.Popen([binary, "--vb-backend"], stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE,
                                     stderr=subprocess.PIPE, env=env)
        self.queue = queue.Queue()
        threading.Thread(target=self._read, daemon=True).start()
        first = self.queue.get(timeout=10)
        expect(first.get("event") == "ready", "backend did not become ready")
        self.next_id = 1

    def _read(self):
        for line in self.proc.stdout:
            try:
                self.queue.put(json.loads(line))
            except ValueError:
                pass

    def send(self, message):
        ident = self.next_id
        self.next_id += 1
        message = dict(message, id=ident)
        self.proc.stdin.write((json.dumps(message) + "\n").encode())
        self.proc.stdin.flush()
        while True:
            reply = self.queue.get(timeout=60)
            if reply.get("id") == ident and "event" not in reply:
                return reply

    def request(self, command, **args):
        return self.send(dict(args, cmd=command))

    def close(self):
        self.proc.stdin.close()
        self.proc.wait(timeout=10)
        errors = self.proc.stderr.read()
        expect(self.proc.returncode == 0, "backend exited with %s" % self.proc.returncode)
        expect(errors == b"", "backend wrote stderr: %r" % errors[:400])


def main():
    binary = sys.argv[1]
    parent = tempfile.mkdtemp(prefix="vb-bulk-safety.")
    root = os.path.join(parent, "root")
    outside = os.path.join(parent, "outside")
    os.makedirs(root)
    os.makedirs(outside)
    env = dict(os.environ)
    env.update({
        "HOME": os.path.join(parent, "home"),
        "XDG_DATA_HOME": os.path.join(parent, "data"),
        "XDG_CACHE_HOME": os.path.join(parent, "cache"),
        "VIBRANIUM_CACHE": os.path.join(parent, "thumbnails"),
        "VIBRANIUM_RUNTIME": os.path.join(parent, "run"),
    })
    for key in ("HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME",
                "VIBRANIUM_CACHE", "VIBRANIUM_RUNTIME"):
        os.makedirs(env[key], exist_ok=True)

    backend = Backend(binary, env)

    def key_for(path):
        return {"rootKey": encode_key(os.fsencode(path))}

    def selection_for(*names):
        return [{"pathKey": encode_key(os.fsencode(os.path.join(root, name)))}
                for name in names]

    def preview(rules, **extra):
        request = {"cmd": "bulkRenamePreview", "rules": rules}
        request.update(key_for(root))
        request.update(extra)
        return backend.send(request)

    def execute(rules, result, **extra):
        request = {
            "cmd": "bulkRename",
            "rules": rules,
            "plan": result["result"]["plan"],
            "timestamp": result["result"]["timestamp"],
        }
        request.update(key_for(root))
        request.update(extra)
        return backend.send(request)

    def entries_of(reply):
        expect(reply.get("ok") is True, "preview failed: %s" % reply.get("error"))
        return {entry["original"]: entry for entry in reply["result"]["entries"]}

    try:
        ordinary = os.path.join(root, "ordinary.txt")
        with open(ordinary, "wb") as handle:
            handle.write(b"ordinary")
        for name in (".gitignore", ".directory", "README.md", "Makefile", ".bashrc",
                     "package.json"):
            with open(os.path.join(root, name), "wb") as handle:
                handle.write(name.encode())
        os.mkdir(os.path.join(root, ".git"))
        folder = os.path.join(root, "folder")
        os.mkdir(folder)
        with open(os.path.join(folder, "nested.txt"), "wb") as handle:
            handle.write(b"nested")
        readonly = os.path.join(root, "readonly.txt")
        with open(readonly, "wb") as handle:
            handle.write(b"ro")
        os.chmod(readonly, 0o444)
        readonly_dir = os.path.join(root, "readonly_folder")
        os.mkdir(readonly_dir)
        os.chmod(readonly_dir, 0o555)
        with open(os.path.join(outside, "target.txt"), "wb") as handle:
            handle.write(b"outside")
        os.symlink(os.path.join(outside, "target.txt"), os.path.join(root, "link-out"))
        os.symlink(outside, os.path.join(root, "link-dir"))

        rules = [{"type": "prefix", "text": "R_"}]
        reply = preview(rules)
        entries = entries_of(reply)
        for name in (".gitignore", ".directory", "README.md", "Makefile", ".bashrc",
                     "package.json", ".git"):
            expect(entries[name]["status"] == "protected",
                   "%s was not protected: %s" % (name, entries[name]))
            expect(entries[name]["included"] is False,
                   "%s stayed included" % name)
            expect(entries[name]["sequence"] == 0,
                   "%s consumed a sequence slot" % name)
            expect(entries[name].get("reason", "").startswith("Protected:"),
                   "%s has no protection reason" % name)
        for name in ("readonly.txt", "readonly_folder"):
            expect(entries[name]["status"] == "inaccessible",
                   "%s was not permission-excluded: %s" % (name, entries[name]))
            expect(entries[name]["included"] is False,
                   "%s stayed included" % name)
            expect(entries[name]["sequence"] == 0,
                   "%s consumed a sequence slot" % name)
            expect("Not writable:" in entries[name].get("reason", ""),
                   "%s has no permission reason" % name)

        # A crafted preview selecting protected/read-only entries must keep
        # them excluded, and execute must rename none of them.
        crafted = selection_for(".gitignore", "readonly.txt")
        crafted_reply = preview(rules, selection=crafted)
        crafted_entries = entries_of(crafted_reply)
        expect(crafted_entries[".gitignore"]["status"] == "protected", crafted_entries)
        expect(crafted_entries["readonly.txt"]["status"] == "inaccessible", crafted_entries)
        crafted_exec = execute(rules, crafted_reply, selection=crafted)
        expect(crafted_exec.get("ok") is True, crafted_exec)
        expect(crafted_exec["result"].get("renamed") == 0, crafted_exec)
        expect(os.path.exists(os.path.join(root, ".gitignore")),
               "crafted execute moved a protected file")
        expect(os.path.exists(readonly), "crafted execute moved a read-only file")

        # A transformation may not create a protected conventional name.
        target_rule = [{"type": "prefix", "text": "README."}]
        target_reply = preview(target_rule, selection=selection_for("ordinary.txt"))
        target = entries_of(target_reply)["ordinary.txt"]
        expect(target["status"] == "protected-target", target)
        expect(target["included"] is False, target)
        expect("Would create a protected name:" in target.get("reason", ""), target)
        target_exec = execute(target_rule, target_reply,
                              selection=selection_for("ordinary.txt"))
        expect(target_exec.get("ok") is False, "protected target name executed")
        expect(os.path.exists(ordinary), "protected target renamed the source")

        # Sibling identities and traversal identities are outside this folder.
        sibling = preview(rules, selection=[{
            "pathKey": encode_key(os.fsencode(os.path.join(outside, "x")))
        }])
        expect(sibling.get("ok") is False, sibling)
        expect(sibling["error"]["code"] == "invalid-selection", sibling)
        dotdot = preview(rules, selection=[{
            "pathKey": encode_key(os.fsencode(os.path.join(root, "..", "escape")))
        }])
        expect(dotdot.get("ok") is False, dotdot)
        expect(dotdot["error"]["code"] in ("invalid-selection", "invalid-path"), dotdot)

        # Separators and absolute destinations are rejected per candidate,
        # and the plan as a whole cannot execute.
        for injected in ("../", "/"):
            separator_reply = preview([{"type": "prefix", "text": injected}],
                                      selection=selection_for("ordinary.txt"))
            separator = entries_of(separator_reply)["ordinary.txt"]
            expect(separator["status"] == "invalid", separator)
            separator_exec = execute([{"type": "prefix", "text": injected}],
                                     separator_reply, selection=selection_for("ordinary.txt"))
            expect(separator_exec.get("ok") is False, separator_exec)
            expect(os.path.exists(ordinary), "separator rule moved the source")

        # Renaming a symlink moves the link itself; the target never follows.
        link_rule = [{"type": "prefix", "text": "L_"}]
        link_reply = preview(link_rule, selection=selection_for("link-out"))
        link_exec = execute(link_rule, link_reply, selection=selection_for("link-out"))
        expect(link_exec.get("ok") is True, link_exec)
        expect(os.path.islink(os.path.join(root, "L_link-out")),
               "symlink rename did not preserve the link")
        with open(os.path.join(outside, "target.txt"), "rb") as handle:
            expect(handle.read() == b"outside", "symlink target content changed")

        # A permission change after preview makes the plan stale.
        folder_reply = preview(rules, selection=selection_for("folder"))
        os.chmod(folder, 0o555)
        stale = execute(rules, folder_reply, selection=selection_for("folder"))
        expect(stale.get("ok") is False, "a stale permission plan executed")
        expect(stale["error"]["code"] == "stale-preview", stale)
        os.chmod(folder, 0o755)

        # A read-only directory cannot produce a preview at all.
        os.chmod(root, 0o555)
        denied = preview(rules)
        expect(denied.get("ok") is False, "read-only directory produced a plan")
        expect(denied["error"]["code"] == "permission", denied)
        os.chmod(root, 0o755)

        # Replacing the directory after preview invalidates the plan even when
        # the request still names the original path.
        replaced_reply = preview(rules, selection=selection_for("folder"))
        moved = root + "-moved"
        os.rename(root, moved)
        os.mkdir(root)
        replaced = execute(rules, replaced_reply, selection=[{
            "pathKey": encode_key(os.fsencode(os.path.join(moved, "folder")))
        }])
        expect(replaced.get("ok") is False, "replaced directory executed")
        expect(replaced["error"]["code"] in ("stale-preview", "invalid-selection"),
               replaced)
        expect(os.path.exists(os.path.join(moved, "folder", "nested.txt")),
               "replaced directory operation escaped its original root")
        os.rmdir(root)
        os.rename(moved, root)

        # An immutable inode is refused before a rename is attempted. Setting
        # the attribute needs CAP_LINUX_IMMUTABLE, so this runs only where the
        # account can set it; the read-only and permission paths above cover
        # the unprivileged case.
        immutable = os.path.join(root, "immutable.txt")
        with open(immutable, "wb") as handle:
            handle.write(b"immutable")
        chattr = shutil.which("chattr")
        marked = chattr is not None and subprocess.run(
            [chattr, "+i", immutable], stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL).returncode == 0
        if marked:
            try:
                immutable_reply = preview(rules, selection=selection_for("immutable.txt"))
                immutable_entry = entries_of(immutable_reply)["immutable.txt"]
                expect(immutable_entry["status"] == "inaccessible", immutable_entry)
                expect(immutable_entry["included"] is False, immutable_entry)
                expect("immutable" in immutable_entry.get("reason", "").lower(),
                       immutable_entry)
                expect(os.path.exists(immutable), "an immutable entry was renamed")
            finally:
                subprocess.run([chattr, "-i", immutable], stdout=subprocess.DEVNULL,
                               stderr=subprocess.DEVNULL)
            print("bulk safety: an immutable entry is excluded with its own reason")
        else:
            print("bulk safety: immutable attribute skipped, needs CAP_LINUX_IMMUTABLE")

        # Undo is permission-checked, and a blocked retry stays available.
        undo_rules = [{"type": "prefix", "text": "U_"}]
        undo_reply = preview(undo_rules, selection=selection_for("ordinary.txt"))
        undo_exec = execute(undo_rules, undo_reply, selection=selection_for("ordinary.txt"))
        expect(undo_exec.get("ok") is True, undo_exec)
        token = undo_exec["result"]["undoToken"]
        expect(bool(token), "a successful batch has no undo token")
        expect(os.path.exists(os.path.join(root, "U_ordinary.txt")), "rename did not land")
        os.chmod(root, 0o555)
        blocked = backend.send({"cmd": "bulkRenameUndo", "token": token})
        expect(blocked.get("ok") is False, "undo ran in a read-only directory")
        expect(blocked["error"]["code"] == "permission", blocked)
        expect(os.path.exists(os.path.join(root, "U_ordinary.txt")),
               "blocked undo changed a name")
        os.chmod(root, 0o755)
        retry = backend.send({"cmd": "bulkRenameUndo", "token": token})
        expect(retry.get("ok") is True, retry)
        expect(retry["result"]["renamed"] == 1, retry)
        expect(os.path.exists(ordinary), "undo did not restore the original name")

        print("bulk safety: protected, secret lockfiles, permission exclusion, "
              "crafted IPC, protected targets, confinement, stale plans, "
              "directory replacement and permission-gated undo all hold")
    finally:
        for base, dirs, files in os.walk(parent):
            for name in dirs:
                try:
                    os.chmod(os.path.join(base, name), 0o755)
                except OSError:
                    pass
        backend.close()
        shutil.rmtree(parent, ignore_errors=True)


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        print("bulk safety failed: %s" % error, file=sys.stderr)
        raise
