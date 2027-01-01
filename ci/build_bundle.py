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

# The upgrade scenario installs this older build first when the workflow
# stages packages/previous, so the package transaction crosses a real version
# boundary instead of reinstalling the current version over itself.
PREVIOUS_VERSION = "0.0.0"


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def run_prepare(root: Path, results_dir: Path, cache: Path) -> tuple[int, str]:
    """Delegate artifact preparation to the one runner (no second build authority).

    A fresh per-run cache directory is used with ``--cache-mode reuse`` so the
    run builds every declared artifact exactly once from this revision and
    publishes each into the cache for the immutable test bundle. Nothing is
    reused from a previous run; ccache is the only cross-run compiler reuse.
    """
    cmd = [
        "bash", "tests/shell/run-all.sh", "--prepare-artifacts",
        "--cache-mode", "reuse", "--artifact-cache", str(cache),
        "--results-dir", str(results_dir), "--no-color",
    ]
    try:
        proc = subprocess.run(
            cmd, cwd=str(root), stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT, text=True, check=False,
        )
        return proc.returncode, proc.stdout
    except OSError as exc:
        return 2, f"cannot invoke runner: {exc}"


def failed_artifact_details(results_dir: Path) -> str:
    """Return concise tails for every failed artifact recorded by the runner."""
    results = results_dir / "results.jsonl"
    if not results.is_file():
        return ""
    chunks: list[str] = []
    try:
        lines = results.read_text(encoding="utf-8", errors="replace").splitlines()
    except OSError:
        return ""
    for raw in lines:
        try:
            record = json.loads(raw)
        except ValueError:
            continue
        if not isinstance(record, dict) or record.get("type") != "artifact":
            continue
        if record.get("status") not in ("failed", "invalid"):
            continue
        art_id = str(record.get("id", "?"))
        error = str(record.get("error", "") or "").strip()
        chunk = f"artifact {art_id} ({record.get('status')}):"
        if error:
            chunk += "\n" + error[-4000:]
        log_path = results_dir / "logs" / f"artifact_{art_id.replace('/', '__')}.log"
        if log_path.is_file():
            try:
                tail = log_path.read_text(encoding="utf-8", errors="replace")[-4000:]
            except OSError:
                tail = ""
            if tail.strip():
                chunk += f"\n--- {log_path.name} (tail) ---\n{tail}"
        chunks.append(chunk)
    return "\n\n".join(chunks)[:20000]


def stage_bundle(root: Path, bundle: Path, results_dir: Path) -> dict:
    """Copy runner-produced build outputs into the immutable bundle."""
    bundle.mkdir(parents=True, exist_ok=True)
    staged: dict[str, str] = {}
    modes: list[tuple[str, str]] = []
    # The runner writes prepared artifacts under its results/work roots.
    # Copy regular files only; skip lock/lease/staging internals so the
    # bundle carries just published artifact entries. Artifact trees may
    # contain symlinks (asset aliases): dereference them into regular files
    # after proving the target stays inside the results root, and never
    # mutate the read-only cache (it is part of the hashed bundle input).
    results_root = results_dir.resolve()
    candidates: list[Path] = []
    for sub in ("artifacts", "work", "build"):
        base = results_dir / sub
        if base.is_dir():
            for p in base.rglob("*"):
                relparts = p.relative_to(base).parts
                if any(part.startswith(".") for part in relparts):
                    continue
                if p.is_symlink():
                    try:
                        target = p.resolve(strict=True)
                    except OSError:
                        continue
                    try:
                        target.relative_to(results_root)
                    except ValueError:
                        raise RuntimeError(
                            f"artifact symlink escapes results root: {p}") from None
                    if target.is_file():
                        candidates.append(p)
                elif p.is_file():
                    candidates.append(p)
    for p in sorted(candidates):
        rel = p.relative_to(results_dir).as_posix()
        dst = bundle / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(p, dst)
        staged[rel] = sha256_file(dst)
        modes.append((rel, f"{p.stat().st_mode & 0o777:04o}"))
    # Always include the canonical catalog and manifests for hash binding.
    for rel in ("tests/shell/catalog.toml", "governance.toml"):
        src = root / rel
        if src.is_file():
            dst = bundle / rel
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(src, dst)
            staged[rel] = sha256_file(dst)
    modes_text = "".join(f"{rel}\t{mode}\n" for rel, mode in sorted(modes))
    modes_path = bundle / "file-modes.tsv"
    modes_path.write_text(modes_text, encoding="utf-8")
    staged["file-modes.tsv"] = sha256_file(modes_path)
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
    artifact_cache = results_dir / "artifacts"
    artifact_cache.mkdir(parents=True, exist_ok=True)

    rc, log = run_prepare(root, results_dir, artifact_cache)
    (results_dir / "prepare.log").write_text(log, encoding="utf-8")
    # A cold artifact preparation failure is a build failure, not a test failure.
    if rc != 0:
        print(f"runner artifact preparation failed (exit {rc}):", file=sys.stderr)
        details = failed_artifact_details(results_dir)
        if details:
            print(details, file=sys.stderr)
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
        "interface_version": 1,
        "cases": {},
        "build_manifest_digest": sha256_file(bundle / "build-manifest.json"),
    }
    (results_dir / "case-manifest.json").write_text(
        json.dumps(case_manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")

    # Build the pacman packages from the same-run artifacts. The packaging
    # provider consumes these exact outputs; a build failure fails the build
    # job rather than silently leaving provider inputs empty.
    package_build = subprocess.run(
        [sys.executable, str(root / "tools/package/build.py"),
         "--root", str(root), "--out", str(packages),
         "--artifacts-cache", str(artifact_cache)],
        cwd=str(root), stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        text=True, check=False,
    )
    print(package_build.stdout[-8000:])
    if package_build.returncode != 0:
        print("package build failed", file=sys.stderr)
        return 2
    previous = packages / "previous"
    if previous.exists():
        shutil.rmtree(previous)
    previous_build = subprocess.run(
        [sys.executable, str(root / "tools/package/build.py"),
         "--root", str(root), "--out", str(previous),
         "--artifacts-cache", str(artifact_cache),
         "--version", PREVIOUS_VERSION],
        cwd=str(root), stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        text=True, check=False,
    )
    print(previous_build.stdout[-4000:])
    if previous_build.returncode != 0:
        print("previous-version package build failed", file=sys.stderr)
        return 2
    found_pkgs = sorted(p.name for p in packages.glob("*.pkg.tar.zst")
                        if p.is_file() and not p.is_symlink())
    manifest = packages / "manifest.json"
    if not manifest.is_file():
        manifest.write_text(
            json.dumps({"schema": 1, "packages": found_pkgs},
                       indent=2, sort_keys=True) + "\n", encoding="utf-8")
    previous_pkgs = sorted(p.name for p in previous.glob("*.pkg.tar.zst")
                           if p.is_file() and not p.is_symlink())
    print(f"bundle: {len(staged)} file(s); packages: {len(found_pkgs)}; "
          f"previous packages: {len(previous_pkgs)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
