#!/usr/bin/env python3
"""Build-once CI step: immutable test bundle + case manifest + packages.

Proposal-v5 §3.3 / §5.2 step 2. Runs once inside the pinned dependency
container (unprivileged, offline, read-only checkout). Native artifacts are
prepared by the runner's own ``--prepare-artifacts`` mechanism; this script
only stages their outputs into a canonical, immutable bundle, records a
build manifest with digests, and emits a case manifest for plan freeze.

No compilation is performed by shards; no host-side build or mutable cache
is shared into the bundle. Packaging inputs are optional: when no built
package artifacts exist, the packages directory stays empty and provider
scenarios report BLOCK (never SKIP/pass).
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def run_prepare(root: Path, results_dir: Path) -> tuple[int, str]:
    """Delegate artifact preparation to the one runner (no second build authority)."""
    cmd = [
        sys.executable, "tests/shell/run-all.sh", "--prepare-artifacts",
        "--cache-mode", "cold", "--results-dir", str(results_dir), "--no-color",
    ]
    try:
        proc = subprocess.run(
            ["bash"] + cmd, cwd=str(root), stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT, text=True, check=False,
        )
        return proc.returncode, proc.stdout
    except OSError as exc:
        return 2, f"cannot invoke runner: {exc}"


def stage_bundle(root: Path, bundle: Path, results_dir: Path) -> dict:
    """Copy runner-produced build outputs into the immutable bundle."""
    bundle.mkdir(parents=True, exist_ok=True)
    staged: dict[str, str] = {}
    # The runner writes prepared artifacts under its results/work roots;
    # scan those roots for regular files only and refuse symlink escapes.
    candidates: list[Path] = []
    for sub in ("artifacts", "work", "build"):
        base = results_dir / sub
        if base.is_dir():
            for p in base.rglob("*"):
                if p.is_symlink():
                    p.unlink()
                elif p.is_file():
                    candidates.append(p)
    for p in sorted(candidates):
        rel = p.relative_to(results_dir).as_posix()
        dst = bundle / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(p, dst)
        staged[rel] = sha256_file(dst)
    # Always include the canonical catalog and manifests for hash binding.
    for rel in ("tests/shell/catalog.toml", "governance.toml"):
        src = root / rel
        if src.is_file():
            dst = bundle / rel
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(src, dst)
            staged[rel] = sha256_file(dst)
    return staged


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--root", default=".")
    ap.add_argument("--bundle", required=True)
    ap.add_argument("--packages", required=True)
    ap.add_argument("--results-dir", required=True)
    args = ap.parse_args(argv)
    root = Path(args.root).resolve()
    bundle = Path(args.bundle).resolve()
    packages = Path(args.packages).resolve()
    results_dir = Path(args.results_dir).resolve()
    packages.mkdir(parents=True, exist_ok=True)
    results_dir.mkdir(parents=True, exist_ok=True)

    rc, log = run_prepare(root, results_dir)
    (results_dir / "prepare.log").write_text(log, encoding="utf-8")
    # A cold artifact preparation failure is a build failure, not a test failure.
    if rc != 0:
        print(f"runner artifact preparation failed (exit {rc}):", file=sys.stderr)
        print(log[-4000:], file=sys.stderr)
        return 2

    staged = stage_bundle(root, bundle, results_dir)
    build_manifest = {
        "schema": 1,
        "source_sha": os.environ.get("GITHUB_SHA", ""),
        "files": staged,
    }
    (bundle / "build-manifest.json").write_text(
        json.dumps(build_manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")

    # Case manifest attaches build-time discovered cases to target ids;
    # empty when no structured adapters emit case lists yet.
    case_manifest = {
        "schema": 1,
        "cases": {},
        "build_manifest_digest": sha256_file(bundle / "build-manifest.json"),
    }
    (results_dir / "case-manifest.json").write_text(
        json.dumps(case_manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")

    # Discover any built packages from the runner's artifact staging roots.
    # Absence is explicit and drives provider BLOCK (not SKIP/pass).
    found_pkgs = []
    for base in (results_dir / "artifacts", results_dir / "packages"):
        if base.is_dir():
            for p in sorted(base.rglob("*.pkg.tar.zst")):
                if p.is_symlink():
                    continue
                dst = packages / p.name
                shutil.copyfile(p, dst)
                found_pkgs.append(p.name)
    (packages / "manifest.json").write_text(
        json.dumps({"schema": 1, "packages": sorted(found_pkgs)},
                   indent=2, sort_keys=True) + "\n", encoding="utf-8")
    print(f"bundle: {len(staged)} file(s); packages: {len(found_pkgs)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
