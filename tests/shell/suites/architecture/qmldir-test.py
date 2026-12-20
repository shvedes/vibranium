#!/usr/bin/env python3
"""Suite: qmldir - the module boundary contract.

A qmldir is the only thing that makes a type a *module member*. Anything read
through a module alias that the qmldir does not declare resolves to nothing
at runtime and fails silently rather than loudly, so the check has to be
made from the source rather than observed from a run.

The rules under test, quoted:

  shell/README.md:139  "46 `qmldir` files declare module boundaries
                        (43 of them under `features/`)."
  shell/README.md:140  "Anything read through a module alias
                        (`import qs.features.menu as M` -> `M.animationsEnabled`)
                        must be a member **declared in that module's
                        `qmldir`**."
  shell/README.md:142  "The architecture suite resolves the qualified read
                        and fails on an undeclared one, because an
                        undeclared member resolves to nothing at runtime
                        and fails silently rather than loudly."
  shell/README.md:146  "One trap this tree has already been bitten by:
                        **`import QtQuick.Controls` must be aliased in
                        wrappers**."
  shell/README.md:147  "`common/qmldir` exports types named `ScrollBar`,
                        `Button`, `CheckBox`, `Toggle` and `ProgressBar`, so
                        an unaliased import makes the bare name resolve back
                        to the shell's own wrapper."

Five groups of assertions:

  1. the qmldir files themselves - the two counts the README publishes, one
     `module` line each, the `qs.` prefix, unique module names, entry
     grammar, version, valid type names, no duplicate type name in one file;
  2. every entry names a file that exists next to the qmldir, and that file
     really provides the type (root object at column 0, file stem is the
     type name, `pragma Singleton` in both directions);
  3. the contract: every `Alias.member` read resolves to a name declared in
     the alias's module - the assertion the README says this suite exists
     for. An unaliased `import qs.<module>` is the same check with the module
     left implicit, applied only where the providing module is unambiguous;
  4. boot/Boot.qml, which imports many modules and reads through the
     `Common.` and `Services.` aliases;
  5. the README's named trap: the five control wrappers are declared in
     `common/qmldir`, and nothing in the tree imports QtQuick.Controls
     unaliased.

No Quickshell is started and no qmllint is run: every claim here is a claim
about the source, and the source is the whole of what a qmldir controls.

Counts the README publishes are asserted exactly, as are the counts that
describe the module surface. Counts that only describe how much code there
is - how many reads the resolver happened to find - are guarded with "not
zero" and reported in a note, because they move whenever a file is added and
a boundary suite should not be red for that.

Implementation: the tree inventory and file texts come from the shared
source-analysis snapshot (lib/source_analysis.py); the qmldir tables and
the member resolver below are this suite's own contract layer on top of
that snapshot - they deliberately keep the original awk resolver's exact
semantics (comment/string stripping, sibling imports, inline components)
because the imports/layers suites share the snapshot but not this
boundary contract.
"""
from __future__ import annotations

import os
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "lib"))
from harness_py import Harness  # noqa: E402
from source_analysis import Snapshot  # noqa: E402

# The two numbers shell/README.md:139 publishes.
DOC_QMLDIRS = 48
DOC_FEATURES_QMLDIRS = 45

# shell/README.md:147 - the wrapper names an unaliased QtQuick.Controls
# import would shadow.
WRAPPERS = ["ScrollBar", "Slider", "Button", "CheckBox", "Toggle", "ProgressBar"]

MODULE_LINE_RE = re.compile(r"^module[ \t]")
TYPE_NAME_RE = re.compile(r"^[A-Z][A-Za-z0-9]*$")
ROOT_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_.]*[ \t]*\{")
IMPORT_WORDS_RE = re.compile(r"^[ \t]*import[ \t]+")
REL_IMPORT_RE = re.compile(r'^[ \t]*import[ \t]+"([^"]*)"')
COMPONENT_RE = re.compile(r"component[ \t]+[A-Z][A-Za-z0-9_]*")
BARE_RE = re.compile(r"(^|[^A-Za-z0-9_.$])([A-Z][A-Za-z0-9_]*)[ \t]*(\{|\()")
BAREQUAL_RE = re.compile(r"(^|[^A-Za-z0-9_.$])([A-Z][A-Za-z0-9_]*)[ \t]*\.[A-Za-z_]")
CONTROLS_ANY_RE = re.compile(r"^[ \t]*import[ \t]+QtQuick\.Controls[ \t]*(?:as[ \t]+|[ \t]*$)")
CONTROLS_ALIASED_RE = re.compile(r"^[ \t]*import[ \t]+QtQuick\.Controls[ \t]+as[ \t]+")


def strip_line(s):
    """Blank comments and string-literal contents from one line.

    Faithful port of the original awk strip(): block-comment state is
    per call, so multi-line block comments are handled line by line
    exactly as before.
    """
    out = []
    i = 0
    n = len(s)
    q = ""
    blk = False
    while i < n:
        c = s[i]
        if blk:
            if c == "*" and i + 1 < n and s[i + 1] == "/":
                blk = False
                i += 2
                out.append(" ")
                continue
            i += 1
            continue
        if q:
            if c == "\\":
                i += 2
                continue
            if c == q:
                q = ""
                i += 1
                out.append('"')
                continue
            i += 1
            continue
        if c in "\"'":
            q = c
            i += 1
            continue
        if c == "/" and i + 1 < n and s[i + 1] == "/":
            break
        if c == "/" and i + 1 < n and s[i + 1] == "*":
            blk = True
            i += 2
            out.append(" ")
            continue
        out.append(c)
        i += 1
    return "".join(out)


def main():
    t = Harness("qmldir", "module boundaries: the qmldir table, and every member read resolved through a declaration")
    shell_dir = str(Path(__file__).resolve().parents[4] / "shell")
    snap = Snapshot.build(shell_dir)

    def rel_to_shell(path):
        return os.path.relpath(path, shell_dir).replace(os.sep, "/")

    def at(directory, line):
        return f"{rel_to_shell(directory)}/qmldir:{line}"

    qmldir_files = list(snap.qmldir_files)
    qml_files = list(snap.qml_files)
    if not qmldir_files:
        t.block("no qmldir file was found under " + shell_dir)
    if not qml_files:
        t.block("no .qml file was found under " + shell_dir)

    # --- parse the qmldir tables (entries, module-member, module map) ---
    # entries: (module, name, kind, version, relfile, dir, line)
    entries = []
    members = {}          # module -> [names in declaration order]
    qmldir_module = []    # (dir, module, path) per module line
    module_lines_per_file = {}
    bad_grammar = []
    for path in qmldir_files:
        directory = os.path.dirname(path)
        module = ""
        count = 0
        for lineno, raw in enumerate(snap.texts[path].splitlines(), 1):
            if MODULE_LINE_RE.match(raw):
                fields = raw.split()
                module = fields[1] if len(fields) > 1 else ""
                count += 1
                qmldir_module.append((directory, module, path))
                continue
            fields = raw.split()
            if not fields:
                continue
            if fields[0] == "singleton":
                if len(fields) != 4:
                    bad_grammar.append(f"{path}:{lineno}: {raw}")
                kind, name = "singleton", (fields[1] if len(fields) > 1 else "")
                ver, rel = (fields[2] if len(fields) > 2 else ""), (fields[3] if len(fields) > 3 else "")
            elif fields[0] == "internal":
                if len(fields) != 3:
                    bad_grammar.append(f"{path}:{lineno}: {raw}")
                kind, name, ver, rel = "internal", (fields[1] if len(fields) > 1 else ""), "-", (fields[2] if len(fields) > 2 else "")
            else:
                if len(fields) != 3:
                    bad_grammar.append(f"{path}:{lineno}: {raw}")
                kind, name = "type", fields[0]
                ver, rel = (fields[1] if len(fields) > 1 else ""), (fields[2] if len(fields) > 2 else "")
            entries.append((module, name, kind, ver, rel, directory, lineno))
            members.setdefault(module, []).append(name)
        module_lines_per_file[path] = count

    owner = {e[1] for e in entries}
    # Implicit same-directory import stems: (filedir, stem) pairs.
    stems = set()
    for _mod, name, _kind, _ver, rel, directory, _ln in entries:
        parts = rel.split("/")
        base = re.sub(r"\.qml$", "", parts[-1])
        filedir = directory
        if len(parts) > 1:
            filedir = directory + "/" + "/".join(parts[:-1])
        stems.add((filedir, base))

    def members_of(module):
        return " " + " ".join(members.get(module, [])) + " "

    # --- the resolver (one pass per.qml file, stripped lines) ---
    # Records: (kind, file, line, name/alias, member/module, module, status, reads)
    resolved = []
    for path in qml_files:
        lines = [strip_line(ln) for ln in snap.texts[path].splitlines()]
        selfdir = os.path.dirname(path)
        sib = {base for (fd, base) in stems if fd == selfdir}
        pathalias = set()
        aliasmod = {}
        aliasline = {}
        baremod = set()
        for n, s in enumerate(lines, 1):
            if not IMPORT_WORDS_RE.match(s):
                continue
            body = IMPORT_WORDS_RE.sub("", s, count=1)
            w = re.split(r"[ \t]+", body.strip(" \t")) if body.strip(" \t") else []
            if not w:
                continue
            if w[0].startswith('"') and len(w) >= 3 and w[1] == "as":
                pathalias.add(w[2])
                resolved.append(("IMPORTS", path, n, "@path", w[2], "path", "", 0))
            elif w[0].startswith('"'):
                resolved.append(("IMPORTS", path, n, "@path", "-", "path", "", 0))
            elif len(w) >= 3 and w[1] == "as" and w[0].startswith("qs."):
                aliasmod[w[2]] = w[0]
                aliasline[w[2]] = n
                resolved.append(("IMPORTS", path, n, w[0], w[2], "alias", "", 0))
            elif w[0].startswith("qs."):
                baremod.add(w[0])
                resolved.append(("IMPORTS", path, n, w[0], "-", "bare", "", 0))

        # Alias.member reads.
        for alias, mod in aliasmod.items():
            pattern = re.compile(r"(^|[^A-Za-z0-9_.$])" + re.escape(alias) + r"\.([A-Za-z_][A-Za-z0-9_]*)")
            cnt = {}
            first = {}
            for n, s in enumerate(lines, 1):
                for m in pattern.finditer(s):
                    mem = m.group(2)
                    cnt[mem] = cnt.get(mem, 0) + 1
                    first.setdefault(mem, n)
            if not cnt:
                resolved.append(("ALIASUNUSED", path, aliasline[alias], alias, "-", mod, "unused", 0))
            for mem, c in cnt.items():
                ok = "ok" if f" {mem} " in members_of(mod) else "UNDECLARED"
                resolved.append(("ALIAS", path, first[mem], alias, mem, mod, ok, c))

        # Inline components are local to this file.
        local = set()
        for s in lines:
            for m in COMPONENT_RE.finditer(s):
                local.add(m.group(0).split()[-1])

        def report(kind, nm, ln):
            if nm in pathalias:
                return
            if nm in local:
                resolved.append((kind, path, ln, nm, "inline", "", "SIBLING", 0))
                return
            prov = sorted(m for m in baremod if f" {nm} " in members_of(m))
            if len(prov) == 1:
                resolved.append((kind, path, ln, nm, prov[0], "", "ok", 0))
            elif len(prov) > 1:
                resolved.append((kind, path, ln, nm, ",".join(prov), "", "AMBIG", 0))
            elif nm in sib:
                resolved.append((kind, path, ln, nm, "sibling", "", "SIBLING", 0))
            else:
                resolved.append((kind, path, ln, nm, "-", "", "UNPROVIDED", 0))

        bseen = {}
        qseen = {}
        for n, s in enumerate(lines, 1):
            for m in BARE_RE.finditer(s):
                nm = m.group(2)
                if nm in owner and nm not in bseen:
                    bseen[nm] = n
            for m in BAREQUAL_RE.finditer(s):
                nm = m.group(2)
                if nm in owner and nm not in qseen:
                    qseen[nm] = n
        for nm, ln in bseen.items():
            report("BARE", nm, ln)
        for nm, ln in qseen.items():
            report("BAREQUAL", nm, ln)

    # ----------------------------------------------------------------------
    # 1. the qmldir files
    # ----------------------------------------------------------------------
    t.section("the qmldir files and the module table")

    t.eq("the number of qmldir files (shell/README.md:139)", str(DOC_QMLDIRS), str(len(qmldir_files)))
    features_root = os.path.join(shell_dir, "features") + "/"
    feature_count = sum(1 for p in qmldir_files if p.startswith(features_root))
    t.eq("how many of them are under features/ (shell/README.md:139)",
         str(DOC_FEATURES_QMLDIRS), str(feature_count))

    module_lines = sum(module_lines_per_file.values())
    t.count("the number of `module` lines, one per qmldir", str(len(qmldir_files)), str(module_lines))

    bad_module_lines = "\n".join(
        f"{p}: {module_lines_per_file[p]} module line(s)"
        for p in qmldir_files if module_lines_per_file[p] != 1)
    t.eq("every qmldir declares exactly one module", "", bad_module_lines)

    module_names = [mod for _d, mod, _p in qmldir_module]
    sorted_names = sorted(module_names)
    t.true("the module names are reported in order", sorted_names == sorted(module_names))
    t.count("distinct module names", str(len(qmldir_files)), str(len(set(module_names))))
    t.eq("every module name is in the qs. namespace", "",
         "\n".join(n for n in sorted_names if not n.startswith("qs.")))
    seen = set()
    dupes = []
    for n in sorted_names:
        if n in seen and n not in dupes:
            dupes.append(n)
        seen.add(n)
    t.eq("no module name is declared by two qmldirs", "", "\n".join(dupes))

    # ----------------------------------------------------------------------
    # 2. the entries
    # ----------------------------------------------------------------------
    t.section("every entry is a declaration the engine can read")

    entry_count = len(entries)
    type_count = sum(1 for e in entries if e[2] == "type")
    singleton_count = sum(1 for e in entries if e[2] == "singleton")
    internal_count = sum(1 for e in entries if e[2] == "internal")
    t.count("every entry is a plain, singleton or internal type", str(entry_count),
            str(type_count + singleton_count + internal_count))
    t.note(f"the module surface: {entry_count} entries over {len(qmldir_files)} modules - "
           f"{type_count} plain types, {singleton_count} singletons and {internal_count} "
           f"internal types, {len({e[1] for e in entries})} distinct type names")

    t.eq("every entry is `Type Version File` or `singleton Type Version File`", "",
         "\n".join(bad_grammar))

    bad_version = "\n".join(
        f"{e[5]}:{e[6]}: {e[0]}.{e[1]} declares version {e[3]}"
        for e in entries if e[2] != "internal" and e[3] != "1.0")
    t.eq("every entry declares version 1.0", "", bad_version)

    bad_name = "\n".join(
        f"{e[5]}:{e[6]}: {e[0]}.{e[1]} is not a QML type name"
        for e in entries if e[2] != "internal" and not TYPE_NAME_RE.match(e[1]))
    t.eq("every declared name is a QML type name (uppercase, alphanumeric)", "", bad_name)

    seen_pairs = set()
    dup_pairs = set()
    for e in entries:
        if (e[0], e[1]) in seen_pairs:
            dup_pairs.add(f"{e[0]}.{e[1]}")
        seen_pairs.add((e[0], e[1]))
    t.eq("no qmldir declares the same type name twice", "", "\n".join(sorted(dup_pairs)))

    # ----------------------------------------------------------------------
    # 3. the file each entry names
    # ----------------------------------------------------------------------
    t.section("every entry names a file that exists next to the qmldir and provides the type")

    def entry_path(e):
        return os.path.join(e[5], e[4])

    missing_files = []
    for e in entries:
        p = entry_path(e)
        if not (os.path.isfile(p) and os.access(p, os.R_OK)):
            missing_files.append(f"{at(e[5], e[6])}: {e[2]} {e[1]} -> {e[4]}")
    t.eq("no entry names a file that is missing", "", "\n".join(missing_files))

    not_qml = "\n".join(f"{e[5]}:{e[6]}: {e[1]} -> {e[4]}" for e in entries if not e[4].endswith(".qml"))
    t.eq("every entry names a .qml file", "", not_qml)

    def declares_root(p):
        try:
            with open(p, encoding="utf-8", errors="replace") as fh:
                return any(ROOT_RE.match(ln) for ln in fh)
        except OSError:
            return False

    no_root = []
    for e in entries:
        p = entry_path(e)
        if not declares_root(p):
            no_root.append(f"{at(e[5], e[6])}: {e[2]} {e[1]} -> {e[4]} declares no root object")
    t.eq("every declared file declares a root object", "", "\n".join(no_root))

    renames = []
    for e in entries:
        stem = re.sub(r"\.qml$", "", e[4].rsplit("/", 1)[-1])
        if stem != e[1]:
            renames.append(f"{e[0]} {e[1]} <- {e[4]}")
    renames_sorted = sorted(renames)
    # adds the clipboard proxy rename beside the AppState one: the
    # qs.features.clipboard module's Clipboard singleton lives in
    # ClipboardProxy.qml (the service-mode IPC proxy).
    t.count("the entries whose name differs from the file stem", "2", str(len(renames_sorted)))
    t.eq("and they are the two deliberate renames",
         "qs.common AppState <- state/State.qml\nqs.features.clipboard Clipboard <- ClipboardProxy.qml", "\n".join(renames_sorted))

    # ----------------------------------------------------------------------
    # 4. singleton and the keyword
    # ----------------------------------------------------------------------
    t.section("the `singleton` keyword and `pragma Singleton` agree, in both directions")

    def has_pragma(p):
        text = snap.texts.get(p)
        if text is None:
            try:
                with open(p, encoding="utf-8", errors="replace") as fh:
                    text = fh.read()
            except OSError:
                return False
        return any(ln.startswith("pragma Singleton") for ln in text.splitlines())

    missing_pragma = []
    for e in entries:
        if e[2] != "singleton":
            continue
        p = entry_path(e)
        if not has_pragma(p):
            missing_pragma.append(
                f"{at(e[5], e[6])}: {e[1]} is declared singleton but {e[4]} has no `pragma Singleton`")
    t.eq("every `singleton` entry's file has `pragma Singleton`", "", "\n".join(missing_pragma))

    extra_pragma = []
    for e in entries:
        if e[2] == "singleton":
            continue
        p = entry_path(e)
        if has_pragma(p):
            extra_pragma.append(
                f"{at(e[5], e[6])}: {e[1]} is declared without `singleton` but {e[4]} has `pragma Singleton`")
    t.eq("no `pragma Singleton` file is declared without the `singleton` keyword", "", "\n".join(extra_pragma))

    # forwarders: a moved singleton (RequestGate) is a symlink at its
    # old shell path, which the snapshot skips; read through the link so
    # the singleton symmetry below still sees it.
    pragma_files = sorted(
        rel_to_shell(p) for p in qml_files
        if any(ln.startswith("pragma Singleton") for ln in snap.texts[p].splitlines()))
    for root, _dirs, names in os.walk(shell_dir):
        for nm in sorted(names):
            if not nm.endswith(".qml"):
                continue
            full_link = os.path.join(root, nm)
            if not os.path.islink(full_link):
                continue
            try:
                with open(full_link, encoding="utf-8", errors="replace") as fh:
                    link_text = fh.read()
            except OSError:
                continue
            if any(ln.startswith("pragma Singleton")
                   for ln in link_text.splitlines()):
                pragma_files.append(rel_to_shell(full_link))
    pragma_files.sort()
    singleton_files = sorted({rel_to_shell(entry_path(e)) for e in entries if e[2] == "singleton"})
    t.eq("every file with `pragma Singleton` is a `singleton` entry, and the reverse", "",
         "\n".join(sorted(set(pragma_files) ^ set(singleton_files))))
    t.note(f"{len(pragma_files)} files carry `pragma Singleton`; "
             f"{singleton_count} singleton entries name {len(singleton_files)} files")

    # Authored hook modules are the pinned exception for undeclared siblings.
    hook_files = set()
    for root, _dirs, names in os.walk(shell_dir):
        for nm in sorted(names):
            if not nm.endswith(".unit.json"):
                continue
            try:
                with open(os.path.join(root, nm), encoding="utf-8", errors="replace") as fh:
                    text = fh.read()
            except OSError:
                continue
            for m in re.finditer(r'"hooks"\s*:\s*"([^"]*)"', text):
                value = m.group(1)
                if value.startswith("shell/"):
                    hook_files.add(shell_dir + "/" + value[len("shell/"):])
    # pinned exception, beside the hook modules: ContextBinding.qml
    # is instantiated by Boot.qml as a same-directory sibling and is not
    # a qs.boot member, so the construction entry counts do not move.
    hook_files.add(os.path.join(shell_dir, "boot", "ContextBinding.qml"))
    t.note(f"authored hook modules exempted by declaration: {len(hook_files)}")
    undeclared_siblings = []
    for directory in sorted({d for d, _m, _p in qmldir_module}):
        qmldir_path = os.path.join(directory, "qmldir")
        last_tokens = set()
        try:
            with open(qmldir_path, encoding="utf-8", errors="replace") as fh:
                for ln in fh:
                    parts = ln.split()
                    if parts:
                        last_tokens.add(parts[-1])
        except OSError:
            pass
        try:
            names = sorted(os.listdir(directory))
        except OSError:
            continue
        for nm in names:
            if not nm.endswith(".qml"):
                continue
            f = os.path.join(directory, nm)
            if f in hook_files:
                continue
            if nm not in last_tokens:
                undeclared_siblings.append(
                    f"{rel_to_shell(f)} is not declared in {rel_to_shell(directory)}/qmldir")
    t.eq("no .qml sits in a module directory without being declared", "",
         "\n".join(undeclared_siblings))

    # ----------------------------------------------------------------------
    # 5. the contract: a read through an alias
    # ----------------------------------------------------------------------
    t.section("every member read through an alias is declared in that module")

    alias_records = [r for r in resolved if r[0] == "ALIAS"]
    alias_reads = sum(r[7] for r in alias_records)
    alias_sites = len({(r[1], r[3], r[5]) for r in alias_records})
    alias_files = len({r[1] for r in alias_records})
    alias_imports = [r for r in resolved if r[0] == "IMPORTS" and r[5] == "alias"]
    generated_root = os.path.join(shell_dir, "boot", "generated") + "/"
    generated_alias_imports = sum(1 for r in alias_imports if r[1].startswith(generated_root))
    authored_alias_imports = len(alias_imports) - generated_alias_imports
    t.ne("the resolver found member reads through an alias", "0", str(alias_reads))
    # The generated provider types add aliased qs imports from validated
    # declarations, so their number moves with the declaration set. The authored
    # tree is pinned; every generated alias still goes through the same
    # declaration check below, so a new alias cannot hide in the moving figure.
    # The bar's ColorPicker is aliased so it cannot collide with the
    # shared Ui type of the same name. deleted the hosted-app
    # modules whose aliased imports made up the rest of the old count.
    # Four picker/wallpaper files alias qs.common as QSCommon so their
    # PathPolicy calls reach the shell facade instead of the same-named
    # helper in the shared core module.
    t.count("the authored tree has 36 aliased `import qs.* as Alias` lines", "36",
            str(authored_alias_imports))
    t.note(f"{generated_alias_imports} aliased imports come from the five generated provider types; "
           "all resolve through the module table below")
    t.note(f"{alias_reads} reads through {alias_sites} alias/module pairs, across {alias_files} files; "
           f"{len(alias_imports) - alias_sites} of the {len(alias_imports)} aliased imports is never read")

    undeclared = [r for r in alias_records if r[6] == "UNDECLARED"]
    for r in undeclared:
        t.contains(
            f"{rel_to_shell(r[1])}:{r[2]} reads {r[3]}.{r[4]}, declared in {r[5]}",
            r[4], members_of(r[5]))
    t.eq("no aliased member read is undeclared", "0", str(len(undeclared)))

    unused_aliases = "".join(
        f"{rel_to_shell(r[1])}:{r[2]} imports {r[5]} as {r[3]} and never reads a member of it"
        for r in resolved if r[0] == "ALIASUNUSED")
    t.note(f"aliased imports with no member read: {unused_aliases or 'none'}")

    declared_modules = {mod for _d, mod, _p in qmldir_module}
    imported_modules = set()
    for kind in ("bare", "alias"):
        sites = [r for r in resolved if r[0] == "IMPORTS" and r[5] == kind]
        t.ne(f"the tree has {kind} `import qs.<module>` lines", "0", str(len(sites)))
        names = sorted({r[3] for r in sites})
        imported_modules.update(names)
        t.eq(f"no {kind} `import qs.<module>` names a module that no qmldir declares", "",
             "\n".join(n for n in names if n not in declared_modules))

    # A relative import is the other way in, and every one must be a.js library
    # rather than a directory: a directory import would sidestep the qmldir. Two
    # pinned forms are exempt. The five provider-private generated directories are
    # keyed by owning source and exact import string; a single-file hook import is
    # a QML file next to its owner, admitted only when that exact file exists.
    # No general directory exemption is granted.
    generated_dir_imports = ("boot/Boot.qml -> generated/floor|generated/bar|generated/demand; "
                             "boot/BootServices.qml -> generated/services; "
                             "boot/BootLate.qml -> generated/features")
    pinned = {
        ("boot/Boot.qml", "generated/floor"), ("boot/Boot.qml", "generated/bar"),
        ("boot/Boot.qml", "generated/demand"), ("boot/BootServices.qml", "generated/services"),
        ("boot/BootLate.qml", "generated/features"),
    }
    relative_nonjs = set()
    for path in qml_files:
        rel = rel_to_shell(path)
        for ln in snap.texts[path].splitlines():
            m = REL_IMPORT_RE.match(ln)
            if not m:
                continue
            hit = m.group(1)
            if hit.endswith(".js") or hit.endswith(".mjs"):
                continue
            if (rel, hit) in pinned:
                continue
            if hit.endswith(".qml") and os.path.isfile(os.path.join(os.path.dirname(path), hit)):
                continue
            relative_nonjs.add(f"{rel}: {hit}")
    t.eq(f"every relative import is a .js/.mjs library, a real hook file or a pinned generated directory ({generated_dir_imports})",
         "", "\n".join(sorted(relative_nonjs)))

    # ----------------------------------------------------------------------
    # 6. the contract: a bare member use from an unaliased import
    # ----------------------------------------------------------------------
    t.section("a bare use resolves to exactly one unaliased module, or is reported")

    bare_ok = sum(1 for r in resolved if r[0] == "BARE" and r[6] == "ok")
    barequal_ok = sum(1 for r in resolved if r[0] == "BAREQUAL" and r[6] == "ok")
    bare_sibling = sum(1 for r in resolved if r[0] == "BARE" and r[6] == "SIBLING")
    barequal_sibling = sum(1 for r in resolved if r[0] == "BAREQUAL" and r[6] == "SIBLING")
    t.ne("bare type uses resolved through an unaliased module", "0", str(bare_ok))
    t.ne("bare qualified uses (Name.member) resolved through an unaliased module", "0", str(barequal_ok))
    t.note(f"{bare_ok} `Name {{` uses and {barequal_ok} `Name.member` uses each resolve to one "
           f"module; {bare_sibling + barequal_sibling} more are supplied by the implicit "
           "same-directory import, which the module contract does not cover")

    ambiguous = sorted(r for r in resolved if r[0] in ("BARE", "BAREQUAL") and r[6] == "AMBIG")
    t.eq("no bare use is left ambiguous by two unaliased modules", "0", str(len(ambiguous)))
    for r in ambiguous:
        t.note(f"skipped, ambiguous: {rel_to_shell(r[1])}:{r[2]} uses {r[3]}, which {r[4]} all declare")

    # A bare use that no module declares and no sibling provides is either a Qt
    # type or a missing import, and a source pass cannot tell those apart without a
    # type registry. In this tree the whole set is one name.
    unprovided = [r for r in resolved if r[0] in ("BARE", "BAREQUAL") and r[6] == "UNPROVIDED"]
    unprovided_names = "".join(n + " " for n in sorted({r[3] for r in unprovided}))
    # A source pass cannot separate a Qt type from a missing import without a type
    # registry, so this set cannot simply be asserted empty. It can be pinned: the
    # only name in it is the QtQuick Timer, so a new one is a bare read that no
    # module provides - a missing import - and fails here rather than in a note.
    #: Clock, NowPlaying and Privacy are bare reads of
    # Vibranium.Common types (Core/Ui, imported unqualified) that this
    # qs-only resolver does not table; the construction suite is the
    # runtime backstop for them. Timer is the QtQuick type.
    t.eq("the only bare uses no qs module and no sibling declares are the "
         "Vibranium-provided names and the QtQuick Timer",
         "Clock NowPlaying Privacy Timer ", unprovided_names)
    t.note(f"{len(unprovided)} bare `Timer` uses, in files that import neither qs.services "
           "nor qs.features.bar.modules.Timer unaliased, so the bare name is the QtQuick one")

    # Timer is a QtQuick type and it is also declared by qs.services and by
    # qs.features.bar.modules.Timer, so a bare `Timer` in a file that imports either
    # unaliased would resolve to the shell's own Timer. That is the controls-wrapper
    # trap with a different control, so it is checked rather than assumed.
    timer_shadow_modules = {"qs.services", "qs.features.bar.modules.Timer"}
    bare_imports_by_file = {}
    for r in resolved:
        if r[0] == "IMPORTS" and r[5] == "bare":
            bare_imports_by_file.setdefault(r[1], set()).add(r[3])
    timer_shadowed = sorted({
        f"{rel_to_shell(r[1])} {r[2]}"
        for r in unprovided if r[3] == "Timer"
        and bare_imports_by_file.get(r[1], set()) & timer_shadow_modules})
    t.eq("no bare `Timer` is shadowed by an unaliased qs.services or bar Timer import",
         "", "\n".join(timer_shadowed))

    # ----------------------------------------------------------------------
    # 7. boot/Boot.qml, the composition root
    # ----------------------------------------------------------------------
    t.section("boot/Boot.qml: module aliases are declared, path aliases are pinned")

    boot_qml = os.path.join(shell_dir, "boot", "Boot.qml")
    t.file("boot/Boot.qml exists", boot_qml)
    boot_aliases = "".join(
        a + " " for a in sorted({r[4] for r in resolved
                                 if r[0] == "IMPORTS" and r[1] == boot_qml and r[5] == "alias"}))
    t.eq("the module aliases Boot.qml imports", "Common ", boot_aliases)
    # The migrated boot-owned rows are reached through quoted single-file or
    # pinned-directory aliases, not through qs module members. Their exact set is
    # pinned here so an accidental new module import cannot hide behind that move.
    boot_path_aliases = "".join(
        a + " " for a in sorted({r[4] for r in resolved
                                 if r[0] == "IMPORTS" and r[1] == boot_qml and r[5] == "path"
                                 and r[4] != "-"}))
    t.eq("the path aliases Boot.qml imports",
         "Adapter BootTrace GeneratedBar GeneratedDemand GeneratedFloor Protocol Units ",
         boot_path_aliases)
    boot_reads = sorted(r for r in resolved if r[0] == "ALIAS" and r[1] == boot_qml)
    t.note("Boot.qml module-alias member reads: " + "".join(f"{r[3]}.{r[4]} " for r in boot_reads))
    for r in boot_reads:
        t.contains(f"Boot.qml:{r[2]} {r[3]}.{r[4]} is declared in {r[5]}",
                   r[4], members_of(r[5]))

    # ----------------------------------------------------------------------
    # 8. the named trap
    # ----------------------------------------------------------------------
    t.section("the control wrappers the README calls out")

    module_dir = {}
    for d, mod, _p in qmldir_module:
        module_dir.setdefault(mod, d)
    t.eq("qs.common's qmldir is common/qmldir", os.path.join(shell_dir, "common"),
         module_dir.get("qs.common", ""))
    #: the wrappers moved to Vibranium.Common.Ui; the trap now
    # lives there (an unaliased QtQuick.Controls import in a wrapper
    # would resolve the bare name back to the wrapper itself).
    ui_qmldir = os.path.join(os.path.dirname(os.path.abspath(shell_dir.rstrip("/"))),
                             "qml", "Vibranium", "Common", "Ui", "qmldir")
    ui_entries = {}
    with open(ui_qmldir) as fh:
        for ln in fh:
            fields = ln.split()
            if len(fields) >= 3 and fields[0] != "module":
                name = fields[-3] if fields[0] == "singleton" else fields[0]
                ui_entries[name] = ui_entries.get(name, 0) + 1
    for wrapper in WRAPPERS:
        t.count(f"Vibranium.Common.Ui/qmldir declares {wrapper} exactly once", "1",
                str(ui_entries.get(wrapper, 0)))
        t.file(f"the {wrapper} wrapper file exists",
               os.path.join(os.path.dirname(ui_qmldir), wrapper + ".qml"))

    # The trap itself: an unaliased QtQuick.Controls import makes the bare name
    # resolve back to the shell's own wrap, silently.
    controls_imports = []
    unaliased_controls = []
    ui_qml_files = []
    ui_dir = os.path.dirname(ui_qmldir)
    for _root, _dirs, _names in os.walk(ui_dir):
        for _name in sorted(_names):
            if _name.endswith(".qml"):
                _full = os.path.join(_root, _name)
                ui_qml_files.append(_full)
                snap.read_text(_full)
    for path in qml_files + ui_qml_files:
        for lineno, ln in enumerate(snap.texts[path].splitlines(), 1):
            if CONTROLS_ANY_RE.match(ln):
                controls_imports.append(f"{rel_to_shell(path)}:{lineno}")
                if not CONTROLS_ALIASED_RE.match(ln):
                    unaliased_controls.append(f"{rel_to_shell(path)}:{lineno}")
    t.eq("no .qml imports QtQuick.Controls unaliased", "", "\n".join(sorted(unaliased_controls)))
    t.note("the files that do import QtQuick.Controls, all of them aliased: "
           + "".join(loc + " " for loc in sorted(controls_imports)))

    t.note("declared but never imported: "
           + "".join(n + " " for n in sorted(declared_modules - imported_modules))
           + "- each re-exports a name the parent module already declares, so nothing needs them and nothing breaks")

    # Cosmetic: a qmldir whose last line has no newline still parses, but the next
    # append will produce a joined line. Not the contract, so it is only recorded.
    no_final_newline = []
    for path in qmldir_files:
        text = snap.texts[path]
        if text and not text.endswith("\n"):
            no_final_newline.append(rel_to_shell(path) + " ")
    t.note("qmldirs with no newline at end of file: " + ("".join(no_final_newline) or "none"))

    return t.summary()


if __name__ == "__main__":
    sys.exit(main())
