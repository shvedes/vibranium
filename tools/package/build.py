#!/usr/bin/env python3
"""Build Vibranium pacman packages from the source tree and prepared artifacts.

The package build script copies each PKGBUILD into a scratch directory, maps
prepared component artifacts to module ids, runs `makepkg` without network or
dependency resolution, collects the `.pkg.tar.zst` outputs and writes the
same-run `manifest.json`.

By default one version applies to the whole package set, matching local
developer builds. When `--fingerprints` or `--previous-manifest` is provided,
packages whose build/packaging fingerprint matches the previous channel
manifest reuse their version, filename, URL and SHA-256 hash instead of being
rebuilt; `vibranium-core` and the `vibranium` meta package always take the
current bundle version. The meta package's generated `DEPENDS` file pins the
actual tested version of every other package.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import tomllib
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fingerprints  # noqa: E402
import release_manifest as rm  # noqa: E402
import stage  # noqa: E402
import themes_pin  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
PACKAGES = stage.PACKAGES
NO_ARTIFACTS = frozenset(("vibranium-themes", "vibranium"))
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


def _previous_entry(previous: dict | None, name: str) -> dict | None:
    if previous is None:
        return None
    for entry in previous.get("packages", []):
        if isinstance(entry, dict) and entry.get("name") == name:
            return entry
    return None


def check_previous_manifest(previous: dict | None, channel: str) -> None:
    if previous is None:
        return
    if previous.get("schema") != 1:
        raise ValueError("previous manifest schema is unsupported")
    if previous.get("channel") != channel:
        raise ValueError(
            f"previous manifest channel {previous.get('channel')!r} does not match {channel!r}")


def _bumped_pkgrel(previous: str | None, requested: str) -> str:
    if not isinstance(previous, str) or not previous.isdigit():
        return requested
    return str(max(int(previous) + 1, int(requested)))


def resolve_package_versions(
    bundle_version: str,
    *,
    root: Path = ROOT,
    pkgrel: str = "1",
    fingerprints_map: dict[str, str] | None = None,
    previous: dict | None = None,
    explicit: dict[str, str] | None = None,
    themes_version: str | None = None,
    compute_fingerprints: bool = False,
) -> dict[str, dict]:
    """Resolve each package's version and reuse decision.

    Local builds without fingerprints/previous produce one version for every
    package. With fingerprints and a previous channel manifest, unchanged
    non-bundle packages copy their previous version, filename, URL and hash;
    changed or unseen packages take the bundle version (or an explicit
    override such as the themes pin version).
    """
    rm.package_version(bundle_version, pkgrel)
    base_fps = dict(fingerprints_map) if fingerprints_map is not None else (
        fingerprints.package_fingerprints(root=root)
        if (previous is not None or compute_fingerprints) else {})
    explicit = explicit or {}
    resolved: dict[str, dict] = {}
    for name in PACKAGES:
        fingerprint = base_fps.get(name)
        prev = _previous_entry(previous, name)
        if (name not in rm.BUNDLE_PACKAGES and prev is not None
                and fingerprint is not None
                and prev.get("fingerprint") == fingerprint):
            resolved[name] = {
                "version": prev["version"],
                "pkgrel": prev["pkgrel"],
                "fingerprint": fingerprint,
                "reused": True,
                "filename": prev["filename"],
                "url": prev["url"],
                "sha256": prev["sha256"],
            }
            continue
        version = bundle_version
        if name == "vibranium-themes" and themes_version:
            version = themes_version
        elif name in explicit:
            version = explicit[name]
        used_pkgrel = pkgrel
        if (name not in rm.BUNDLE_PACKAGES and prev is not None
                and fingerprint is not None
                and prev.get("fingerprint") != fingerprint
                and prev.get("version") == version):
            used_pkgrel = _bumped_pkgrel(prev.get("pkgrel"), pkgrel)
        rm.package_version(version, used_pkgrel)
        resolved[name] = {
            "version": version,
            "pkgrel": used_pkgrel,
            "fingerprint": fingerprint,
            "reused": False,
        }
    deps = stage.meta_depends(
        {name: rm.package_version(info["version"], info["pkgrel"])
         for name, info in resolved.items()})
    resolved["vibranium"]["depends"] = deps
    # Meta's fingerprint reflects the exact tested dependency set it pins.
    meta_digest = hashlib.sha256()
    meta_digest.update((base_fps.get("vibranium") or "").encode("utf-8"))
    meta_digest.update(b"\0")
    meta_digest.update((bundle_version + "\0").encode("utf-8"))
    meta_digest.update(("\n".join(deps)).encode("utf-8"))
    resolved["vibranium"]["fingerprint"] = meta_digest.hexdigest()
    return resolved


def package_work_versions(resolved: dict[str, dict]) -> dict[str, str]:
    """Map package names to exact `version-pkgrel` strings for meta deps."""
    return {name: rm.package_version(info["version"], info["pkgrel"])
            for name, info in resolved.items()}


def prepare_package_work(name: str, root: Path, work: Path, version: str, *,
                         depends: list[str] | None = None,
                         pkgrel: str = "1") -> None:
    """Populate a private makepkg scratch directory for one package."""
    pkgbuild = work / "PKGBUILD"
    shutil.copy2(root / "packaging" / name / "PKGBUILD", pkgbuild)
    with pkgbuild.open("a", encoding="utf-8") as handle:
        handle.write(f"\npkgrel={pkgrel}\n")
    (work / "VERSION").write_text(version + "\n", encoding="utf-8")
    depends_file = work / "DEPENDS"
    if name == "vibranium":
        if depends is None:
            depends = stage.meta_depends({})
        depends_file.write_text("\n".join(depends) + "\n", encoding="utf-8")
    elif depends_file.exists():
        depends_file.unlink()


def build_package(name: str, root: Path, out: Path, artifacts: Path,
                  version: str, *, bundle_version: str | None = None,
                  pkgrel: str = "1", depends: list[str] | None = None) -> Path:
    with tempfile.TemporaryDirectory(prefix=f"vb-makepkg-{name}-") as td:
        work = Path(td)
        prepare_package_work(name, root, work, version, depends=depends,
                             pkgrel=pkgrel)
        env = dict(os.environ)
        env.update({
            "VB_PACKAGE_REPO": str(root),
            "VB_PACKAGE_ARTIFACTS": str(artifacts),
            "VB_BUNDLE_VERSION": bundle_version or version,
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
        candidates = sorted(out.glob(f"{name}-{version}-{pkgrel}-*.pkg.tar.zst"))
        if not candidates:
            raise RuntimeError(f"makepkg produced no package for {name}")
        return candidates[-1]


def _themes_pin_version(root: Path, pin: str | None = None) -> str | None:
    """Derive a time-sortable themes version from the pinned commit's date.

    The date comes from a materialized themes checkout marker (including the
    CI themes directory) or a local themes git checkout; a themes commit that
    is present in the main repository is also accepted. Otherwise themes falls
    back to the bundle version so local development builds keep working.
    """
    sha = pin or themes_pin.pinned_commit(root)
    date = ""
    candidates = []
    env_themes = os.environ.get("VB_THEMES_DIR", "").strip()
    if env_themes:
        candidates.append(Path(env_themes))
    candidates.append(root / "themes")
    for candidate in candidates:
        date = themes_pin.pinned_date(candidate, sha)
        if date:
            break
    if not date:
        try:
            exists = subprocess.run(
                ["git", "-C", str(root), "cat-file", "-e", sha],
                capture_output=True, check=False, timeout=10)
            if exists.returncode == 0:
                proc = subprocess.run(
                    ["git", "-C", str(root), "show", "-s", "--format=%cs", sha],
                    capture_output=True, text=True, check=False, timeout=10)
                if proc.returncode == 0:
                    date = proc.stdout.strip().replace("-", "")
        except (OSError, subprocess.SubprocessError):
            date = ""
    if len(date) != 8 or not date.isdigit():
        return None
    try:
        return rm.themes_version(date, sha)
    except ValueError:
        return None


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
    ap.add_argument("--version", default=None,
                    help="bundle/core version (default: packaging/VERSION)")
    ap.add_argument("--pkgrel", default="1")
    ap.add_argument("--fingerprints", default=None,
                    help="JSON map of package fingerprints (computed when needed)")
    ap.add_argument("--fingerprints-out", default=None,
                    help="write the resolved fingerprint map to this path")
    ap.add_argument("--fingerprints-only", action="store_true",
                    help="compute/write fingerprints without building packages")
    ap.add_argument("--previous-manifest", default=None,
                    help="previous channel release-manifest.json for fingerprint reuse")
    ap.add_argument("--versions-file", default=None,
                    help="JSON map of explicit per-package versions")
    ap.add_argument("--themes-version", default=None,
                    help="explicit vibranium-themes version (default: from themes pin when reusing)")
    ap.add_argument("--release-manifest", default=None,
                    help="write a release-manifest.json with resolved per-package versions")
    ap.add_argument("--channel", default="checkout", choices=rm.CHANNELS,
                    help="channel for --release-manifest (default: checkout)")
    ap.add_argument("--asset-base-url", default=None,
                    help="https base URL for --release-manifest package URLs")
    ap.add_argument("--source-commit", default="")
    ap.add_argument("--themes-commit", default="")
    ap.add_argument("--compatibility", default=None)
    args = ap.parse_args(argv)
    root = Path(args.root).resolve()
    out = Path(args.out).resolve()
    out.mkdir(parents=True, exist_ok=True)
    bundle_version = args.version or (root / "packaging/VERSION").read_text(
        encoding="utf-8").strip()
    previous = rm.read_manifest(Path(args.previous_manifest)) if args.previous_manifest else None
    try:
        check_previous_manifest(previous, args.channel)
    except ValueError as exc:
        raise SystemExit(f"build: {exc}")
    fp_input = rm.load_fingerprints(Path(args.fingerprints)) if args.fingerprints else None
    explicit = rm.load_fingerprints(Path(args.versions_file)) if args.versions_file else None
    compute_fingerprints = bool(
        args.fingerprints_only or args.fingerprints_out or args.release_manifest)
    themes_version = args.themes_version
    if themes_version is None and not (fp_input or explicit):
        themes_version = _themes_pin_version(root)
    resolved = resolve_package_versions(
        bundle_version, root=root, pkgrel=args.pkgrel,
        fingerprints_map=fp_input, previous=previous,
        explicit=explicit, themes_version=themes_version,
        compute_fingerprints=compute_fingerprints,
    )
    fp_map = {name: info["fingerprint"] for name, info in resolved.items()
              if info.get("fingerprint")}
    if args.fingerprints_out:
        rm.write_json(Path(args.fingerprints_out), fp_map)
    if args.fingerprints_only:
        if not args.fingerprints_out:
            print(json.dumps(fp_map, indent=2, sort_keys=True))
        return 0
    names = args.package or list(PACKAGES)
    needs_artifacts = any(n not in NO_ARTIFACTS and not resolved[n].get("reused")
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
            info = resolved[name]
            if info.get("reused"):
                if (out / info["filename"]).is_file():
                    built.append(info["filename"])
                continue
            print(f"building {name} ({info['version']}-{info['pkgrel']})...")
            package = build_package(
                name, root, out, artifact_root, info["version"],
                bundle_version=bundle_version, pkgrel=info["pkgrel"],
                depends=info.get("depends"))
            built.append(package.name)
        manifest = {"schema": 1, "packages": sorted(built)}
        (out / "manifest.json").write_text(
            json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        print(f"built {len(built)} package(s): {', '.join(built)}")
    if args.release_manifest:
        if not args.asset_base_url:
            raise SystemExit("--release-manifest requires --asset-base-url")
        release = rm.build_manifest(
            out, channel=args.channel, version=bundle_version, pkgrel=args.pkgrel,
            source_commit=args.source_commit, themes_commit=args.themes_commit,
            compatibility=rm.load_compatibility(
                Path(args.compatibility) if args.compatibility else None),
            asset_base_url=args.asset_base_url,
            fingerprints=fp_map, previous=previous,
        )
        rm.write_json(Path(args.release_manifest), release)
    return 0


if __name__ == "__main__":
    sys.exit(main())
