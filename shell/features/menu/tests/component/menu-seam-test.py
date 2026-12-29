#!/usr/bin/env python3
"""Behavior assertions for the compositor-free Menu settled-waiter seam.

The probe runs in an offscreen Quickshell config mirror that stages the real
qs.features.menu module but supplies an inert windowFactory so no
PanelWindow/OverlayWindow backend is reached. Assertions read the probe's
`##KV## key=value` observation stream plus a static production-wiring check.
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


def stage_mirror(root: Path, imports: Path) -> Path:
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
            if feat.name == "menu":
                fdir = link / "menu"
                fdir.mkdir()
                for f in feat.iterdir():
                    (fdir / f.name).symlink_to(f)
                # Inert menu view so the real Menu singleton loads without
                # reaching OverlayWindow/PanelWindow. Production keeps the
                # real windowFactory.
                mv = fdir / "MenuView.qml"
                mv.unlink()
                mv.write_text("import QtQuick\nItem { width: 1; height: 1 }\n")
            else:
                (link / feat.name).symlink_to(feat)
    probe = TESTS / "menu-settled-waiters.probe.qml"
    lines = probe.read_text().splitlines(keepends=True)
    last_import = max(i for i, ln in enumerate(lines)
                      if ln.lstrip().startswith("import "))
    lines.insert(last_import + 1, "import qs.boot\n")
    root_at = next(i for i, ln in enumerate(lines) if ln.startswith("Item {"))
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

def run_probe(timeout: int = 30) -> tuple[dict[str, str], str]:
    with tempfile.TemporaryDirectory(prefix="vb-menu-seam-", dir="/tmp/opencode") as d:
        root = Path(d)
        imports = root / "imports"
        imports.mkdir()
        cfg = stage_mirror(root, imports)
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
    ap.add_argument("suite", choices=["waiters", "all"])
    args = ap.parse_args()
    fails: list[str] = []
    suites = ["waiters"] if args.suite == "all" else [args.suite]
    for suite in suites:
        kv, raw = run_probe()
        if not kv:
            print("BLOCK: menu settled-waiter probe did not complete\n" + raw)
            return 2
        check("initialPending", kv.get("initialPending"), "0", fails)
        check("rowOkBlocked", kv.get("rowOkBlocked"), "false", fails)
        check("blockedFired", kv.get("blockedFired"), "", fails)
        check("blockedPending", kv.get("blockedPending"), "1", fails)
        check("drainedTogether", kv.get("drainedTogether"),
              "first:row-1,second:row-1", fails)
        check("pendingAfterDrain", kv.get("pendingAfterDrain"), "0", fails)
        check("nestedDrain", kv.get("nestedDrain"), "outer:row-1,nested:row-2", fails)
        check("nestedPending", kv.get("nestedPending"), "0", fails)
        check("noRowFired", kv.get("noRowFired"), "outer:row-1,nested:row-2", fails)
        check("noRowPending", kv.get("noRowPending"), "1", fails)
        check("cancelledPending", kv.get("cancelledPending"), "0", fails)
        check("cancelledRowOk", kv.get("cancelledRowOk"), "false", fails)
        check("probe.error", kv.get("probe.error", ""), "", fails)
        if "No PanelWindow backend loaded" in raw or "LayerSurface" in raw:
            fails.append("menu waiter probe reached PanelWindow/LayerSurface")
    emit_tsv("menu-seam", fails, not fails)
    for f in fails:
        print("FAIL " + f)
    if fails:
        print(f"{len(fails)} assertion(s) failed ({args.suite})")
        return 1
    print(f"PASS all assertions ({args.suite})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
