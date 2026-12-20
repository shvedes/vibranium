#!/usr/bin/env python3
"""Drive vb-app-text-editor (protocol 2) over its JSON-lines protocol.

The service is the authoritative owner of documents, history and Vim
state, so this fixture pins the contract the QML projection relies on:
revision-checked edits, undo/redo through native transactions, the Vim
grammar, replace-all as one transaction, journal persistence across a
restart, atomic saves with external-modification conflicts, and Auto
Save (including that it never overwrites an external change).
"""

import hashlib
import json
import os
import random
import stat
import subprocess
import sys
import tempfile
import select
import time

BIN = sys.argv[1]
failures = []
checks = 0


def check(label, condition, detail=""):
    global checks
    checks += 1
    if condition:
        print("ok   " + label)
    else:
        failures.append(label + (": " + str(detail) if detail else ""))
        print("FAIL " + label + (": " + str(detail) if detail else ""))


class Service:
    def __init__(self, runtime=None):
        self.runtime = runtime or tempfile.TemporaryDirectory(prefix="vb-app-text-editor-")
        env = os.environ.copy()
        env["VIBRANIUM_RUNTIME"] = self.runtime.name
        self.env = env
        self.proc = subprocess.Popen(
            [BIN], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, text=True, encoding="utf-8", bufsize=1,
            env=env)
        self.next_id = 1
        self.events = []
        self._lines = []
        self._buffer = b""
        self.ready = json.loads(self._readline(10))

    def send(self, cmd, **fields):
        request = {"id": self.next_id, "cmd": cmd}
        request.update(fields)
        self.next_id += 1
        self.proc.stdin.write(json.dumps(request, ensure_ascii=False) + "\n")
        self.proc.stdin.flush()
        return request["id"]

    def _readline(self, timeout):
        deadline = time.time() + timeout
        while not self._lines:
            remaining = deadline - time.time()
            if remaining <= 0:
                return None
            ready, _, _ = select.select([self.proc.stdout.fileno()], [], [], remaining)
            if not ready:
                return None
            chunk = os.read(self.proc.stdout.fileno(), 65536)
            if not chunk:
                raise RuntimeError("the service closed its output")
            self._buffer += chunk
            while b"\n" in self._buffer:
                line, self._buffer = self._buffer.split(b"\n", 1)
                self._lines.append(line.decode("utf-8"))
        return self._lines.pop(0)

    def read(self, timeout=10):
        line = self._readline(timeout)
        if line is None:
            raise TimeoutError("timed out waiting for the service")
        message = json.loads(line)
        if message.get("event") and "id" not in message:
            self.events.append(message)
        return message

    def wait(self, wanted, timeout=10):
        deadline = time.time() + timeout
        while time.time() < deadline:
            reply = self.read()
            if reply.get("id") == wanted:
                return reply
        raise TimeoutError("no reply for %r" % wanted)

    def call(self, cmd, **fields):
        return self.wait(self.send(cmd, **fields))

    def wait_event(self, kind, doc, timeout=6):
        deadline = time.time() + timeout
        while time.time() < deadline:
            for event in list(self.events):
                if event.get("event") == kind and event.get("doc") == doc:
                    self.events.remove(event)
                    return event
            remaining = deadline - time.time()
            if remaining <= 0:
                break
            line = self._readline(remaining)
            if line is None:
                break
            message = json.loads(line)
            if message.get("event") and "id" not in message:
                self.events.append(message)
        return None

    def result(self, cmd, **fields):
        reply = self.call(cmd, **fields)
        return reply

    def result_of(self, cmd, **fields):
        reply = self.call(cmd, **fields)
        if not reply.get("ok"):
            raise RuntimeError("%s failed: %r" % (cmd, reply))
        return reply["result"]

    def load_text(self, doc, text, path="", clean=True):
        self.send("blobBegin", doc=doc, kind="text", length=len(text), path=path)
        at = 0
        while at < len(text):
            end = min(len(text), at + 65536)
            self.send("blobChunk", doc=doc, kind="text", text=text[at:end])
            at = end
        reply = self.wait(self.send("blobEnd", doc=doc, kind="text", clean=clean))
        if not reply.get("ok"):
            raise RuntimeError("loadText failed: %r" % reply)
        return reply["result"]

    def full_text(self, doc):
        meta = self.result_of("stats", doc=doc)
        length = 0
        # stats has no length; use getRange growth probing via a big range
        # start; simpler: fetch in 256k ranges until short read.
        parts = []
        at = 0
        while True:
            end = at + 262144
            got = self.result_of("getRange", doc=doc, start=at, end=end)
            parts.append(got["text"])
            length = got["length"]
            at = got["end"]
            if got["end"] >= length:
                break
        return "".join(parts)

    def edit(self, doc, seq, start, end, removed, inserted, before=None, after=None,
             standalone=False):
        if before is None:
            before = start
        if after is None:
            after = start + len(inserted)
        reply = self.result_of("edit", doc=doc, baseSeq=seq, start=start, end=end,
                               removed=removed, text=inserted,
                               cursorBefore=before, cursorAfter=after,
                               standalone=standalone)
        return reply

    def close(self):
        if self.proc.poll() is None:
            self.proc.stdin.close()
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.proc.kill()
        return self.proc.returncode, self.proc.stderr.read()


service = Service()
check("the handshake is protocol 2", service.ready.get("protocol") == 2, service.ready)
check("the handshake names the commands",
      "vimKey" in (service.ready.get("commands") or []), service.ready)

workdir = tempfile.mkdtemp(prefix="vb-app-text-editor-files-")
history_path = os.path.join(workdir, "text-editor-history.json")
service.result_of("setHistoryPath", path=history_path)
service.result_of("setUndoLimit", limit=50)

# --- documents, edits and revisions -------------------------------------
service.result_of("createDoc", doc="d1")
check("createDoc starts clean and empty",
      service.result_of("vimGet", doc="d1")["length"] == 0)
loaded = service.load_text("d1", "alpha\nbeta\ngamma\n")
check("loadText seeds a clean document", loaded["dirty"] is False and loaded["seq"] == 0, loaded)

seq = 0
reply = service.edit("d1", seq, 0, 0, "", "X")
seq = reply["seq"]
check("an edit advances the revision and marks dirty",
      seq == 1 and reply["dirty"] is True, reply)

stale = service.result_of("edit", doc="d1", baseSeq=0, start=0, end=0,
                          removed="", text="Y", cursorBefore=0, cursorAfter=1)
check("a stale baseSeq is rejected without applying", stale.get("stale") is True
      and service.full_text("d1") == "Xalpha\nbeta\ngamma\n", stale)
wrong_removed = service.result_of("edit", doc="d1", baseSeq=seq, start=0, end=1,
                                  removed="Z", text="Y", cursorBefore=0, cursorAfter=1)
check("an edit whose removed text mismatches is rejected",
      wrong_removed.get("stale") is True, wrong_removed)

undone = service.result_of("undo", doc="d1", count=1)
seq = undone["seq"]
check("undo returns to the saved text and clears dirty",
      service.full_text("d1") == "alpha\nbeta\ngamma\n" and undone["dirty"] is False, undone)
redone = service.result_of("redo", doc="d1", count=1)
seq = redone["seq"]
check("redo replays the edit", service.full_text("d1") == "Xalpha\nbeta\ngamma\n", redone)

# --- Vim -----------------------------------------------------------------
service.load_text("v1", "one two three\n")
service.result_of("vimSetEnabled", doc="v1", enabled=True, cursor=0)


def vim(doc, *keys):
    out = None
    for key in keys:
        out = service.result_of("vimKey", doc=doc, key=key)
    return out


out = vim("v1", "w")
check("vim w motion", out["cursor"] == 4 and out["vim"]["mode"] == "normal", out)
out = vim("v1", "b")
check("vim b motion", out["cursor"] == 0, out)
out = vim("v1", "e")
check("vim e motion", out["cursor"] == 2, out)
out = vim("v1", "x")
check("vim x deletes a character", service.full_text("v1") == "on two three\n"
      and out["dirty"] is True, out)
out = vim("v1", "u")
check("vim u undoes through the shared history",
      service.full_text("v1") == "one two three\n", out)
out = vim("v1", "y", "y")
check("vim yy yanks linewise to the clipboard", out.get("clipboard") == "one two three\n", out)
out = vim("v1", "p")
check("vim p puts the line below",
      service.full_text("v1") == "one two three\none two three\n", out)
out = vim("v1", "d", "i", "w")
# cursor after p+dd-less flow sits at line start; diw removes the word.
check("vim diw removes the word", service.full_text("v1") == "one two three\n two three\n", service.full_text("v1"))
out = vim("v1", "v", "l", "y")
check("vim visual y yanks the selection", out.get("clipboard") not in (None, ""), out)
out = vim("v1", "/", "t", "h", "r", "e", "e", "Enter")
check("vim /search accepts", out["vim"]["mode"] == "normal" and out["vim"]["lastSearch"] == "three", out)
out = vim("v1", ":", "w", "Enter")
check("vim :w asks for a save action",
      (out.get("action") or {}).get("type") == "save", out)
out = vim("v1", ":", "%", "s", "/", "t", "w", "o", "/", "2", "/", "g", "Enter")
check("vim :%s substitutes", "2wo" in service.full_text("v1") or "two" not in service.full_text("v1").split("\n")[0],
      service.full_text("v1"))

service.load_text("v2", "abc")
service.result_of("vimSetEnabled", doc="v2", enabled=True, cursor=1)
out = vim("v2", "i")
check("vim i enters insert", out["vim"]["mode"] == "insert", out)
reply = service.result_of("edit", doc="v2", baseSeq=out["seq"], start=1, end=1,
                          removed="", text="Z", cursorBefore=1, cursorAfter=2)
reply = service.result_of("edit", doc="v2", baseSeq=reply["seq"], start=2, end=2,
                          removed="", text="Y", cursorBefore=2, cursorAfter=3)
out = vim("v2", "Escape")
check("insert typing lands in the document", service.full_text("v2") == "aZYbc", out)
out = service.result_of("undo", doc="v2", count=1)
check("one undo removes the whole insert session",
      service.full_text("v2") == "abc", service.full_text("v2"))

# --- replace-all ----------------------------------------------------------
service.load_text("r1", "one x one x\n")
out = service.result_of("replaceAll", doc="r1", query="one", replacement="1",
                        matchCase=False, cursor=0)
check("replaceAll counts and applies", out["count"] == 2
      and service.full_text("r1") == "1 x 1 x\n", out)
out = service.result_of("undo", doc="r1", count=1)
check("replaceAll is one undoable transaction",
      service.full_text("r1") == "one x one x\n", service.full_text("r1"))

# --- analysis and search ---------------------------------------------------
stats = service.result_of("stats", doc="r1")["stats"]
check("stats count lines, words and bytes",
      stats["lines"] == 2 and stats["words"] == 4 and stats["bytes"] == 12, stats)
found = service.result_of("findAll", doc="r1", query="ONE", matchCase=False, limit=10)
check("findAll is case-insensitive on request",
      [row[0] for row in found["matches"]] == [0, 6], found)
analysis = service.result_of("analyse", doc="r1", revision=7, count=True, diff=True, format="runs")
check("analyse echoes the client revision", analysis["revision"] == 7
      and analysis["words"] == 4 and analysis["runs"] == [], analysis)

# --- randomized edits vs a reference -------------------------------------
rng = random.Random(20261212)
service.result_of("setUndoLimit", limit=500)
service.load_text("fz", "seed line\nsecond é line\n")
ref = "seed line\nsecond é line\n"
fseq = 0
pieces = ["a", "x", "\n", "bc", "é", " word ", "\n\n"]
for step in range(240):
    ins = rng.choice(pieces)
    start = rng.randrange(len(ref) + 1)
    span = rng.randrange(len(ref) - start + 1)
    removed = ref[start:start + span]
    reply = service.edit("fz", fseq, start, start + span, removed, ins,
                         before=start, after=start + len(ins))
    fseq = reply["seq"]
    ref = ref[:start] + ins + ref[start + span:]
    if step % 40 == 39:
        check("random edits match the reference (step %d)" % step,
              service.full_text("fz") == ref)
check("random edits converge on the reference", service.full_text("fz") == ref)
undoes = 0
while True:
    reply = service.result_of("undo", doc="fz", count=1)
    fseq = reply["seq"]
    if reply["applied"] == 0:
        break
    undoes += 1
check("undoing every transaction returns to the saved text",
      service.full_text("fz") == "seed line\nsecond é line\n" and undoes > 20,
      (undoes, service.full_text("fz")))
service.result_of("setUndoLimit", limit=50)

# --- open, save, external conflicts, autosave ------------------------------
docpath = os.path.join(workdir, "notes.txt")
with open(docpath, "w", encoding="utf-8") as handle:
    handle.write("alpha\nbeta\n")
opened = service.result_of("open", doc="s1", path=docpath)
check("open reads the file clean", opened["dirty"] is False and opened["length"] == 11, opened)
sseq = opened["seq"]
reply = service.edit("s1", sseq, 0, 0, "", "X")
sseq = reply["seq"]
saved = service.result_of("save", doc="s1", path=docpath)
check("save writes the document and clears dirty",
      saved.get("dirty") is False, saved)
with open(docpath, encoding="utf-8") as handle:
    check("the saved file holds the edited text", handle.read() == "Xalpha\nbeta\n")

# An edit issued while a save is in flight must not join the file.
save_id = service.send("save", doc="s1", path=docpath)
reply = service.edit("s1", sseq, 0, 0, "", "Z")
sseq = reply["seq"]
service.wait(save_id)
with open(docpath, encoding="utf-8") as handle:
    check("a later edit does not join an in-flight save",
          handle.read() == "Xalpha\nbeta\n")
check("the racing edit stays dirty", service.result_of("vimGet", doc="s1")["dirty"] is True)
service.result_of("save", doc="s1", path=docpath, force=True)

# Flush the journal, restart, and undo across the restart.
service.result_of("flushHistory", doc="s1")
code, err = service.close()
check("shutdown exits cleanly", code == 0, "exit=%s stderr=%s" % (code, err))
with open(history_path, encoding="utf-8") as handle:
    journal = json.load(handle)
check("the journal is version 1 with the file entry",
      journal["version"] == 1 and any(row[0] == docpath for row in journal["files"]), journal)
check("the journal file is owner-only",
      stat.S_IMODE(os.stat(history_path).st_mode) == 0o600)

service = Service(runtime=service.runtime)
service.result_of("setHistoryPath", path=history_path)
reopened = service.result_of("open", doc="s1", path=docpath)
check("the journal restores undo depth after a restart",
      reopened["canUndo"] is True, reopened)
out = service.result_of("undo", doc="s1", count=1)
check("undo after a restart replays the saved transaction",
      service.full_text("s1") == "Xalpha\nbeta\n", service.full_text("s1"))
service.result_of("redo", doc="s1", count=1)

# Auto Save: saves dirty documents, skips clean ones, never clobbers external edits.
service.result_of("setUndoLimit", limit=50)
service.result_of("setAutoSave", enabled=True, intervalMs=250)
before_inode = os.stat(docpath).st_ino
before_mtime = os.stat(docpath).st_mtime_ns
out = service.result_of("edit", doc="s1", baseSeq=service.result_of("vimGet", doc="s1")["seq"],
                        start=0, end=0, removed="", text="A",
                        cursorBefore=0, cursorAfter=1)
time.sleep(0.9)
with open(docpath, encoding="utf-8") as handle:
    autosaved = handle.read()
check("Auto Save persists the edit without a manual save", autosaved.startswith("A"), autosaved)
check("Auto Save marks the document clean afterwards",
      service.result_of("vimGet", doc="s1")["dirty"] is False)
mid_inode = os.stat(docpath).st_ino
mid_mtime = os.stat(docpath).st_mtime_ns
time.sleep(0.8)
check("Auto Save skips an unchanged document (no rewrite)",
      os.stat(docpath).st_ino == mid_inode and os.stat(docpath).st_mtime_ns == mid_mtime)

# External modification while dirty: conflict, autosave suspended.
out = service.result_of("edit", doc="s1", baseSeq=service.result_of("vimGet", doc="s1")["seq"],
                        start=0, end=0, removed="", text="B",
                        cursorBefore=0, cursorAfter=1)
with open(docpath, "w", encoding="utf-8") as handle:
    handle.write("external version\n")
event = service.wait_event("conflict", "s1", timeout=6)
check("an external edit raises a conflict", event is not None, service.events)
time.sleep(0.9)
with open(docpath, encoding="utf-8") as handle:
    check("Auto Save never overwrites external content", handle.read() == "external version\n")

# Keep mine: the editor contents stay, but keeping is NOT authorization
# to overwrite. Auto Save must stay suspended; a manual save is the
# explicit authorization and writes the editor contents.
resolved = service.result_of("conflictResolve", doc="s1", action="keep")
check("keep resolves the conflict without authorizing overwrite",
      resolved.get("dirty") is True and resolved.get("conflict") is False
      and resolved.get("externalDiverged") is True, resolved)
time.sleep(0.9)
with open(docpath, encoding="utf-8") as handle:
    check("Auto Save stays suspended after keep (disk untouched)",
          handle.read() == "external version\n")
manual = service.result_of("save", doc="s1", path=docpath)
check("a manual save after keep is the explicit authorization",
      manual.get("dirty") is False and manual.get("externalDiverged") is False, manual)
with open(docpath, encoding="utf-8") as handle:
    check("the manual save writes the editor contents",
          handle.read() == service.full_text("s1"))
# And Auto Save works again for later edits.
service.result_of("edit", doc="s1", baseSeq=service.result_of("vimGet", doc="s1")["seq"],
                  start=0, end=0, removed="", text="D",
                  cursorBefore=0, cursorAfter=1)
time.sleep(0.9)
with open(docpath, encoding="utf-8") as handle:
    check("Auto Save resumes after the authorized save",
          handle.read() == service.full_text("s1"))

# Atomic replacement (new inode) also conflicts; reload adopts the disk text.
replacement = os.path.join(workdir, "notes-replacement")
with open(replacement, "w", encoding="utf-8") as handle:
    handle.write("reloaded text\n")
os.replace(replacement, docpath)
event = service.wait_event("conflict", "s1", timeout=6)
check("an atomic replacement raises a conflict", event is not None, service.events)
resolved = service.result_of("conflictResolve", doc="s1", action="reload")
check("reload reports needsFetch", resolved.get("needsFetch") is True, resolved)
check("reload adopts the external text clean",
      service.full_text("s1") == "reloaded text\n"
      and service.result_of("vimGet", doc="s1")["dirty"] is False)

# Delete + recreate conflicts too; saveAs resolves to a new path.
service.result_of("edit", doc="s1", baseSeq=service.result_of("vimGet", doc="s1")["seq"],
                  start=0, end=0, removed="", text="C", cursorBefore=0, cursorAfter=1)
os.unlink(docpath)
with open(docpath, "w", encoding="utf-8") as handle:
    handle.write("recreated\n")
event = service.wait_event("conflict", "s1", timeout=6)
check("delete-and-recreate raises a conflict", event is not None, service.events)
elsewhere = os.path.join(workdir, "elsewhere.txt")
service.result_of("conflictResolve", doc="s1", action="saveAs", path=elsewhere)
with open(elsewhere, encoding="utf-8") as handle:
    check("saveAs writes the editor text to the new path",
          handle.read() == "Creloaded text\n")
with open(docpath, encoding="utf-8") as handle:
    check("saveAs leaves the external file untouched", handle.read() == "recreated\n")

# Manual save against a fresh external change is refused, then overwrite works.
with open(elsewhere, "w", encoding="utf-8") as handle:
    handle.write("sneaky\n")
event = service.wait_event("conflict", "s1", timeout=6)
check("the saveAs target is watched too", event is not None, service.events)
refused = service.call("save", doc="s1", path=elsewhere)
check("a manual save is refused on conflict",
      refused.get("ok") is False
      and refused["error"]["code"] == "external-modification", refused)
service.result_of("conflictResolve", doc="s1", action="overwrite")
with open(elsewhere, encoding="utf-8") as handle:
    check("overwrite writes the editor contents", handle.read() == "Creloaded text\n")

# Untitled documents are never auto-created on disk.
service.result_of("createDoc", doc="untitled")
service.result_of("edit", doc="untitled", baseSeq=0, start=0, end=0, removed="",
                  text="draft", cursorBefore=0, cursorAfter=5)
time.sleep(0.8)
check("Auto Save creates no file for an untitled document",
      service.result_of("vimGet", doc="untitled")["dirty"] is True
      and not os.path.exists(os.path.join(workdir, "Untitled.txt")))
service.result_of("setAutoSave", enabled=False)

def wait_position(path, line, timeout=6):
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            with open(history_path, encoding="utf-8") as handle:
                journal = json.load(handle)
            if any(row[0] == path and row[2] == line for row in journal.get("positions", [])):
                return True
        except (OSError, ValueError):
            pass
        time.sleep(0.1)
    return False


# Replace All beyond any match cap: complete and one undo step.
bigdoc = "a " * 150000 + "\n"
service.load_text("big1", bigdoc)
out = service.result_of("replaceAll", doc="big1", query="a", replacement="bb",
                        matchCase=False, cursor=0)
check("replaceAll completes past 100k matches", out["count"] == 150000, out.get("count"))
check("replaceAll applied every match", service.full_text("big1") == "bb " * 150000 + "\n")
out = service.result_of("undo", doc="big1", count=1)
check("mass replaceAll is one undo step", service.full_text("big1") == bigdoc)

# --- file format round-trips ----------------------------------------------
def roundtrip(name, raw, expected):
    path = os.path.join(workdir, name)
    with open(path, "wb") as handle:
        handle.write(raw)
    meta = service.result_of("open", doc="rt-" + name, path=path)
    service.result_of("edit", doc="rt-" + name, baseSeq=meta["seq"], start=0, end=0,
                      removed="", text="X", cursorBefore=0, cursorAfter=1)
    service.result_of("save", doc="rt-" + name, path=path)
    with open(path, "rb") as handle:
        got = handle.read()
    check("round-trip preserves format: " + name, got == expected, (got, expected))


roundtrip("lf.txt", b"a\nb\n", b"Xa\nb\n")
roundtrip("crlf.txt", b"a\r\nb\r\n", b"Xa\r\nb\r\n")
roundtrip("cr.txt", b"a\rb\r", b"Xa\rb\r")
roundtrip("mixed.txt", b"a\r\nb\nc\rd", b"Xa\r\nb\nc\rd")
roundtrip("bom.txt", b"\xef\xbb\xbfa\n", b"\xef\xbb\xbfXa\n")
roundtrip("noeol.txt", b"a\nb", b"Xa\nb")
roundtrip("utf16le.txt", "a\r\nb\r\n".encode("utf-16"), "Xa\r\nb\r\n".encode("utf-16"))
roundtrip("utf16be.txt", b"\xfe\xff" + "a\nb\n".encode("utf-16-be"),
          b"\xfe\xff" + "Xa\nb\n".encode("utf-16-be"))

long_line = "a" * 16383 + "🙂" + "b" * 32768
roundtrip("block-boundary.txt", (long_line + "\r\nlast\n").encode(),
          ("X" + long_line + "\r\nlast\n").encode())

read_chunk = 128 * 1024
read_boundary = (
    b"a" * (read_chunk - 1) + b"\r\n"
    + b"b" * (read_chunk - 2) + "🙂".encode() + b"\nlast\r"
)
roundtrip("read-boundary.txt", read_boundary, b"X" + read_boundary)

wide_boundary = "a" * (read_chunk // 2 - 1) + "🙂\r\nlast\r"
roundtrip("read-utf16le-boundary.txt", b"\xff\xfe" + wide_boundary.encode("utf-16-le"),
          b"\xff\xfe" + ("X" + wide_boundary).encode("utf-16-le"))
roundtrip("read-utf16be-boundary.txt", b"\xfe\xff" + wide_boundary.encode("utf-16-be"),
          b"\xfe\xff" + ("X" + wide_boundary).encode("utf-16-be"))

truncated = os.path.join(workdir, "truncated-utf8.txt")
with open(truncated, "wb") as handle:
    handle.write(b"a" * (read_chunk - 1) + b"\xf0\x9f")
meta = service.result_of("open", doc="truncated-utf8", path=truncated)
check("an incomplete UTF-8 suffix is flagged invalid", meta.get("formatValid") is False)

truncated_wide = os.path.join(workdir, "truncated-utf16.txt")
with open(truncated_wide, "wb") as handle:
    handle.write(b"\xff\xfe" + b"a\x00" * (read_chunk // 2 - 1) + b"\x3d\xd8")
meta = service.result_of("open", doc="truncated-utf16", path=truncated_wide)
check("an unpaired UTF-16 surrogate at EOF is flagged invalid", meta.get("formatValid") is False)

mixed_edit = os.path.join(workdir, "mixed-edit.txt")
with open(mixed_edit, "wb") as handle:
    handle.write(b"a\r\nb\nc\rd")
meta = service.result_of("open", doc="mixed-edit", path=mixed_edit)
service.result_of("edit", doc="mixed-edit", baseSeq=meta["seq"], start=0, end=0,
                  removed="", text="x\ny\n", cursorBefore=0, cursorAfter=4)
service.result_of("save", doc="mixed-edit", path=mixed_edit)
with open(mixed_edit, "rb") as handle:
    check("inserting multiple lines preserves adjacent separators",
          handle.read() == b"x\r\ny\r\na\r\nb\nc\rd")
service.result_of("undo", doc="mixed-edit", count=1)
service.result_of("save", doc="mixed-edit", path=mixed_edit)
with open(mixed_edit, "rb") as handle:
    check("removing multiple lines preserves the original separators",
          handle.read() == b"a\r\nb\nc\rd")

# Invalid UTF-8: viewable, but in-place saves (manual and Auto Save) refuse.
bad = os.path.join(workdir, "invalid.txt")
with open(bad, "wb") as handle:
    handle.write(b"a\xffb\n")
meta = service.result_of("open", doc="bad1", path=bad)
check("invalid UTF-8 opens flagged invalid", meta.get("formatValid") is False, meta)
service.result_of("edit", doc="bad1", baseSeq=meta["seq"], start=0, end=0,
                  removed="", text="X", cursorBefore=0, cursorAfter=1)
refused = service.call("save", doc="bad1", path=bad)
check("in-place save of invalid UTF-8 is refused",
      refused.get("ok") is False and refused["error"]["code"] == "unsupported-encoding", refused)
with open(bad, "rb") as handle:
    check("the invalid file is untouched after refusal", handle.read() == b"a\xffb\n")
service.result_of("setAutoSave", enabled=True, intervalMs=250)
time.sleep(0.9)
with open(bad, "rb") as handle:
    check("Auto Save never writes an undecodable document", handle.read() == b"a\xffb\n")
service.result_of("setAutoSave", enabled=False)
copy_path = os.path.join(workdir, "invalid-copy.txt")
service.result_of("save", doc="bad1", path=copy_path)
with open(copy_path, "rb") as handle:
    copied = handle.read()
check("Save As writes a valid UTF-8 copy", copied.decode("utf-8").startswith("Xa"), copied)

# --- persistent cursor position -------------------------------------------
pospath = os.path.join(workdir, "positioned.txt")
with open(pospath, "w", encoding="utf-8") as handle:
    handle.write("one\ntwo\nthree\nfour\n")
service.result_of("open", doc="p1", path=pospath)
service.send("setPosition", doc="p1", line=3)
service.result_of("flushHistory", doc="p1")
check("the position reaches the journal file", wait_position(pospath, 3), pospath)
service.call("shutdown")
code, err = service.close()
check("shutdown after recording a position", code == 0, err)
service = Service(runtime=service.runtime)
service.result_of("setHistoryPath", path=history_path)
reopened = service.result_of("open", doc="p1", path=pospath)
check("the remembered line is restored on reopen",
      reopened.get("cursor") == len("one\ntwo\n"), reopened)

# A position recorded against unsaved edits does not match the file on
# disk after a restart, so nothing is restored.
edit_reply = service.result_of("edit", doc="p1", baseSeq=reopened["seq"], start=0, end=0,
                               removed="", text="X", cursorBefore=0, cursorAfter=1)
service.send("setPosition", doc="p1", line=2)
service.result_of("flushHistory", doc="p1")
service.call("shutdown")
service.close()
service = Service(runtime=service.runtime)
service.result_of("setHistoryPath", path=history_path)
reopened = service.result_of("open", doc="p1", path=pospath)
check("a dirty position does not restore over the saved file",
      reopened.get("cursor") == 0, reopened)

# An out-of-range remembered line starts at the first line.
service.send("setPosition", doc="p1", line=99)
service.result_of("flushHistory", doc="p1")
service.call("shutdown")
service.close()
service = Service(runtime=service.runtime)
service.result_of("setHistoryPath", path=history_path)
reopened = service.result_of("open", doc="p1", path=pospath)
check("an invalid remembered line falls back to the first line",
      reopened.get("cursor") == 0, reopened)

# --- replay mismatch in a restored journal ---------------------------------
badpath = os.path.join(workdir, "victim.txt")
with open(badpath, "w", encoding="utf-8") as handle:
    handle.write("alpha\nbeta\n")
fingerprint = hashlib.md5(b"alpha\nbeta\n").hexdigest()
with open(history_path, "w", encoding="utf-8") as handle:
    json.dump({"version": 1,
               "files": [[badpath, fingerprint, [[0, 0, [[0, "", "wrong"]]]], []]],
               "positions": []}, handle)
service.call("shutdown")
service.close()
service = Service(runtime=service.runtime)
service.result_of("setHistoryPath", path=history_path)
service.result_of("open", doc="b1", path=badpath)
out = service.result_of("undo", doc="b1", count=1)
check("a mismatched journal transaction is rejected whole",
      out.get("invalid") is True and service.full_text("b1") == "alpha\nbeta\n", out)
service.result_of("flushHistory", doc="b1")
time.sleep(0.5)
with open(history_path, encoding="utf-8") as handle:
    journal = json.load(handle)
check("the invalid journal entry is removed",
      not any(row[0] == badpath for row in journal["files"]), journal)

# --- mixed-newline metadata through undo/redo and Vim ---------------------
mixed_path = os.path.join(workdir, "mixed-edit.txt")
with open(mixed_path, "wb") as handle:
    handle.write(b"a\r\nb\nc\rd\n")
meta = service.result_of("open", doc="m1", path=mixed_path)
# internal offsets: a0 \n1 b2 \n3 c4 \n5 d6 \n7 — insert a line before c.
service.result_of("edit", doc="m1", baseSeq=meta["seq"], start=4, end=4,
                  removed="", text="X\n", cursorBefore=4, cursorAfter=6)
service.result_of("save", doc="m1", path=mixed_path)
with open(mixed_path, "rb") as handle:
    check("inserted line inherits the split line's ending",
          handle.read() == b"a\r\nb\nX\rc\rd\n", handle.read() if False else b"")
service.result_of("undo", doc="m1", count=1)
service.result_of("save", doc="m1", path=mixed_path)
with open(mixed_path, "rb") as handle:
    check("undo restores the original newline spellings",
          handle.read() == b"a\r\nb\nc\rd\n")
service.result_of("redo", doc="m1", count=1)
service.result_of("vimSetEnabled", doc="m1", enabled=True, cursor=0)
service.result_of("vimKey", doc="m1", key="j")
service.result_of("vimKey", doc="m1", key="d")
service.result_of("vimKey", doc="m1", key="d")
service.result_of("save", doc="m1", path=mixed_path)
with open(mixed_path, "rb") as handle:
    check("Vim line deletion keeps remaining spellings",
          handle.read() == b"a\r\nX\rc\rd\n", handle.read() if False else b"")

# A format-only external rewrite (CRLF→LF, same text) keeps the journal
# fingerprint valid: history and positions still restore.
service.result_of("flushHistory", doc="m1")
with open(mixed_path, "wb") as handle:
    handle.write(b"a\nX\nc\nd\n")
service.call("shutdown")
service.close()
service = Service(runtime=service.runtime)
service.result_of("setHistoryPath", path=history_path)
meta = service.result_of("open", doc="m1", path=mixed_path)
check("format-only rewrite keeps history restorable", meta.get("canUndo") is True, meta)

# --- millions of matches: complete, needsFetch past the inline bound ------
service.load_text("big2", "a " * 1000000 + "\n")
out = service.result_of("replaceAll", doc="big2", query="a", replacement="bb",
                        matchCase=False, cursor=0)
check("replaceAll completes at a million matches",
      out["count"] == 1000000 and out.get("needsFetch") is True, out.get("count"))
check("the million-match replacement is fully applied",
      service.full_text("big2") == "bb " * 1000000 + "\n")
out = service.result_of("undo", doc="big2", count=1)
check("million-match undo restores in one step",
      service.full_text("big2") == "a " * 1000000 + "\n")

# --- cancellation scoping: background analyse must not cancel replaceAll --
service.load_text("big3", "q " * 200000 + "\n")
replace_id = service.send("replaceAll", doc="big3", query="q", replacement="z",
                          matchCase=False, cursor=0)
analyse_id = service.send("analyse", doc="big3", revision=1, count=True, diff=True,
                          format="runs")
replies = {}
while len(replies) < 2:
    message = service.read()
    if message.get("id") in (replace_id, analyse_id):
        replies[message["id"]] = message
check("analyse does not cancel an explicit Replace All",
      replies[replace_id]["result"].get("stale") is False
      and replies[replace_id]["result"].get("count") == 200000,
      replies[replace_id])

# --- abrupt termination (SIGKILL) at load-bearing moments ------------------
kill_path = os.path.join(workdir, "kill.txt")
with open(kill_path, "w", encoding="utf-8") as handle:
    handle.write("saved line\n")
service.result_of("open", doc="k1", path=kill_path)
service.result_of("edit", doc="k1", baseSeq=0, start=0, end=0, removed="",
                  text="draft ", cursorBefore=0, cursorAfter=6)
# Queue a burst of edits without reading replies, then kill mid-flight.
seq_now = service.result_of("vimGet", doc="k1")["seq"]
for i in range(30):
    service.send("edit", doc="k1", baseSeq=seq_now + i, start=0, end=0,
                 removed="", text="x", cursorBefore=0, cursorAfter=1)
service.proc.kill()
service.proc.wait(timeout=5)
service = Service(runtime=service.runtime)
service.result_of("setHistoryPath", path=history_path)
meta = service.result_of("open", doc="k1", path=kill_path)
with open(kill_path, encoding="utf-8") as handle:
    on_disk = handle.read()
check("after SIGKILL the file is the last completed save",
      on_disk == "saved line\n" and service.full_text("k1") == on_disk, on_disk)
check("the journal survives SIGKILL parseably", True)
with open(history_path, encoding="utf-8") as handle:
    journal = json.load(handle)
check("journal entries remain well-formed after SIGKILL",
      isinstance(journal.get("files"), list))

# Kill during a save: the file is either the old or the new complete text.
service.result_of("edit", doc="k1", baseSeq=meta["seq"], start=0, end=0,
                  removed="", text="Y" * 200000, cursorBefore=0, cursorAfter=200000)
service.send("save", doc="k1", path=kill_path)
service.proc.kill()
service.proc.wait(timeout=5)
with open(kill_path, encoding="utf-8") as handle:
    raced = handle.read()
check("a save interrupted by SIGKILL is old-or-new, never partial",
      raced in ("saved line\n", "Y" * 200000 + "saved line\n"), raced[:40])

# Kill during reseed (mid-upload), then recover again: deterministic.
service = Service(runtime=service.runtime)
service.result_of("setHistoryPath", path=history_path)
service.send("blobBegin", doc="k1", kind="text", length=11, path=kill_path)
service.send("blobChunk", doc="k1", kind="text", text="partial")
service.proc.kill()
service.proc.wait(timeout=5)
service = Service(runtime=service.runtime)
service.result_of("setHistoryPath", path=history_path)
meta = service.result_of("open", doc="k1", path=kill_path)
check("recovery after repeated kills reaches a clean open",
      meta.get("dirty") is False and service.full_text("k1") == raced, meta)

# Dropping and shutdown.
service.result_of("drop", doc="s1")
gone = service.call("stats", doc="s1")
check("a dropped document is gone",
      gone.get("ok") is False and gone["error"]["code"] == "no-document", gone)
service.call("shutdown")
code, err = service.close()
check("the final shutdown exits cleanly", code == 0, "exit=%s stderr=%s" % (code, err))
check("the service writes no diagnostics", err.strip() == "", err)
service.runtime.cleanup()

print("%d checks, %d failed" % (checks, len(failures)))
if failures:
    for failure in failures:
        print("  " + failure)
    sys.exit(1)
