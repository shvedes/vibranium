#!/usr/bin/env python3
"""Provider skeleton tests: graceful BLOCK and pinned VM contract (no KVM)."""
from __future__ import annotations

import hashlib
import importlib.util
import json
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
PROVIDERS = HERE.parent
sys.path.insert(0, str(PROVIDERS / "package"))
sys.path.insert(0, str(PROVIDERS / "session"))

import scenarios as pkg  # noqa: E402
import qemu as vm  # noqa: E402


class PackageProviderCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="vb-pkg-")
        self.addCleanup(self.tmp.cleanup)
        self.pkgs = Path(self.tmp.name)

    def test_absent_packages_returns_block(self):
        for name in pkg.SCENARIOS:
            rec = pkg.run_scenario(name, self.pkgs)
            self.assertEqual(rec["status"], "BLOCK", rec)
            self.assertIn("provider unavailable", rec["reason"])
            self.assertEqual(rec["type"], "result")

    def test_present_packages_without_harness_still_blocks(self):
        (self.pkgs / "manifest.json").write_text(
            json.dumps({"schema": 1, "packages": ["vb-test-1-1-x86_64.pkg.tar.zst"]}),
            encoding="utf-8")
        (self.pkgs / "vb-test-1-1-x86_64.pkg.tar.zst").write_bytes(b"stub")
        rec = pkg.run_scenario("fresh", self.pkgs)
        self.assertEqual(rec["status"], "BLOCK")
        self.assertIn("no verified container harness", rec["reason"])

    def test_migration_first_login_and_rollback_scenarios_exist(self):
        for name in ("migrate", "first-login", "rollback"):
            self.assertIn(name, pkg.SCENARIOS)
        self.assertEqual(len(pkg.SCENARIOS), len(set(pkg.SCENARIOS)))
        for script in ("container.sh", "scenario.sh", "run.py"):
            path = PROVIDERS / "package" / script
            self.assertTrue(path.is_file(), script)
        for name in ("container.sh", "scenario.sh"):
            proc = __import__("subprocess").run(
                ["bash", "-n", str(PROVIDERS / "package" / name)],
                capture_output=True, text=True, check=False)
            self.assertEqual(proc.returncode, 0, proc.stderr)

    def test_valid_manifest_still_blocks_without_harness_command(self):
        (self.pkgs / "manifest.json").write_text(
            json.dumps({"schema": 1, "packages": ["vb-test-1-1-x86_64.pkg.tar.zst"]}),
            encoding="utf-8")
        (self.pkgs / "vb-test-1-1-x86_64.pkg.tar.zst").write_bytes(b"stub")
        orig = pkg.shutil.which
        pkg.shutil.which = lambda name: "/usr/bin/podman" if name == "podman" else None
        try:
            rec = pkg.run_scenario("migrate", self.pkgs)
        finally:
            pkg.shutil.which = orig
        self.assertEqual(rec["status"], "BLOCK", rec)
        self.assertIn("no verified container harness", rec["reason"])

    def test_cli_writes_block_results(self):
        run = importlib.util.spec_from_file_location(
            "pkg_run", str(PROVIDERS / "package/run.py"))
        mod = importlib.util.module_from_spec(run)
        run.loader.exec_module(mod)
        out = self.pkgs / "results.jsonl"
        rc = mod.main(["--packages-dir", str(self.pkgs), "--results", str(out)])
        self.assertEqual(rc, 2)
        rows = [json.loads(l) for l in out.read_text(encoding="utf-8").splitlines()]
        self.assertEqual(len(rows), len(pkg.SCENARIOS))
        self.assertTrue(all(r["status"] == "BLOCK" for r in rows))


class SessionProviderCase(unittest.TestCase):
    def test_profile_validation_enforces_pinning_and_kvm(self):
        bad = vm.VMProfile()
        self.assertTrue(any("sha256" in e for e in bad.validate()))
        unsafe = vm.VMProfile(image_path="arch.qcow2", image_sha256="a" * 64,
                              snapshot=False, accel="tcg", display="std")
        errs = unsafe.validate()
        self.assertTrue(any("snapshot" in e for e in errs))
        self.assertTrue(any("KVM" in e for e in errs))
        self.assertTrue(any("virtio-vga-gl" in e for e in errs))
        good = vm.VMProfile(image_path="arch.qcow2", image_sha256="a" * 64)
        self.assertEqual(good.validate(), [])

    def test_qemu_command_contract(self):
        prof = vm.VMProfile(image_path="arch.qcow2", image_sha256="a" * 64)
        cmd = vm.qemu_command(prof, Path("/tmp/arch.qcow2"))
        joined = " ".join(cmd)
        self.assertIn("-enable-kvm", joined)
        self.assertIn("-snapshot", joined)
        self.assertIn("virtio-vga-gl", joined)
        self.assertIn("egl-headless", joined)
        self.assertIn("hostfwd=tcp:127.0.0.1:2222-:22", joined)
        ssh = vm.ssh_command(prof, "systemctl status vibranium")
        self.assertEqual(ssh[0], "ssh")
        self.assertIn("tester@127.0.0.1", ssh)

    def test_verify_pinned_image_digest(self):
        with tempfile.TemporaryDirectory() as td:
            img = Path(td) / "arch.qcow2"
            img.write_bytes(b"qcow2-stub")
            digest = hashlib.sha256(b"qcow2-stub").hexdigest()
            ok, _ = vm.verify_image(img, digest)
            self.assertTrue(ok)
            ok, reason = vm.verify_image(img, "0" * 64)
            self.assertFalse(ok)
            self.assertIn("mismatch", reason)

    def test_check_provider_blocks_without_kvm(self):
        with tempfile.TemporaryDirectory() as td:
            img = Path(td) / "arch.qcow2"
            img.write_bytes(b"qcow2-stub")
            prof = vm.VMProfile(image_path="arch.qcow2",
                                image_sha256=hashlib.sha256(b"qcow2-stub").hexdigest())
            orig = vm.host_capabilities
            vm.host_capabilities = lambda: {"qemu": True, "ssh": True, "kvm": False}
            try:
                ok, reason = vm.check_provider(prof, image_dir=Path(td))
            finally:
                vm.host_capabilities = orig
            self.assertFalse(ok)
            self.assertIn("provider unavailable", reason)

    def test_cli_writes_block_results(self):
        run = importlib.util.spec_from_file_location(
            "session_run", str(PROVIDERS / "session/run.py"))
        mod = importlib.util.module_from_spec(run)
        run.loader.exec_module(mod)
        with tempfile.TemporaryDirectory() as td:
            out = Path(td) / "session.jsonl"
            rc = mod.main(["--packages-dir", td, "--results", str(out)])
            self.assertEqual(rc, 2)
            rows = [json.loads(l) for l in out.read_text(encoding="utf-8").splitlines()]
            self.assertTrue(all(r["status"] == "BLOCK" for r in rows))

    def test_cli_malformed_profile_writes_block_results(self):
        # Decision 0013: a malformed profile is BLOCK gate debt with a
        # results file, never a traceback and no file.
        run = importlib.util.spec_from_file_location(
            "session_run", str(PROVIDERS / "session/run.py"))
        mod = importlib.util.module_from_spec(run)
        run.loader.exec_module(mod)
        with tempfile.TemporaryDirectory() as td:
            profile = Path(td) / "profile.json"
            profile.write_text(json.dumps({"extra": 5}), encoding="utf-8")
            out = Path(td) / "session.jsonl"
            rc = mod.main(["--packages-dir", td, "--results", str(out),
                           "--profile", str(profile)])
            self.assertEqual(rc, 2)
            rows = [json.loads(l) for l in out.read_text(encoding="utf-8").splitlines()]
            self.assertEqual(len(rows), 3)
            self.assertTrue(all(r["status"] == "BLOCK" for r in rows))


if __name__ == "__main__":
    unittest.main()
