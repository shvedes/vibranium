"""qml-component wrapper tests using a fake qml-adapter.sh / qml-host."""
from __future__ import annotations

import json
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from adapters.tests.helpers import AdapterCase, kv_of, run_adapter  # noqa: E402

FAKE_ADAPTER = """#!/bin/bash
# Minimal stand-in for tools/test-runner/qml-adapter.sh delegation contract.
HOST=""
FILE=""
LIST=0
EXPECT=()
while (($#)); do
  case "$1" in
    --qml-host) HOST="$2"; shift 2 ;;
    --file) FILE="$2"; shift 2 ;;
    --result-tsv) TSV="$2"; shift 2 ;;
    --expected-cases) EXPECT+=("$2"); shift 2 ;;
    --list) LIST=1; shift ;;
    *) shift ;;
  esac
done
exec "$HOST" --file "$FILE" --result-tsv "$TSV" --list="$LIST" "${EXPECT[@]}"
"""

FAKE_HOST = """#!/bin/bash
FILE=""
TSV=""
LIST=0
while (($#)); do
  case "$1" in
    --file) FILE="$2"; shift 2 ;;
    --result-tsv) TSV="$2"; shift 2 ;;
    --list=*) LIST="${1#--list=}"; shift ;;
    *) shift ;;
  esac
done
if [ "$LIST" = "1" ]; then
  printf '["comp/one","comp/two"]\\n'
  exit 0
fi
case "$(basename "$FILE")" in
  blocked.qml)
    printf 'BLOCKED\\tcomp/host\\tcompositor unavailable\\n' > "$TSV"
    printf '##DONE##\\n'
    exit 77
    ;;
  fail.qml)
    printf 'PASS\\tcomp/one\\tconstructs\\t\\nFAIL\\tcomp/two\\tproperty\\texpect 1 got 2\\n' > "$TSV"
    printf '##DONE##\\n'
    exit 1
    ;;
  no-done.qml)
    printf 'PASS\\tcomp/one\\tconstructs\\t\\n' > "$TSV"
    exit 0
    ;;
  stdout.qml)
    printf 'PASS\\tcomp/one\\tconstructs\\t\\nPASS\\tcomp/two\\tvisible\\t\\n##DONE##\\n'
    exit 0
    ;;
  *)
    printf 'PASS\\tcomp/one\\tconstructs\\t\\nPASS\\tcomp/two\\tvisible\\t\\n' > "$TSV"
    printf '##DONE##\\n'
    exit 0
    ;;
esac
"""


class QmlComponentTest(AdapterCase):
    def setUp(self):
        super().setUp()
        self.adapter = self.write("qml-adapter.sh", FAKE_ADAPTER, executable=True)
        self.host = self.write("qml-host", FAKE_HOST, executable=True)
        self.qml = self.write("tst_component.qml", "// fake component test\n")
        self.base = ["--qml-adapter", str(self.adapter), "--qml-host", str(self.host),
                     "--file", str(self.qml), "--result-tsv", str(self.tsv),
                     "--result-manifest", str(self.manifest)]

    def test_delegation_success_and_standard_rows(self):
        proc = run_adapter("qml_component.py", self.base + [
            "--target-id", "m/component/ui",
            "--expected-cases", "comp/one", "--expected-cases", "comp/two",
        ])
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(kv_of(proc.stdout)["STATUS"], "OK")
        data = self.results()
        self.assertEqual(data["cases"]["executed"], ["comp/one", "comp/two"])
        self.assertEqual(len(self.tsv_rows()), 2)
        self.assertTrue(data["host_done"])

    def test_stdout_tsv_rows_without_sidecar(self):
        qml = self.write("stdout.qml", "")
        proc = run_adapter("qml_component.py", self.base + ["--file", str(qml)])
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(len(self.tsv_rows()), 2)

    def test_host_failure_and_expected_case_mismatch(self):
        qml = self.write("fail.qml", "")
        proc = run_adapter("qml_component.py", self.base + [
            "--file", str(qml), "--expected-cases", "comp/one",
            "--expected-cases", "comp/missing",
        ])
        self.assertEqual(proc.returncode, 2)
        self.assertEqual(kv_of(proc.stdout)["STATUS"], "ERROR")
        self.assertIn("comp/missing", self.results()["cases"]["missing"])
        self.assertTrue(any(r[0] == "FAIL" for r in self.tsv_rows()))

    def test_missing_done_marker_fails_closed(self):
        qml = self.write("no-done.qml", "")
        proc = run_adapter("qml_component.py", self.base + ["--file", str(qml)])
        self.assertEqual(proc.returncode, 2)
        self.assertIn("##DONE##", self.results()["reason"])

    def test_host_block_exit_77(self):
        qml = self.write("blocked.qml", "")
        proc = run_adapter("qml_component.py", self.base + ["--file", str(qml)])
        self.assertEqual(proc.returncode, 77)
        self.assertEqual(kv_of(proc.stdout)["STATUS"], "BLOCK")

    def test_missing_host_or_adapter_fails_closed(self):
        proc = run_adapter("qml_component.py", self.base + [
            "--qml-host", str(self.root / "missing-host")])
        self.assertEqual(proc.returncode, 77)
        self.assertEqual(kv_of(proc.stdout)["STATUS"], "BLOCK")
        self.assertIn("qml-host executable not found", self.results()["reason"])
        proc = run_adapter("qml_component.py", self.base + [
            "--qml-adapter", str(self.root / "missing-adapter.sh")])
        self.assertEqual(proc.returncode, 77)
        self.assertEqual(kv_of(proc.stdout)["STATUS"], "BLOCK")

    def test_list_delegation_and_static_manifest(self):
        proc = run_adapter("qml_component.py", self.base + ["--list"])
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(json.loads(proc.stdout)["cases"], ["comp/one", "comp/two"])
        cases = self.write("cases.txt", "static/a\nstatic/b\n")
        proc = run_adapter("qml_component.py", self.base + [
            "--list", "--case-manifest", str(cases)])
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(json.loads(proc.stdout)["cases"], ["static/a", "static/b"])

    def test_default_paths_fail_closed_when_host_absent(self):
        # No qml-adapter.sh/qml-host exists yet in this checkout; the wrapper
        # must report BLOCK (infrastructure), never OK or SKIP.
        proc = run_adapter("qml_component.py", [
            "--file", str(self.qml), "--result-tsv", str(self.tsv),
            "--result-manifest", str(self.manifest),
        ])
        self.assertIn(proc.returncode, (77, 2))
        self.assertNotEqual(kv_of(proc.stdout)["STATUS"], "OK")
        self.assertNotEqual(kv_of(proc.stdout)["STATUS"], "SKIP")


if __name__ == "__main__":
    unittest.main()
