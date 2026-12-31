#!/usr/bin/env python3
"""Policy check architecture/imports: every import, module entry and alias resolves.

Relational invariants over the shared source_analysis graph:
* every qs.* import names a qmldir-declared module; external imports are
  Qt/Quickshell/Vibranium.Common;
* every relative import and member read resolves to a real file or a pinned
  provider directory, and every directory import is pinned to its owner type;
* every .js .import target is a .pragma library, and no .qml uses .import;
* QtQuick.Controls is always aliased, only by Vibranium.Common.Ui wrappers,
  and every alias is actually used.

Blind spot: qmllint diagnostics are a recorded note only (tool availability
varies); this check owns static resolution, not Qt's type checker.
"""
from __future__ import annotations

import os
import re
import sys
from collections import Counter
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from report import Report, repo_root, root_arg  # noqa: E402
from shell_graph import PIN, shell_snapshot  # noqa: E402

CHECK = "architecture/imports"


def check(root: Path, shell_dir: str | None = None) -> Report:
    rep = Report(CHECK, "every import, module entry and alias in shell/ resolves")
    snap = shell_snapshot(root, shell_dir)
    edges = snap.resolve()

    def zero(rule: str, pred) -> bool:
        return rep.add(rule, [
            f"{e.src}:{e.line}\t{e.kind} {e.detail} -> {e.target or '-'} ({e.how})"
            for e in edges if pred(e)
        ])

    declared = set(snap.modules_table())
    ext_bad = [f"{e.src}:{e.line}\t{e.detail}" for e in edges
               if e.kind == "module" and e.how == "external"
               and not re.match(r"^Qt[.A-Z]", e.detail)
               and not re.match(r"^Quickshell([.]|$)", e.detail)
               and not re.match(r"^Vibranium\.Common([.]|$)", e.detail)
               and not re.match(r"^Vibranium\.Host([.]|$)", e.detail)]
    rep.add("module-edge-whitelist", ext_bad)
    imported_qs = sorted({e.detail for e in edges
                          if e.kind == "module" and e.detail.startswith("qs.")})
    rep.add("qs-import-declared", [m for m in imported_qs if m not in declared])
    rep.add("edges-resolved", [
        f"{e.src}:{e.line}\t{e.kind} {e.detail} ({e.how})"
        for e in edges if e.how in ("unknown-module", "missing", "noalias")
    ])
    rep.note(f"{len(imported_qs)} of {len(declared)} declared qs.* modules are imported; "
             "an unimported module is a boundary, not a broken edge")
    kinds = Counter(f"{e.kind}/{e.how}" for e in edges)
    rep.note("edges by kind: " + " ".join(f"{k}={v}" for k, v in sorted(kinds.items())))

    zero("reljs-target-exists", lambda e: e.kind == "reljs" and e.how == "missing")
    zero("relqml-target-exists", lambda e: e.kind == "relqml" and e.how == "missing")
    zero("member-target-exists", lambda e: e.kind == "member" and e.how == "missing")
    zero("member-alias-declared", lambda e: e.kind == "member" and e.how == "noalias")
    zero("member-module-declared",
         lambda e: e.kind == "member" and e.how == "unknown-module")
    zero("qml-no-dot-import", lambda e: e.kind == "reljs" and e.src.endswith(".qml"))

    not_lib = []
    for target in sorted({e.target for e in edges
                          if e.kind == "reljs" and e.target.endswith(".js")}):
        if target and target != "-":
            txt = snap.read_text(os.path.join(snap.shell_dir, target[len("shell/"):]))
            if not any(ln.startswith(".pragma library") for ln in txt.splitlines()):
                not_lib.append(target)
    rep.add("reljs-target-is-library", not_lib)
    rep.add("tree-has-relqml-edges", [] if any(e.kind == "relqml" for e in edges)
            else ["no relative QML import edges found (vacuous import check)"])
    rep.add("tree-has-member-module-edges",
            [] if any(e.kind == "member" and e.how == "module" for e in edges)
            else ["no qualified reads through module aliases found"])

    dir_edges = [e for e in edges if e.kind == "relqml" and e.how == "dir"]
    pair_map = {f"{src} {imp}": fname for (src, imp), fname in PIN.items()}
    unpinned = []
    for e in dir_edges:
        key = f"{e.src} {e.detail}"
        if key not in pair_map:
            unpinned.append(f"{e.src}:{e.line}\t{key} is not a pinned owner/type pair")
    rep.add("directory-imports-pinned", unpinned)
    rep.add("directory-imports-nonvacuous", [] if dir_edges
            else ["no relative directory imports found (pin table unexercised)"])

    # QtQuick.Controls trap (also covers Vibranium.Common.Ui wrappers).
    unal_re = re.compile(r"^[ \t]*import[ \t]+QtQuick\.Controls[ \t]*$")
    aliased_re = re.compile(r"^[ \t]*import[ \t]+QtQuick\.Controls[ \t]+as[ \t]+")
    any_ctl_re = re.compile(r"^[ \t]*import[ \t]+QtQuick\.Controls")
    alias_re = re.compile(
        r"^[ \t]*import[ \t]+QtQuick\.Controls[ \t]+as[ \t]+([A-Za-z_][A-Za-z0-9_]*)")
    scan_files = list(snap.qml_files + snap.js_files)
    ui_root = root / "src" / "ui-kit" / "Vibranium" / "Common" / "Ui"
    if ui_root.is_dir():
        for base, _dirs, names in os.walk(ui_root):
            for name in sorted(names):
                if name.endswith((".qml", ".js")):
                    full = os.path.join(base, name)
                    scan_files.append(full)
                    snap.read_text(full)
    unaliased = []
    ctl_files = []
    any_files = []
    for full in sorted(scan_files):
        lines = snap.texts[full].splitlines()
        for idx, ln in enumerate(lines, 1):
            if unal_re.match(ln):
                unaliased.append(f"{snap.rel(full)}:{idx}\tunaliased QtQuick.Controls import")
        if any(aliased_re.match(ln) for ln in lines):
            ctl_files.append(full)
        if any(any_ctl_re.match(ln) for ln in lines):
            any_files.append(full)
    rep.add("controls-always-aliased", unaliased)
    rep.add("controls-import-exercised", [] if ctl_files
            else ["no file imports QtQuick.Controls (trap rule unexercised)"])
    rep.add("controls-all-aliased", [
        f"{snap.rel(f)}\tControls import without alias"
        for f in sorted(set(any_files) - set(ctl_files))
    ])
    rep.add("controls-only-ui-wrappers", [
        f"{snap.rel(f)}\tControls import outside Vibranium.Common.Ui wrappers"
        for f in ctl_files
        if not (snap.rel(f).startswith("shell/common/")
                or "/src/ui-kit/Vibranium/Common/Ui/" in f.replace(os.sep, "/"))
    ])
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
            unused.append(f"{snap.rel(f)}\talias {am or '<none>'} never read")
    rep.add("controls-alias-used", unused)
    ui_qmldir = ui_root / "qmldir"
    if ui_qmldir.is_file():
        ents = set()
        for ln in ui_qmldir.read_text(encoding="utf-8", errors="replace").splitlines():
            fields = ln.split()
            if len(fields) >= 3 and fields[0] != "module":
                ents.add(fields[-3] if fields[0] == "singleton" else fields[0])
        rep.add("ui-wrapper-exports", [
            f"src/ui-kit/Vibranium/Common/Ui/qmldir\tmissing colliding wrapper {w}"
            for w in ("ScrollBar", "Button", "CheckBox", "Toggle", "ProgressBar")
            if w not in ents
        ])
    return rep


def main(argv: list[str] | None = None) -> int:
    ap = root_arg(__doc__)
    ap.add_argument("--shell-dir", default=None, help="shell tree to analyze")
    args = ap.parse_args(argv)
    return check(repo_root(args.root), args.shell_dir).summary(as_json=args.json)


if __name__ == "__main__":
    raise SystemExit(main())
