#!/usr/bin/env python3
"""Suite: imports - every dependency edge in shell/ resolves to something real.

Companion to layers-test, which decides which directions are legal. This
suite decides whether an edge exists at all: module imports must name a
qmldir-declared module, relative imports must land on a real file (or one
of the five pinned provider directories), and member reads through every
alias kind must resolve. Nothing here needs a live Quickshell; qmllint is
run at the end as a recorded cross-check only, and its absence changes
nothing.
"""
from __future__ import annotations

import argparse
import hashlib
import os
import re
import shutil
import subprocess
import sys
import tempfile
from collections import Counter
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "lib"))
from harness_py import Harness  # noqa: E402
from source_analysis import PIN, Snapshot  # noqa: E402


def _augment_common_symlinks(snap):
    """Symlink forwarders: moved Common files leave a symlink at their old
    shell path (the snapshot skips symlinks). An import naming an old
    path resolves through the symlink to qml/Vibranium/Common, so the
    symlink paths and the boot VibraniumContext directory join the
    exists set under their old shell-relative names.
    """
    for root, dirs, names in os.walk(snap.shell_dir):
        dirs.sort()
        for name in names:
            full = os.path.join(root, name)
            if os.path.islink(full) and name.endswith((".qml", ".js")):
                snap.exists.add(snap.rel(full))
    ctx_dir = os.path.join(snap.shell_dir, "boot", "VibraniumContext")
    if os.path.isdir(ctx_dir):
        for name in sorted(os.listdir(ctx_dir)):
            if name.endswith((".qml", ".js")) or name == "qmldir":
                snap.exists.add(f"shell/boot/VibraniumContext/{name}")


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--shell-dir", default=None,
                    help="shell tree to analyze (default: the repo shell/)")
    args = ap.parse_args()

    if args.shell_dir:
        shell_dir = os.path.abspath(args.shell_dir)
    else:
        shell_dir = str(Path(__file__).resolve().parents[4] / "shell")

    t = Harness("imports", "every import, module entry and alias in shell/ resolves")
    snap = Snapshot.build(shell_dir)
    _augment_common_symlinks(snap)
    edges = snap.resolve()

    def zero(label, pred):
        hits = [e for e in edges if pred(e)]
        t.eq(label, "0", str(len(hits)))
        if hits:
            t.note(f'offenders for "{label}":\n' + "\n".join(
                f"{e.src}\t{e.line}\t{e.kind}\t{e.detail}\t{e.target}\t{e.how}"
                for e in hits))

    t.section("the qmldir declaration contract belongs to qmldir-test.py")
    t.note("qmldir grammar, versions, singleton agreement and aliased member reads are asserted in qmldir-test.py")
    t.note("this suite owns import resolution: module edges, relative edges, the QtQuick.Controls trap")

    t.section("every import qs.<x> names a module a qmldir in the tree declares")
    zero("no versioned import names an undeclared module",
         lambda e: e.kind == "module" and e.how == "unknown-module")
    ext_bad = [e for e in edges if e.kind == "module" and e.how == "external"
               and not re.match(r"^Qt[.A-Z]", e.detail)
               and not re.match(r"^Quickshell([.]|$)", e.detail)
               and not re.match(r"^Vibranium\.(Common|Host)([.]|$)", e.detail)]
    t.eq("every module edge is either a declared qs.* module or a Qt/Quickshell/Vibranium.Common/Vibranium.Host module",
         "0", str(len(ext_bad)))
    declared = [mod for _d, mod, _ln in snap.qmldir_mods]
    declared_set = set(declared)
    imported_qs = sorted({e.detail for e in edges
                          if e.kind == "module" and e.detail.startswith("qs.")})
    not_declared = [m for m in imported_qs if m not in declared_set]
    t.eq("no qs.* module is imported that the tree does not declare",
         "0", str(len(not_declared)))
    t.note(f"{len(imported_qs)} of the {len(declared)} declared modules are named "
           "by an import; a module nobody imports is a boundary, not a broken edge")
    kinds = Counter(f"{e.kind}/{e.how}" for e in edges)
    t.note("edges by kind: " + " ".join(f"{k}={v}" for k, v in sorted(kinds.items()))
           + (" " if kinds else ""))

    t.section("every relative import resolves to a real file")
    zero("no .js .import points at a file that is not there",
         lambda e: e.kind == "reljs" and e.how == "missing")
    zero("no .qml relative import points at a file that is not there",
         lambda e: e.kind == "relqml" and e.how == "missing")
    not_lib = []
    js_targets = sorted({e.target for e in edges
                         if e.kind == "reljs" and e.target.endswith(".js")})
    for target in js_targets:
        if target and target != "-":
            txt = snap.read_text(os.path.join(shell_dir, target[len("shell/"):]))
            if not any(ln.startswith(".pragma library") for ln in txt.splitlines()):
                not_lib.append(target)
    t.eq("every .js .import target declares .pragma library", "0", str(len(not_lib)))
    if not_lib:
        t.note("imported without .pragma library:\n" + "\n".join(not_lib))
    t.eq("no .qml file uses the .import form", "0",
         str(len([e for e in edges if e.kind == "reljs" and e.src.endswith(".qml")])))
    relqml_n = len([e for e in edges if e.kind == "relqml"])
    t.note(f"the .qml-to-library edge is the directory-relative form instead: "
           f"{relqml_n} of them, all resolved")
    t.true("and at least one library is reached that way", relqml_n > 0)

    t.section("single-file hook imports resolve as files, never as directories")
    zero("no member read through a relative alias points at a missing file",
         lambda e: e.kind == "member" and e.how == "missing")
    t.note(f"relative member reads: "
           f"{len([e for e in edges if e.kind == 'member' and e.how in ('relfile', 'reldir')])}")
    dir_edges = [e for e in edges if e.kind == "relqml" and e.how == "dir"]
    t.eq("every relative directory import is one of the five pinned owner edges",
         "5", str(len(dir_edges)))
    pair_map = {f"{src} {imp}": fname for (src, imp), fname in PIN.items()}
    pinned = []
    for e in dir_edges:
        key = f"{e.src} {e.detail}"
        pinned.append(f"{key} {pair_map.get(key, '<UNPINNED>')}")
    expected_pinned = (
        "shell/boot/Boot.qml generated/bar BarHandlers.qml\n"
        "shell/boot/Boot.qml generated/demand DemandHandlers.qml\n"
        "shell/boot/Boot.qml generated/floor FloorHandlers.qml\n"
        "shell/boot/BootLate.qml generated/features FeaturesHandlers.qml\n"
        "shell/boot/BootServices.qml generated/services ServicesHandlers.qml")
    t.eq("the pinned directory imports name the exact five owner/type pairs",
         expected_pinned, "\n".join(sorted(pinned)))

    t.section("a member read resolves through its alias to a module that exists")
    zero("no member read goes through an alias no import declared",
         lambda e: e.kind == "member" and e.how == "noalias")
    zero("no member read goes through an alias whose module is undeclared",
         lambda e: e.kind == "member" and e.how == "unknown-module")
    member_module = [e for e in edges if e.kind == "member" and e.how == "module"]
    t.true("the tree does read members through module aliases", len(member_module) > 0)
    t.note(f"{len(member_module)} member reads through module aliases, all resolved; "
           "qmldir-test.py asserts each is declared")

    t.section("the QtQuick.Controls trap: aliased everywhere, and used")
    unal_re = re.compile(r"^[ \t]*import[ \t]+QtQuick\.Controls[ \t]*$")
    aliased_re = re.compile(r"^[ \t]*import[ \t]+QtQuick\.Controls[ \t]+as[ \t]+")
    any_ctl_re = re.compile(r"^[ \t]*import[ \t]+QtQuick\.Controls")
    #: the Controls wrappers live in Vibranium.Common.Ui (outside
    # the shell snapshot), so scan that module's files directly or
    # the trap rule would go vacuous exactly where it matters most.
    scan_files = list(snap.qml_files + snap.js_files)
    ui_root = os.path.join(os.path.dirname(os.path.abspath(shell_dir.rstrip("/"))),
                           "qml", "Vibranium", "Common", "Ui")
    for root, _dirs, names in os.walk(ui_root):
        for name in sorted(names):
            if name.endswith((".qml", ".js")):
                full = os.path.join(root, name)
                scan_files.append(full)
                snap.read_text(full)
    unaliased = []
    ctl_files = []
    any_files = []
    for full in sorted(scan_files):
        lines = snap.texts[full].splitlines()
        for idx, ln in enumerate(lines, 1):
            if unal_re.match(ln):
                unaliased.append(f"{full}:{idx}:{ln}")
        if any(aliased_re.match(ln) for ln in lines):
            ctl_files.append(full)
        if any(any_ctl_re.match(ln) for ln in lines):
            any_files.append(full)
    t.eq("no file in the tree imports QtQuick.Controls unaliased",
         "0", str(len(unaliased)))
    if unaliased:
        t.note("unaliased imports:\n" + "\n".join(
            u.replace(shell_dir + "/", "") for u in unaliased))
    t.not_empty("the tree does import QtQuick.Controls, so the rule is exercised",
                ctl_files)
    t.eq("every file that imports QtQuick.Controls aliases it",
         str(len(ctl_files)), str(len(any_files)))
    def _allowed_ctl(f):
        rel = snap.rel(f)
        return rel.startswith("shell/common/") or "/qml/Vibranium/Common/Ui/" in f.replace(os.sep, "/")
    outside = [f for f in ctl_files if not _allowed_ctl(f)]
    t.eq("every QtQuick.Controls importer is one of the Vibranium.Common.Ui wrappers",
         "0", str(len(outside)))
    if outside:
        t.note("importers outside the Ui wrappers:\n" + "\n".join(
            snap.rel(f) for f in outside))
    ui_ents = set()
    with open(os.path.join(ui_root, "qmldir")) as fh:
        for ln in fh:
            fields = ln.split()
            if len(fields) >= 3 and fields[0] != "module":
                ui_ents.add(fields[-3] if fields[0] == "singleton" else fields[0])
    for wrapper in ["ScrollBar", "Button", "CheckBox", "Toggle", "ProgressBar"]:
        t.true(f"Vibranium.Common.Ui exports {wrapper}, the colliding name the README names",
               wrapper in ui_ents)
    alias_re = re.compile(
        r"^[ \t]*import[ \t]+QtQuick\.Controls[ \t]+as[ \t]+([A-Za-z_][A-Za-z0-9_]*)")
    used_aliases = sorted({m.group(1) for f in scan_files
                           for m in (alias_re.match(ln)
                                     for ln in snap.texts[f].splitlines()) if m})
    t.note("aliases used for QtQuick.Controls: " + " ".join(used_aliases)
           + (" " if used_aliases else ""))
    unused = []
    for f in ctl_files:
        am = None
        for ln in snap.texts[f].splitlines():
            m = alias_re.match(ln)
            if m:
                am = m.group(1)
                break
        if not am or not re.search(r"(^|[^A-Za-z0-9_.])" + re.escape(am) + r"\.",
                                   snap.texts[f], re.M):
            unused.append(f"{snap.rel(f)[len('shell/'):]}: {am or '<no alias>'} is never read")
    t.eq("every QtQuick.Controls alias is used for a qualified read",
         "0", str(len(unused)))
    if unused:
        t.note("unused aliases:\n" + "\n".join(unused))

    t.section("cross-check only: qmllint's own import diagnostics")
    _note_crosscheck(t, snap)

    return t.summary()


def _qmllint_baseline(snap):
    """Diagnostic stream text, from the cache lib.sh's qmllint_baseline owns.

    The cache key is the same stream lib.sh feeds cksum: the tool version,
    the sorted linted paths, and their mtime/size/path lines. Only a run
    that exited 0 is cached.
    """
    qmllint = os.environ.get("QMLLINT_BIN") or "/usr/lib/qt6/bin/qmllint"
    files = sorted(snap.qml_files)
    root = os.environ.get("SHELL_TEST_CACHE_DIR") or os.path.join(
        os.environ.get("TMPDIR", "/tmp"), "vb-shell-lint-cache")

    def run(out_path):
        cfg = tempfile.mkdtemp(prefix="vb-qmllint-i.", dir=os.environ.get("TMPDIR", "/tmp"))
        try:
            os.symlink(snap.shell_dir, os.path.join(cfg, "qs"))
            proc = subprocess.run([qmllint, "-I", cfg] + files,
                                  stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                  text=True, errors="replace")
            with open(out_path, "w", encoding="utf-8") as fh:
                fh.write(proc.stdout)
            return proc.returncode
        finally:
            shutil.rmtree(cfg, ignore_errors=True)

    try:
        os.makedirs(root, exist_ok=True)
    except OSError:
        fd, tmp = tempfile.mkstemp(prefix="vb-qmllint-out.")
        os.close(fd)
        run(tmp)
        with open(tmp, encoding="utf-8", errors="replace") as fh:
            return fh.read()
    key = None
    try:
        version = subprocess.run([qmllint, "--version"], stdout=subprocess.PIPE,
                                 stderr=subprocess.DEVNULL)
        listing = subprocess.run(
            ["find", snap.shell_dir, "-name", "*.qml", "-type", "f",
             "-printf", "%T@ %s %p\n"], stdout=subprocess.PIPE)
        stream = version.stdout
        stream += "".join(f"{f}\n" for f in files).encode()
        stream += b"\n".join(sorted(listing.stdout.splitlines())) + b"\n"
        cksum = subprocess.run(["cksum"], input=stream, stdout=subprocess.PIPE)
        fields = cksum.stdout.decode().split()
        if len(fields) >= 2:
            key = f"{fields[0]}-{fields[1]}"
    except OSError:
        key = None
    if key is None:
        h = hashlib.sha256()
        for f in files:
            st = os.stat(f)
            h.update(f"{f}\0{st.st_mtime_ns}\0{st.st_size}\0".encode())
        key = h.hexdigest()
    entry = os.path.join(root, f"lint-{key}.txt")
    if os.path.isfile(entry) and os.path.getsize(entry) > 0:
        with open(entry, encoding="utf-8", errors="replace") as fh:
            return fh.read()
    try:
        entries = [os.path.join(root, n) for n in os.listdir(root)
                   if n.startswith("lint-") and n.endswith(".txt")]
        if len(entries) >= 8:
            entries.sort(key=lambda p: os.path.getmtime(p))
            for stale in entries[:-4]:
                os.unlink(stale)
    except OSError:
        pass
    fd, tmp = tempfile.mkstemp(dir=root, prefix=".entry.")
    os.close(fd)
    rc = run(tmp)
    if rc == 0:
        try:
            os.replace(tmp, entry)
            return _read(entry)
        except OSError:
            pass
    text = _read(tmp)
    os.unlink(tmp)
    return text


def _read(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            return fh.read()
    except OSError:
        return ""


def _note_crosscheck(t, snap):
    qmllint = os.environ.get("QMLLINT_BIN") or "/usr/lib/qt6/bin/qmllint"
    if os.path.isfile(qmllint) and os.access(qmllint, os.X_OK):
        out = _qmllint_baseline(snap)
        lines = out.splitlines()
        warnings = sum(1 for ln in lines if "Warning:" in ln)
        errors = sum(1 for ln in lines if "Error:" in ln)
        unresolved = sum(1 for ln in lines
                         if re.search(r"unresolved-type|uncreatable-type", ln))
        t.note(f"qmllint on {len(snap.qml_files)} files: "
               f"{warnings} warnings, {errors} errors")
        t.note(f"of which unresolved-type/uncreatable-type: {unresolved}")
    else:
        t.note(f"qmllint is not at {qmllint}, so the cross-check is "
               "unavailable and nothing is asserted about it")


if __name__ == "__main__":
    sys.exit(main())
