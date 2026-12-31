#!/usr/bin/env python3
"""Build Vibranium pacman packages from the source tree and prepared artifacts.

The package build script copies each PKGBUILD into a scratch directory, maps
prepared component artifacts to module ids, runs `makepkg` without network or
dependency resolution, collects the `.pkg.tar.zst` outputs and writes the
same-run `manifest.json`.
"""
from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile
import tomllib
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import themes_pin  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
PACKAGES = (
    "vibranium-core",
    "vibranium-daemon",
    "vibranium-shell",
    "vibranium-apps",
    "vibranium-themes",
    "vibranium",
)
MODULES = (
    "service/vibranium",
    "service/clipboard",
    "lib/host",
    "tool/file-picker-portal",
    "tool/screenshot",
    "app/audio-settings",
    "app/canvas",
    "app/document-viewer",
    "app/file-manager",
    "app/media-player",
    "app/mpd-player",
    "app/paint",
    "app/text-editor",
    "app/yt-music",
)


def module_component(module_id: str) -> tuple[str, str] | None:
    kind, name = module_id.split("/", 1)
    folders = {"app": "apps", "service": "services", "tool": "tools", "lib": "lib"}
    path = ROOT / "src" / folders.get(kind, kind) / name
    if module_id == "lib/host":
        path = ROOT / "src/lib/host"
    manifest = path / "module.toml"
    try:
        data = tomllib.loads(manifest.read_text(encoding="utf-8"))
    except (OSError, tomllib.TOMLDecodeError):
        return None
    build = data.get("build") or {}
    component = build.get("component")
    if not component:
        return None
    produces = list(build.get("produces") or [])
    return component, produces[0] if produces else ""


def find_cache_entry(cache: Path, component: str, first_output: str) -> Path | None:
    base = Path(component).name
    matches = []
    if not cache.is_dir():
        return None
    for entry in cache.iterdir():
        if not entry.is_dir() or not entry.name.startswith(base + "-"):
            continue
        if first_output and not (entry / first_output).exists():
            continue
        matches.append(entry)
    if not matches:
        return None
    return max(matches, key=lambda p: p.stat().st_mtime)


def map_artifacts(root: Path, cache: Path, artifact_root: Path) -> str | None:
    missing = []
    for module_id in MODULES:
        info = module_component(module_id)
        if info is None:
            continue
        component, first_output = info
        entry = find_cache_entry(cache, component, first_output)
        if entry is None:
            missing.append(module_id)
            continue
        target = artifact_root / module_id.replace("/", "--")
        if target.exists() or target.is_symlink():
            target.unlink()
        target.symlink_to(entry, target_is_directory=True)
    if missing:
        return ", ".join(missing)
    return None


def prepare_artifacts(root: Path, cache: Path) -> None:
    cache.mkdir(parents=True, exist_ok=True)
    results = Path(tempfile.mkdtemp(prefix="vb-pkg-results-"))
    try:
        proc = subprocess.run(
            ["bash", "tests/shell/run-all.sh", "--prepare-artifacts",
             "--cache-mode", "reuse", "--artifact-cache", str(cache),
             "--results-dir", str(results), "--no-color"],
            cwd=root, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            text=True, check=False,
        )
        if proc.returncode != 0:
            raise RuntimeError("artifact preparation failed:\n" + proc.stdout[-4000:])
    finally:
        shutil.rmtree(results, ignore_errors=True)


def build_package(name: str, root: Path, out: Path, artifacts: Path,
                  version: str) -> Path:
    with tempfile.TemporaryDirectory(prefix=f"vb-makepkg-{name}-") as td:
        work = Path(td)
        shutil.copy2(root / "packaging" / name / "PKGBUILD", work / "PKGBUILD")
        (work / "VERSION").write_text(version + "\n", encoding="utf-8")
        env = dict(os.environ)
        env.update({
            "VB_PACKAGE_REPO": str(root),
            "VB_PACKAGE_ARTIFACTS": str(artifacts),
            "PKGDEST": str(out),
            "SRCDEST": str(work / "src"),
            "BUILDDIR": str(work / "build"),
            "PACKAGER": "Vibranium Packaging <packaging@vibranium.invalid>",
        })
        if name == "vibranium-themes" and not os.environ.get("VB_THEMES_DIR"):
            env["VB_THEMES_DIR"] = str(
                themes_pin.materialize(root / "themes",
                                       repo=os.environ.get("VB_THEMES_REPO", themes_pin.THEMES_REPO)))
        cmd = ["makepkg", "--nodeps", "--noconfirm", "--force", "--cleanbuild"]
        proc = subprocess.run(cmd, cwd=work, env=env, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, text=True, check=False)
        if proc.returncode != 0:
            raise RuntimeError(f"makepkg failed for {name}:\n{proc.stdout[-4000:]}")
        candidates = sorted(out.glob(f"{name}-{version}-*.pkg.tar.zst"))
        if not candidates:
            raise RuntimeError(f"makepkg produced no package for {name}")
        return candidates[-1]


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--root", default=str(ROOT))
    ap.add_argument("--out", required=True, help="output directory for packages")
    ap.add_argument("--artifacts-cache", default=None,
                    help="existing runner artifact cache (uses reuse-only if given)")
    ap.add_argument("--prepare-artifacts", action="store_true",
                    help="prepare missing artifacts through the runner first")
    ap.add_argument("--package", action="append", choices=PACKAGES,
                    help="package to build (repeatable; default all)")
    ap.add_argument("--version", default=None)
    args = ap.parse_args(argv)
    root = Path(args.root).resolve()
    out = Path(args.out).resolve()
    out.mkdir(parents=True, exist_ok=True)
    version = args.version or (root / "packaging/VERSION").read_text(
        encoding="utf-8").strip()
    names = args.package or list(PACKAGES)
    needs_artifacts = any(n in ("vibranium-daemon", "vibranium-shell", "vibranium-apps")
                          for n in names)
    with tempfile.TemporaryDirectory(prefix="vb-pkg-artifacts-") as td:
        cache = Path(args.artifacts_cache).resolve() if args.artifacts_cache else Path(td) / "cache"
        if needs_artifacts:
            artifact_root = Path(td) / "artifacts"
            artifact_root.mkdir(parents=True, exist_ok=True)
            missing = map_artifacts(root, cache, artifact_root)
            if missing and args.prepare_artifacts:
                prepare_artifacts(root, cache)
                missing = map_artifacts(root, cache, artifact_root)
            if missing:
                raise SystemExit(
                    f"prepared artifacts missing for: {missing}; "
                    "pass --artifacts-cache or --prepare-artifacts")
        else:
            artifact_root = Path(td) / "artifacts"
            artifact_root.mkdir(parents=True, exist_ok=True)
        built = []
        for name in names:
            print(f"building {name}...")
            package = build_package(name, root, out, artifact_root, version)
            built.append(package.name)
        manifest = {"schema": 1, "packages": sorted(built)}
        (out / "manifest.json").write_text(
            json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        print(f"built {len(built)} package(s): {', '.join(built)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
