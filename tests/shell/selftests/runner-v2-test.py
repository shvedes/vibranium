#!/usr/bin/env python3
"""Runner v2 regressions (proposal-v5 Phase 3/5):

* --reuse-only cache mode (hit reuse, miss fail closed, no cache mutation);
* --affected RANGE PR fast path over frozen plans + manifest modules;
* run/summary/result provenance fields;
* --shard / --aggregate end-to-end with generated catalogs and plans;
* VB_REPO_ROOT / VB_TEST_LIB root contract and legacy compatibility.
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                     "..", "..", ".."))
sys.path.insert(0, os.path.join(REPO, "tests/shell"))

from runner import aggregate as agg_mod  # noqa: E402
from runner import artifacts as artifacts_mod  # noqa: E402
from runner import catalog as catalog_mod  # noqa: E402
from runner import cli as cli_mod  # noqa: E402
from runner import collector as collector_mod  # noqa: E402
from runner import isolation as isolation_mod  # noqa: E402
from runner.scheduler import Scheduler  # noqa: E402

OK_SH = '#!/bin/bash\nprintf "PASS\\ts\\tok\\t\\n" >>"$SHELL_TEST_RESULTS"\n'

MAKEFILE = '''COMPONENT_ID := apps/fake
COMPONENT_EXECUTABLES := vb-fake
COMPONENT_LIBRARIES :=
all:
\t@mkdir -p $(BUILD_DIR)/bin
\t@printf '#!/bin/sh\\necho fake\\n' > $(BUILD_DIR)/bin/vb-fake
\t@chmod +x $(BUILD_DIR)/bin/vb-fake
metadata:
\t@printf 'executables=vb-fake\\n'
fingerprint:
\t@printf 'src=%s\\n' "$$(sha256sum $(CURDIR)/src.txt | cut -d' ' -f1)"
'''

GOV = '''schema = 1
maintainers = ["@maintainer"]
[owners]
"app/x" = "@maintainer"
"lib/y" = "@maintainer"
"app/z" = "@maintainer"
"bucket/docs" = "@maintainer"
"bucket/test-infrastructure" = "@maintainer"
"bucket/root-files" = "@maintainer"
'''

RETIRE = '''schema = 1
retired = []
'''

MOD_X = '''schema = 1
id = "x"
kind = "app"
root = "src/apps/x"
summary = "App x"
owner = "app/x"
uses = ["y"]
source = ["src/apps/x/src/**"]
tests = ["src/apps/x/tests"]
fixtures = []

[[target]]
id = "x/contract/t-x"
file = "src/apps/x/tests/t-x-test.sh"
level = "contract"
plane = "behavior"
adapter = "bash-contract"
'''

MOD_Y = '''schema = 1
id = "y"
kind = "lib"
root = "src/lib/y"
summary = "Lib y"
owner = "lib/y"
uses = []
source = ["src/lib/y/src/**"]
tests = ["src/lib/y/tests"]
fixtures = []

[[target]]
id = "y/contract/t-y"
file = "src/lib/y/tests/t-y-test.sh"
level = "contract"
plane = "behavior"
adapter = "bash-contract"
'''

MOD_Z = '''schema = 1
id = "z"
kind = "app"
root = "src/apps/z"
summary = "App z"
owner = "app/z"
uses = []
source = ["src/apps/z/src/**"]
tests = ["src/apps/z/tests"]
fixtures = []

[[target]]
id = "z/contract/t-z"
file = "src/apps/z/tests/t-z-test.sh"
level = "contract"
plane = "behavior"
adapter = "bash-contract"
'''


def read_jsonl(path):
    with open(path) as fh:
        return [json.loads(line) for line in fh if line.strip()]


def git(root, *args):
    return subprocess.run(
        ["git", "-C", str(root), "-c", "user.name=Test", "-c",
         "user.email=test@example.invalid", *args],
        check=True, capture_output=True, text=True).stdout.strip()


class ReuseOnlyCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="vb-reuse-only-")
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.comp = os.path.join(self.tmp, "fake")
        os.makedirs(self.comp)
        with open(os.path.join(self.comp, "Makefile"), "w") as fh:
            fh.write(MAKEFILE)
        with open(os.path.join(self.comp, "src.txt"), "w") as fh:
            fh.write("v1\n")
        self.cache = os.path.join(self.tmp, "cache")
        os.makedirs(self.cache)

    def prepare(self, mode):
        return artifacts_mod.prepare(
            self.comp, cache=self.cache, jobs=1, mode=mode,
            produces=["bin/vb-fake"])

    def test_reuse_only_hits_without_mutating_cache(self):
        built = self.prepare("reuse")
        self.assertEqual(built["status"], "built")
        before = sorted(os.listdir(self.cache))
        hit = self.prepare("reuse-only")
        self.assertEqual(hit["status"], "hit")
        self.assertEqual(hit["entry"], built["entry"])
        self.assertEqual(sorted(os.listdir(self.cache)), before)

    def test_reuse_only_miss_fails_closed_without_building(self):
        miss = self.prepare("reuse-only")
        self.assertEqual(miss["status"], "miss")
        self.assertIsNone(miss["entry"])
        self.assertIn("cache miss", miss["error"])
        self.assertEqual(os.listdir(self.cache), [])

    def test_reuse_only_rejects_invalid_entry_without_rename_or_build(self):
        built = self.prepare("reuse")
        os.chmod(os.path.join(built["entry"], "bin"), 0o700)
        os.unlink(os.path.join(built["entry"], "bin", "vb-fake"))
        before = sorted(os.listdir(self.cache))
        miss = self.prepare("reuse-only")
        self.assertEqual(miss["status"], "miss")
        self.assertIsNone(miss["entry"])
        self.assertEqual(sorted(os.listdir(self.cache)), before)

    def _synthetic_runner_repo(self):
        root = Path(self.tmp) / "repo"
        (root / "tests/shell").mkdir(parents=True)
        os.symlink(os.path.join(REPO, "tests/shell/runner"),
                   root / "tests/shell/runner")
        (root / "ok.sh").write_text(OK_SH, encoding="utf-8")
        (root / "tests/shell/expected-failures.toml").write_text("", encoding="utf-8")
        (root / "tests/shell/quarantine.toml").write_text(
            "schema = 1\nquarantine = []\n", encoding="utf-8")
        (root / "tests/shell/catalog.toml").write_text(
            '[profiles.headless]\ndescription = "h"\n'
            '[artifacts.a]\ncomponent = "fake"\nproduces = ["bin/vb-fake"]\n'
            '[[target]]\nid = "x/contract/t-x"\nfile = "ok.sh"\n'
            'description = "t-x"\ncategory = "cli"\n'
            'mechanisms = ["bash"]\ncapabilities = ["filesystem"]\n'
            'services = []\nartifacts = ["a"]\nisolation = "target"\n'
            'deadline_s = 30\nestimate_s = 1\nprofiles = ["headless"]\n'
            'module = "x"\nlevel = "contract"\nplane = "behavior"\n'
            'adapter = "bash-contract"\nowner = "app/x"\n',
            encoding="utf-8")
        return root

    def _catalog(self, root, name="a"):
        cat = catalog_mod.Catalog(path="catalog.toml", repo_root=str(root))
        cat.profiles = {"headless": {"description": ""}}
        cat.targets = {
            "x/contract/t-x": catalog_mod.Target(
                id="x/contract/t-x", file="ok.sh", description="t-x",
                category="cli", profiles=["headless"], module="x",
                level="contract", plane="behavior", adapter="bash-contract",
                owner="app/x"),
        }
        cat.artifacts = {
            name: catalog_mod.Artifact(
                name=name, component="fake", produces=["bin/vb-fake"]),
        }
        cat.targets["x/contract/t-x"].artifacts = [name]
        return cat

    def test_cli_reuse_only_prepare_artifacts_hit_and_miss(self):
        root = self._synthetic_runner_repo()
        (root / "fake").mkdir()
        (root / "fake/Makefile").write_text(MAKEFILE, encoding="utf-8")
        (root / "fake/src.txt").write_text("v1\n", encoding="utf-8")
        built = artifacts_mod.prepare(
            str(root / "fake"), cache=self.cache, jobs=1, mode="reuse",
            produces=["bin/vb-fake"])
        self.assertEqual(built["status"], "built")
        results = str(root / "results-hit")
        env = dict(os.environ, VB_REPO_ROOT=str(root),
                   VB_TEST_ARTIFACT_CACHE=self.cache)
        old = os.environ.copy()
        try:
            os.environ.update(env)
            rc = cli_mod.main([
                "--reuse-only", "--prepare-artifacts",
                "--artifact-cache", self.cache, "--results-dir", results,
                "--no-color", "--quiet"])
        finally:
            os.environ.clear()
            os.environ.update(old)
        self.assertEqual(rc, 0)
        rows = read_jsonl(os.path.join(results, "results.jsonl"))
        arts = [r for r in rows if r.get("type") == "artifact"]
        self.assertEqual(len(arts), 1)
        self.assertEqual(arts[0]["artifact_status"], "hit")
        self.assertEqual(arts[0]["status"], "built")
        self.assertEqual(rows[-1]["cache_mode"], "reuse-only")

        # Cache miss: no compilation and no target execution.
        artifacts_mod.rmtree_force(built["entry"])
        miss_results = str(root / "results-miss")
        try:
            os.environ.update(env)
            rc = cli_mod.main([
                "--cache-mode", "reuse-only", "--prepare-artifacts",
                "--artifact-cache", self.cache, "--results-dir", miss_results,
                "--no-color", "--quiet"])
        finally:
            os.environ.clear()
            os.environ.update(old)
        self.assertEqual(rc, 2)
        rows = read_jsonl(os.path.join(miss_results, "results.jsonl"))
        arts = [r for r in rows if r.get("type") == "artifact"]
        self.assertEqual(len(arts), 1)
        self.assertEqual(arts[0]["artifact_status"], "miss")
        self.assertEqual(arts[0]["status"], "failed")
        self.assertFalse([n for n in os.listdir(self.cache)
                          if n.startswith("fake-")], "reuse-only built an artifact")
        self.assertFalse([n for n in os.listdir(self.cache)
                          if n.startswith(".staging-")], "reuse-only staged a build")

    def test_scheduler_reuse_only_miss_blocks_target(self):
        root = self._synthetic_runner_repo()
        (root / "fake").mkdir()
        (root / "fake/Makefile").write_text(MAKEFILE, encoding="utf-8")
        (root / "fake/src.txt").write_text("v1\n", encoding="utf-8")
        results = str(root / "results")
        sched = Scheduler(
            self._catalog(root), ["x/contract/t-x"], profile="headless",
            results_dir=results, jobs_opt=1, cache_mode="reuse-only",
            cache_dir=self.cache, quiet=True)
        code = sched.run()
        self.assertEqual(code, 2)
        rows = {r["id"]: r for r in read_jsonl(os.path.join(results, "results.jsonl"))
                if r.get("type") == "result"}
        self.assertEqual(rows["x/contract/t-x"]["status"], "BLOCK")
        self.assertIn("cache miss", rows["x/contract/t-x"]["reason"])
        self.assertEqual(os.listdir(self.cache), [])


class SyntheticPlanRepo:
    """A git checkout with real manifests, generated catalog/plan and runnable targets."""

    def __init__(self, tmp):
        self.root = Path(tmp) / "plan-repo"
        self.root.mkdir(parents=True)
        self.write("governance.toml", GOV)
        self.write("tests/retirement.toml", RETIRE)
        (self.root / "tests/shell").mkdir(parents=True)
        (self.root / "tools").mkdir(parents=True)
        os.symlink(os.path.join(REPO, "tests/shell/runner"),
                   self.root / "tests/shell/runner")
        self.write("tests/shell/expected-failures.toml", "")
        self.write("tests/shell/quarantine.toml", "schema = 1\nquarantine = []\n")
        os.symlink(os.path.join(REPO, "tools/test-runner"),
                   self.root / "tools/test-runner")
        for mod, guid, src in (("x", MOD_X, "src/apps/x"),
                               ("y", MOD_Y, "src/lib/y"),
                               ("z", MOD_Z, "src/apps/z")):
            self.write(f"{src}/module.toml", guid)
            self.write(f"{src}/src/main.cpp", "int main() { return 0; }\n")
            tests = f"{src}/tests"
            self.write(f"{tests}/t-{mod}-test.sh", OK_SH)
        self.write("docs/guide.md", "intro\n")
        # Import the real manifest generator to obtain the canonical plan
        # and generated catalog before freezing the base commit.
        sys.path.insert(0, os.path.join(REPO, "tools/test-runner"))
        import manifest as mf  # noqa: E402
        _mods, _gov, self.plan, errors = mf.validate_repo(self.root)
        if errors:
            raise AssertionError(f"synthetic manifest errors: {errors}")
        self.plan = dict(self.plan)
        self.plan["provenance"] = dict(agg_mod.DEFAULT_PROVENANCE)
        self.plan["digest"] = agg_mod.canonical_plan_digest(self.plan)
        self.catalog_toml = mf.plan_to_catalog_toml(self.plan)
        self.write("tests/shell/catalog.toml", self.catalog_toml)
        self.write("plan.json", json.dumps(self.plan))
        git(self.root, "init", "-q")
        git(self.root, "add", "-A")
        git(self.root, "commit", "-qm", "base")
        self.base = self.head = git(self.root, "rev-parse", "HEAD")

    def write(self, rel, text):
        p = self.root / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text, encoding="utf-8")
        return p

    def commit(self, rel, text):
        self.write(rel, text)
        git(self.root, "add", "-A")
        git(self.root, "commit", "-qm", f"change {rel}")
        return git(self.root, "rev-parse", "HEAD")

    def run_cli(self, *args, results=None):
        if results is None:
            results = str(self.root / f"results-{len(list(self.root.glob('results-*')))}")
        old = os.environ.copy()
        try:
            os.environ["VB_REPO_ROOT"] = str(self.root)
            code = cli_mod.main([
                "--results-dir", results, "--no-color", "--quiet", *args])
        finally:
            os.environ.clear()
            os.environ.update(old)
        return code, results


class AffectedAndProvenanceCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="vb-v2-plan-")
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.repo = SyntheticPlanRepo(self.tmp)
        self.all_ids = {t["id"] for t in self.repo.plan["targets"]}

    def _provenance_args(self):
        p = agg_mod.DEFAULT_PROVENANCE
        return [
            "--gate-kind", p["gate_kind"], "--base-sha", p["base_sha"],
            "--head-sha", p["head_sha"], "--merge-sha", p["merge_group_sha"],
            "--source-sha", p["source_sha"], "--image-digest", p["image_digest"],
            "--bundle-digest", p["bundle_digest"],
            "--packages-digest", p["packages_digest"],
            "--manifest-digest", p["manifest_digest"],
            "--dependency-digest", p["dependency_digest"],
        ]

    def test_affected_reverse_uses_closure_and_provenance(self):
        head = self.repo.commit("src/lib/y/src/main.cpp", "int main() { return 1; }\n")
        code, results = self.repo.run_cli(
            "--plan", str(self.repo.root / "plan.json"),
            "--affected", f"{self.repo.base}..{head}",
            *self._provenance_args())
        self.assertEqual(code, 0)
        rows = read_jsonl(os.path.join(results, "results.jsonl"))
        recs = {r["id"]: r for r in rows if r.get("type") == "result"}
        # y changed; x uses y; z unaffected.
        self.assertEqual(set(recs), {"x/contract/t-x", "y/contract/t-y"})
        for tid, rec in recs.items():
            self.assertEqual(rec["module"], tid.split("/")[0])
            self.assertEqual(rec["level"], "contract")
            self.assertEqual(rec["owner"], f"app/{rec['module']}" if rec["module"] != "y"
                             else "lib/y")
            self.assertEqual(rec["plane"], "behavior")
            self.assertEqual(rec["adapter"], "bash-contract")
            self.assertEqual(rec["plan_digest"], self.repo.plan["digest"])
            self.assertEqual(rec["gate_kind"], "pr")
            p = agg_mod.DEFAULT_PROVENANCE
            self.assertEqual(rec["base_sha"], p["base_sha"])
            self.assertEqual(rec["head_sha"], p["head_sha"])
            self.assertEqual(rec["image_digest"], p["image_digest"])
            self.assertEqual(rec["bundle_digest"], p["bundle_digest"])
            self.assertEqual(rec["selection_kind"], "affected")
            self.assertTrue(rec["affected_non_gate"])
            self.assertIn("module reverse-dependency", rec["selection_reason"])
        run_rec = rows[0]
        self.assertEqual(run_rec["type"], "run")
        self.assertEqual(run_rec["plan_digest"], self.repo.plan["digest"])
        self.assertEqual(run_rec["selection_kind"], "affected")
        summary = rows[-1]
        self.assertEqual(summary["type"], "summary")
        self.assertEqual(summary["exit_code"], 0)
        self.assertEqual(summary["plan_digest"], self.repo.plan["digest"])
        self.assertEqual(summary["verdict"], "PASS")
        self.assertTrue(summary["affected_non_gate"])

    def test_affected_docs_only_is_explicit_no_tests_affected(self):
        head = self.repo.commit("docs/guide.md", "updated guide\n")
        code, results = self.repo.run_cli(
            "--plan", str(self.repo.root / "plan.json"),
            "--affected", f"{self.repo.base}..{head}",
            *self._provenance_args())
        self.assertEqual(code, 0)
        rows = read_jsonl(os.path.join(results, "results.jsonl"))
        self.assertEqual([r for r in rows if r.get("type") == "result"], [])
        self.assertEqual(rows[0]["type"], "run")
        self.assertEqual(rows[-1]["type"], "summary")
        self.assertEqual(rows[-1]["verdict"], "NO_TESTS_AFFECTED")
        self.assertIn("NO_TESTS_AFFECTED", rows[-1]["selection_reason"])
        self.assertTrue(rows[-1]["affected_non_gate"])

    def test_affected_global_change_selects_all(self):
        head = self.repo.commit("Makefile", "all:\n\t@true\n")
        code, results = self.repo.run_cli(
            "--plan", str(self.repo.root / "plan.json"),
            "--affected", f"{self.repo.base}..{head}",
            *self._provenance_args())
        self.assertEqual(code, 0)
        rows = read_jsonl(os.path.join(results, "results.jsonl"))
        recs = {r["id"] for r in rows if r.get("type") == "result"}
        self.assertEqual(recs, self.all_ids)
        summary = [r for r in rows if r.get("type") == "summary"][-1]
        self.assertTrue(summary["affected_all_required"])

    def test_affected_fail_closed_on_bad_invocation_and_empty_code_selection(self):
        head = self.repo.commit("src/apps/z/src/main.cpp", "int main() { return 2; }\n")
        plan = str(self.repo.root / "plan.json")
        cases = [
            ["--affected", f"{self.repo.base}..{head}", *self._provenance_args()],
            ["--plan", plan, "--affected", f"{self.repo.base}..{head}"],
            ["--plan", plan, "--affected", f"{self.repo.base}..{head}",
             "--gate-kind", "merge_group"],
            ["--plan", plan, "--affected", "nope..nope", *self._provenance_args()],
            ["--plan", plan, "--affected", f"{self.repo.base}..{head}",
             "--aggregate", "--result-file", plan, *self._provenance_args()],
            ["--plan", plan, "--affected", f"{self.repo.base}..{head}",
             "--shard", "1/2", *self._provenance_args()],
        ]
        for args in cases:
            code, _ = self.repo.run_cli(*args)
            self.assertEqual(code, 2, args)
        # Code change that maps to no selected target must be an infra failure.
        head_y = self.repo.commit("src/lib/y/src/main.cpp", "int main() { return 3; }\n")
        partial = agg_mod.make_plan([{
            "id": "z/contract/t-z", "module": "z", "level": "contract",
            "plane": "behavior", "adapter": "bash-contract", "owner": "app/z",
            "profiles": ["headless"],
        }])
        partial_path = self.repo.root / "partial-plan.json"
        partial_path.write_text(json.dumps(partial), encoding="utf-8")
        code, _ = self.repo.run_cli(
            "--plan", str(partial_path),
            "--affected", f"{head}..{head_y}", *self._provenance_args())
        self.assertEqual(code, 2)

    def test_shard_and_aggregate_end_to_end(self):
        plan_path = str(self.repo.root / "plan.json")
        prov = self._provenance_args()
        shard_files = []
        seen = []
        for idx in (1, 2):
            code, results = self.repo.run_cli(
                "--plan", plan_path, "--shard", f"{idx}/2", *prov)
            self.assertEqual(code, 0, f"shard {idx}")
            rows = read_jsonl(os.path.join(results, "results.jsonl"))
            recs = [r for r in rows if r.get("type") == "result"]
            ids = [r["id"] for r in recs]
            seen += ids
            for rec in recs:
                self.assertEqual(rec["shard"], f"{idx}/2")
                self.assertEqual(rec["plan_digest"], self.repo.plan["digest"])
                self.assertEqual(rec["module"], rec["id"].split("/")[0])
                self.assertEqual(rec["level"], "contract")
                self.assertEqual(rec["owner"],
                                 "lib/y" if rec["module"] == "y"
                                 else f"app/{rec['module']}")
            summary = rows[-1]
            self.assertEqual(summary["shard"], f"{idx}/2")
            self.assertEqual(summary["plan_digest"], self.repo.plan["digest"])
            rp = os.path.join(results, "results.jsonl")
            shard_files.append(rp)
        self.assertEqual(sorted(seen), sorted(self.all_ids))
        self.assertEqual(len(seen), len(set(seen)))
        agg_args = ["--aggregate", "--plan", plan_path]
        for rp in shard_files:
            agg_args += ["--result-file", rp]
        agg_args += ["--aggregate-json"]
        code, results = self.repo.run_cli(*agg_args)
        self.assertEqual(code, 0)
        agg = json.loads(subprocess.run(
            [sys.executable, "-m", "runner.cli", *agg_args],
            capture_output=True, text=True,
            env=dict(os.environ, PYTHONPATH=os.path.join(REPO, "tests/shell"),
                     VB_REPO_ROOT=str(self.repo.root))).stdout)
        self.assertEqual(agg["verdict"], "PASS")
        self.assertEqual(agg["targets_expected"], len(self.all_ids))
        self.assertEqual(agg["targets_recorded"], len(self.all_ids))
        self.assertEqual(agg["plan_digest"], self.repo.plan["digest"])
        self.assertEqual(agg["gate_kind"], "pr")
        self.assertEqual(agg["base_sha"], agg_mod.DEFAULT_PROVENANCE["base_sha"])
        self.assertEqual(agg["image_digest"], agg_mod.DEFAULT_PROVENANCE["image_digest"])

    def test_shard_validation(self):
        plan = self.repo.plan
        with self.assertRaises(ValueError):
            agg_mod.validate_shard_spec("2")
        with self.assertRaises(ValueError):
            agg_mod.validate_shard_spec("0/2")
        with self.assertRaises(ValueError):
            agg_mod.validate_shard_spec("3/2")
        self.assertEqual(agg_mod.validate_shard_coverage(plan, 2), [])
        self.assertEqual(agg_mod.validate_shard_coverage(plan, 0),
                         ["shard count must be >= 1"])
        code, _ = self.repo.run_cli(
            "--plan", str(self.repo.root / "plan.json"), "--shard", "1/2",
            *self._provenance_args())
        self.assertEqual(code, 0)
        code, _ = self.repo.run_cli("--shard", "1/2", *self._provenance_args())
        self.assertEqual(code, 2)

    def test_aggregate_rejects_mixed_provenance_and_affected_non_gate(self):
        plan_path = str(self.repo.root / "plan.json")
        prov = self._provenance_args()
        code, r1 = self.repo.run_cli("--plan", plan_path, *prov)
        self.assertEqual(code, 0)
        p1 = os.path.join(r1, "results.jsonl")
        rows = read_jsonl(p1)
        good_rows = []
        bad_rows = []
        for r in rows:
            if r.get("type") == "result" and r["id"] == "x/contract/t-x":
                r = dict(r)
                r["plan_digest"] = "0" * 64
                bad_rows.append(r)
            else:
                good_rows.append(r)
        p1 = os.path.join(r1, "good-split.jsonl")
        p2 = os.path.join(r1, "bad.jsonl")
        for path, chunk in ((p1, good_rows), (p2, bad_rows)):
            with open(path, "w") as fh:
                for r in chunk:
                    fh.write(json.dumps(r) + "\n")
        _code, summary, errs = agg_mod.aggregate(
            self.repo.plan, [Path(p1), Path(p2)])
        self.assertEqual(summary["verdict"], "INCOMPLETE")
        self.assertTrue(any("plan_digest" in e for e in errs), errs)
        # affected result cannot satisfy a full-gate aggregate
        affected_rows = []
        for r in rows:
            r = dict(r)
            if r.get("type") == "result":
                r["affected_non_gate"] = True
            affected_rows.append(r)
        p3 = os.path.join(r1, "affected.jsonl")
        with open(p3, "w") as fh:
            for r in affected_rows:
                fh.write(json.dumps(r) + "\n")
        _code, _summary, errs = agg_mod.aggregate(self.repo.plan, [Path(p3)])
        self.assertTrue(any("affected (non-gate)" in e for e in errs), errs)


class RootContractCase(unittest.TestCase):
    def test_cli_and_isolation_honor_explicit_root(self):
        old = os.environ.copy()
        try:
            os.environ["VB_REPO_ROOT"] = "/tmp/vb-explicit-root"
            self.assertEqual(cli_mod.repo_root(), "/tmp/vb-explicit-root")
            env = isolation_mod.build_env({}, "/tmp/vb-private-root",
                                          repo_root="/tmp/vb-explicit-root")
            self.assertEqual(env["QML_IMPORT_PATH"], "/tmp/vb-explicit-root/src/ui-kit")
            self.assertEqual(isolation_mod.repo_qml_import_path("/tmp/vb-explicit-root"),
                             "/tmp/vb-explicit-root/src/ui-kit")
        finally:
            os.environ.clear()
            os.environ.update(old)
        self.assertEqual(cli_mod.repo_root(), REPO)

    def test_lib_sh_uses_injected_roots(self):
        fake = "/tmp/vb-fake-checkout"
        res = subprocess.run(
            ["bash", "-c",
             f'VB_REPO_ROOT={fake} VB_TEST_LIB={fake}/tests/shell/lib '
             'source tests/shell/lib/lib.sh; '
             'printf "%s|%s|%s|%s\\n" "$VIBRANIUM_DIR" "$TESTS_DIR" '
             '"$TESTS_SHELL_DIR" "$SHELL_TEST_LIB_DIR"'],
            cwd=REPO, capture_output=True, text=True, check=True)
        self.assertEqual(res.stdout.strip(),
                         f"{fake}|{fake}/tests|{fake}/tests/shell|{fake}/tests/shell/lib")

    def test_mjs_helpers_use_vb_repo_root(self):
        fake = "/tmp/vb-fake-checkout"
        res = subprocess.run(
            ["node", "--input-type=module", "-e",
             "import { SHELL_DIR } from './tests/shell/lib/assert.mjs'; "
             "console.log(SHELL_DIR)"],
            cwd=REPO, capture_output=True, text=True,
            env=dict(os.environ, VB_REPO_ROOT=fake), check=True)
        self.assertEqual(res.stdout.strip(), f"{fake}/shell")
        res = subprocess.run(
            ["node", "--input-type=module", "-e",
             "import { loadModuleNamespace } from './tests/shell/lib/qmlloader.mjs'; "
             "try { loadModuleNamespace('Vibranium.Common.Nope') } catch (e) { console.log(e.message) }"],
            cwd=REPO, capture_output=True, text=True,
            env=dict(os.environ, VB_REPO_ROOT=fake), check=True)
        self.assertIn(f"{fake}/src/ui-kit/Vibranium/Common/Nope/qmldir", res.stdout)

    def test_scheduler_injects_roots_and_provenance_in_record(self):
        root = tempfile.mkdtemp(prefix="vb-roots-")
        self.addCleanup(shutil.rmtree, root, ignore_errors=True)
        with open(os.path.join(root, "ok.sh"), "w") as fh:
            fh.write(OK_SH + 'printf "%s|%s\\n" "$VB_REPO_ROOT" "$VB_TEST_LIB" > "$VB_TEST_ROOT/roots.txt"\n')
        cat = catalog_mod.Catalog(path="catalog.toml", repo_root=root)
        cat.profiles = {"headless": {"description": ""}}
        cat.targets = {
            "x/contract/t-x": catalog_mod.Target(
                id="x/contract/t-x", file="ok.sh", description="t-x",
                category="cli", profiles=["headless"], module="x",
                level="contract", plane="behavior", adapter="bash-contract",
                owner="app/x"),
        }
        results = os.path.join(root, "results")
        sched = Scheduler(cat, ["x/contract/t-x"], profile="headless",
                          results_dir=results, jobs_opt=1, quiet=True)
        task = sched.tasks["x/contract/t-x"]
        sched._prepare_target_job(task)
        with open(task.job_file) as fh:
            env = json.load(fh)["env"]
        self.assertEqual(env["VB_REPO_ROOT"], root)
        self.assertEqual(env["VB_TEST_LIB"], os.path.join(root, "tests/shell/lib"))
        self.assertEqual(env["QML_IMPORT_PATH"], os.path.join(root, "src", "ui-kit"))

    def test_catalog_optional_provenance_fields(self):
        root = tempfile.mkdtemp(prefix="vb-cat-prov-")
        self.addCleanup(shutil.rmtree, root, ignore_errors=True)
        os.makedirs(os.path.join(root, "tests/shell/fixtures/x"))
        with open(os.path.join(root, "tests/shell/fixtures/x/one-test.sh"), "w") as fh:
            fh.write(OK_SH)
        toml = '''[profiles.headless]
description = "h"
[[target]]
id = "x/one"
file = "tests/shell/fixtures/x/one-test.sh"
description = "one"
category = "cli"
mechanisms = ["bash"]
capabilities = ["filesystem"]
services = []
artifacts = []
isolation = "target"
deadline_s = 60
estimate_s = 1
profiles = ["headless"]
'''
        p = os.path.join(root, "tests/shell/catalog.toml")
        with open(p, "w") as fh:
            fh.write(toml)
        cat, errs = catalog_mod.load_catalog(p, root)
        self.assertEqual(errs, [])
        self.assertEqual(cat.targets["x/one"].provenance(),
                         {"module": "", "level": "", "plane": "",
                          "adapter": "", "owner": ""})
        with open(p, "w") as fh:
            fh.write(toml.replace('profiles = ["headless"]',
                                  'profiles = ["headless"]\n'
                                  'module = "x"\nlevel = "contract"\n'
                                  'plane = "behavior"\nadapter = "bash-contract"\n'
                                  'owner = "app/x"'))
        cat, errs = catalog_mod.load_catalog(p, root)
        self.assertEqual(errs, [])
        self.assertEqual(cat.targets["x/one"].provenance(),
                         {"module": "x", "level": "contract",
                          "plane": "behavior", "adapter": "bash-contract",
                          "owner": "app/x"})


def main():
    suite = unittest.defaultTestLoader.loadTestsFromModule(sys.modules[__name__])
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    out = os.environ.get("SHELL_TEST_RESULTS", "")
    ok = result.wasSuccessful() and result.testsRun > 0
    if out:
        status = "PASS" if ok else "FAIL"
        try:
            collector_mod.write_internal_counts(
                out, kind="selftest", checks=result.testsRun,
                failed=len(result.failures) + len(result.errors),
                skipped=len(result.skipped), wrapper_rows=1,
                wrapper_failed_rows=0 if ok else 1)
        except OSError:
            pass
        with open(out, "a") as fh:
            fh.write(f"{status}\tsummary\trunner v2 regressions\t{result.testsRun} cases\n")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
