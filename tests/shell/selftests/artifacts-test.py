#!/usr/bin/env python3
"""Native artifact manager regressions with a synthetic component.

The synthetic Makefile implements the production component contract
(metadata/fingerprint/BUILD_DIR) so these tests exercise the real
identity/publication path without compiling the tree.
"""
import json
import os
import stat
import subprocess
import sys
import tempfile
import shutil
import threading
import time
import unittest

REPO = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                     "..", "..", ".."))
sys.path.insert(0, os.path.join(REPO, "tests/shell"))

from runner import artifacts as artifacts_mod

MAKEFILE = '''
COMPONENT_ID := apps/fake
COMPONENT_EXECUTABLES := vb-fake
COMPONENT_LIBRARIES :=
all:
\t@mkdir -p $(BUILD_DIR)/bin
\t@if [ "$(FAILBUILD)" = "1" ]; then echo boom >&2; exit 1; fi
	@if [ "$(EMPTYBUILD)" != "1" ]; then printf '#!/bin/sh\\necho fake\\n' > $(BUILD_DIR)/bin/vb-fake; chmod +x $(BUILD_DIR)/bin/vb-fake; fi
	@if [ "$(UNITBUILD)" = "nonexec" ]; then mkdir -p $(BUILD_DIR)/tests; printf 'x\\n' > $(BUILD_DIR)/tests/vb-fake-unit; chmod 644 $(BUILD_DIR)/tests/vb-fake-unit; elif [ "$(UNITBUILD)" != "missing" ]; then mkdir -p $(BUILD_DIR)/tests; printf '#!/bin/sh\\necho unit\\n' > $(BUILD_DIR)/tests/vb-fake-unit; chmod +x $(BUILD_DIR)/tests/vb-fake-unit; fi
	@if [ -n "$(SENTINEL)" ]; then ln -s "$(SENTINEL)" $(BUILD_DIR)/bin/link-file; fi
	@if [ -n "$(SENTINEL)" ]; then ln "$(SENTINEL)" $(BUILD_DIR)/bin/hard-file; fi
metadata:
\t@printf 'id=%s\\n' '$(COMPONENT_ID)'
\t@printf 'executables=%s\\n' '$(COMPONENT_EXECUTABLES)'
\t@printf 'libraries=%s\\n' '$(COMPONENT_LIBRARIES)'
fingerprint:
\t@printf 'id=%s\\n' '$(COMPONENT_ID)'
\t@printf 'source=%s\\n' "$$(sha256sum $(CURDIR)/src.txt | cut -d' ' -f1)"
\t@printf 'flags=%s\\n' "$(FAILBUILD)$(EMPTYBUILD)$(UNITBUILD)"
'''

PRODUCES = ["bin/vb-fake"]


class ArtifactCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="vb-art-test-")
        self.component = os.path.join(self.tmp, "fake")
        os.makedirs(self.component)
        with open(os.path.join(self.component, "Makefile"), "w") as fh:
            fh.write(MAKEFILE)
        with open(os.path.join(self.component, "src.txt"), "w") as fh:
            fh.write("v1\n")
        self.cache = os.path.join(self.tmp, "cache")
        os.makedirs(self.cache)

    def tearDown(self):
        # Published fake entries are read-only; make the tree writable
        # before deleting or empty shells leak per run. Never chmod
        # through a symlink or a hard link: both would mutate the
        # (possibly outside) file they name.
        for root, dirs, files in os.walk(self.tmp):
            dirs[:] = [d for d in dirs
                       if not os.path.islink(os.path.join(root, d))]
            if not os.path.islink(root):
                try:
                    os.chmod(root, 0o700)
                except OSError:
                    pass
            for name in files:
                fpath = os.path.join(root, name)
                try:
                    st = os.lstat(fpath)
                except OSError:
                    continue
                if stat.S_ISLNK(st.st_mode) or st.st_nlink > 1:
                    continue
                try:
                    os.chmod(fpath, 0o600)
                except OSError:
                    pass
        shutil.rmtree(self.tmp, ignore_errors=True)

    def prepare(self, **kw):
        kw.setdefault("produces", PRODUCES)
        return artifacts_mod.prepare(self.component, cache=self.cache, jobs=1, **kw)

    def test_cold_build_then_warm_hit(self):
        first = self.prepare()
        self.assertEqual(first["status"], "built", first)
        self.assertTrue(os.path.isfile(os.path.join(first["entry"], "bin/vb-fake")))
        second = self.prepare()
        self.assertEqual(second["status"], "hit")
        self.assertEqual(second["entry"], first["entry"])

    def test_source_change_invalidates(self):
        first = self.prepare()
        with open(os.path.join(self.component, "src.txt"), "a") as fh:
            fh.write("v2\n")
        second = self.prepare()
        self.assertEqual(second["status"], "built")
        self.assertNotEqual(second["entry"], first["entry"])

    def test_make_var_variant_is_distinct(self):
        a = self.prepare(make_vars={"FAILBUILD": "0"})
        b = self.prepare(make_vars={"FAILBUILD": "0", "EXTRA": "x"})
        self.assertNotEqual(a["entry"], b["entry"])

    def test_failed_build_propagates_and_publishes_nothing(self):
        res = self.prepare(make_vars={"FAILBUILD": "1"})
        self.assertEqual(res["status"], "failed")
        self.assertIsNone(res["entry"])
        self.assertIn("boom", res["error"])

    def test_invalid_output_rejected(self):
        res = self.prepare(make_vars={"EMPTYBUILD": "1"})
        self.assertEqual(res["status"], "invalid")
        self.assertIsNone(res["entry"])

    def test_nonexecutable_unit_output_rejected(self):
        both = ["bin/vb-fake", "tests/vb-fake-unit"]
        bad = self.prepare(produces=both, make_vars={"UNITBUILD": "nonexec"})
        self.assertEqual(bad["status"], "invalid", bad)
        self.assertIsNone(bad["entry"])
        missing = self.prepare(produces=both, make_vars={"UNITBUILD": "missing"})
        self.assertEqual(missing["status"], "invalid", missing)
        self.assertIsNone(missing["entry"])
        ok = self.prepare(produces=both, make_vars={"UNITBUILD": "exec"})
        self.assertEqual(ok["status"], "built", ok)
        self.assertTrue(os.access(
            os.path.join(ok["entry"], "tests/vb-fake-unit"), os.X_OK))

    def test_cold_mode_never_reuses(self):
        warm = self.prepare()
        cold = self.prepare(mode="cold")
        self.assertEqual(cold["status"], "built-private")
        self.assertNotEqual(cold["entry"], warm["entry"])

    def test_concurrent_prepare_builds_once(self):
        results = []

        def go():
            results.append(self.prepare())

        threads = [threading.Thread(target=go) for _ in range(3)]
        for t in threads:
            t.start()
        for t in threads:
            t.join(timeout=60)
        self.assertEqual(len(results), 3)
        entries = {r["entry"] for r in results}
        self.assertEqual(len(entries), 1, results)
        built = [r for r in results if r["status"] in ("built", "hit-locked", "hit")]
        self.assertTrue(built)

    def test_prune_respects_lease_then_collects(self):
        res = self.prepare()
        lease = artifacts_mod.lease_key(self.cache, "run-test", res["key"])
        removed = artifacts_mod.prune(self.cache, "fake", keep=0)
        self.assertEqual(removed, [])
        self.assertTrue(os.path.isdir(res["entry"]))
        artifacts_mod.release_lease(lease)
        removed = artifacts_mod.prune(self.cache, "fake", keep=0)
        self.assertIn(os.path.basename(res["entry"]), removed)
        self.assertFalse(os.path.exists(res["entry"]))

    def test_prune_ignores_lease_with_unknown_start(self):
        # A lease recorded with start=None must not pin forever:
        # proc_starttime(dead pid) is also None, so plain equality
        # would treat a dead owner as live.
        res = self.prepare()
        leases = os.path.join(self.cache, ".leases")
        os.makedirs(leases, exist_ok=True)
        with open(os.path.join(leases, f"run-dead-{res['key']}.lease"), "w") as fh:
            json.dump({"pid": os.getpid(), "start": None, "key": res["key"]}, fh)
        removed = artifacts_mod.prune(self.cache, "fake", keep=0)
        self.assertIn(os.path.basename(res["entry"]), removed)
        self.assertFalse(os.path.exists(res["entry"]))

    def test_published_entry_is_not_writable(self):
        res = self.prepare()
        mode = os.stat(os.path.join(res["entry"], "bin", "vb-fake")).st_mode
        self.assertFalse(mode & 0o222, "published artifact must be read-only")

    def test_abandoned_staging_is_collected_but_live_staging_is_kept(self):
        old = os.path.join(self.cache, ".staging-fake-old-1-1")
        fresh = os.path.join(self.cache, ".staging-fake-live-2-2")
        for path in (old, fresh):
            os.makedirs(path)
            with open(os.path.join(path, "partial"), "w") as fh:
                fh.write("x")
        three_hours_ago = time.time() - 3 * 3600
        os.utime(old, (three_hours_ago, three_hours_ago))
        removed = artifacts_mod.clean_stale_staging(self.cache, "fake")
        self.assertIn(os.path.basename(old), removed)
        self.assertFalse(os.path.exists(old))
        self.assertTrue(os.path.isdir(fresh))
        sentinel = os.path.join(self.tmp, "outside.txt")
        with open(sentinel, "w") as fh:
            fh.write("outside\n")
        os.chmod(sentinel, 0o640)
        res = self.prepare(make_vars={"SENTINEL": sentinel})
        self.assertEqual(res["status"], "built", res)
        self.assertTrue(os.path.islink(os.path.join(res["entry"], "bin", "link-file")))
        self.assertEqual(stat.S_IMODE(os.stat(sentinel).st_mode), 0o640,
                         "publishing an artifact chmodded a symlink target")
        with open(sentinel) as fh:
            self.assertEqual(fh.read(), "outside\n")


FP_MAKEFILE = '''
COMPONENT_ID := apps/fake-fp
COMPONENT_EXECUTABLES := vb-fake
COMPONENT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
@NATIVE_LINE@
CXX ?= clang++
@AR_LINE@
MOC := @MOC@
READELF ?= readelf
COMPONENT_SOURCE_PATHS := .
CPPFLAGS += -I$(COMPONENT_DIR)/include
LDLIBS += -lm
include @INCLUDE@
'''

FP_ENV_KEYS = {"AR", "MOC", "READELF", "LDLIBS", "CPPFLAGS", "CXXFLAGS",
               "LDFLAGS", "CC", "CXX", "PKG_CONFIG"}


class ComponentFingerprintCase(unittest.TestCase):
    """Production component.mk fingerprint channels (LDLIBS/tools/-I/symlinks)."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="vb-fp-test-")
        self.tools = os.path.join(self.tmp, "tools")
        os.makedirs(self.tools)
        self.fake_ar = os.path.join(self.tools, "fake-ar")
        self.fake_moc = os.path.join(self.tools, "fake-moc")
        self._write_tool(self.fake_ar, "fake-ar 1")
        self._write_tool(self.fake_moc, "fake-moc 1")
        self.comp = self._build_component(
            os.path.join(self.tmp, "fake"),
            ar_line=f"AR := {self.fake_ar}",
            moc=self.fake_moc,
            native_line=f"NATIVE_ROOT := {os.path.join(REPO, 'src')}",
            include=os.path.join(REPO, "src/build/component.mk"))

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def _write_tool(self, path, version):
        with open(path, "w") as fh:
            fh.write(f"#!/bin/sh\necho '{version}'\n")
        os.chmod(path, 0o755)

    def _build_component(self, comp, *, ar_line, moc, native_line, include):
        os.makedirs(os.path.join(comp, "include"))
        with open(os.path.join(comp, "Makefile"), "w") as fh:
            fh.write(FP_MAKEFILE.replace("@NATIVE_LINE@", native_line)
                     .replace("@AR_LINE@", ar_line)
                     .replace("@MOC@", moc)
                     .replace("@INCLUDE@", include))
        with open(os.path.join(comp, "src.txt"), "w") as fh:
            fh.write("v1\n")
        with open(os.path.join(comp, "include", "local.h"), "w") as fh:
            fh.write("/* local */\n")
        return comp

    def fingerprint(self, comp, args=(), env_extra=None):
        env = {k: v for k, v in os.environ.items() if k not in FP_ENV_KEYS}
        env.update(env_extra or {})
        res = subprocess.run(
            ["make", "-s", "-C", comp, "fingerprint", *args],
            capture_output=True, text=True, env=env)
        self.assertEqual(res.returncode, 0, res.stderr)
        return res.stdout

    def test_ldlibs_cmdline_and_env_change_fingerprint(self):
        base = self.fingerprint(self.comp)
        self.assertNotEqual(base, self.fingerprint(self.comp, ("LDLIBS=-lother",)))
        self.assertNotEqual(base, self.fingerprint(
            self.comp, env_extra={"LDLIBS": "-lenv"}))

    def test_ar_and_readelf_tool_change_fingerprint(self):
        base = self.fingerprint(self.comp)
        self.assertNotEqual(base, self.fingerprint(self.comp, ("AR=/bin/false",)))
        self.assertNotEqual(base, self.fingerprint(
            self.comp, ("READELF=/bin/false",)))
        self._write_tool(self.fake_ar, "fake-ar 2")
        self.assertNotEqual(base, self.fingerprint(self.comp))

    def test_moc_cmdline_change_fingerprint(self):
        base = self.fingerprint(self.comp)
        self.assertNotEqual(base, self.fingerprint(self.comp, ("MOC=/bin/false",)))

    def test_symlinked_source_content_change_fingerprint(self):
        base = self.fingerprint(self.comp)
        target = os.path.join(self.tmp, "link-target.txt")
        with open(target, "w") as fh:
            fh.write("link v1\n")
        os.symlink(target, os.path.join(self.comp, "linked.txt"))
        v1 = self.fingerprint(self.comp)
        self.assertNotEqual(base, v1)
        with open(target, "w") as fh:
            fh.write("link v2\n")
        self.assertNotEqual(v1, self.fingerprint(self.comp))

    def test_external_include_path_and_header_change_fingerprint(self):
        ext = os.path.join(self.tmp, "extinc")
        ext2 = os.path.join(self.tmp, "extinc2")
        for d in (ext, ext2):
            os.makedirs(d)
            with open(os.path.join(d, "ext.h"), "w") as fh:
                fh.write("/* v1 */\n")
        base = self.fingerprint(self.comp)
        v1 = self.fingerprint(self.comp, env_extra={"CPPFLAGS": f"-I{ext}"})
        self.assertNotEqual(base, v1)
        with open(os.path.join(ext, "ext.h"), "w") as fh:
            fh.write("/* v2 */\n")
        self.assertNotEqual(v1, self.fingerprint(
            self.comp, env_extra={"CPPFLAGS": f"-I{ext}"}))
        self.assertNotEqual(v1, self.fingerprint(
            self.comp, env_extra={"CPPFLAGS": f"-isystem {ext2}"}))

    def test_cross_checkout_fingerprint_identical(self):
        ext = os.path.join(self.tmp, "shared-extinc")
        os.makedirs(ext)
        with open(os.path.join(ext, "ext.h"), "w") as fh:
            fh.write("/* shared */\n")

        def tree(base):
            src_root = os.path.join(base, "src")
            os.makedirs(os.path.join(src_root, "build"))
            shutil.copy(os.path.join(REPO, "src/build/component.mk"),
                        os.path.join(src_root, "build/component.mk"))
            comp = self._build_component(
                os.path.join(src_root, "apps", "fake"),
                ar_line="AR ?= ar",
                moc=self.fake_moc,
                native_line="",
                include="../../build/component.mk")
            with open(os.path.join(comp, "target.txt"), "w") as fh:
                fh.write("linked\n")
            os.symlink("target.txt", os.path.join(comp, "linked.txt"))
            return comp

        env = {"CPPFLAGS": f"-I{ext}"}
        a = self.fingerprint(tree(os.path.join(self.tmp, "copy-a")), env_extra=env)
        b = self.fingerprint(tree(os.path.join(self.tmp, "copy-b")), env_extra=env)
        self.assertEqual(a, b)


class CmakeFingerprintCase(unittest.TestCase):
    """CMake artifact identity covers the staged shared trees and toolchain."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="vb-cmake-fp-")
        self.repo = os.path.join(self.tmp, "repo")
        self.component = os.path.join(self.repo, "src", "apps", "fake")
        for base in (self.component, os.path.join(self.repo, "src", "lib"),
                     os.path.join(self.repo, "src", "ui-kit", "Vibranium", "Common"),
                     os.path.join(self.repo, "shell", "assets", "icons")):
            os.makedirs(base, exist_ok=True)
        self.write("src/apps/fake/CMakeLists.txt", "project(fake)\n")
        self.write("src/apps/fake/main.cpp", "int main() { return 0; }\n")
        self.write("src/lib/shared.cpp", "int shared() { return 1; }\n")
        self.write("src/ui-kit/Vibranium/Common/Core/x.js", "// qml v1\n")
        self.write("shell/assets/icons/a.svg", "<svg/>\n")

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def write(self, rel, text):
        path = os.path.join(self.repo, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as fh:
            fh.write(text)

    def digest(self):
        return artifacts_mod._cmake_fingerprint(self.component, [])[0]

    def test_shared_qml_icon_and_lib_changes_invalidate(self):
        base = self.digest()
        for rel, text in (("src/ui-kit/Vibranium/Common/Core/x.js", "// qml v2\n"),
                          ("shell/assets/icons/a.svg", "<svg id='v2'/>\n"),
                          ("src/lib/shared.cpp", "int shared() { return 2; }\n")):
            self.write(rel, text)
            changed = self.digest()
            self.assertNotEqual(base, changed, rel)
            base = changed

    def test_compiler_and_qt_version_change_invalidate(self):
        tool = os.path.join(self.tmp, "fake-cxx")
        version = os.path.join(self.tmp, "version")
        with open(version, "w") as fh:
            fh.write("v1\n")
        with open(tool, "w") as fh:
            fh.write("#!/bin/sh\n"
                     "if [ \"$1\" = --version ]; then cat \"" + version + "\"; exit 0; fi\n"
                     "echo x86_64-fake\n")
        os.chmod(tool, 0o755)
        pkg = os.path.join(self.tmp, "fake-pkg")
        with open(pkg, "w") as fh:
            fh.write("#!/bin/sh\necho 6.12.1\n")
        os.chmod(pkg, 0o755)
        saved = {k: os.environ.get(k) for k in ("CXX", "PKG_CONFIG")}
        try:
            os.environ["CXX"] = tool
            os.environ["PKG_CONFIG"] = pkg
            base = self.digest()
            with open(version, "w") as fh:
                fh.write("v2\n")
            self.assertNotEqual(base, self.digest())
            base = self.digest()
            with open(pkg, "w") as fh:
                fh.write("#!/bin/sh\necho 6.13.0\n")
            self.assertNotEqual(base, self.digest())
        finally:
            for key, value in saved.items():
                if value is None:
                    os.environ.pop(key, None)
                else:
                    os.environ[key] = value


def main():
    suite = unittest.defaultTestLoader.loadTestsFromTestCase(ArtifactCase)
    suite.addTests(unittest.defaultTestLoader.loadTestsFromTestCase(
        ComponentFingerprintCase))
    suite.addTests(unittest.defaultTestLoader.loadTestsFromTestCase(
        CmakeFingerprintCase))
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    out = os.environ.get("SHELL_TEST_RESULTS", "")
    # Fail closed on a zero-case run: success with no cases
    # executed demonstrates nothing.
    ok = result.wasSuccessful() and result.testsRun > 0
    if out:
        status = "PASS" if ok else "FAIL"
        try:
            from runner.collector import write_internal_counts
            write_internal_counts(
                out, kind="selftest", checks=result.testsRun,
                failed=len(result.failures) + len(result.errors),
                skipped=len(result.skipped), wrapper_rows=1,
                wrapper_failed_rows=0 if ok else 1)
        except OSError:
            pass
        with open(out, "a") as fh:
            fh.write(f"{status}\tsummary\tartifact manager regressions\t{result.testsRun} cases\n")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
