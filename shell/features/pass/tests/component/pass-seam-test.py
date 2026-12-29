#!/usr/bin/env python3
"""Behavior assertions for the Pass projection seam and production wiring.

Each probe runs in an offscreen Quickshell config mirror that stages the
production QML modules (including PassProjection.qml and the real Pass.qml
singleton). The mirror substitutes only the compositor window tree
(MenuView/MenuPanel) with inert Items so no PanelWindow backend is needed;
the projection probe never imports qs.features.menu at all.

Assertions read the probes' `##KV## key=value` observation stream.
"""
from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[5]
SHELL = ROOT / "shell"
QML = ROOT / "qml"
TESTS = Path(__file__).resolve().parent

INERT_VIEW = "import QtQuick\nItem { width: 1; height: 1 }\n"
KV_RE = re.compile(r"(?:^| [A-Z]+ qml: )##KV## ([^=\s]+)=(.*)$")
DONE_RE = re.compile(r"(?:^| [A-Z]+ qml: )##DONE##\s*$")


def parse_kv(text: str) -> dict[str, str]:
    vals: dict[str, str] = {}
    done = False
    for line in text.splitlines():
        if DONE_RE.search(line):
            done = True
            break
        m = KV_RE.search(line)
        if m:
            vals[m.group(1)] = m.group(2)
    return vals if done else {}


def stage_mirror(root: Path, mode: str, imports: Path, probe: Path) -> Path:
    cfg = root / "cfg"
    cfg.mkdir()
    (imports / "Vibranium").symlink_to(QML / "Vibranium")
    for entry in SHELL.iterdir():
        link = cfg / entry.name
        if entry.name != "features":
            link.symlink_to(entry)
            continue
        link.mkdir()
        for feat in entry.iterdir():
            fname = feat.name
            if fname not in ("menu", "pass"):
                (link / fname).symlink_to(feat)
                continue
            fdir = link / fname
            fdir.mkdir()
            for f in feat.iterdir():
                name = f.name
                if mode == "projection" and fname == "pass" and name in (
                        "Pass.qml", "PassController.qml", "PassUnitHooks.qml"):
                    continue
                if mode == "production" and fname == "menu" and name in (
                        "MenuView.qml", "MenuPanel.qml"):
                    continue
                (fdir / name).symlink_to(f)
            if fname == "pass" and mode == "projection":
                q = fdir / "qmldir"
                q.unlink()
                q.write_text("module qs.features.pass\nPassProjection 1.0 PassProjection.qml\n")
            if fname == "menu" and mode == "production":
                for name in ("MenuView.qml", "MenuPanel.qml"):
                    (fdir / name).write_text(INERT_VIEW)
    # Compile the probe itself as the config root so its own imports (and
    # singleton types) resolve in place; ContextBinding supplies the boot
    # context children complete before the root's Component.onCompleted.
    lines = probe.read_text().splitlines(keepends=True)
    last_import = max(i for i, ln in enumerate(lines)
                      if ln.lstrip().startswith("import "))
    lines.insert(last_import + 1, "import qs.boot\n")
    root_at = next(i for i, ln in enumerate(lines)
                   if ln.startswith("Item {"))
    lines.insert(root_at + 1, "  ContextBinding {}\n")
    (cfg / "__probe.qml").write_text("".join(lines))
    return cfg



def isolated_env(root: Path) -> dict[str, str]:
    """Private HOME/XDG/runtime env for standalone invocation (matches runner)."""
    for name in ("home", "config", "cache", "state", "data", "run",
                 "run/vibranium", "tmp", "state/vibranium", "cache/vibranium"):
        (root / name).mkdir(parents=True, exist_ok=True)
    return {
        "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
        "QT_QPA_PLATFORM": "offscreen",
        "QML_IMPORT_PATH": "",  # filled by caller
        "HOME": str(root / "home"),
        "XDG_CONFIG_HOME": str(root / "config"),
        "XDG_CACHE_HOME": str(root / "cache"),
        "XDG_STATE_HOME": str(root / "state"),
        "XDG_DATA_HOME": str(root / "data"),
        "XDG_RUNTIME_DIR": str(root / "run"),
        "TMPDIR": str(root / "tmp"),
        "VIBRANIUM": str(ROOT),
        "VIBRANIUM_STATE": str(root / "state/vibranium"),
        "VIBRANIUM_CACHE": str(root / "cache/vibranium"),
        "VIBRANIUM_RUNTIME": str(root / "run/vibranium"),
        "NO_COLOR": "1",
        "LANG": "C.UTF-8",
        "LC_ALL": "C.UTF-8",
        "TZ": "UTC",
    }

def run_probe(mode: str, probe: Path, timeout: int = 30) -> tuple[dict[str, str], str]:
    with tempfile.TemporaryDirectory(prefix="vb-pass-seam-", dir="/tmp/opencode") as d:
        root = Path(d)
        imports = root / "imports"
        imports.mkdir()
        cfg = stage_mirror(root, mode, imports, probe)
        env = isolated_env(root)
        env["QML_IMPORT_PATH"] = str(cfg) + ":" + str(imports)
        try:
            out = subprocess.run(["setsid", "qs", "--no-color", "-p", str(cfg / "__probe.qml")],
                                 env=env, capture_output=True, text=True, timeout=timeout)
            text = out.stdout + out.stderr
        except subprocess.TimeoutExpired as e:
            text = ((e.stdout or b"").decode(errors="replace")
                    + (e.stderr or b"").decode(errors="replace"))
        return parse_kv(text), text


def check(name: str, got: str, want: str, fails: list[str]):
    if got != want:
        fails.append(f"{name}: expected {want!r}, got {got!r}")


def check_in(name: str, got: str, needle: str, fails: list[str]):
    if needle not in got:
        fails.append(f"{name}: expected {needle!r} in {got!r}")


def projection_assertions(kv: dict[str, str], raw: str, fails: list[str]):
    check("publishCount", kv.get("publishCount"), "1", fails)
    check("order", kv.get("order"), "pass-menu,pass-vault", fails)
    check("menu.title", kv.get("menu.title"), "Password manager", fails)
    check("vault.title", kv.get("vault.title"), "Vault", fails)
    check("menu.items", kv.get("menu.items"), "pass:browse,pass:git", fails)
    check("browse.sub", kv.get("browse.sub"), "2 entries", fails)
    check("browse.page", kv.get("browse.page"), "pass-vault", fails)
    check("vault.items", kv.get("vault.items"),
          "pass:create-group:root,pass:sep,pass:dir:empty,pass:dir:mail,pass:file:bank", fails)
    check("fileGroup.children", kv.get("fileGroup.children"),
          "pass:create-group:mail,pass:sep:mail,pass:file:mail/gmail", fails)
    check("fileGroup.delCommand", kv.get("fileGroup.delCommand"), "@forget", fails)
    check("page.maxHeight", kv.get("page.maxHeight"), "1100", fails)
    check("provider.foreign", kv.get("provider.foreign"), "true", fails)
    check("provider.delete.accent", kv.get("provider.delete.accent"), "red", fails)
    check("provider.delete.confirm", kv.get("provider.delete.confirm"), "true", fails)
    check("provider.create.flow", kv.get("provider.create.flow"), "function", fails)
    check("provider.dir.forget", kv.get("provider.dir.forget"), "true", fails)
    check("verbs.afterProviders", kv.get("verbs.afterProviders"), "delete:bank,delete:mail", fails)
    check("verbs.afterFlows", kv.get("verbs.afterFlows"),
          "delete:bank,delete:mail,folder:work,resetFlow:u1,insert:notes,resetFlow:u2", fails)
    check("publishCountAfterNoop", kv.get("publishCountAfterNoop"),
          kv.get("publishCountBeforeNoop", "?"), fails)
    check("menuNoGit", kv.get("menuNoGit"), "pass:browse", fails)
    check("publishCountAfterGit", kv.get("publishCountAfterGit"),
          str(int(kv.get("publishCountBeforeNoop", "0")) + 1), fails)
    check("warningMenu", kv.get("warningMenu"), "pass:warning", fails)
    check("warningVault", kv.get("warningVault"), "pass:vault-warning", fails)
    check("jumped", kv.get("jumped"), "pass-menu:0", fails)
    check("copyAccepted", kv.get("copyAccepted"), "true", fails)
    check("copyRejectedWhileRunning", kv.get("copyRejectedWhileRunning"), "false", fails)
    check("startedCount", kv.get("startedCount"), "1", fails)
    check("startedHandle", kv.get("startedHandle"), "pass:r:mail/gmail", fails)
    check("fedHandles", kv.get("fedHandles"), "pass:r:mail/gmail", fails)
    check("closedEdges", kv.get("closedEdges"), "1", fails)
    check("secretHandlesAfterFeed", kv.get("secretHandlesAfterFeed"), "", fails)
    check("copyIdle", kv.get("copyIdle"), "true", fails)
    check("droppedHandles", kv.get("droppedHandles"), "pass:r:mail/gmail", fails)
    check("finishedHandle", kv.get("finishedHandle"), "pass:r:mail/gmail", fails)
    check("probe.error", kv.get("probe.error", ""), "", fails)
    if "No PanelWindow backend loaded" in raw or "qs.features.menu" in raw:
        fails.append("projection probe reached Menu/PanelWindow")


def production_assertions(kv: dict[str, str], raw: str, fails: list[str]):
    check("tag", kv.get("tag"), "pass", fails)
    check("menuPage", kv.get("menuPage"), "pass-menu", fails)
    check("vaultPage", kv.get("vaultPage"), "pass-vault", fails)
    check("facadeReady", kv.get("facadeReady"), "true", fails)
    check("ownsFrameClosed", kv.get("ownsFrameClosed"), "false", fails)
    check("copyIdle", kv.get("copyIdle"), "true", fails)
    check("status.ok", kv.get("status.ok"), "true", fails)
    check("status.controller", kv.get("status.controller"), "unloaded", fails)
    check("before.menu", kv.get("before.menu"), "false", fails)
    check("publishedMenu", kv.get("publishedMenu"), "true", fails)
    check("publishedVault", kv.get("publishedVault"), "true", fails)
    check("published.menuItems", kv.get("published.menuItems"), "pass:warning", fails)
    check("published.vaultItems", kv.get("published.vaultItems"), "pass:vault-warning", fails)
    check("published.providerApi", kv.get("published.providerApi"), "function", fails)
    check("projection.menuRows", kv.get("projection.menuRows"), "pass:warning", fails)
    check("projection.vaultFirst", kv.get("projection.vaultFirst"), "pass:vault-warning", fails)
    check("projection.provider", kv.get("projection.provider"), "function", fails)
    check("warning.label", kv.get("warning.label"), "Password manager unavailable", fails)
    check("warning.type", kv.get("warning.type"), "expandable", fails)
    check("warning.enabled", kv.get("warning.enabled"), "false", fails)
    check("pageFacts.keys", kv.get("pageFacts.keys"),
          "allDirs,entries,gitReady,initialized,passBinary", fails)
    check("probe.error", kv.get("probe.error", ""), "", fails)



def emit_tsv(suite: str, fails: list[str], passed: bool) -> None:
    path = os.environ.get("SHELL_TEST_RESULTS")
    if not path:
        return
    with open(path, "a", encoding="utf-8") as fh:
        if fails:
            for f in fails:
                label = str(f).replace("\t", " ").replace("\n", " ")
                fh.write(f"FAIL\t{suite}\t{label}\t{label}\n")
        else:
            fh.write(f"PASS\t{suite}\t{suite} seam assertions\t\n")

def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("suite", choices=["projection", "production", "all"])
    args = ap.parse_args()
    fails: list[str] = []
    suites = ["projection", "production"] if args.suite == "all" else [args.suite]
    for suite in suites:
        probe = TESTS / ("pass-projection.probe.qml" if suite == "projection"
                         else "pass-production.probe.qml")
        kv, raw = run_probe(suite, probe)
        if not kv:
            print(f"BLOCK: {suite} probe did not complete\n{raw}")
            return 2
        if suite == "projection":
            projection_assertions(kv, raw, fails)
        else:
            production_assertions(kv, raw, fails)
    emit_tsv("pass-seam", fails, not fails)
    for f in fails:
        print("FAIL " + f)
    if fails:
        print(f"{len(fails)} assertion(s) failed ({args.suite})")
        return 1
    print(f"PASS all assertions ({args.suite})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
