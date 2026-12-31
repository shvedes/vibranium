#!/usr/bin/env python3
"""Catalog validation, selection and expected-failure regressions."""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

REPO = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                     "..", "..", ".."))
sys.path.insert(0, os.path.join(REPO, "tests/shell"))

from runner import catalog as catalog_mod
from runner import collector as collector_mod


def real_catalog():
    cat, errors = catalog_mod.load_catalog(
        os.path.join(REPO, "tests/shell/catalog.toml"), REPO)
    return cat, errors


class CatalogCase(unittest.TestCase):
    def test_real_catalog_is_valid_and_complete(self):
        cat, errors = real_catalog()
        self.assertEqual(errors, [])
        self.assertIsNotNone(cat)
        # Compositor-dependent targets are registered but out of headless.
        for tid, t in cat.targets.items():
            if "compositor" in t.profiles:
                self.assertNotIn("headless", t.profiles, tid)
            elif not t.manual:
                self.assertIn("headless", t.profiles, tid)
        ids = set(cat.targets)
        # Manifest-generated structured ids (module/level/name).
        for must in ("qml-common/ui/component/ui-rest",
                     "qml-common/core/unit/appearance",
                     "shell-composition/contract/template-engine",
                     "app/text-editor/contract/text-editor-native",
                     "app/audio-settings/unit/audio-settings-unit"):
            self.assertIn(must, ids)
        self.assertGreaterEqual(len(ids), 265)

    def test_selection_exact_short_and_group(self):
        cat, _ = real_catalog()
        sel, errs = catalog_mod.resolve_selection(cat, ["qml-common/ui/component/ui-rest"])
        self.assertEqual((sel, errs), (["qml-common/ui/component/ui-rest"], []))
        sel, errs = catalog_mod.resolve_selection(cat, ["numberpicker"])
        self.assertEqual(sel, ["shell-feature/menu/component/numberpicker"])
        # Group prefix ending in '/' selects all targets in that group.
        sel, errs = catalog_mod.resolve_selection(cat, ["shell-feature/menu/component/"])
        self.assertTrue(sel and all(i.startswith("shell-feature/menu/component/") for i in sel))
        sel, errs = catalog_mod.resolve_selection(
            cat, ["qml-common/ui/component/ui-rest", "shell-composition/component/unitgate"])
        self.assertEqual(set(sel), {"qml-common/ui/component/ui-rest",
                                    "shell-composition/component/unitgate"})

    def test_selection_ambiguous_and_invalid_rejected(self):
        cat, _ = real_catalog()
        # context-menu exists in two layers: short name is ambiguous.
        sel, errs = catalog_mod.resolve_selection(cat, ["context-menu"])
        self.assertTrue(errs, "ambiguous short name must be an error")
        sel, errs = catalog_mod.resolve_selection(cat, ["definitely-not-a-target"])
        self.assertTrue(errs)
        sel, errs = catalog_mod.resolve_selection(cat, ["qml/ipc-"])
        # multi-match prefix without group semantics: ambiguous
        self.assertTrue(errs)

    def _synthetic_repo(self, toml_text, suite_files=()):
        root = tempfile.mkdtemp(prefix="vb-cat-test-")
        self.addCleanup(shutil.rmtree, root, ignore_errors=True)
        os.makedirs(os.path.join(root, "tests/shell/fixtures/x"))
        for rel in suite_files:
            path = os.path.join(root, rel)
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "w") as fh:
                fh.write("#!/bin/bash\n")
        with open(os.path.join(root, "tests/shell/catalog.toml"), "w") as fh:
            fh.write(toml_text)
        return root

    BASE = '''
[profiles.headless]
description = "h"
[[target]]
id = "x/one"
file = "tests/shell/fixtures/x/one-test.sh"
description = "one"
category = "static-data"
mechanisms = ["bash"]
capabilities = ["filesystem"]
services = []
artifacts = []
isolation = "target"
deadline_s = 60
estimate_s = 1
profiles = ["headless"]
'''

    def test_duplicate_and_unknown_field_and_missing_file_rejected(self):
        root = self._synthetic_repo(self.BASE + self.BASE.split("[[target]]", 1)[1].join(["[[target]]", ""]),
                                    ("tests/shell/fixtures/x/one-test.sh",))
        _cat, errors = catalog_mod.load_catalog(
            os.path.join(root, "tests/shell/catalog.toml"), root)
        self.assertTrue(any("duplicate" in e for e in errors), errors)

        root = self._synthetic_repo(self.BASE.replace('id = "x/one"', 'id = "x/one"\nbogus_field = 1'),
                                    ("tests/shell/fixtures/x/one-test.sh",))
        _cat, errors = catalog_mod.load_catalog(
            os.path.join(root, "tests/shell/catalog.toml"), root)
        self.assertTrue(any("unknown field" in e for e in errors), errors)

        root = self._synthetic_repo(self.BASE, ())
        _cat, errors = catalog_mod.load_catalog(
            os.path.join(root, "tests/shell/catalog.toml"), root)
        self.assertTrue(any("does not exist" in e for e in errors), errors)

    def test_unregistered_suite_and_cycle_rejected(self):
        root = self._synthetic_repo(self.BASE,
                                    ("tests/shell/fixtures/x/one-test.sh",
                                     "tests/shell/fixtures/x/two-test.sh"))
        _cat, errors = catalog_mod.load_catalog(
            os.path.join(root, "tests/shell/catalog.toml"), root)
        self.assertTrue(any("unregistered" in e for e in errors), errors)

        cyclic = self.BASE.replace('profiles = ["headless"]',
                                   'needs = ["x/two"]\nprofiles = ["headless"]') + '''
[[target]]
id = "x/two"
file = "tests/shell/fixtures/x/two-test.sh"
description = "two"
category = "static-data"
mechanisms = ["bash"]
capabilities = ["filesystem"]
services = []
artifacts = []
isolation = "target"
deadline_s = 60
estimate_s = 1
needs = ["x/one"]
profiles = ["headless"]
'''
        root = self._synthetic_repo(cyclic, ("tests/shell/fixtures/x/one-test.sh",
                                              "tests/shell/fixtures/x/two-test.sh"))
        _cat, errors = catalog_mod.load_catalog(
            os.path.join(root, "tests/shell/catalog.toml"), root)
        self.assertTrue(any("cycle" in e for e in errors), errors)

    def test_self_build_field_rejected_as_unknown(self):
        self.assertNotIn("self_build", catalog_mod.TARGET_FIELDS)
        cat, errors = real_catalog()
        self.assertEqual(errors, [])
        self.assertFalse(hasattr(cat.targets["app/text-editor/contract/text-editor-native"],
                                 "self_build"))
        root = self._synthetic_repo(
            self.BASE.replace('profiles = ["headless"]',
                              'self_build = true\nprofiles = ["headless"]'),
            ("tests/shell/fixtures/x/one-test.sh",))
        _cat, errors = catalog_mod.load_catalog(
            os.path.join(root, "tests/shell/catalog.toml"), root)
        self.assertTrue(any("unknown field" in e and "self_build" in e
                            for e in errors), errors)

    def test_unknown_meta_field_rejected(self):
        root = self._synthetic_repo('[meta]\ndescription = "x"\nbogus = 1\n' + self.BASE,
                                    ("tests/shell/fixtures/x/one-test.sh",))
        _cat, errors = catalog_mod.load_catalog(
            os.path.join(root, "tests/shell/catalog.toml"), root)
        self.assertTrue(any("meta" in e and "unknown field" in e
                            for e in errors), errors)
        root = self._synthetic_repo('[meta]\ndescription = "x"\n' + self.BASE,
                                    ("tests/shell/fixtures/x/one-test.sh",))
        _cat, errors = catalog_mod.load_catalog(
            os.path.join(root, "tests/shell/catalog.toml"), root)
        self.assertEqual(errors, [])

    def _artifact_repo(self, second_env_var):
        artifacts = (
            '[artifacts.one]\ncomponent = "src/apps/one-comp"\n'
            'env_var = "VB_DUP_BIN"\n'
            '[artifacts.two]\ncomponent = "src/apps/two-comp"\n'
            f'env_var = "{second_env_var}"\n')
        root = self._synthetic_repo(artifacts + self.BASE,
                                    ("tests/shell/fixtures/x/one-test.sh",))
        for comp in ("one-comp", "two-comp"):
            comp_dir = os.path.join(root, "src/apps", comp)
            os.makedirs(comp_dir, exist_ok=True)
            with open(os.path.join(comp_dir, "Makefile"), "w") as fh:
                fh.write("# synthetic\n")
        return root

    def test_duplicate_artifact_env_var_rejected(self):
        root = self._artifact_repo("VB_DUP_BIN")
        _cat, errors = catalog_mod.load_catalog(
            os.path.join(root, "tests/shell/catalog.toml"), root)
        self.assertTrue(any("duplicate" in e and "env_var" in e
                            for e in errors), errors)
        root = self._artifact_repo("VB_OTHER_BIN")
        _cat, errors = catalog_mod.load_catalog(
            os.path.join(root, "tests/shell/catalog.toml"), root)
        self.assertEqual(errors, [])
        # A target env key must not shadow a published artifact env var.
        root = self._artifact_repo("VB_OTHER_BIN")
        path = os.path.join(root, "tests/shell/catalog.toml")
        with open(path) as fh:
            text = fh.read()
        with open(path, "w") as fh:
            fh.write(text.replace('profiles = ["headless"]',
                                  'env = { VB_DUP_BIN = "/host/bin" }\n'
                                  'profiles = ["headless"]'))
        _cat, errors = catalog_mod.load_catalog(path, root)
        self.assertTrue(any("env key" in e and "VB_DUP_BIN" in e
                            for e in errors), errors)

    def test_forbidden_env_keys_rejected_and_benign_allowed(self):
        root = self._synthetic_repo(
            self.BASE.replace('profiles = ["headless"]',
                              'env = { VB_EXAMPLE_FLAG = "1" }\n'
                              'profiles = ["headless"]'),
            ("tests/shell/fixtures/x/one-test.sh",))
        _cat, errors = catalog_mod.load_catalog(
            os.path.join(root, "tests/shell/catalog.toml"), root)
        self.assertEqual(errors, [])
        for key in ("LD_PRELOAD", "LD_LIBRARY_PATH", "HOME", "PATH",
                    "WAYLAND_DISPLAY", "DISPLAY", "QT_QPA_PLATFORM",
                    "DBUS_SESSION_BUS_ADDRESS", "DBUS_FOO"):
            root = self._synthetic_repo(
                self.BASE.replace('profiles = ["headless"]',
                                  f'env = {{ {key} = "/tmp/x" }}\n'
                                  'profiles = ["headless"]'),
                ("tests/shell/fixtures/x/one-test.sh",))
            _cat, errors = catalog_mod.load_catalog(
                os.path.join(root, "tests/shell/catalog.toml"), root)
            self.assertTrue(any("env key" in e and key in e for e in errors),
                            (key, errors))

    def test_headless_needs_that_cannot_run_headless_rejected(self):
        def two_target(profiles, extra=""):
            return (
                '[[target]]\nid = "x/two"\n'
                'file = "tests/shell/fixtures/x/two-test.sh"\n'
                'description = "two"\ncategory = "static-data"\n'
                'mechanisms = ["bash"]\ncapabilities = ["filesystem"]\n'
                'services = []\nartifacts = []\nisolation = "target"\n'
                'deadline_s = 60\nestimate_s = 1\n'
                + extra
                + f'profiles = {profiles}\n')

        def repo_with(second, extra_profiles=""):
            text = self.BASE.replace("[[target]]", extra_profiles + "[[target]]", 1)
            text = text.replace('profiles = ["headless"]',
                                'needs = ["x/two"]\nprofiles = ["headless"]')
            return self._synthetic_repo(
                text + second,
                ("tests/shell/fixtures/x/one-test.sh",
                 "tests/shell/fixtures/x/two-test.sh"))

        root = repo_with(two_target('["compositor"]'),
                         '[profiles.compositor]\ndescription = "c"\n')
        _cat, errors = catalog_mod.load_catalog(
            os.path.join(root, "tests/shell/catalog.toml"), root)
        self.assertTrue(any("impossible profile dependency" in e
                            for e in errors), errors)

        root = repo_with(two_target('["benchmark"]', "manual = true\n"),
                         '[profiles.benchmark]\ndescription = "b"\n')
        _cat, errors = catalog_mod.load_catalog(
            os.path.join(root, "tests/shell/catalog.toml"), root)
        self.assertTrue(any("impossible profile dependency" in e
                            for e in errors), errors)

        root = repo_with(two_target('["headless"]'))
        _cat, errors = catalog_mod.load_catalog(
            os.path.join(root, "tests/shell/catalog.toml"), root)
        self.assertEqual(errors, [])

    def test_python_suite_discovery_requires_registration(self):
        root = self._synthetic_repo(
            self.BASE,
            ("tests/shell/fixtures/x/one-test.sh",
             "tests/shell/fixtures/x/two-test.py"))
        _cat, errors = catalog_mod.load_catalog(
            os.path.join(root, "tests/shell/catalog.toml"), root)
        self.assertTrue(any("unregistered" in e and "two-test.py" in e
                            for e in errors), errors)

        registered = self.BASE + '''
[[target]]
id = "x/two"
file = "tests/shell/fixtures/x/two-test.py"
description = "two"
category = "static-data"
mechanisms = ["python"]
capabilities = ["filesystem"]
services = []
artifacts = []
isolation = "target"
deadline_s = 60
estimate_s = 1
profiles = ["headless"]
'''
        root = self._synthetic_repo(
            registered,
            ("tests/shell/fixtures/x/one-test.sh",
             "tests/shell/fixtures/x/two-test.py"))
        _cat, errors = catalog_mod.load_catalog(
            os.path.join(root, "tests/shell/catalog.toml"), root)
        self.assertEqual(errors, [])


class XfailCase(unittest.TestCase):
    def _tsv(self, rows):
        fd, path = tempfile.mkstemp(prefix="vb-xfail-")
        with os.fdopen(fd, "w") as fh:
            for r in rows:
                fh.write("\t".join(r) + "\n")
        return path

    XF = [{"target": "qml-common/ui/component/ui-rest", "assertion": "exact label",
           "signature": "expect: 1", "reason": "r", "owner": "o",
           "expires": "2999-01-01"}]
    XF_TARGET = "qml-common/ui/component/ui-rest"

    def test_precise_xfail_only(self):
        ok_rec = {"worker_rc": 0, "cleanup_ok": True}
        path = self._tsv([("PASS", "s", "other", ""), ("FAIL", "s", "exact label", "expect: 1 got: 2")])
        status, _info = collector_mod.classify(
            supervisor_record=ok_rec, tsv_path=path, xfails=self.XF, target_id=self.XF_TARGET)
        self.assertEqual(status, "XFAIL")

    def test_same_label_different_failure_not_waived(self):
        ok_rec = {"worker_rc": 0, "cleanup_ok": True}
        path = self._tsv([("FAIL", "s", "exact label", "something else entirely")])
        status, _info = collector_mod.classify(
            supervisor_record=ok_rec, tsv_path=path, xfails=self.XF, target_id=self.XF_TARGET)
        self.assertEqual(status, "FAIL")

    def test_xpass_fails_gate(self):
        ok_rec = {"worker_rc": 0, "cleanup_ok": True}
        path = self._tsv([("PASS", "s", "exact label", "")])
        status, _info = collector_mod.classify(
            supervisor_record=ok_rec, tsv_path=path, xfails=self.XF, target_id=self.XF_TARGET)
        self.assertEqual(status, "XPASS")

    def test_empty_and_blocked_and_malformed_classification(self):
        ok_rec = {"worker_rc": 0, "cleanup_ok": True}
        empty = self._tsv([])
        status, _ = collector_mod.classify(supervisor_record=ok_rec, tsv_path=empty, target_id="x/a")
        self.assertEqual(status, "EMPTY")
        blocked = self._tsv([("BLOCKED", "s", "x/a", "no tool")])
        status, _ = collector_mod.classify(
            supervisor_record={"worker_rc": 77, "cleanup_ok": True},
            tsv_path=blocked, target_id="x/a")
        self.assertEqual(status, "BLOCK")
        bad = self._tsv([("PASS", "s", "label", ""), ("garbage line",)])
        fh = open(bad, "a"); fh.write("not a tsv row\n"); fh.close()
        status, _ = collector_mod.classify(supervisor_record=ok_rec, tsv_path=bad, target_id="x/a")
        self.assertEqual(status, "MALFORMED")

    def test_xpass_does_not_hide_a_second_failure(self):
        ok_rec = {"worker_rc": 0, "cleanup_ok": True}
        path = self._tsv([("PASS", "s", "exact label", ""),
                          ("FAIL", "s", "other label", "real failure")])
        status, info = collector_mod.classify(
            supervisor_record=ok_rec, tsv_path=path, xfails=self.XF, target_id=self.XF_TARGET)
        self.assertEqual(status, "FAIL")
        self.assertIn("other label", info["reason"])

    def test_carriage_return_in_detail_is_only_data(self):
        ok_rec = {"worker_rc": 0, "cleanup_ok": True}
        path = self._tsv([("PASS", "s", "label", "has\rcarriage")])
        status, _ = collector_mod.classify(
            supervisor_record=ok_rec, tsv_path=path, target_id="x/a")
        self.assertEqual(status, "OK")

    def test_internal_counts_sidecar_validation(self):
        # Structured sidecar accounting is fail-closed on shape:
        # missing fields, wrong/bool types, negatives, unknown kinds
        # and internally contradictory totals are all malformed.
        good = {"kind": "native", "checks": 10, "failed": 1, "skipped": 2,
                "wrapper_rows": 1, "wrapper_failed_rows": 1}
        bad_payloads = [
            {k: v for k, v in good.items() if k != "wrapper_failed_rows"},
            {**good, "checks": -1},
            {**good, "checks": "10"},
            {**good, "checks": True},
            {**good, "checks": 10.0},
            {**good, "kind": "bogus"},
            {**good, "failed": 11},
            {**good, "failed": 9, "skipped": 2},   # failed+skipped > checks
            {**good, "wrapper_failed_rows": 2},    # exceeds wrapper_rows
        ]
        for payload in bad_payloads:
            with self.subTest(payload=payload):
                tsv = self._tsv([("PASS", "s", "ok", "")])
                with open(collector_mod.internal_counts_path(tsv), "w") as fh:
                    json.dump(payload, fh)
                counts, err = collector_mod.read_internal_counts(tsv)
                self.assertIsNone(counts)
                self.assertIn("malformed internal-counts sidecar", err)
        tsv = self._tsv([("PASS", "s", "ok", "")])
        counts, err = collector_mod.read_internal_counts(tsv)
        self.assertEqual((counts, err), (None, ""))  # absent is not malformed
        collector_mod.write_internal_counts(
            tsv, kind="native", checks=10, failed=1, skipped=2,
            wrapper_rows=1, wrapper_failed_rows=1)
        counts, err = collector_mod.read_internal_counts(tsv)
        self.assertEqual(err, "")
        self.assertEqual(counts["checks"], 10)

    def test_aggregate_precedence(self):
        self.assertEqual(collector_mod.aggregate_exit([{"status": "FAIL"}], 0), 1)
        self.assertEqual(collector_mod.aggregate_exit([{"status": "FAIL"}, {"status": "TIMEOUT"}], 0), 2)
        self.assertEqual(collector_mod.aggregate_exit([{"status": "FAIL"}], 2), 130)
        self.assertEqual(collector_mod.aggregate_exit([{"status": "OK"}, {"status": "SKIP"}], 0), 0)
        self.assertEqual(collector_mod.aggregate_exit([{"status": "BLOCK"}], 0), 2)


class ResultSemanticsCase(unittest.TestCase):
    def _tsv(self, rows):
        fd, path = tempfile.mkstemp(prefix="vb-sem-")
        with os.fdopen(fd, "w") as fh:
            for row in rows:
                fh.write("\t".join(row) + "\n")
        return path

    def test_missing_supervisor_and_signal_death_are_infrastructure(self):
        path = self._tsv([("PASS", "s", "ok", "")])
        status, _ = collector_mod.classify(
            supervisor_record=None, tsv_path=path, target_id="x/a")
        self.assertEqual(status, "CRASH")
        status, _ = collector_mod.classify(
            supervisor_record={"worker_rc": -11, "cleanup_ok": True},
            tsv_path=path, target_id="x/a")
        self.assertEqual(status, "CRASH")

    def test_expired_and_bad_signature_xfails_rejected(self):
        cat, errors = real_catalog()
        self.assertEqual(errors, [])
        for body in (
            '''[[xfail]]
target="qml-common/ui/component/ui-rest"
assertion="a"
signature="x"
reason="r"
owner="o"
expires=2000-01-01
''',
            '''[[xfail]]
target="qml-common/ui/component/ui-rest"
assertion="a"
signature="["
reason="r"
owner="o"
expires=2999-01-01
''',
        ):
            fd, path = tempfile.mkstemp(prefix="vb-xfail-", suffix=".toml")
            with os.fdopen(fd, "w") as fh:
                fh.write(body)
            self.addCleanup(os.unlink, path)
            entries, errs = catalog_mod.load_expected_failures(path, cat)
            self.assertTrue(errs, body)


class QuarantineCase(unittest.TestCase):
    def setUp(self):
        self.cat, errors = real_catalog()
        self.assertEqual(errors, [])
        self.target = "qml-common/ui/component/ui-rest"
        self.adapter = self.cat.targets[self.target].adapter
        self.assertTrue(self.adapter)
        self.today = "2026-01-10"

    def _entry(self, **overrides):
        entry = {
            "target": self.target,
            "owner": "@maintainer",
            "issue": "https://github.com/shvedes/vibranium/issues/1",
            "evidence": "run 123 job 456 failure log",
            "created": "2026-01-01",
            "expires": "2026-01-10",
            "platform": catalog_mod.platform_key(),
            "adapter": self.adapter,
            "image": "sha256:" + "a" * 64,
        }
        entry.update(overrides)
        return entry

    def _load(self, entries=None, text=None):
        if text is None:
            body = "schema = 1\n"
            if entries is not None:
                body += "\n".join(
                    "[[quarantine]]\n" + "\n".join(
                        f"{k} = {json.dumps(v)}" for k, v in e.items())
                    for e in entries)
                body += "\n"
            text = body
        fd, path = tempfile.mkstemp(prefix="vb-quarantine-", suffix=".toml")
        with os.fdopen(fd, "w") as fh:
            fh.write(text)
        self.addCleanup(os.unlink, path)
        return catalog_mod.load_quarantine(path, self.cat, today=self.today)

    def test_valid_registry_and_environment_match(self):
        e = self._entry()
        entries, errors = self._load([e])
        self.assertEqual(errors, [])
        self.assertEqual(len(entries), 1)
        self.assertIsNotNone(catalog_mod.find_quarantine(
            entries, self.target, self.adapter, e["image"], e["platform"]))
        self.assertIsNone(catalog_mod.find_quarantine(
            entries, self.target, self.adapter, "sha256:" + "b" * 64, e["platform"]))
        self.assertIsNone(catalog_mod.find_quarantine(
            entries, self.target, "other-adapter", e["image"], e["platform"]))

    def test_missing_and_invalid_entries_rejected(self):
        self.assertTrue(self._load([])[1] == [] )
        for overrides in (
            {"target": "missing/target/x"},
            {"issue": "not-a-url"},
            {"evidence": ""},
            {"expires": "2026-01-05"},
            {"expires": "2026-01-09", "created": "2026-01-10"},
            {"expires": "2026-02-15", "approved_by": "@maintainer"},
            {"expires": "2026-01-20"},  # >14 days without approval
            {"adapter": "bogus-adapter"},
        ):
            _entries, errors = self._load([self._entry(**overrides)])
            self.assertTrue(errors, overrides)
        body = ("schema = 1\n[[quarantine]]\n"
                + "\n".join(f"{k} = {json.dumps(v)}" for k, v in self._entry().items())
                + "\n")
        # >14 days is allowed with a recorded approval/self-review.
        ok = self._entry(expires="2026-01-20", approved_by="@maintainer")
        _entries, errors = self._load([ok])
        self.assertEqual(errors, [])
        # duplicate target/environment pairs are rejected, but distinct
        # environments may quarantine the same target separately.
        _entries, errors = self._load([self._entry(), self._entry()])
        self.assertTrue(any("duplicate" in e for e in errors))
        other_env = self._entry(platform="linux-aarch64")
        _entries, errors = self._load([self._entry(), other_env])
        self.assertEqual(errors, [])
        # future-dated entries and timestamp values are rejected
        _entries, errors = self._load([self._entry(
            created="2026-01-20", expires="2026-01-25")])
        self.assertTrue(any("future" in e for e in errors))
        _entries, errors = self._load([self._entry(created="2026-01-01T00:00:00Z")])
        self.assertTrue(any("timestamp" in e for e in errors))
        # expired entries fail before execution
        _entries, errors = self._load([self._entry(created="2025-12-01",
                                                  expires="2025-12-10")])
        self.assertTrue(any("expired" in e for e in errors))
        # missing file is fail-closed
        entries, errors = catalog_mod.load_quarantine(
            "/nonexistent/quarantine.toml", self.cat, today=self.today)
        self.assertTrue(errors)
        _ = body

    def test_quarantine_status_mapping(self):
        entry = self._entry()
        self.assertEqual(
            collector_mod.apply_quarantine("OK", "", entry)[0], "QUARANTINED_PASS")
        status, reason = collector_mod.apply_quarantine("FAIL", "boom", entry)
        self.assertEqual(status, "QUARANTINED_FAIL")
        self.assertIn("FAIL: boom", reason)
        self.assertIn("issue=", reason)
        self.assertEqual(
            collector_mod.apply_quarantine("BLOCK", "no provider", entry),
            ("BLOCK", "no provider"))
        self.assertEqual(collector_mod.aggregate_exit(
            [{"status": "QUARANTINED_FAIL"}], 0), 0)
        self.assertEqual(collector_mod.aggregate_exit(
            [{"status": "QUARANTINED_PASS"}], 0), 0)


class NativeWrapperCase(unittest.TestCase):
    def _run(self, body):
        tmp = tempfile.mkdtemp(prefix="vb-wrapper-test-")
        self.addCleanup(shutil.rmtree, tmp, ignore_errors=True)
        binary = os.path.join(tmp, "fake-unit")
        with open(binary, "w") as fh:
            fh.write(body)
        os.chmod(binary, 0o755)
        tsv = os.path.join(tmp, "results.tsv")
        env = dict(os.environ, FAKE_UNIT_BIN=binary, SHELL_TEST_RESULTS=tsv)
        proc = subprocess.run(
            [sys.executable, os.path.join(REPO, "tests/shell/wrappers/native-unit.py"),
             "--bin-env", "FAKE_UNIT_BIN"], env=env, capture_output=True, text=True)
        rows = open(tsv).read() if os.path.isfile(tsv) else ""
        return proc, rows

    def test_binary_without_a_positive_check_summary_fails(self):
        proc, rows = self._run("#!/bin/sh\nexit 0\n")
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("FAIL\t", rows)

    def test_zero_checks_fails(self):
        proc, rows = self._run("#!/bin/sh\nprintf '0 checks, 0 failed\\n'\n")
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("FAIL\t", rows)

    def test_positive_check_summary_passes(self):
        proc, rows = self._run("#!/bin/sh\nprintf '3 checks, 0 failed\\n'\n")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("PASS\t", rows)
        self.assertIn("3 checks", rows)


def main():
    loader = unittest.defaultTestLoader
    suite = unittest.TestSuite()
    suite.addTests(loader.loadTestsFromTestCase(CatalogCase))
    suite.addTests(loader.loadTestsFromTestCase(XfailCase))
    suite.addTests(loader.loadTestsFromTestCase(ResultSemanticsCase))
    suite.addTests(loader.loadTestsFromTestCase(NativeWrapperCase))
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
            fh.write(f"{status}\tsummary\tcatalog/selection/xfail regressions\t"
                     f"{result.testsRun} cases\n")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
