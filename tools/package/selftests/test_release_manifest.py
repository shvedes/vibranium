#!/usr/bin/env python3
"""Selftests for the release manifest and package-version update-check PoC."""
from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "tools/package"))

import release_manifest as rm  # noqa: E402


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

    def make_package(self, name: str, version: str = "0.9.0", pkgrel: str = "1",
                     arch: str = "x86_64", content: bytes = b"package") -> Path:
        path = self.packages / f"{name}-{version}-{pkgrel}-{arch}.pkg.tar.zst"
        path.write_bytes(content)
        return path

    def run_cli(self, *args: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, str(ROOT / "tools/package/release_manifest.py"), *args],
            cwd=ROOT,
            text=True,
            capture_output=True,
            check=False,
        )

    def test_release_and_upstream_versions(self):
        self.assertEqual(rm.release_version("v0.9.0"), "0.9.0")
        self.assertEqual(rm.upstream_version("0.9.0", 12, "abc1234def"), "0.9.0.r12.gabc1234")
        with self.assertRaises(ValueError):
            rm.release_version("0.9.0.r12.gabc1234")
        with self.assertRaises(ValueError):
            rm.upstream_version("0.9.0", 12, "not-a-sha")
        result = self.run_cli("version", "--channel", "upstream",
                              "--base-version", "0.9.0", "--distance", "3",
                              "--commit", "0123456789abcdef")
        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stdout.strip(), "0.9.0.r3.g0123456")

    def test_manifest_hashes_top_level_packages_only(self):
        self.make_package("vibranium-core")
        self.make_package("vibranium-themes", arch="any", content=b"themes")
        previous = self.packages / "previous"
        previous.mkdir()
        (previous / "vibranium-core-0.8.0-1-x86_64.pkg.tar.zst").write_bytes(b"old")
        manifest_path = self.base / "manifest.json"
        result = self.run_cli(
            "write", "--packages-dir", str(self.packages), "--out", str(manifest_path),
            "--channel", "release", "--version", "0.9.0", "--pkgrel", "1",
            "--source-commit", "abc1234def", "--themes-commit", "fedcba9876",
            "--compatibility", str(self.compat),
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        self.assertEqual(manifest["package_version"], "0.9.0-1")
        self.assertEqual(manifest["compatibility"], {"hyprland": "0.50", "qt6-base": "6.12"})
        self.assertEqual([p["name"] for p in manifest["packages"]],
                         ["vibranium-core", "vibranium-themes"])
        self.assertNotIn("previous", manifest_path.read_text(encoding="utf-8"))
        result = self.run_cli("verify", "--manifest", str(manifest_path),
                              "--packages-dir", str(self.packages))
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_verify_rejects_tamper_and_missing_package(self):
        path = self.make_package("vibranium-core", version="0.9.0.r12.gabc1234")
        manifest_path = self.base / "manifest.json"
        result = self.run_cli(
            "write", "--packages-dir", str(self.packages), "--out", str(manifest_path),
            "--channel", "upstream", "--version", "0.9.0.r12.gabc1234",
            "--source-commit", "abc1234def",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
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

    def test_update_check_compares_package_version_only(self):
        self.make_package("vibranium-core", version="0.9.0.r12.gabc1234")
        manifest_path = self.base / "manifest.json"
        result = self.run_cli(
            "write", "--packages-dir", str(self.packages), "--out", str(manifest_path),
            "--channel", "upstream", "--version", "0.9.0.r12.gabc1234",
            "--source-commit", "abc1234def",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        self.assertFalse(rm.update_available(manifest, "0.9.0.r12.gabc1234-1"))
        self.assertTrue(rm.update_available(manifest, "0.9.0.r11.gabc1234-1"))
        result = self.run_cli(
            "check", "--manifest", str(manifest_path),
            "--installed-version", "0.9.0.r12.gabc1234-1",
        )
        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")
        result = self.run_cli(
            "check", "--manifest", str(manifest_path),
            "--installed-version", "0.9.0.r11.gabc1234-1",
        )
        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stdout.strip(), "0.9.0.r12.gabc1234")
        # Provenance fields do not participate in the update decision.
        manifest["source_commit"] = "different"
        self.assertFalse(rm.update_available(manifest, "0.9.0.r12.gabc1234-1"))

    def test_release_check_uses_conventional_version(self):
        self.make_package("vibranium-core", version="0.9.0")
        manifest_path = self.base / "manifest.json"
        result = self.run_cli(
            "write", "--packages-dir", str(self.packages), "--out", str(manifest_path),
            "--channel", "release", "--version", "0.9.0",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        self.assertEqual(manifest["package_version"], "0.9.0-1")
        self.assertFalse(rm.update_available(manifest, "0.9.0-1"))
        self.assertTrue(rm.update_available(manifest, "0.8.0-1"))


if __name__ == "__main__":
    unittest.main()
