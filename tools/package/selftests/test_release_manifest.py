#!/usr/bin/env python3
"""Selftests for the draft release manifest and package-version checks."""
from __future__ import annotations

import json
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "tools/package"))

import release_manifest as rm  # noqa: E402
import stage  # noqa: E402

ALL_PACKAGES = tuple(stage.PACKAGES)
NO_ARCH = {"vibranium", "vibranium-themes"}


class ReleaseManifestCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="vb-release-manifest-")
        self.addCleanup(self.tmp.cleanup)
        self.base = Path(self.tmp.name)
        self.packages = self.base / "packages"
        self.packages.mkdir()
        self.compat = self.base / "compatibility.toml"
        self.compat.write_text(
            "[compatibility]\nqt6-base = \"6.12\"\nhyprland = \"0.50\"\n",
            encoding="utf-8",
        )
        self.root = self.base / "root"
        (self.root / "packaging").mkdir(parents=True)
        (self.root / "packaging/VERSION").write_text("0.9.0\n", encoding="utf-8")

    def make_package(self, package: str, version: str = "0.9.0",
                     pkgrel: str = "1", content: bytes | None = None,
                     directory: Path | None = None) -> Path:
        folder = directory or self.packages
        arch = "any" if package in NO_ARCH else "x86_64"
        path = folder / f"{package}-{version}-{pkgrel}-{arch}.pkg.tar.zst"
        path.write_bytes(content if content is not None else f"{package}-{version}".encode())
        return path

    def make_all(self, version: str = "0.9.0", pkgrel: str = "1",
                 directory: Path | None = None) -> None:
        for package in ALL_PACKAGES:
            self.make_package(package, version=version, pkgrel=pkgrel, directory=directory)

    def fingerprints(self, **overrides: str) -> dict[str, str]:
        result = {name: f"fp-{name}" for name in ALL_PACKAGES}
        result.update(overrides)
        return result

    def write_fingerprints(self, data: dict[str, str], name: str = "fingerprints.json") -> Path:
        path = self.base / name
        path.write_text(json.dumps(data), encoding="utf-8")
        return path

    def run_cli(self, *args: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, str(ROOT / "tools/package/release_manifest.py"), *args],
            cwd=ROOT,
            text=True,
            capture_output=True,
            check=False,
        )

    def write_manifest(self, packages: Path, out: Path, *, channel: str = "release",
                       version: str = "0.9.0", base_url: str = "https://example.invalid/releases/download/v0.9.0",
                       extra: tuple[str, ...] = (),
                       include_fingerprints: bool = True) -> subprocess.CompletedProcess[str]:
        args = list(extra)
        if include_fingerprints and "--fingerprints" not in extra:
            fps = self.write_fingerprints(
                self.fingerprints(),
                f"fps-default-{len(list(self.base.glob('fps-default-*.json')))}.json")
            args.extend(["--fingerprints", str(fps)])
        return self.run_cli(
            "write", "--packages-dir", str(packages), "--out", str(out),
            "--channel", channel, "--version", version, "--pkgrel", "1",
            "--source-commit", "abc1234def", "--themes-commit", "fedcba9876",
            "--compatibility", str(self.compat), "--asset-base-url", base_url,
            *args,
        )

    def test_versions_and_tag_validation(self):
        self.assertEqual(rm.release_version("v0.9.0", self.root), "0.9.0")
        with self.assertRaisesRegex(ValueError, "does not match packaging/VERSION"):
            rm.release_version("v0.8.0", self.root)
        self.assertEqual(rm.upstream_version("0.9.0", 12, "abc1234def"),
                         "0.9.0.r12.gabc1234")
        self.assertEqual(rm.themes_version("20270102", "abc1234def"),
                         "1.20270102.gabc1234")
        result = self.run_cli("version", "--channel", "release", "--tag", "v0.8.0",
                              "--root", str(self.root))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("does not match packaging/VERSION", result.stderr)
        result = self.run_cli("version", "--channel", "upstream",
                              "--base-version", "0.9.0", "--distance", "3",
                              "--commit", "0123456789abcdef")
        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stdout.strip(), "0.9.0.r3.g0123456")
        result = self.run_cli("version", "--channel", "themes",
                              "--themes-date", "20270102",
                              "--commit", "0123456789abcdef")
        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stdout.strip(), "1.20270102.g0123456")

    @unittest.skipUnless(shutil.which("vercmp"), "vercmp is available on Arch/package systems")
    def test_version_comparison_matches_pacman_for_supported_versions(self):
        self.assertEqual(rm._fallback_vercmp("0.9.0", "0.9.0"), 0)
        self.assertEqual(rm._fallback_vercmp("0.9.0.r12.gabc1234-1", "0.9.0.r11.gabc1234-1"), 1)
        self.assertEqual(rm._fallback_vercmp("0.9.0-1", "0.9.0-2"), -1)
        self.assertEqual(rm._fallback_vercmp("1.20270102.gab12345-1",
                                             "1.20261231.g9f31234-1"), 1)
        self.assertEqual(rm.version_compare("0.9.0.r12.gabc1234-1",
                                            "0.9.0.r11.gabc1234-1"), 1)
        self.assertEqual(rm.version_compare("1.20270102.gab12345-1",
                                            "1.20261231.g9f31234-1"), 1)

    def test_manifest_hashes_complete_set_and_urls(self):
        self.make_all()
        previous = self.packages / "previous"
        previous.mkdir()
        self.make_package("vibranium-core", version="0.8.0", directory=previous)
        manifest_path = self.base / rm.MANIFEST_NAME
        result = self.write_manifest(self.packages, manifest_path)
        self.assertEqual(result.returncode, 0, result.stderr)
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        self.assertEqual(manifest["package_version"], "0.9.0-1")
        self.assertEqual(manifest["compatibility"], {"hyprland": "0.50", "qt6-base": "6.12"})
        self.assertEqual({entry["name"] for entry in manifest["packages"]},
                         set(ALL_PACKAGES))
        self.assertEqual(len(manifest["packages"]), len(ALL_PACKAGES))
        core = next(entry for entry in manifest["packages"] if entry["name"] == "vibranium-core")
        self.assertEqual(core["url"],
                         "https://example.invalid/releases/download/v0.9.0/"
                         f"{core['filename']}")
        self.assertNotIn("previous", manifest_path.read_text(encoding="utf-8"))
        result = self.run_cli("verify", "--manifest", str(manifest_path),
                              "--packages-dir", str(self.packages))
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_manifest_write_requires_all_fingerprints(self):
        self.make_all()
        result = self.write_manifest(
            self.packages, self.base / rm.MANIFEST_NAME,
            include_fingerprints=False,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("missing fingerprints", result.stderr)
        fps = self.fingerprints()
        del fps["vibranium-paint"]
        fps_path = self.write_fingerprints(fps, "fps-missing.json")
        result = self.write_manifest(
            self.packages, self.base / rm.MANIFEST_NAME,
            extra=("--fingerprints", str(fps_path)),
            include_fingerprints=False,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("vibranium-paint", result.stderr)

    def test_changed_fingerprint_same_version_requires_pkgrel_bump(self):
        self.make_all(version="0.9.0")
        previous_path = self.base / "previous.json"
        result = self.write_manifest(self.packages, previous_path)
        self.assertEqual(result.returncode, 0, result.stderr)
        second = self.base / "packages-same-version"
        second.mkdir()
        self.make_all(version="0.9.0", directory=second)
        fps = self.fingerprints(**{"vibranium-themes": "fp-vibranium-themes-changed"})
        fps_path = self.write_fingerprints(fps, "fps-changed.json")
        result = self.write_manifest(
            second, self.base / "same-version.json",
            extra=("--fingerprints", str(fps_path),
                   "--previous-manifest", str(previous_path)),
            include_fingerprints=False,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("without a new version or pkgrel", result.stderr)

    def test_manifest_requires_https_urls(self):
        self.make_all()
        result = self.write_manifest(
            self.packages, self.base / rm.MANIFEST_NAME,
            base_url="http://example.invalid/releases/download/v0.9.0",
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("https", result.stderr)

    def test_invalid_incomplete_or_duplicate_package_sets_fail(self):
        self.make_package("vibranium-core")
        result = self.write_manifest(self.packages, self.base / rm.MANIFEST_NAME)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("missing current package file", result.stderr)

    def test_verify_rejects_tamper_and_missing_package(self):
        self.make_all()
        manifest_path = self.base / rm.MANIFEST_NAME
        result = self.write_manifest(self.packages, manifest_path)
        self.assertEqual(result.returncode, 0, result.stderr)
        core = next(entry for entry in json.loads(manifest_path.read_text())["packages"]
                    if entry["name"] == "vibranium-core")
        path = self.packages / core["filename"]
        path.write_bytes(b"tampered")
        result = self.run_cli("verify", "--manifest", str(manifest_path),
                              "--packages-dir", str(self.packages))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("sha256 mismatch", result.stderr)
        path.unlink()
        result = self.run_cli("verify", "--manifest", str(manifest_path),
                              "--packages-dir", str(self.packages))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("missing package file", result.stderr)

    def test_previous_manifest_reuses_unchanged_fingerprints(self):
        self.make_all(version="0.9.0")
        previous_path = self.base / "previous-release-manifest.json"
        fps = self.write_fingerprints(self.fingerprints(), "fp1.json")
        result = self.write_manifest(
            self.packages, previous_path,
            extra=("--fingerprints", str(fps)),
        )
        self.assertEqual(result.returncode, 0, result.stderr)

        second = self.base / "packages-2"
        second.mkdir()
        self.make_package("vibranium-core", version="0.9.1", directory=second)
        self.make_package("vibranium", version="0.9.1", directory=second)
        # Keep the core fingerprint the same to prove core is never reused.
        fps2 = self.write_fingerprints(self.fingerprints(), "fp2.json")
        merged_path = self.base / "merged-release-manifest.json"
        result = self.write_manifest(
            second, merged_path, version="0.9.1",
            base_url="https://example.invalid/releases/download/v0.9.1",
            extra=("--fingerprints", str(fps2),
                   "--previous-manifest", str(previous_path)),
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        previous = json.loads(previous_path.read_text(encoding="utf-8"))
        merged = json.loads(merged_path.read_text(encoding="utf-8"))
        by_name = {entry["name"]: entry for entry in merged["packages"]}
        old_by_name = {entry["name"]: entry for entry in previous["packages"]}
        self.assertEqual(set(by_name), set(ALL_PACKAGES))
        for name in ("vibranium-core", "vibranium"):
            self.assertEqual(by_name[name]["version"], "0.9.1")
            self.assertFalse(by_name[name].get("reused", False))
        for name in ("vibranium-canvas", "vibranium-themes", "vibranium-file-manager"):
            old = old_by_name[name]
            self.assertEqual(by_name[name]["filename"], old["filename"])
            self.assertEqual(by_name[name]["sha256"], old["sha256"])
            self.assertEqual(by_name[name]["url"], old["url"])
            self.assertTrue(by_name[name]["reused"])
        self.assertEqual(
            rm.referenced_filenames([previous, merged]),
            {entry["filename"] for entry in previous["packages"]}
            | {entry["filename"] for entry in merged["packages"]},
        )
        # Missing reused files require the explicit CI option.
        result = self.run_cli("verify", "--manifest", str(merged_path),
                              "--packages-dir", str(second))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("missing package file", result.stderr)
        result = self.run_cli("verify", "--manifest", str(merged_path),
                              "--packages-dir", str(second), "--allow-missing-reused")
        self.assertEqual(result.returncode, 0, result.stderr)
        # A present reused file is still hashed and must match.
        canvas = by_name["vibranium-canvas"]
        (second / canvas["filename"]).write_bytes(b"tampered")
        result = self.run_cli("verify", "--manifest", str(merged_path),
                              "--packages-dir", str(second), "--allow-missing-reused")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("sha256 mismatch", result.stderr)

    def test_previous_manifest_tolerates_retired_and_missing_packages(self):
        self.make_all(version="0.9.0")
        previous_path = self.base / "previous.json"
        fps = self.write_fingerprints(self.fingerprints(), "fp-retired.json")
        result = self.write_manifest(
            self.packages, previous_path,
            extra=("--fingerprints", str(fps)),
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        previous = json.loads(previous_path.read_text(encoding="utf-8"))
        previous["packages"].append({"name": "vibranium-daemon"})
        previous["packages"] = [
            entry for entry in previous["packages"] if entry["name"] != "vibranium-canvas"
        ]
        previous_path.write_text(json.dumps(previous), encoding="utf-8")
        second = self.base / "packages-2"
        second.mkdir()
        self.make_all(version="0.9.1", directory=second)
        merged_path = self.base / "merged.json"
        result = self.write_manifest(
            second, merged_path, version="0.9.1",
            extra=("--fingerprints", str(fps),
                   "--previous-manifest", str(previous_path)),
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        merged = json.loads(merged_path.read_text(encoding="utf-8"))
        by_name = {entry["name"]: entry for entry in merged["packages"]}
        self.assertEqual(set(by_name), set(ALL_PACKAGES))
        self.assertEqual(by_name["vibranium-canvas"]["version"], "0.9.1")
        self.assertFalse(by_name["vibranium-canvas"].get("reused", False))
        self.assertTrue(by_name["vibranium-paint"].get("reused", False))

    def test_update_check_uses_vercmp_and_handles_channel_switch(self):
        self.make_all(version="0.9.0.r12.gabc1234")
        manifest_path = self.base / rm.MANIFEST_NAME
        result = self.write_manifest(
            self.packages, manifest_path, channel="upstream",
            version="0.9.0.r12.gabc1234",
            base_url="https://example.invalid/releases/download/upstream",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        self.assertTrue(rm.update_available(manifest, "0.9.0.r11.gabc1234-1"))
        self.assertFalse(rm.update_available(manifest, "0.9.0.r12.gabc1234-1"))
        self.assertFalse(rm.update_available(manifest, "0.9.0.r13.gabc1234-1"))
        result = self.run_cli("check", "--manifest", str(manifest_path),
                              "--installed-version", "0.9.0.r11.gabc1234-1")
        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stdout.strip(), "0.9.0.r12.gabc1234")
        result = self.run_cli("check", "--manifest", str(manifest_path),
                              "--installed-version", "0.9.0.r13.gabc1234-1")
        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")

        release_dir = self.base / "release-packages"
        release_dir.mkdir()
        self.make_all(version="0.9.0", directory=release_dir)
        release_path = self.base / "release-release-manifest.json"
        result = self.write_manifest(release_dir, release_path,
                                     base_url="https://example.invalid/releases/download/v0.9.0")
        self.assertEqual(result.returncode, 0, result.stderr)
        release = json.loads(release_path.read_text(encoding="utf-8"))
        self.assertTrue(rm.update_available(release, "0.8.0-1"))
        self.assertFalse(rm.update_available(release, "0.9.0-1"))
        self.assertFalse(rm.update_available(release, "0.10.0-1"))
        self.assertTrue(rm.update_available(release, "0.9.0.r12.gabc1234-1",
                                            installed_channel="upstream"))

    def test_partial_transaction_verifies_files_and_installed_versions(self):
        self.make_all()
        manifest_path = self.base / rm.MANIFEST_NAME
        result = self.write_manifest(self.packages, manifest_path)
        self.assertEqual(result.returncode, 0, result.stderr)
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        entries = {entry["name"]: entry for entry in manifest["packages"]}
        transaction = ["vibranium", "vibranium-core"]
        installed = {
            name: entry["package_version"]
            for name, entry in entries.items() if name not in transaction
        }
        installed_path = self.base / "installed.json"
        installed_path.write_text(json.dumps(installed), encoding="utf-8")
        rm.verify_transaction(manifest, self.packages, transaction, installed)
        result = self.run_cli(
            "verify-transaction", "--manifest", str(manifest_path),
            "--packages-dir", str(self.packages),
            "--installed-versions", str(installed_path),
            "--package", "vibranium", "--package", "vibranium-core",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        installed.pop("vibranium-canvas")
        with self.assertRaisesRegex(ValueError, "vibranium-canvas installed version"):
            rm.verify_transaction(manifest, self.packages, transaction, installed)
        (self.packages / entries["vibranium-core"]["filename"]).write_bytes(b"tampered")
        with self.assertRaisesRegex(ValueError, "sha256 mismatch"):
            rm.verify_transaction(manifest, self.packages, transaction, {
                name: entry["package_version"]
                for name, entry in entries.items() if name not in transaction
            })
        with self.assertRaisesRegex(ValueError, "unknown transaction packages"):
            rm.verify_transaction(manifest, self.packages, ["vibranium", "unknown"], installed)

    def test_skipped_versions_can_install_reused_package(self):
        self.make_all(version="0.9.0")
        previous_path = self.base / "previous.json"
        fps = self.write_fingerprints(self.fingerprints(), "fp-skip.json")
        result = self.write_manifest(
            self.packages, previous_path,
            extra=("--fingerprints", str(fps)),
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        second = self.base / "packages-2"
        second.mkdir()
        self.make_package("vibranium-core", version="0.9.1", directory=second)
        self.make_package("vibranium", version="0.9.1", directory=second)
        merged_path = self.base / "merged.json"
        result = self.write_manifest(
            second, merged_path, version="0.9.1",
            base_url="https://example.invalid/releases/download/v0.9.1",
            extra=("--fingerprints", str(fps),
                   "--previous-manifest", str(previous_path)),
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        manifest = json.loads(merged_path.read_text(encoding="utf-8"))
        entries = {entry["name"]: entry for entry in manifest["packages"]}
        # A skipped user has old paint; include its reused asset in the transaction.
        paint = entries["vibranium-paint"]
        (second / paint["filename"]).write_bytes(
            (self.packages / paint["filename"]).read_bytes())
        installed = {
            name: entry["package_version"]
            for name, entry in entries.items()
            if name not in ("vibranium", "vibranium-core", "vibranium-paint")
        }
        installed["vibranium-paint"] = "0.8.0-1"
        rm.verify_transaction(
            manifest, second,
            ["vibranium", "vibranium-core", "vibranium-paint"], installed)


    def test_release_manifest_cli_check_requires_complete_package_files(self):
        self.make_all()
        manifest_path = self.base / rm.MANIFEST_NAME
        result = self.write_manifest(self.packages, manifest_path)
        self.assertEqual(result.returncode, 0, result.stderr)
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        manifest["packages"] = manifest["packages"][:1]
        manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
        result = self.run_cli("verify", "--manifest", str(manifest_path),
                              "--packages-dir", str(self.packages))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("incomplete package set", result.stderr)


if __name__ == "__main__":
    unittest.main()
