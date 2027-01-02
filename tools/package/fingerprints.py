#!/usr/bin/env python3
"""Package identity fingerprints built from the runner artifact identity.

An app's package version follows the *build fingerprint* of its compiled and
QML inputs, not just its source subtree: `make fingerprint` and
`_cmake_fingerprint` in `tests/shell/runner/artifacts.py` include shared
`src/lib` sources and the toolchain, so a fix in a shared library or a Qt
update re-versions every app that compiles against it. On top of that runner
identity this module hashes the packaging inputs owned by each package:
`PKGBUILD`, `stage.py`, user units, desktop/D-Bus/portal templates and, for
core, the shared data/shell/command trees.

Fingerprints are content-derived and path-independent. They are stored in
`release-manifest.json` so an unchanged package can reuse its previous
version, filename, URL and SHA-256 hash.
"""
from __future__ import annotations

import argparse
import hashlib
import importlib.util
import json
import os
import sys
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(Path(__file__).resolve().parent))
import stage  # noqa: E402

CATALOG = ROOT / "tests/shell/catalog.toml"
RUNNER = ROOT / "tests/shell/runner/artifacts.py"

# Modules whose runner artifacts contribute to each package's identity.
# Core and meta are never reused from a previous manifest, but they still get
# a deterministic fingerprint for provenance and local comparisons.
PACKAGE_MODULES: dict[str, tuple[str, ...]] = {
    "vibranium-core": (
        "service/vibranium", "service/clipboard", "tool/screenshot", "lib/host",
    ),
    "vibranium-file-manager": ("app/file-manager", "tool/file-picker-portal"),
    **{f"vibranium-{app}": (f"app/{app}",) for app in stage.APP_PACKAGES
       if app != "file-manager"},
    "vibranium-themes": (),
    "vibranium": (),
}

APP_SHARE_INPUTS = {
    app: (f"src/apps/{app}/share",) for app in stage.APP_PACKAGES
}
APP_SHARE_INPUTS["file-manager"] += ("src/tools/file-picker-portal/share",
                                     "src/tools/file-picker-portal/qml")

CORE_INPUTS = (
    "packaging/VERSION",
    "packaging/compatibility.toml",
    "packaging/alpm",
    "packaging/scripts",
    "packaging/systemd/user-preset",
    "src/commands",
    "src/services/vibranium/share",
    "src/services/clipboard/share",
    "src/tools/screenshot/share",
    "src/tools/screenshot/qml",
    "data",
    "shell",
    "migrations",
    "LICENSE",
)
THEMES_INPUTS = (
    "packaging/themes.commit",
    "packaging/vibranium-themes/NOTICE",
    "tools/package/themes_pin.py",
)

SKIP_DIRS = frozenset((".git", ".github", "__pycache__", "build", "CMakeFiles"))
SKIP_SUFFIXES = (".pyc", ".o", ".a", ".so")


def _load_runner():
    spec = importlib.util.spec_from_file_location("vb_artifacts_fingerprint", RUNNER)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"cannot load runner artifacts module: {RUNNER}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _load_catalog() -> dict:
    with CATALOG.open("rb") as handle:
        data = tomllib.load(handle)
    return data.get("artifacts", {})


def _hash_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def _digest_tree(root: Path, rel: str, entries: dict[str, str]) -> None:
    base = root / rel
    if base.is_file() and not base.is_symlink():
        entries[rel] = _hash_file(base)
        return
    if not base.is_dir():
        return
    for cur, dirs, names in os.walk(base):
        dirs[:] = sorted(d for d in dirs if d not in SKIP_DIRS)
        for name in sorted(names):
            if name.endswith(SKIP_SUFFIXES):
                continue
            path = Path(cur) / name
            label = path.relative_to(root).as_posix()
            if path.is_symlink():
                entries[label] = "link:" + os.readlink(path)
            elif path.is_file():
                entries[label] = _hash_file(path)


def artifact_identity(root: Path, module_id: str, catalog: dict | None = None,
                      runner=None) -> tuple[str, str]:
    """Return the runner's cache-key digest and fingerprint text for a module.

    This mirrors `tests/shell/runner/artifacts.prepare`: the builder's
    fingerprint digest combined with the variant hash of its make/CMake
    options. It does not compile or mutate the artifact cache.
    """
    artifacts = catalog if catalog is not None else _load_catalog()
    runner = runner or _load_runner()
    spec = artifacts.get(module_id)
    if spec is None:
        raise ValueError(f"no artifact catalog entry for {module_id}")
    builder = spec.get("builder", "make")
    component = spec["component"]
    make_vars = dict(spec.get("make_vars") or {})
    make_targets = list(spec.get("make_targets") or [])
    cmake_targets = list(spec.get("cmake_targets") or [])
    component_dir = root / component
    if builder == "cmake":
        digest, fp_text = runner._cmake_fingerprint(str(component_dir), cmake_targets)
    elif builder == "make":
        digest, fp_text = runner.fingerprint(str(component_dir), make_vars)
    else:
        raise ValueError(f"unsupported artifact builder for {module_id}: {builder}")
    variant = hashlib.sha256(json.dumps(
        {"b": builder, "v": make_vars, "t": make_targets, "c": cmake_targets},
        sort_keys=True,
    ).encode()).hexdigest()[:12]
    key = hashlib.sha256(f"{digest}|{variant}".encode()).hexdigest()[:40]
    return key, fp_text


def package_inputs(root: Path, package: str) -> dict[str, str]:
    """Packaging-owned files that affect one package's staged contents."""
    entries: dict[str, str] = {}
    _digest_tree(root, f"packaging/{package}/PKGBUILD", entries)
    _digest_tree(root, "tools/package/stage.py", entries)
    if package == "vibranium-core":
        for rel in CORE_INPUTS:
            _digest_tree(root, rel, entries)
        for unit in stage.CORE_SYSTEMD:
            _digest_tree(root, f"packaging/systemd/user/{unit}", entries)
    elif package in stage.APP_PACKAGES.values():
        app = next(k for k, v in stage.APP_PACKAGES.items() if v == package)
        for unit in stage.APP_SYSTEMD.get(app, ()):
            _digest_tree(root, f"packaging/systemd/user/{unit}", entries)
        for rel in APP_SHARE_INPUTS.get(app, ()):
            _digest_tree(root, rel, entries)
    elif package == "vibranium-themes":
        for rel in THEMES_INPUTS:
            _digest_tree(root, rel, entries)
    elif package == "vibranium":
        _digest_tree(root, "packaging/compatibility.toml", entries)
    else:
        raise ValueError(f"unknown package: {package}")
    return entries


def package_fingerprint(
    package: str,
    *,
    root: Path = ROOT,
    catalog: dict | None = None,
    runner=None,
    extra: dict[str, str] | None = None,
) -> str:
    """Content fingerprint for one package's build and packaging inputs."""
    artifacts = catalog if catalog is not None else _load_catalog()
    runner = runner or _load_runner()
    digest = hashlib.sha256()
    digest.update(("package:" + package + "\0").encode("utf-8"))
    for module_id in PACKAGE_MODULES.get(package, ()):
        key, fp_text = artifact_identity(root, module_id, artifacts, runner)
        digest.update((f"artifact:{module_id}={key}\0").encode("utf-8"))
        digest.update((f"fp-text:{module_id}="
                       + hashlib.sha256(fp_text.encode("utf-8")).hexdigest()
                       + "\0").encode("utf-8"))
    for label, value in sorted(package_inputs(root, package).items()):
        digest.update((f"file:{label}={value}\0").encode("utf-8"))
    for label, value in sorted((extra or {}).items()):
        digest.update((f"extra:{label}={value}\0").encode("utf-8"))
    return digest.hexdigest()


def package_fingerprints(
    *,
    root: Path = ROOT,
    meta_extra: dict[str, str] | None = None,
    catalog: dict | None = None,
    runner=None,
) -> dict[str, str]:
    """Fingerprints for all packages in `stage.PACKAGES`."""
    artifacts = catalog if catalog is not None else _load_catalog()
    runner = runner or _load_runner()
    result = {}
    for name in stage.PACKAGES:
        extra = meta_extra if name == "vibranium" else None
        result[name] = package_fingerprint(
            name, root=root, catalog=artifacts, runner=runner, extra=extra)
    return result


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--root", default=str(ROOT))
    ap.add_argument("--out", default=None, help="write the JSON map to this path")
    ap.add_argument("--meta-extra", default=None,
                    help="JSON object of extra meta-package fingerprint fields")
    args = ap.parse_args(argv)
    extra = json.loads(args.meta_extra) if args.meta_extra else None
    data = package_fingerprints(root=Path(args.root).resolve(), meta_extra=extra)
    text = json.dumps(data, indent=2, sort_keys=True) + "\n"
    if args.out:
        Path(args.out).write_text(text, encoding="utf-8")
    else:
        sys.stdout.write(text)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
