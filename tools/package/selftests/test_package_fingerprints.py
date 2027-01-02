#!/usr/bin/env python3
"""Selftests for package fingerprints, per-package version resolution and reuse."""
from __future__ import annotations

import hashlib
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "tools/package"))

import build as pkg_build  # noqa: E402
import fingerprints as fp  # noqa: E402
import release_manifest as rm  # noqa: E402
import stage  # noqa: E402

ALL_PACKAGES = stage.PACKAGES


class FakeRunner:
    """Deterministic stand-in for tests/shell/runner/artifacts.py."""

    def __init__(self, root: Path):
        self.root = root

    def _digest(self, name: str) -> str:
        path = self.root / "component-inputs" / name
        return hashlib.sha256(path.read_bytes()).hexdigest() if path.is_file() else "missing"

    def fingerprint(self, component_dir: str, make_vars: dict) -> tuple[str, str]:
        name = Path(component_dir).name
        return self._digest(name), f"make:{name}\n"

    def _cmake_fingerprint(self, component_dir: str, cmake_targets: list) -> tuple[str, str]:
        name = Path(component_dir).name
        return self._digest(name), f"cmake:{name}\n"


class PackageFingerprintCase(unittest.TestCase):
    @staticmethod
    def mirror_dir(src: Path, dst: Path, mutable: tuple[str, ...] = (),
                   skip: tuple[str, ...] = ()) -> None:
        """Link read-only entries; copy only files/dirs mutated by tests."""
        dst.mkdir(parents=True, exist_ok=True)
        for path in sorted(src.iterdir()):
            if path.name == "__pycache__" or path.name in skip:
                continue
            target = dst / path.name
            if path.name in mutable:
                if path.is_dir():
                    shutil.copytree(path, target, symlinks=True)
                else:
                    shutil.copy2(path, target)
            else:
                target.symlink_to(path, target_is_directory=path.is_dir())

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="vb-pkg-fp-")
        self.addCleanup(self.tmp.cleanup)
        self.base = Path(self.tmp.name)
        self.root = self.base / "root"
        self.root.mkdir()
        for name in ("data", "shell", "migrations", "LICENSE"):
            (self.root / name).symlink_to(ROOT / name, target_is_directory=True)
        (self.root / "src").mkdir()
        for name in ("commands", "services", "tools", "ui-kit"):
            (self.root / "src" / name).symlink_to(ROOT / "src" / name, target_is_directory=True)
        self.mirror_dir(ROOT / "src/apps", self.root / "src/apps", mutable=("canvas",))
        (self.root / "tools").mkdir()
        for name in ("path-constants.conf", "path_constants.py"):
            (self.root / "tools" / name).symlink_to(ROOT / "tools" / name)
        self.mirror_dir(ROOT / "tools/package", self.root / "tools/package",
                        mutable=("stage.py",))
        self.mirror_dir(ROOT / "packaging", self.root / "packaging",
                        mutable=("VERSION", "vibranium-canvas",
                                 "vibranium-audio-settings", "vibranium-themes"),
                        skip=("systemd",))
        (self.root / "packaging/systemd").mkdir()
        for path in sorted((ROOT / "packaging/systemd").iterdir()):
            if path.name != "user":
                (self.root / "packaging/systemd" / path.name).symlink_to(path)
        self.mirror_dir(
            ROOT / "packaging/systemd/user", self.root / "packaging/systemd/user",
            mutable=("app-org.vibranium.Canvas.service",))
        (self.root / "packaging/VERSION").write_text("0.9.0\n", encoding="utf-8")
        self.catalog = {}
        self.runner = FakeRunner(self.root)
        (self.root / "component-inputs").mkdir()
        for module_id in set(sum(fp.PACKAGE_MODULES.values(), ())):
            comp = f"component-{module_id.replace('/', '--')}"
            self.catalog[module_id] = {
                "component": f"component-inputs/{comp}",
                "builder": "cmake" if module_id == "app/text-editor" else "make",
                "make_targets": ["all"],
            }
            (self.root / "component-inputs" / comp).write_text("initial\n", encoding="utf-8")

    def fingerprints(self) -> dict[str, str]:
        return fp.package_fingerprints(
            root=self.root, catalog=self.catalog, runner=self.runner)

    def test_artifact_identity_matches_runner_cache_key(self):
        key, text = fp.artifact_identity(
            self.root, "app/paint", self.catalog, self.runner)
        digest, fp_text = self.runner.fingerprint("component-inputs/component-app--paint", {})
        variant = hashlib.sha256(json.dumps(
            {"b": "make", "v": {}, "t": ["all"], "c": []}, sort_keys=True
        ).encode()).hexdigest()[:12]
        self.assertEqual(key, hashlib.sha256(f"{digest}|{variant}".encode()).hexdigest()[:40])
        self.assertEqual(text, fp_text)
        # The real runner identity is also resolvable without building.
        real_key, _ = fp.artifact_identity(ROOT, "app/paint")
        self.assertEqual(len(real_key), 40)
        real_cmake, _ = fp.artifact_identity(ROOT, "app/text-editor")
        self.assertEqual(len(real_cmake), 40)

    def test_fingerprints_follow_artifact_and_packaging_inputs(self):
        base = self.fingerprints()
        self.assertEqual(set(base), set(ALL_PACKAGES))
        # A shared-source/toolchain change in one artifact updates only its
        # own package, not unrelated apps.
        (self.root / "component-inputs/component-app--paint").write_text("shared lib fix\n")
        after_art = self.fingerprints()
        self.assertNotEqual(base["vibranium-paint"], after_art["vibranium-paint"])
        for name in ALL_PACKAGES:
            if name != "vibranium-paint":
                self.assertEqual(base[name], after_art[name], name)
        # Packaging-owned inputs: PKGBUILD, unit and desktop files.
        for rel, expected_package in (
            ("packaging/vibranium-canvas/PKGBUILD", "vibranium-canvas"),
            ("packaging/systemd/user/app-org.vibranium.Canvas.service", "vibranium-canvas"),
            ("src/apps/canvas/share/org.vibranium.Canvas.desktop", "vibranium-canvas"),
            ("packaging/vibranium-audio-settings/PKGBUILD", "vibranium-audio-settings"),
            ("packaging/vibranium-themes/NOTICE", "vibranium-themes"),
        ):
            before = self.fingerprints()
            path = self.root / rel
            path.write_text(path.read_text(encoding="utf-8") + "\n# bump\n", encoding="utf-8")
            after = self.fingerprints()
            self.assertNotEqual(before[expected_package], after[expected_package], rel)
            for name in ALL_PACKAGES:
                if name != expected_package:
                    self.assertEqual(before[name], after[name], rel + " changed " + name)
        # Bundle version bumps never re-version unchanged apps.
        before = self.fingerprints()
        (self.root / "packaging/VERSION").write_text("0.9.1\n", encoding="utf-8")
        after = self.fingerprints()
        self.assertNotEqual(before["vibranium-core"], after["vibranium-core"])
        for name in ALL_PACKAGES:
            if name != "vibranium-core":
                self.assertEqual(before[name], after[name], name)
        # stage.py affects every staged package.
        before = self.fingerprints()
        stage_path = self.root / "tools/package/stage.py"
        stage_path.write_text(stage_path.read_text(encoding="utf-8") + "\n# stage bump\n",
                              encoding="utf-8")
        after = self.fingerprints()
        for name in ALL_PACKAGES:
            self.assertNotEqual(before[name], after[name], name)

    def test_previous_manifest_reuse_and_meta_exact_pins(self):
        previous_dir = self.base / "previous"
        previous_dir.mkdir()
        for name in ALL_PACKAGES:
            self.make_fake_package(previous_dir, name, "0.9.0")
        fps = self.fingerprints()
        previous = rm.build_manifest(
            previous_dir, channel="release", version="0.9.0",
            asset_base_url="https://example.invalid/releases/download/v0.9.0",
            fingerprints=fps,
        )
        changed = dict(fps)
        changed["vibranium-paint"] += "-changed"
        resolved = pkg_build.resolve_package_versions(
            "0.9.1", root=self.root, fingerprints_map=changed, previous=previous,
        )
        self.assertEqual(set(resolved), set(ALL_PACKAGES))
        for name in ("vibranium-core", "vibranium", "vibranium-paint"):
            self.assertEqual(resolved[name]["version"], "0.9.1")
            self.assertFalse(resolved[name]["reused"])
        old_canvas = next(e for e in previous["packages"] if e["name"] == "vibranium-canvas")
        canvas = resolved["vibranium-canvas"]
        self.assertTrue(canvas["reused"])
        self.assertEqual(canvas["version"], old_canvas["version"])
        self.assertEqual(canvas["filename"], old_canvas["filename"])
        self.assertEqual(canvas["url"], old_canvas["url"])
        self.assertEqual(canvas["sha256"], old_canvas["sha256"])
        expected_deps = {
            "vibranium-core=0.9.1-1",
            "vibranium-paint=0.9.1-1",
            "vibranium-canvas=0.9.0-1",
            "vibranium-themes=0.9.0-1",
        }
        self.assertTrue(expected_deps.issubset(set(resolved["vibranium"]["depends"])))
        self.assertEqual(len(resolved["vibranium"]["depends"]), len(ALL_PACKAGES) - 1)

    def make_fake_package(self, directory: Path, name: str, version: str,
                          content: bytes = b"pkg") -> Path:
        arch = "any" if name in ("vibranium", "vibranium-themes") else "x86_64"
        path = directory / f"{name}-{version}-1-{arch}.pkg.tar.zst"
        path.write_bytes(content)
        return path

    def test_changed_fingerprint_same_version_bumps_pkgrel(self):
        previous_dir = self.base / "previous-pkgrel"
        previous_dir.mkdir()
        for name in ALL_PACKAGES:
            version = ("1.20270102.gabcdef0" if name == "vibranium-themes"
                       else "0.9.0")
            self.make_fake_package(previous_dir, name, version)
        fps = self.fingerprints()
        previous = rm.build_manifest(
            previous_dir, channel="release", version="0.9.0",
            asset_base_url="https://example.invalid/releases/download/v0.9.0",
            fingerprints=fps,
        )
        changed = dict(fps)
        changed["vibranium-themes"] += "-changed"
        resolved = pkg_build.resolve_package_versions(
            "0.9.1", root=self.root, fingerprints_map=changed,
            previous=previous, themes_version="1.20270102.gabcdef0",
        )
        themes = resolved["vibranium-themes"]
        self.assertFalse(themes["reused"])
        self.assertEqual(themes["version"], "1.20270102.gabcdef0")
        self.assertEqual(themes["pkgrel"], "2")
        self.assertIn("vibranium-themes=1.20270102.gabcdef0-2",
                      resolved["vibranium"]["depends"])
        self.assertEqual(resolved["vibranium-themes"]["fingerprint"], changed["vibranium-themes"])

    def test_themes_marker_drives_date_sorted_version(self):
        themes = self.base / "themes-marker"
        themes.mkdir()
        (themes / ".vibranium-themes-date").write_text("20270102\n", encoding="utf-8")
        pin = __import__("themes_pin").pinned_commit(self.root)
        old = os.environ.get("VB_THEMES_DIR")
        os.environ["VB_THEMES_DIR"] = str(themes)
        try:
            # A date from a different pinned commit must not be reused.
            (themes / ".vibranium-themes-commit").write_text("0" * 40 + "\n",
                                                             encoding="utf-8")
            self.assertIsNone(pkg_build._themes_pin_version(self.root))
            (themes / ".vibranium-themes-commit").write_text(pin + "\n", encoding="utf-8")
            self.assertEqual(pkg_build._themes_pin_version(self.root),
                             f"1.20270102.g{pin[:7]}")
        finally:
            if old is None:
                os.environ.pop("VB_THEMES_DIR", None)
            else:
                os.environ["VB_THEMES_DIR"] = old

    def test_fingerprints_only_computes_full_map_without_previous(self):
        computed = {name: f"fp-{name}" for name in ALL_PACKAGES}
        with mock.patch.object(pkg_build.fingerprints, "package_fingerprints",
                               return_value=computed) as fingerprint_call:
            resolved = pkg_build.resolve_package_versions(
                "0.9.0", root=self.root, compute_fingerprints=True)
        fingerprint_call.assert_called_once_with(root=self.root)
        self.assertEqual(set(resolved), set(ALL_PACKAGES))
        for name in ALL_PACKAGES:
            self.assertTrue(resolved[name]["fingerprint"], name)
        self.assertNotEqual(resolved["vibranium"]["fingerprint"],
                            computed["vibranium"])

    def test_previous_manifest_channel_is_checked(self):
        previous = {"schema": 1, "channel": "release", "packages": []}
        pkg_build.check_previous_manifest(previous, "release")
        with self.assertRaisesRegex(ValueError, "does not match"):
            pkg_build.check_previous_manifest(previous, "upstream")

    def test_build_smoke_reuses_unchanged_and_pins_meta(self):
        previous_dir = self.base / "previous"
        previous_dir.mkdir()
        for name in ALL_PACKAGES:
            self.make_fake_package(previous_dir, name, "0.9.0")
        fps = self.fingerprints()
        previous_path = self.base / "previous.json"
        rm.write_json(previous_path, rm.build_manifest(
            previous_dir, channel="release", version="0.9.0",
            asset_base_url="https://example.invalid/releases/download/v0.9.0",
            fingerprints=fps,
        ))
        changed = dict(fps)
        changed["vibranium-paint"] += "-changed"
        changed["vibranium-canvas"] += "-changed"
        changed["vibranium-themes"] += "-changed"
        fp_path = self.base / "fingerprints.json"
        rm.write_json(fp_path, changed)
        override_path = self.base / "versions.json"
        rm.write_json(override_path, {"vibranium-canvas": "0.8.0"})

        # Minimal prepared-artifact cache so map_artifacts can resolve every module.
        cache = self.base / "cache"
        for module_id in pkg_build.MODULES:
            info = pkg_build.module_component(module_id)
            assert info is not None
            component, first_output = info
            entry = cache / (Path(component).name + "-fake")
            (entry / Path(first_output).parent).mkdir(parents=True, exist_ok=True)
            (entry / first_output).write_text("artifact", encoding="utf-8")

        # Fake makepkg records its inputs in the emitted archive for assertions.
        bin_dir = self.base / "fakebin"
        bin_dir.mkdir()
        makepkg = bin_dir / "makepkg"
        makepkg.write_text("""#!/bin/bash
set -euo pipefail
startdir="$PWD"
ver="$(cat "$startdir/VERSION")"
deps=""
if [[ -f "$startdir/DEPENDS" ]]; then deps="$(cat "$startdir/DEPENDS")"; fi
name="$(sed -n 's/^pkgname=//p' "$startdir/PKGBUILD" | head -n1)"
rel="$(sed -n 's/^pkgrel=//p' "$startdir/PKGBUILD" | tail -n1)"
arch="x86_64"
[[ "$name" == "vibranium" || "$name" == "vibranium-themes" ]] && arch="any"
out="$PKGDEST/${name}-${ver}-${rel}-${arch}.pkg.tar.zst"
{
  printf 'name=%s\\n' "$name"
  printf 'version=%s\\n' "$ver"
  printf 'bundle=%s\\n' "$VB_BUNDLE_VERSION"
  printf 'deps=%s\\n' "$deps"
} > "$out"
""", encoding="utf-8")
        makepkg.chmod(makepkg.stat().st_mode | stat.S_IEXEC)

        out = self.base / "out"
        release_manifest_path = out / rm.MANIFEST_NAME
        env = dict(os.environ)
        env["PATH"] = f"{bin_dir}:{env['PATH']}"
        env["VB_THEMES_DIR"] = str(self.base / "themes")
        (self.base / "themes").mkdir()
        result = subprocess.run([
            sys.executable, str(ROOT / "tools/package/build.py"),
            "--root", str(ROOT), "--out", str(out),
            "--artifacts-cache", str(cache), "--version", "0.9.1",
            "--fingerprints", str(fp_path),
            "--previous-manifest", str(previous_path),
            "--versions-file", str(override_path),
            "--themes-version", "0.9.0",
            "--release-manifest", str(release_manifest_path),
            "--channel", "release",
            "--asset-base-url", "https://example.invalid/releases/download/v0.9.1",
        ], env=env, text=True, capture_output=True, check=False)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        built = json.loads((out / "manifest.json").read_text(encoding="utf-8"))["packages"]
        self.assertEqual(
            set(built),
            {"vibranium-core-0.9.1-1-x86_64.pkg.tar.zst",
             "vibranium-paint-0.9.1-1-x86_64.pkg.tar.zst",
             "vibranium-canvas-0.8.0-1-x86_64.pkg.tar.zst",
             "vibranium-themes-0.9.0-2-any.pkg.tar.zst",
             "vibranium-0.9.1-1-any.pkg.tar.zst"},
        )
        # Explicit per-package version never leaks into staged bundle identity.
        canvas = (out / "vibranium-canvas-0.8.0-1-x86_64.pkg.tar.zst").read_text(encoding="utf-8")
        self.assertIn("bundle=0.9.1\n", canvas)
        # Meta pins actual versions, including reused old ones and explicit ones.
        meta = (out / "vibranium-0.9.1-1-any.pkg.tar.zst").read_text(encoding="utf-8")
        self.assertIn("vibranium-canvas=0.8.0-1", meta)
        self.assertIn("vibranium-core=0.9.1-1", meta)
        self.assertIn("vibranium-themes=0.9.0-2", meta)
        self.assertIn("vibranium-file-manager=0.9.0-1", meta)
        # Release manifest validates and verifies with the CI-only reused option.
        verify = subprocess.run([
            sys.executable, str(ROOT / "tools/package/release_manifest.py"),
            "verify", "--manifest", str(release_manifest_path),
            "--packages-dir", str(out), "--allow-missing-reused",
        ], text=True, capture_output=True, check=False)
        self.assertEqual(verify.returncode, 0, verify.stdout + verify.stderr)
        release = json.loads(release_manifest_path.read_text(encoding="utf-8"))
        by_name = {e["name"]: e for e in release["packages"]}
        self.assertEqual(by_name["vibranium-canvas"]["version"], "0.8.0")
        self.assertEqual(by_name["vibranium-canvas"]["package_version"], "0.8.0-1")
        self.assertEqual(by_name["vibranium-core"]["version"], "0.9.1")
        self.assertEqual(by_name["vibranium"]["version"], "0.9.1")
        self.assertEqual(by_name["vibranium-themes"]["version"], "0.9.0")
        self.assertEqual(by_name["vibranium-themes"]["pkgrel"], "2")
        self.assertEqual(by_name["vibranium-themes"]["package_version"], "0.9.0-2")
        self.assertTrue(by_name["vibranium-file-manager"]["reused"])


if __name__ == "__main__":
    unittest.main()
