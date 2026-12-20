#!/usr/bin/env python3
"""Suite: layers - the import-direction contract in shell/README.md.

Every assertion restates one rule from "Layers and import direction":
boot may import everything, features may import common/services/own
layer, services may import common/own layer, common may import nothing
but Qt/Quickshell and sibling common code, boot is never a dependency,
and the five generated handler types are private to their provider.
"""
from __future__ import annotations

import argparse
import os
import re
import sys
from collections import Counter
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "lib"))
from harness_py import Harness  # noqa: E402
from source_analysis import Snapshot  # noqa: E402


def _augment_common_symlinks(snap):
    """Symlink forwarders: moved Common files leave a symlink at their old
    shell path (the snapshot skips symlinks). Imports naming an old
    path resolve through the symlink to qml/Vibranium/Common, so the
    symlink paths join the exists set under their old shell names.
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

CLOSURE_SOURCES = (
    "shell/boot/Boot.qml shell/boot/AsyncLoader.qml shell/boot/BootPump.qml "
    "shell/boot/BootTrace.js shell/boot/Units.adapter.js shell/boot/BootServices.qml "
    "shell/boot/BootLate.qml shell/boot/generated/floor/FloorHandlers.qml "
    "shell/boot/generated/services/ServicesHandlers.qml "
    "shell/boot/generated/features/FeaturesHandlers.qml "
    "shell/boot/generated/bar/BarHandlers.qml "
    "shell/boot/generated/demand/DemandHandlers.qml").split()

OWNER_DIR = {"boot": "floor", "services": "services", "features": "features",
             "bar": "bar", "demand": "demand"}
OWNER_TYPE = {"boot": "FloorHandlers", "services": "ServicesHandlers",
              "features": "FeaturesHandlers", "bar": "BarHandlers",
              "demand": "DemandHandlers"}
OWNER_SOURCE = {"boot": "shell/boot/Boot.qml",
                "services": "shell/boot/BootServices.qml",
                "features": "shell/boot/BootLate.qml",
                "bar": "shell/boot/Boot.qml",
                "demand": "shell/boot/Boot.qml"}


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--shell-dir", default=None,
                    help="shell tree to analyze (default: the repo shell/)")
    args = ap.parse_args()

    if args.shell_dir:
        shell_dir = os.path.abspath(args.shell_dir)
    else:
        shell_dir = str(Path(__file__).resolve().parents[4] / "shell")

    t = Harness("layers", "the four-layer import-direction contract from shell/README.md")
    snap = Snapshot.build(shell_dir)
    _augment_common_symlinks(snap)
    edges = snap.resolve()
    closure = snap.closure(edges, CLOSURE_SOURCES)

    def layer_files(layer):
        # The snapshot inventories regular files only. Since the
        # shared-library moves, a moved file's old shell path is a
        # symlink forwarder and still part of the layer's published
        # surface (imports naming it keep resolving), so count
        # forwarder files at their shell paths as well. Directory
        # symlinks (shell/common/Core and kin) are not descended, so
        # no file is counted twice.
        if layer == "composition":
            return len([f for f in snap.files
                        if re.match(r"^shell/[^/]+\.(qml|js)$", f)])
        count = len([f for f in snap.files
                     if f.startswith(f"shell/{layer}/")
                     and (f.endswith(".qml") or f.endswith(".js"))])
        layer_root = os.path.join(snap.shell_dir, layer)
        for root, _dirs, names in os.walk(layer_root):
            for name in names:
                if name.endswith((".qml", ".js")) and os.path.islink(os.path.join(root, name)):
                    count += 1
        return count

    def offenders(pred):
        return [f"{e.src}:{e.line} -> {e.target} [{e.kind} {e.detail}]"
                for e in edges if pred(e)]

    def rule(label, pred):
        offs = offenders(pred)
        t.eq(label, "0", str(len(offs)))
        if offs:
            t.note(f'offenders for "{label}":\n' + "\n".join(offs))

    def strays_list():
        out = []
        for full in sorted(snap.qml_files + snap.js_files):
            rel = snap.rel(full)
            if re.match(r"^shell/(boot|common|features|services)/", rel) \
                    or rel == "shell/shell.qml":
                continue
            out.append(rel)
        return out

    def edge_exists(src, kind, detail, target):
        return any(e.src == src and e.kind == kind and e.detail == detail
                   and e.target == target for e in edges)

    def modules_of(src):
        return sorted({e.detail for e in edges if e.src == src and e.kind == "module"
                       and not re.match(r"^Qt[.A-Z]", e.detail)
                       and not re.match(r"^Quickshell([.]|$)", e.detail)})

    def registered(qmldir_rel, type_name, fname):
        path = os.path.join(shell_dir, qmldir_rel)
        if not os.path.isfile(path):
            return False
        return bool(re.search(rf"^{type_name} .* {re.escape(fname)}$",
                              snap.read_text(path), re.M))

    t.section("the four layers exist, and the README's file counts still hold")
    for layer in ["boot", "common", "features", "services"]:
        t.true(f"the {layer}/ layer directory exists",
               os.path.isdir(os.path.join(shell_dir, layer)))
    t.true("the composition root shell.qml exists",
           os.path.isfile(os.path.join(shell_dir, "shell.qml")))
    #: hosted apps, keybindings and cursor/font/file pickers left
    # features/; the recorded surface is the remainder.
    t.true("features/ still carries at least its recorded file surface",
           layer_files("features") >= 154)
    #: the legacy screenshot module and its hooks left; the proxy
    # unit's own file is the remaining authored module.
    t.count("services/ holds its baseline files plus the screenshot proxy module",
            "30", str(layer_files("services")))
    #: shared types moved to Vibranium.Common.*; their shell
    # symlink forwarders and qs.common entries were deleted.
    t.true("common/ still carries at least its recorded file surface",
           layer_files("common") >= 87)
    boot_hooks = len([f for f in snap.files if f.startswith("shell/boot/")
                      and os.path.basename(f).endswith("UnitHooks.qml")])
    # adds boot/ContextBinding.qml beside the published boot files.
    t.count("boot/ holds the 4 published files, boot records, all five "
            "generated handler types, and ContextBinding", "14",
            str(layer_files("boot") - boot_hooks))
    t.count("boot/ holds two authored hook modules beside the bar and annotation "
            "declarations", "2", str(boot_hooks))
    t.true("the boot recorder exists",
           os.path.isfile(os.path.join(shell_dir, "boot/BootTrace.js")))
    trace_path = os.path.join(shell_dir, "boot/BootTrace.js")
    trace_first = ""
    if os.path.isfile(trace_path) and os.path.getsize(trace_path) > 0:
        trace_lines = snap.read_text(trace_path).splitlines()
        trace_first = trace_lines[0] if trace_lines else ""
    t.eq("the boot recorder is a .pragma library", ".pragma library", trace_first)
    t.true("the FIFO pump exists and is registered in qs.boot",
           os.path.isfile(os.path.join(shell_dir, "boot/BootPump.qml"))
           and registered("boot/qmldir", "BootPump", "BootPump.qml"))
    t.true("the async loader exists and is registered in qs.boot",
           os.path.isfile(os.path.join(shell_dir, "boot/AsyncLoader.qml"))
           and registered("boot/qmldir", "AsyncLoader", "AsyncLoader.qml"))
    t.count("the composition root is the single file the README publishes",
            "1", str(layer_files("composition")))

    t.section("every module sits inside one of the four layers, and every file inside one")
    strays = strays_list()
    t.eq("every .qml and .js in the tree is in boot/ common/ features/ services/ "
         "or is shell.qml", "0", str(len(strays)))
    if strays:
        t.note("files in no layer:\n" + "\n".join(strays))
    rule("no resolved edge lands on a file that is in no layer",
         lambda e: e.how != "external" and e.tlayer == "stray")
    rule("no resolved edge leaves a file that is in no layer",
         lambda e: e.slayer == "stray")

    t.section("the resolver resolves every edge, not only the import lines")
    t.not_empty("the tree has dependency edges to resolve", edges)
    t.eq("no versioned import names a module no qmldir declares", "0",
         str(len([e for e in edges if e.kind == "module" and e.how == "unknown-module"])))
    t.eq("no relative import points at a file that is not there", "0",
         str(len([e for e in edges if e.kind in ("reljs", "relqml") and e.how == "missing"])))
    t.eq("no bare member reference reads through an alias that was never declared", "0",
         str(len([e for e in edges if e.kind == "member" and e.how == "noalias"])))
    kinds = Counter(f"{e.kind}/{e.how}" for e in edges)
    t.note(f"{len(edges)} edges resolved: "
           + " ".join(f"{k}={v}" for k, v in sorted(kinds.items()))
           + (" " if kinds else ""))

    t.section("common/ is the neutral layer: nothing but Qt/Quickshell and siblings")
    rule("no common/ file imports qs.boot",
         lambda e: e.slayer == "common" and e.tlayer == "boot")
    rule("no common/ file imports a qs.features module",
         lambda e: e.slayer == "common" and e.tlayer == "features")
    rule("no common/ file imports a qs.services module",
         lambda e: e.slayer == "common" and e.tlayer == "services")
    rule("no common/ file reaches outside common/ by relative path",
         lambda e: e.slayer == "common" and e.kind in ("reljs", "relqml")
         and e.tlayer != "common")
    t.true("common/ does read sibling common code, so the rule above is not vacuous",
           len([e for e in edges if e.slayer == "common" and e.tlayer == "common"]) > 0)

    t.section("services/ never imports features/: the handoff count is zero")
    handoffs = len([e for e in edges if e.slayer == "services" and e.tlayer == "features"])
    t.note(f"handoffs={handoffs} (services/ -> features/, every edge kind)")
    t.eq("handoffs: no resolved services/ -> features/ edge", "0", str(handoffs))
    rule("no services/ file imports a qs.features module",
         lambda e: e.slayer == "services" and e.kind == "module" and e.tlayer == "features")
    rule("no services/ file reads a member of a features module",
         lambda e: e.slayer == "services" and e.kind == "member" and e.tlayer == "features")
    rule("no services/ file reaches into features/ by relative path",
         lambda e: e.slayer == "services" and e.kind in ("reljs", "relqml")
         and e.tlayer == "features")
    t.note("features/ -> services/ is real and legal: "
           f"{len(sorted({e.src for e in edges if e.slayer == 'features' and e.tlayer == 'services'}))} files do it")

    t.section("features/bar and features/wallpaper never import each other")
    rule("no features/bar file reaches features/wallpaper",
         lambda e: e.ssub == "bar" and e.tsub == "wallpaper")
    rule("no features/wallpaper file reaches features/bar",
         lambda e: e.ssub == "wallpaper" and e.tsub == "bar")
    rule("the forbidden pair is absent as a versioned import, a relative import and a member read",
         lambda e: e.ssub in ("bar", "wallpaper") and e.tsub in ("bar", "wallpaper")
         and e.ssub != e.tsub)
    barview = snap.read_text(os.path.join(shell_dir, "features/bar/BarView.qml"))
    t.match("BarView.qml reads DesktopActions out of common/",
            r"\bDesktopActions\b", barview)
    wallview = snap.read_text(os.path.join(shell_dir, "features/wallpaper/WallpaperView.qml"))
    t.match("WallpaperView.qml reads DesktopLayoutState out of common/",
            r"\bDesktopLayoutState\b", wallview)

    t.section("the bar demands its gated services itself and never names the catalog")
    barruntime = snap.read_text(os.path.join(shell_dir, "features/bar/BarRuntime.qml"))
    t.match("Bar.qml carries an executable UnitGate.ensure call",
            r"\bUnitGate\.ensure\([^)]", barruntime)
    cat_re = re.compile(r"\b(qs\.boot|BootRegistry)\b")
    bar_refs = 0
    boot_named = set()
    for full in sorted(snap.qml_files + snap.js_files):
        txt = snap.texts[full]
        if full.startswith(os.path.join(shell_dir, "features/bar") + os.sep):
            bar_refs += len([ln for ln in txt.splitlines() if cat_re.search(ln)])
        if full.startswith(os.path.join(shell_dir, "boot") + os.sep) \
                or full == os.path.join(shell_dir, "shell.qml"):
            if cat_re.search(txt):
                boot_named.add(full)
    t.note(f"features/bar names qs.boot or BootRegistry on {bar_refs} line(s)")
    t.eq("no features/bar file names qs.boot or BootRegistry", "0", str(bar_refs))
    t.true("boot/ and shell.qml do name both, so the scan above is not vacuous",
           len(boot_named) > 0)

    t.section("only boot/ (and shell.qml) may import every layer")
    rule("no common/ file imports boot",
         lambda e: e.slayer == "common" and e.tlayer == "boot")
    rule("no features/ file imports boot",
         lambda e: e.slayer == "features" and e.tlayer == "boot")
    rule("no services/ file imports boot",
         lambda e: e.slayer == "services" and e.tlayer == "boot")
    for layer in ["common", "features", "services"]:
        t.true(f"boot/ really does reach {layer}/, so the rule above is not vacuous",
               len([e for e in edges if e.slayer == "boot" and e.tlayer == layer]) > 0)

    t.section("boot is the composition root: it is never anyone's dependency")
    rule("the only edge into the boot layer is boot/ reading its own module",
         lambda e: e.tlayer == "boot" and e.slayer not in ("boot", "composition"))
    into_boot = [e for e in edges if e.tlayer == "boot" and e.slayer != "boot"]
    t.eq("shell.qml, the composition root, is the one non-boot importer",
         "1", str(len(into_boot)))
    t.eq("and it is shell.qml that reads it", "shell/shell.qml",
         "\n".join(sorted({e.src for e in into_boot})))
    rule("no boot/ file imports a boot module other than its own",
         lambda e: e.slayer == "boot" and e.tlayer == "boot"
         and e.kind == "module" and e.detail != "qs.boot")
    boot_self = [e for e in edges if e.slayer == "boot" and e.tlayer == "boot"]
    t.note("boot/ reads its own module " + " ".join(
        f"{e.src}:{e.line} ({e.detail})" for e in boot_self)
        + (" " if boot_self else ""))

    t.section("the five generated handler types are private to their own provider")
    for provider in ["boot", "services", "features", "bar", "demand"]:
        gen_dir = f"shell/boot/generated/{OWNER_DIR[provider]}"
        typ = f"{OWNER_TYPE[provider]}.qml"
        src = OWNER_SOURCE[provider]
        t.true(f"the generated {provider} type exists at its pinned path",
               os.path.isfile(os.path.join(shell_dir, gen_dir[len("shell/"):], typ)))
        t.true(f"{src} imports {gen_dir[len('shell/'):]}",
               edge_exists(src, "relqml", f"generated/{OWNER_DIR[provider]}", gen_dir))
        t.true(f"{src} reads the pinned {provider} type out of that directory",
               any(e.src == src and e.kind == "member" and e.target == f"{gen_dir}/{typ}"
                   for e in edges))
        extra = sorted(set(modules_of(f"{gen_dir}/{typ}")) - set(modules_of(src)))
        t.eq(f"the generated {provider} type adds no module its provider does not import",
             "", "\n".join(extra))
    t.true("the generated services type resolves through qs.services",
           edge_exists("shell/boot/generated/services/ServicesHandlers.qml",
                       "module", "qs.services", "shell/services"))
    t.true("the generated features type resolves through qs.features.launcher",
           edge_exists("shell/boot/generated/features/FeaturesHandlers.qml",
                       "module", "qs.features.launcher", "shell/features/launcher"))
    t.true("a generated handler reads a declared member of the qs.services module",
           any(e.src == "shell/boot/generated/services/ServicesHandlers.qml"
               and e.kind == "member" and e.tlayer == "services" for e in edges))
    gen_rel = [e for e in edges if e.src.startswith("shell/boot/generated/")
               and e.kind == "relqml" and e.how == "file"]
    t.note(f"generated single-file hook imports: {len(gen_rel)}")
    bad_gen = [f"{e.src}:{e.line} -> {e.detail}" for e in edges
               if e.src.startswith("shell/boot/generated/")
               and e.kind in ("relqml", "member")
               and e.how not in ("file", "relfile", "dir", "reldir", "module", "external")]
    t.eq("every generated relative import resolves to a file or a pinned directory",
         "", "\n".join(bad_gen))
    unpinned = [f"{e.src}:{e.line} -> {e.detail}" for e in edges
                if e.src.startswith("shell/boot/generated/") and e.kind == "relqml"
                and e.how == "dir"
                and not re.match(r"^generated/(floor|services|features|bar|demand)$",
                                 e.detail)]
    t.eq("no generated type imports an unpinned relative directory",
         "", "\n".join(unpinned))
    for src in ["shell/boot/AsyncLoader.qml", "shell/boot/BootPump.qml",
                "shell/boot/BootTrace.js", "shell/boot/Units.adapter.js"]:
        t.eq(f"{src} reaches no generated directory", "0",
             str(len([c for c in closure if c[0] == src])))
    for provider in ["floor", "services", "features", "bar", "demand"]:
        owner = OWNER_SOURCE[[k for k in OWNER_DIR if OWNER_DIR[k] == provider][-1]]
        reachers = sorted({s for s, c in closure
                           if c.startswith(f"shell/boot/generated/{provider}/")})
        t.eq(f"only {owner} reaches generated/{provider}",
             owner, " ".join(reachers))
    five = [c for c in closure if (c[0] == "shell/boot/Boot.qml" and c[1] in (
        "shell/boot/generated/floor/FloorHandlers.qml",
        "shell/boot/generated/bar/BarHandlers.qml",
        "shell/boot/generated/demand/DemandHandlers.qml"))
        or (c[0] == "shell/boot/BootServices.qml"
            and c[1] == "shell/boot/generated/services/ServicesHandlers.qml")
        or (c[0] == "shell/boot/BootLate.qml"
            and c[1] == "shell/boot/generated/features/FeaturesHandlers.qml")]
    t.true("the closure sees the five pinned owner/type edges, so the rules are not vacuous",
           len(five) == 5)
    for src in ["shell/boot/Boot.qml", "shell/boot/generated/floor/FloorHandlers.qml",
                "shell/boot/generated/bar/BarHandlers.qml",
                "shell/boot/generated/demand/DemandHandlers.qml"]:
        heavy = len([e for e in edges if e.src == src and e.kind == "module"
                     and (e.detail == "qs.features.bar"
                          or re.search(r"annotation", e.detail, re.I))])
        t.eq(f"{src} imports neither the heavy bar module nor an annotation module",
             "0", str(heavy))
    boot_txt = snap.read_text(os.path.join(shell_dir, "boot/Boot.qml"))
    t.contains("the bar runtime is still reached by URL, not by a compile-time import",
               'Qt.resolvedUrl("../features/bar/BarRuntime.qml")', boot_txt)
    t.contains("the annotation controller is still demand-activated",
               "annotationLoader.active = true", boot_txt)

    t.section("the whole table in one derived fact: the set of cross-layer edges")
    cross = sorted({f"{e.slayer} -> {e.tlayer}" for e in edges
                    if e.how != "external" and e.slayer != e.tlayer})
    t.eq("the resolved cross-layer edge set is exactly the contract",
         "boot -> common\nboot -> features\nboot -> services\ncomposition -> boot\n"
         "features -> common\nfeatures -> services\nservices -> common",
         "\n".join(cross))

    t.section("every .js under common/ that is a QML library keeps its layer")
    rule("no common/ .js .imports a file outside common/",
         lambda e: e.slayer == "common" and e.kind == "reljs" and e.tlayer != "common")
    t.true("common/ has .js libraries that do .import their siblings",
           len([e for e in edges if e.slayer == "common" and e.kind == "reljs"
                and e.tlayer == "common"]) > 0)
    shared_js = len([e for e in edges if e.tlayer == "common" and e.slayer != "common"
                     and e.target.endswith(".js")])
    t.true("common/ is the shared library layer: other layers reach its .js files",
           shared_js > 0)
    t.note(f"{shared_js} cross-layer edges land on a .js under common/; "
           "all of them resolve to a real file")

    return t.summary()


if __name__ == "__main__":
    sys.exit(main())
