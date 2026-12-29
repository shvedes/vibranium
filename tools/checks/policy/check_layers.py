#!/usr/bin/env python3
"""Policy check architecture/layers: the four-layer import-direction contract.

Rewrites the legacy exact file-count inventories as relational invariants:
the four layers and composition root exist, the boot recorder is a .pragma
library, each of the five generated handler types exists at its pinned path
and is reached exclusively by its provider. No brittle count of authored
files survives; relational import rules carry the contract.

Blind spot: dynamic Qt.resolvedUrl / Loader URLs are not graph edges; the
two documented boot URLs are checked as literal relational contracts.
"""
from __future__ import annotations

import os
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from report import Report, repo_root, root_arg  # noqa: E402
from shell_graph import shell_snapshot  # noqa: E402

CHECK = "architecture/layers"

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


def check(root: Path, shell_dir: str | None = None) -> Report:
    rep = Report(CHECK, "the four-layer import-direction contract from shell/README.md")
    snap = shell_snapshot(root, shell_dir)
    shell = Path(snap.shell_dir)
    edges = snap.resolve()
    closure = snap.closure(edges, CLOSURE_SOURCES)

    def rule(label: str, pred) -> bool:
        return rep.add(label, [
            f"{e.src}:{e.line}\t-> {e.target} [{e.kind} {e.detail}]"
            for e in edges if pred(e)
        ])

    def offenders(pred):
        return [f"{e.src}:{e.line} -> {e.target} [{e.kind} {e.detail}]"
                for e in edges if pred(e)]

    def edge_exists(src, kind, detail, target):
        return any(e.src == src and e.kind == kind and e.detail == detail
                   and e.target == target for e in edges)

    def modules_of(src):
        return sorted({e.detail for e in edges if e.src == src and e.kind == "module"
                       and not re.match(r"^Qt[.A-Z]", e.detail)
                       and not re.match(r"^Quickshell([.]|$)", e.detail)})

    def registered(qmldir_rel, type_name, fname):
        path = shell / qmldir_rel
        if not path.is_file():
            return False
        return bool(re.search(rf"^{type_name} .* {re.escape(fname)}$",
                              snap.read_text(str(path)), re.M))

    rep.add("layers-exist", [
        f"shell/{layer}\tmissing layer directory"
        for layer in ("boot", "common", "features", "services")
        if not (shell / layer).is_dir()
    ])
    rep.add("composition-root", [] if (shell / "shell.qml").is_file()
            else ["shell/shell.qml\tmissing composition root"])

    # Relational boot-surface invariants (replaces exact file counts).
    trace = shell / "boot/BootTrace.js"
    rep.add("boot-recorder-pragma", [] if trace.is_file() and trace.read_text(
        encoding="utf-8", errors="replace").splitlines()
        and trace.read_text(encoding="utf-8", errors="replace").splitlines()[0]
        == ".pragma library" else ["shell/boot/BootTrace.js\tmissing .pragma library"])
    for name in ("BootPump.qml", "AsyncLoader.qml"):
        type_name = name[:-4]
        rep.add(f"boot-qmldir-{type_name}", [] if registered("boot/qmldir", type_name, name)
                else [f"shell/boot/qmldir\t{type_name} not registered in qs.boot"])
    # Symlink forwarders are allowed to leave a shell path pointing at Common.
    rep.note("layer file counts are intentionally not pinned; structural "
             "relations (layers, registration, import direction) carry the contract")

    strays = []
    for full in sorted(snap.qml_files + snap.js_files):
        rel = snap.rel(full)
        if re.match(r"^shell/(boot|common|features|services)/", rel) \
                or rel == "shell/shell.qml":
            continue
        strays.append(f"{rel}\tfile in no layer")
    rep.add("no-stray-files", strays)
    rule("no-edge-into-stray", lambda e: e.how != "external" and e.tlayer == "stray")
    rule("no-edge-from-stray", lambda e: e.slayer == "stray")

    # Resolver sanity and non-vacuity.
    rep.add("resolver-nonvacuous", [] if edges
            else ["shell\tno dependency edges resolved (vacuous layer rules)"])
    rule("no-unknown-module-import",
         lambda e: e.kind == "module" and e.how == "unknown-module")
    rule("no-missing-relative-import",
         lambda e: e.kind in ("reljs", "relqml") and e.how == "missing")
    rule("no-undeclared-alias-read",
         lambda e: e.kind == "member" and e.how == "noalias")

    # common/ is neutral.
    rule("common-no-boot", lambda e: e.slayer == "common" and e.tlayer == "boot")
    rule("common-no-features", lambda e: e.slayer == "common" and e.tlayer == "features")
    rule("common-no-services", lambda e: e.slayer == "common" and e.tlayer == "services")
    rule("common-relative-stays-in-common",
         lambda e: e.slayer == "common" and e.kind in ("reljs", "relqml")
         and e.tlayer != "common")
    rep.add("common-siblings-exercised",
            [] if any(e.slayer == "common" and e.tlayer == "common" for e in edges)
            else ["shell/common\tno sibling common edges found"])

    # services never import features.
    handoffs = offenders(lambda e: e.slayer == "services" and e.tlayer == "features")
    rep.add("services-no-features-handoff", [
        f"{x}\tservices -> features edge" for x in handoffs
    ])
    rule("services-no-features-module",
         lambda e: e.slayer == "services" and e.kind == "module" and e.tlayer == "features")
    rule("services-no-features-member",
         lambda e: e.slayer == "services" and e.kind == "member" and e.tlayer == "features")
    rule("services-no-features-relative",
         lambda e: e.slayer == "services" and e.kind in ("reljs", "relqml")
         and e.tlayer == "features")

    # bar / wallpaper isolation.
    rule("bar-no-wallpaper", lambda e: e.ssub == "bar" and e.tsub == "wallpaper")
    rule("wallpaper-no-bar", lambda e: e.ssub == "wallpaper" and e.tsub == "bar")
    rule("bar-wallpaper-no-cross-sublayer",
         lambda e: e.ssub in ("bar", "wallpaper") and e.tsub in ("bar", "wallpaper")
         and e.ssub != e.tsub)
    barview = snap.read_text(str(shell / "features/bar/BarView.qml"))
    rep.add("barview-uses-desktop-actions",
            [] if re.search(r"\bDesktopActions\b", barview)
            else ["shell/features/bar/BarView.qml\tdoes not read DesktopActions"])
    wallview = snap.read_text(str(shell / "features/wallpaper/WallpaperView.qml"))
    rep.add("wallview-uses-desktop-layout-state",
            [] if re.search(r"\bDesktopLayoutState\b", wallview)
            else ["shell/features/wallpaper/WallpaperView.qml\t"
                  "does not read DesktopLayoutState"])

    # bar demands its own gated services and never names the catalog.
    barruntime = snap.read_text(str(shell / "features/bar/BarRuntime.qml"))
    rep.add("bar-runtime-unit-gate",
            [] if re.search(r"\bUnitGate\.ensure\([^)]", barruntime)
            else ["shell/features/bar/BarRuntime.qml\tmissing UnitGate.ensure call"])
    cat_re = re.compile(r"\b(qs\.boot|BootRegistry)\b")
    bar_refs = []
    boot_named = []
    for full in sorted(snap.qml_files + snap.js_files):
        rel = snap.rel(full)
        txt = snap.texts[full]
        if rel.startswith("shell/features/bar/"):
            bar_refs += [f"{rel}:{i}\tnames qs.boot or BootRegistry"
                         for i, ln in enumerate(txt.splitlines(), 1) if cat_re.search(ln)]
        if rel.startswith("shell/boot/") or rel == "shell/shell.qml":
            if cat_re.search(txt):
                boot_named.append(rel)
    rep.add("bar-no-boot-catalog", bar_refs)
    rep.add("boot-catalog-exercised", [] if boot_named
            else ["shell/boot\tnothing names qs.boot/BootRegistry (scan unexercised)"])

    # Only boot/ (and shell.qml) may import every layer.
    rule("no-common-imports-boot",
         lambda e: e.slayer == "common" and e.tlayer == "boot")
    rule("no-features-imports-boot",
         lambda e: e.slayer == "features" and e.tlayer == "boot")
    rule("no-services-imports-boot",
         lambda e: e.slayer == "services" and e.tlayer == "boot")
    for layer in ("common", "features", "services"):
        rep.add(f"boot-reaches-{layer}",
                [] if any(e.slayer == "boot" and e.tlayer == layer for e in edges)
                else [f"shell/boot\tno edges into {layer}/ (rule unexercised)"])

    into_boot = [e for e in edges if e.tlayer == "boot" and e.slayer != "boot"]
    rep.add("only-composition-imports-boot", [
        f"{e.src}:{e.line}\tnon-boot importer of boot layer" for e in into_boot
        if e.src != "shell/shell.qml"
    ])
    rep.add("composition-reaches-boot",
            [] if into_boot else ["shell/shell.qml\tno edge into boot layer"])
    rule("boot-only-imports-own-module",
         lambda e: e.slayer == "boot" and e.tlayer == "boot"
         and e.kind == "module" and e.detail != "qs.boot")

    # Five generated handler types are private to their provider.
    for provider in ("boot", "services", "features", "bar", "demand"):
        gen_dir = f"shell/boot/generated/{OWNER_DIR[provider]}"
        typ = f"{OWNER_TYPE[provider]}.qml"
        src = OWNER_SOURCE[provider]
        rep.add(f"generated-{provider}-exists",
                [] if (shell / gen_dir[len("shell/"):] / typ).is_file()
                else [f"{gen_dir}/{typ}\tmissing generated handler type"])
        rep.add(f"generated-{provider}-provider-edge",
                [] if edge_exists(src, "relqml", f"generated/{OWNER_DIR[provider]}",
                                  gen_dir)
                else [f"{src}\tmissing relative import of {gen_dir}"])
        rep.add(f"generated-{provider}-member-edge",
                [] if any(e.src == src and e.kind == "member"
                          and e.target == f"{gen_dir}/{typ}" for e in edges)
                else [f"{src}\tmissing qualified read of {typ}"])
        extra = sorted(set(modules_of(f"{gen_dir}/{typ}")) - set(modules_of(src)))
        rep.add(f"generated-{provider}-no-extra-modules", [
            f"{gen_dir}/{typ}\tadds module {m}" for m in extra
        ])
    rep.add("generated-services-qs-services",
            [] if edge_exists("shell/boot/generated/services/ServicesHandlers.qml",
                              "module", "qs.services", "shell/services")
            else ["shell/boot/generated/services/ServicesHandlers.qml\t"
                  "does not resolve qs.services"])
    rep.add("generated-features-launcher",
            [] if edge_exists("shell/boot/generated/features/FeaturesHandlers.qml",
                              "module", "qs.features.launcher", "shell/features/launcher")
            else ["shell/boot/generated/features/FeaturesHandlers.qml\t"
                  "does not resolve qs.features.launcher"])
    rep.add("generated-services-member-read",
            [] if any(e.src == "shell/boot/generated/services/ServicesHandlers.qml"
                      and e.kind == "member" and e.tlayer == "services" for e in edges)
            else ["shell/boot/generated/services/ServicesHandlers.qml\t"
                  "no qualified read into services"])
    bad_gen = [f"{e.src}:{e.line}\t{e.detail} ({e.how})" for e in edges
               if e.src.startswith("shell/boot/generated/")
               and e.kind in ("relqml", "member")
               and e.how not in ("file", "relfile", "dir", "reldir", "module", "external")]
    rep.add("generated-imports-resolve", bad_gen)
    unpinned = [f"{e.src}:{e.line}\t{e.detail}" for e in edges
                if e.src.startswith("shell/boot/generated/") and e.kind == "relqml"
                and e.how == "dir"
                and not re.match(r"^generated/(floor|services|features|bar|demand)$",
                                 e.detail)]
    rep.add("generated-no-unpinned-dirs", unpinned)
    for src in ("shell/boot/AsyncLoader.qml", "shell/boot/BootPump.qml",
                "shell/boot/BootTrace.js", "shell/boot/Units.adapter.js"):
        rep.add(f"{src}-reaches-no-generated", [
            f"{src}\treaches {c}" for c in closure if c[0] == src
        ])
    for provider in ("floor", "services", "features", "bar", "demand"):
        owner = OWNER_SOURCE[[k for k in OWNER_DIR if OWNER_DIR[k] == provider][-1]]
        reachers = sorted({s for s, c in closure
                           if c.startswith(f"shell/boot/generated/{provider}/")})
        rep.add(f"only-{owner}-reaches-{provider}", [
            f"{r}\treaches generated/{provider} (owner: {owner})"
            for r in reachers if r != owner
        ])
        if not reachers:
            rep.add(f"{owner}-reaches-{provider}",
                    [f"{owner}\tno closure reach to generated/{provider}"])
    five = [c for c in closure if (c[0] == "shell/boot/Boot.qml" and c[1] in (
        "shell/boot/generated/floor/FloorHandlers.qml",
        "shell/boot/generated/bar/BarHandlers.qml",
        "shell/boot/generated/demand/DemandHandlers.qml"))
        or (c[0] == "shell/boot/BootServices.qml"
            and c[1] == "shell/boot/generated/services/ServicesHandlers.qml")
        or (c[0] == "shell/boot/BootLate.qml"
            and c[1] == "shell/boot/generated/features/FeaturesHandlers.qml")]
    rep.add("closure-exercises-five-owners", [] if len(five) == 5
            else [f"shell/boot\tclosure sees {len(five)} of 5 pinned owner edges"])
    for src in ("shell/boot/Boot.qml", "shell/boot/generated/floor/FloorHandlers.qml",
                "shell/boot/generated/bar/BarHandlers.qml",
                "shell/boot/generated/demand/DemandHandlers.qml"):
        heavy = [f"{src}:{e.line}\t{e.detail}" for e in edges
                 if e.src == src and e.kind == "module"
                 and (e.detail == "qs.features.bar"
                      or re.search(r"annotation", e.detail, re.I))]
        rep.add(f"{src}-no-heavy-modules", heavy)
    boot_txt = snap.read_text(str(shell / "boot/Boot.qml"))
    rep.add("boot-url-bar-runtime",
            [] if 'Qt.resolvedUrl("../features/bar/BarRuntime.qml")' in boot_txt
            else ["shell/boot/Boot.qml\tbar runtime URL contract changed"])
    rep.add("boot-annotation-demand",
            [] if "annotationLoader.active = true" in boot_txt
            else ["shell/boot/Boot.qml\tannotation demand activation changed"])

    # Whole derived fact: the cross-layer edge set is exactly the contract.
    cross = sorted({f"{e.slayer} -> {e.tlayer}" for e in edges
                    if e.how != "external" and e.slayer != e.tlayer})
    contract = ("boot -> common\nboot -> features\nboot -> services\n"
                "composition -> boot\nfeatures -> common\nfeatures -> services\n"
                "services -> common")
    rep.add("cross-layer-edge-contract",
            [] if "\n".join(cross) == contract
            else [f"shell\tcross-layer edge set: {', '.join(cross)}"])

    # common/ .js libraries keep their layer.
    rule("common-js-relative-stays",
         lambda e: e.slayer == "common" and e.kind == "reljs" and e.tlayer != "common")
    rep.add("common-js-reljs-exercised",
            [] if any(e.slayer == "common" and e.kind == "reljs"
                      and e.tlayer == "common" for e in edges)
            else ["shell/common\tno .js sibling .import edges found"])
    shared_js = len([e for e in edges if e.tlayer == "common" and e.slayer != "common"
                     and e.target.endswith(".js")])
    rep.add("common-js-shared", [] if shared_js > 0
            else ["shell/common\tno cross-layer .js edges found"])
    rep.note(f"{shared_js} cross-layer edges land on .js under common/")
    return rep


def main(argv: list[str] | None = None) -> int:
    ap = root_arg(__doc__)
    ap.add_argument("--shell-dir", default=None, help="shell tree to analyze")
    args = ap.parse_args(argv)
    return check(repo_root(args.root), args.shell_dir).summary(as_json=args.json)


if __name__ == "__main__":
    raise SystemExit(main())
