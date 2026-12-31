#!/usr/bin/env python3
"""Policy check architecture/qmldir: the module boundary contract.

Every declared qmldir entry is a real QML type providing the declared name;
every qualified (`Alias.member`) read resolves through a qmldir declaration;
`singleton` and `pragma Singleton` agree in both directions; QtQuick.Controls
is always aliased so the colliding Vibranium.Common.Ui wrappers keep their names.

Relational invariants only: README qmldir/type counts, exact alias-line counts
and exact file inventories were dropped in favour of structural rules and
two small explicit ratchet allowlists (declared renames, hook siblings).

Blind spot: a bare identifier not in any qs module or same-directory sibling
cannot be distinguished from a Qt type without a type registry; the known
Vibranium-provided bare names and QtQuick Timer are allowed, and any new
unprovided bare name fails.
"""
from __future__ import annotations

import os
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from report import Report, repo_root, root_arg  # noqa: E402
from shell_graph import PIN, shell_snapshot  # noqa: E402

CHECK = "architecture/qmldir"

TYPE_NAME_RE = re.compile(r"^[A-Z][A-Za-z0-9]*$")
ROOT_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_.]*[ \t]*\{")
IMPORT_WORDS_RE = re.compile(r"^[ \t]*import[ \t]+")
REL_IMPORT_RE = re.compile(r'^[ \t]*import[ \t]+"([^"]*)"')
COMPONENT_RE = re.compile(r"component[ \t]+[A-Z][A-Za-z0-9_]*")
BARE_RE = re.compile(r"(^|[^A-Za-z0-9_.$])([A-Z][A-Za-z0-9_]*)[ \t]*(\{|\()")
BAREQUAL_RE = re.compile(r"(^|[^A-Za-z0-9_.$])([A-Z][A-Za-z0-9_]*)[ \t]*\.[A-Za-z_]")
CONTROLS_ANY_RE = re.compile(r"^[ \t]*import[ \t]+QtQuick\.Controls[ \t]*(?:as[ \t]+|[ \t]*$)")
CONTROLS_ALIASED_RE = re.compile(r"^[ \t]*import[ \t]+QtQuick\.Controls[ \t]+as[ \t]+")
WRAPPERS = ("ScrollBar", "Slider", "Button", "CheckBox", "Toggle", "ProgressBar")

# Ratchet of deliberate `Type <- File.qml` renames, plus bare names supplied
# by Vibranium.Common or QtQuick outside the qs resolver's module table.
DECLARED_RENAMES = {
    "qs.common AppState <- state/State.qml",
    "qs.features.clipboard Clipboard <- ClipboardProxy.qml",
}
ALLOWED_BARE_UNPROVIDED = {"Clock", "NowPlaying", "Privacy", "Timer"}
TIMER_SHADOW_MODULES = {"qs.services", "qs.features.bar.modules.Timer"}


def strip_line(s: str) -> str:
    """Blank comments and string-literal contents from one line."""
    out, i, n, q, blk = [], 0, len(s), "", False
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


def check(root: Path, shell_dir: str | None = None) -> Report:
    rep = Report(CHECK, "qmldir table and every qualified member read through a declaration")
    snap = shell_snapshot(root, shell_dir)
    qmldir_files = list(snap.qmldir_files)
    qml_files = list(snap.qml_files)

    def rel_to_shell(path) -> str:
        return os.path.relpath(path, snap.shell_dir).replace(os.sep, "/")

    def at(directory, line) -> str:
        return f"{rel_to_shell(directory)}/qmldir:{line}"

    rep.add("qmldir-tree-nonempty", [] if qmldir_files and qml_files
            else ["shell\tno qmldir or .qml files found"])

    entries = []
    members: dict[str, list[str]] = {}
    qmldir_module = []
    module_lines_per_file = {}
    bad_grammar = []
    for path in qmldir_files:
        directory = os.path.dirname(path)
        module = ""
        count = 0
        for lineno, raw in enumerate(snap.texts[path].splitlines(), 1):
            if raw.startswith("module"):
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
                    bad_grammar.append(f"{at(directory, lineno)}\t{raw}")
                kind, name = "singleton", (fields[1] if len(fields) > 1 else "")
                ver, rel = (fields[2] if len(fields) > 2 else ""), (fields[3] if len(fields) > 3 else "")
            elif fields[0] == "internal":
                if len(fields) != 3:
                    bad_grammar.append(f"{at(directory, lineno)}\t{raw}")
                kind, name, ver, rel = "internal", (fields[1] if len(fields) > 1 else ""), "-", (fields[2] if len(fields) > 2 else "")
            else:
                if len(fields) != 3:
                    bad_grammar.append(f"{at(directory, lineno)}\t{raw}")
                kind, name = "type", fields[0]
                ver, rel = (fields[1] if len(fields) > 1 else ""), (fields[2] if len(fields) > 2 else "")
            entries.append((module, name, kind, ver, rel, directory, lineno))
            members.setdefault(module, []).append(name)
        module_lines_per_file[path] = count

    owner = {e[1] for e in entries}
    stems = set()
    for _mod, _name, _kind, _ver, rel, directory, _ln in entries:
        parts = rel.split("/")
        base = re.sub(r"\.qml$", "", parts[-1])
        filedir = directory + ("/" + "/".join(parts[:-1]) if len(parts) > 1 else "")
        stems.add((filedir, base))

    def members_of(module):
        return " " + " ".join(members.get(module, [])) + " "

    # --- qmldir table invariants ---
    rep.add("one-module-line-per-qmldir", [
        f"{at(os.path.dirname(p), 1)}\t{module_lines_per_file[p]} module lines"
        for p in qmldir_files if module_lines_per_file[p] != 1
    ])
    names = sorted(mod for _d, mod, _p in qmldir_module)
    rep.add("module-names-qs-prefix", [
        f"shell\tmodule {n} is not in the qs. namespace" for n in names if not n.startswith("qs.")
    ])
    seen, dupes = set(), set()
    for n in names:
        if n in seen:
            dupes.add(n)
        seen.add(n)
    rep.add("module-names-unique", [f"shell\tduplicate module {n}" for n in sorted(dupes)])
    rep.add("entry-grammar", bad_grammar)
    rep.add("entry-version-1.0", [
        f"{at(e[5], e[6])}\t{e[0]}.{e[1]} declares version {e[3]}"
        for e in entries if e[2] != "internal" and e[3] != "1.0"
    ])
    rep.add("entry-type-name", [
        f"{at(e[5], e[6])}\t{e[0]}.{e[1]} is not a QML type name"
        for e in entries if e[2] != "internal" and not TYPE_NAME_RE.match(e[1])
    ])
    seen_pairs, dup_pairs = set(), set()
    for e in entries:
        if (e[0], e[1]) in seen_pairs:
            dup_pairs.add(f"{e[0]}.{e[1]}")
        seen_pairs.add((e[0], e[1]))
    rep.add("no-duplicate-type-in-module", [
        f"shell\tduplicate type {n}" for n in sorted(dup_pairs)
    ])

    def entry_path(e):
        return os.path.join(e[5], e[4])

    def declares_root(p):
        try:
            return any(ROOT_RE.match(ln) for ln in snap.read_text(p).splitlines())
        except OSError:
            return False

    def has_pragma(p):
        try:
            return any(ln.startswith("pragma Singleton")
                       for ln in snap.read_text(p).splitlines())
        except OSError:
            return False

    rep.add("entry-file-exists", [
        f"{at(e[5], e[6])}\t{e[2]} {e[1]} -> {e[4]} is missing"
        for e in entries if not (os.path.isfile(entry_path(e))
                                 and os.access(entry_path(e), os.R_OK))
    ])
    rep.add("entry-file-is-qml", [
        f"{at(e[5], e[6])}\t{e[1]} -> {e[4]} is not a .qml file"
        for e in entries if not e[4].endswith(".qml")
    ])
    rep.add("entry-file-declares-root", [
        f"{at(e[5], e[6])}\t{e[1]} -> {e[4]} declares no root object"
        for e in entries if not declares_root(entry_path(e))
    ])
    renames = sorted(f"{e[0]} {e[1]} <- {e[4]}" for e in entries
                     if re.sub(r"\.qml$", "", e[4].rsplit("/", 1)[-1]) != e[1])
    rep.add("declared-renames-ratchet", [
        f"shell\tundeclared rename {r}" for r in renames if r not in DECLARED_RENAMES
    ])
    rep.add("declared-renames-not-stale", [
        f"shell\tstale rename allowlist entry {r}" for r in DECLARED_RENAMES
        if r not in renames
    ])
    rep.add("singleton-pragma-agreement", [
        f"{at(e[5], e[6])}\t{e[1]} declared singleton but {e[4]} has no pragma Singleton"
        for e in entries if e[2] == "singleton" and not has_pragma(entry_path(e))
    ] + [
        f"{at(e[5], e[6])}\t{e[1]} has pragma Singleton but is not declared singleton"
        for e in entries if e[2] != "singleton" and has_pragma(entry_path(e))
    ])
    pragma_files = sorted(rel_to_shell(p) for p in qml_files if has_pragma(p))
    for root_dir, _dirs, names in os.walk(snap.shell_dir):
        for nm in sorted(names):
            if not nm.endswith(".qml"):
                continue
            full = os.path.join(root_dir, nm)
            if os.path.islink(full) and has_pragma(full):
                pragma_files.append(rel_to_shell(full))
    singleton_files = sorted({rel_to_shell(entry_path(e))
                              for e in entries if e[2] == "singleton"})
    rep.add("pragma-singleton-symmetry", [
        f"shell\t{rel_to_shell(p)} disagrees between pragma and qmldir"
        for p in sorted(set(pragma_files) ^ set(singleton_files))
    ])

    # Hook sibling exemption: authored .unit.json hook modules + ContextBinding.
    hook_files = {os.path.join(snap.shell_dir, "boot", "ContextBinding.qml")}
    for root_dir, _dirs, names in os.walk(snap.shell_dir):
        for nm in sorted(names):
            if not nm.endswith(".unit.json"):
                continue
            try:
                text = (Path(root_dir) / nm).read_text(encoding="utf-8", errors="replace")
            except OSError:
                continue
            for m in re.finditer(r'"hooks"\s*:\s*"([^"]*)"', text):
                value = m.group(1)
                if value.startswith("shell/"):
                    hook_files.add(os.path.join(snap.shell_dir, value[len("shell/"):]))
    undeclared_siblings = []
    for directory in sorted({d for d, _m, _p in qmldir_module}):
        last_tokens = set()
        try:
            for ln in (Path(directory) / "qmldir").read_text(
                    encoding="utf-8", errors="replace").splitlines():
                parts = ln.split()
                if parts:
                    last_tokens.add(parts[-1])
        except OSError:
            # Missing qmldir contributes no declared last tokens.
            pass
        for nm in sorted(os.listdir(directory)):
            if not nm.endswith(".qml"):
                continue
            f = os.path.join(directory, nm)
            if f in hook_files or nm in last_tokens:
                continue
            undeclared_siblings.append(
                f"{rel_to_shell(f)}\tnot declared in {rel_to_shell(directory)}/qmldir")
    rep.add("no-undeclared-qml-sibling", undeclared_siblings)

    # --- alias / bare resolver ---
    resolved = []
    for path in qml_files:
        lines = [strip_line(ln) for ln in snap.texts[path].splitlines()]
        selfdir = os.path.dirname(path)
        pathalias, aliasmod, aliasline, baremod = set(), {}, {}, set()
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
        for alias, mod in aliasmod.items():
            pattern = re.compile(
                r"(^|[^A-Za-z0-9_.$])" + re.escape(alias) + r"\.([A-Za-z_][A-Za-z0-9_]*)")
            cnt, first = {}, {}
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
        local = {m.group(0).split()[-1] for s in lines for m in COMPONENT_RE.finditer(s)}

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
            elif (selfdir, nm) in stems:
                resolved.append((kind, path, ln, nm, "sibling", "", "SIBLING", 0))
            else:
                resolved.append((kind, path, ln, nm, "-", "", "UNPROVIDED", 0))

        bseen, qseen = {}, {}
        for n, s in enumerate(lines, 1):
            for m in BARE_RE.finditer(s):
                if m.group(2) in owner and m.group(2) not in bseen:
                    bseen[m.group(2)] = n
            for m in BAREQUAL_RE.finditer(s):
                if m.group(2) in owner and m.group(2) not in qseen:
                    qseen[m.group(2)] = n
        for nm, ln in bseen.items():
            report("BARE", nm, ln)
        for nm, ln in qseen.items():
            report("BAREQUAL", nm, ln)

    alias_records = [r for r in resolved if r[0] == "ALIAS"]
    rep.add("alias-reads-exist", [] if alias_records
            else ["shell\tno qualified reads through module aliases (vacuous contract)"])
    rep.add("aliased-member-declared", [
        f"{rel_to_shell(r[1])}:{r[2]}\t{r[3]}.{r[4]} not declared in {r[5]}"
        for r in alias_records if r[6] == "UNDECLARED"
    ])
    declared_modules = {mod for _d, mod, _p in qmldir_module}
    for kind in ("bare", "alias"):
        sites = [r for r in resolved if r[0] == "IMPORTS" and r[5] == kind]
        rep.add(f"{kind}-imports-exist", [] if sites
                else [f"shell\tno {kind} qs.* imports found"])
        rep.add(f"{kind}-imports-declared", [
            f"{rel_to_shell(r[1])}:{r[2]}\tmodule {r[3]} not declared in any qmldir"
            for r in sites if r[3] not in declared_modules
        ])

    pinned = set(PIN)
    relative_nonjs = set()
    for path in qml_files:
        rel = rel_to_shell(path)
        for ln in snap.texts[path].splitlines():
            m = REL_IMPORT_RE.match(ln)
            if not m:
                continue
            hit = m.group(1)
            if hit.endswith((".js", ".mjs")) or (f"shell/{rel}", hit) in pinned:
                continue
            if hit.endswith(".qml") and os.path.isfile(os.path.join(os.path.dirname(path), hit)):
                continue
            relative_nonjs.add(f"{rel}\trelative import {hit} is neither a library nor a pinned hook")
    rep.add("relative-imports-pinned", sorted(relative_nonjs))

    ambiguous = [r for r in resolved if r[0] in ("BARE", "BAREQUAL") and r[6] == "AMBIG"]
    rep.add("no-ambiguous-bare-use", [
        f"{rel_to_shell(r[1])}:{r[2]}\t{r[3]} declared by {r[4]}" for r in ambiguous
    ])
    unprovided = [r for r in resolved if r[0] in ("BARE", "BAREQUAL") and r[6] == "UNPROVIDED"]
    rep.add("no-new-unprovided-bare-use", [
        f"{rel_to_shell(r[1])}:{r[2]}\tbare {r[3]} is neither a module nor sibling type"
        for r in unprovided if r[3] not in ALLOWED_BARE_UNPROVIDED
    ])
    bare_imports_by_file = {}
    for r in resolved:
        if r[0] == "IMPORTS" and r[5] == "bare":
            bare_imports_by_file.setdefault(r[1], set()).add(r[3])
    # A bare `Timer` in a file that imports qs.services or the bar Timer
    # module unaliased resolves to the shell's own Timer instead of QtQuick's.
    timer_rows = [r for r in resolved
                  if r[0] in ("BARE", "BAREQUAL")
                  and r[3] == "Timer"
                  and r[6] in ("ok", "UNPROVIDED", "AMBIG")]
    rep.add("bare-timer-not-shadowed", [
        f"{rel_to_shell(r[1])}:{r[2]}\tbare Timer shadowed by unaliased qs import"
        for r in timer_rows
        if bare_imports_by_file.get(r[1], set()) & TIMER_SHADOW_MODULES
    ])

    # Boot.qml: every module-alias read is declared, no unpinned module aliases.
    boot_qml = os.path.join(snap.shell_dir, "boot", "Boot.qml")
    rep.add("boot-qml-exists", [] if os.path.isfile(boot_qml)
            else ["shell/boot/Boot.qml\tmissing"])
    if os.path.isfile(boot_qml):
        boot_aliases = sorted({r[4] for r in resolved
                               if r[0] == "IMPORTS" and r[1] == boot_qml and r[5] == "alias"})
        rep.add("boot-one-module-alias", [] if len(boot_aliases) <= 1
                else [f"shell/boot/Boot.qml\tmodule aliases {boot_aliases} exceed the single-alias contract"])

    # The named trap: colliding wrappers exist and Controls is always aliased.
    ui_qmldir = root / "src" / "ui-kit" / "Vibranium" / "Common" / "Ui" / "qmldir"
    rep.add("ui-qmldir-exists", [] if ui_qmldir.is_file()
            else ["src/ui-kit/Vibranium/Common/Ui/qmldir\tmissing"])
    ui_entries: dict[str, int] = {}
    if ui_qmldir.is_file():
        for ln in ui_qmldir.read_text(encoding="utf-8", errors="replace").splitlines():
            fields = ln.split()
            if len(fields) >= 3 and fields[0] != "module":
                name = fields[-3] if fields[0] == "singleton" else fields[0]
                ui_entries[name] = ui_entries.get(name, 0) + 1
        rep.add("ui-wrapper-exports", [
            f"src/ui-kit/Vibranium/Common/Ui/qmldir\t{wrapper} declared {ui_entries.get(wrapper, 0)} times"
            for wrapper in WRAPPERS if ui_entries.get(wrapper, 0) != 1
        ])
        rep.add("ui-wrapper-files", [
            f"src/ui-kit/Vibranium/Common/Ui/{wrapper}.qml\tmissing wrapper file"
            for wrapper in WRAPPERS
            if not (ui_qmldir.parent / f"{wrapper}.qml").is_file()
        ])
    ui_qml_files = []
    if ui_qmldir.parent.is_dir():
        for bd, _dirs, names in os.walk(ui_qmldir):
            for name in sorted(names):
                if name.endswith(".qml"):
                    full = os.path.join(bd, name)
                    ui_qml_files.append(full)
                    snap.read_text(full)
    unaliased_controls = []
    for path in qml_files + ui_qml_files:
        for lineno, ln in enumerate(snap.texts[path].splitlines(), 1):
            if CONTROLS_ANY_RE.match(ln) and not CONTROLS_ALIASED_RE.match(ln):
                unaliased_controls.append(f"{rel_to_shell(path)}:{lineno}\t"
                                          "unaliased QtQuick.Controls import")
    rep.add("controls-always-aliased", unaliased_controls)
    rep.note("exact qmldir/file/alias counts are intentionally not pinned; "
             "structural declaration and resolution invariants carry the contract")
    return rep


def main(argv: list[str] | None = None) -> int:
    ap = root_arg(__doc__)
    ap.add_argument("--shell-dir", default=None, help="shell tree to analyze")
    args = ap.parse_args(argv)
    return check(repo_root(args.root), args.shell_dir).summary(as_json=args.json)


if __name__ == "__main__":
    raise SystemExit(main())
