"""Tests for bash-contract, python-contract and native-unit adapter wrappers."""
from __future__ import annotations

import json
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from adapters.tests.helpers import AdapterCase, kv_of, run_adapter  # noqa: E402

HARNESS_SH = ("t_section() { T_SECTION=\"$1\"; }\n"
              "t_ok() { printf 'PASS\\t%s\\t%s\\t\\n' \"$T_SECTION\" \"$1\" >>\"$SHELL_TEST_RESULTS\"; }\n"
              "t_no() { printf 'FAIL\\t%s\\t%s\\t%s\\n' \"$T_SECTION\" \"$1\" \"$2\" >>\"$SHELL_TEST_RESULTS\"; }\n"
              "t_block() { printf 'BLOCKED\\t\\t%s\\t%s\\n' \"$1\" \"$2\" >>\"$SHELL_TEST_RESULTS\"; exit 77; }\n")


class ContractSuiteTest(AdapterCase):
    def test_bash_contract_pass_and_expected_cases(self):
        suite = self.write("sample-test.sh", HARNESS_SH + """
t_section "parse"
t_ok "empty input"
t_ok "valid input"
""", executable=True)
        proc = run_adapter("bash_contract.py", [
            "--target-id", "m/contract/parse", "--file", str(suite),
            "--result-tsv", str(self.tsv), "--result-manifest", str(self.manifest),
            "--expected-cases", "parse",
        ])
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(kv_of(proc.stdout)["STATUS"], "OK")
        self.assertEqual(len(self.tsv_rows()), 2)
        self.assertEqual(self.results()["cases"]["executed"], ["parse"])

    def test_bash_contract_failure_and_expected_case_mismatch(self):
        suite = self.write("fail-test.sh", HARNESS_SH + """
t_section "parse"
t_no "bad input" "expected 1 got 2"
""", executable=True)
        proc = run_adapter("bash_contract.py", [
            "--file", str(suite), "--result-tsv", str(self.tsv),
            "--result-manifest", str(self.manifest),
            "--expected-cases", "parse", "--expected-cases", "parse/extra",
        ])
        self.assertEqual(proc.returncode, 2)
        self.assertEqual(kv_of(proc.stdout)["STATUS"], "ERROR")
        self.assertIn("parse/extra", self.results()["cases"]["missing"])
        # The child's FAIL row is still preserved in TSV.
        self.assertEqual(self.tsv_rows()[0][0], "FAIL")

    def test_bash_contract_block_exit_77(self):
        suite = self.write("block-test.sh", HARNESS_SH + """
t_block "engine" "missing fixture support"
""", executable=True)
        proc = run_adapter("bash_contract.py", [
            "--file", str(suite), "--result-tsv", str(self.tsv),
            "--result-manifest", str(self.manifest),
        ])
        self.assertEqual(proc.returncode, 77)
        self.assertEqual(kv_of(proc.stdout)["STATUS"], "BLOCK")
        self.assertEqual(self.tsv_rows()[0][0], "BLOCKED")

    def test_bash_contract_forwards_internal_sidecar(self):
        # A suite may itself wrap an internal binary using the legacy sidecar.
        suite = self.write("wrapped-test.sh", HARNESS_SH + """
printf 'PASS\\twrapped\\tsummary\\t5 checks, 0 failed\\n' >>"$SHELL_TEST_RESULTS"
printf '{"kind":"native","checks":5,"failed":0,"skipped":0,"wrapper_rows":1,"wrapper_failed_rows":0}\\n' >"$SHELL_TEST_RESULTS.internal.json"
""", executable=True)
        proc = run_adapter("bash_contract.py", [
            "--file", str(suite), "--result-tsv", str(self.tsv),
            "--result-manifest", str(self.manifest),
        ])
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertTrue((Path(str(self.tsv) + ".internal.json")).is_file())
        self.assertEqual(self.results()["internal_counts"]["checks"], 5)
        self.assertTrue(self.results()["internal_sidecar_forwarded"])

    def test_bash_contract_list_via_suite_and_static_manifest(self):
        suite = self.write("list-test.sh", """
if [[ "${1:-}" == "--list" ]]; then
  printf '["case/one","case/two"]\\n'
  exit 0
fi
""", executable=True)
        proc = run_adapter("bash_contract.py", ["--list", "--file", str(suite)])
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(json.loads(proc.stdout)["cases"], ["case/one", "case/two"])

        cases = self.write("cases.json", '["static/a", "static/b"]')
        proc = run_adapter("bash_contract.py", [
            "--list", "--file", str(suite), "--case-manifest", str(cases)])
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(json.loads(proc.stdout)["cases"], ["static/a", "static/b"])

    def test_bash_contract_list_fails_closed_on_legacy_suite(self):
        # A legacy suite ignores --list and executes its assertions instead.
        suite = self.write("legacy-test.sh", """
printf 'PASS\\tlegacy\\tassertion\\t\\n' >>"$SHELL_TEST_RESULTS"
""", executable=True)
        proc = run_adapter("bash_contract.py",
                           ["--list", "--file", str(suite)])
        self.assertEqual(proc.returncode, 2, proc.stdout)
        self.assertNotIn('"cases"', proc.stdout)

    def test_bash_contract_malformed_row_fails_closed(self):
        suite = self.write("malformed-test.sh", "echo 'NOT_A_TSV_ROW' >\"$SHELL_TEST_RESULTS\"\n")
        proc = run_adapter("bash_contract.py", [
            "--file", str(suite), "--result-tsv", str(self.tsv),
            "--result-manifest", str(self.manifest),
        ])
        self.assertEqual(proc.returncode, 2)
        self.assertEqual(kv_of(proc.stdout)["STATUS"], "ERROR")

    def test_python_contract_pass_and_fail(self):
        suite = self.write("sample-test.py", """
import os, sys
p = os.environ['SHELL_TEST_RESULTS']
if '--list' in sys.argv:
    print('["py/one"]')
    sys.exit(0)
with open(p, 'a') as fh:
    fh.write('PASS\\tpy/one\\tassertion\\t\\n')
""")
        proc = run_adapter("python_contract.py", [
            "--file", str(suite), "--result-tsv", str(self.tsv),
            "--result-manifest", str(self.manifest), "--expected-cases", "py/one",
        ])
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(self.results()["cases"]["executed"], ["py/one"])
        proc = run_adapter("python_contract.py", ["--list", "--file", str(suite)])
        self.assertEqual(proc.returncode, 0)
        self.assertEqual(json.loads(proc.stdout)["cases"], ["py/one"])


class NativeUnitTest(AdapterCase):
    def test_native_summary_and_internal_counts(self):
        binary = self.write("te-unit", """#!/bin/sh
echo "PASS case/a"
echo "PASS case/b"
echo "3 checks, 0 failed"
""", executable=True)
        proc = run_adapter("native_unit.py", [
            "--bin-env", "VB_UNIT_BIN", "--file", str(binary),
            "--result-tsv", str(self.tsv), "--result-manifest", str(self.manifest),
        ], env={"VB_UNIT_BIN": str(binary)})
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(kv_of(proc.stdout)["STATUS"], "OK")
        internal = self.results()["internal_counts"]
        self.assertEqual(internal["kind"], "native")
        self.assertEqual(internal["checks"], 3)
        self.assertEqual(internal["wrapper_rows"], len(self.tsv_rows()))
        # assertions - wrapper_rows + internal_checks == 3
        self.assertEqual(len(self.tsv_rows()) - internal["wrapper_rows"] + internal["checks"], 3)

    def test_native_failed_checks_and_fail_lines(self):
        binary = self.write("te-unit", """#!/bin/sh
echo "FAIL case/a: expected 2 got 3"
echo "2 checks, 1 failed"
exit 1
""", executable=True)
        proc = run_adapter("native_unit.py", [
            "--file", str(binary), "--label", "te unit",
            "--result-tsv", str(self.tsv), "--result-manifest", str(self.manifest),
        ])
        self.assertEqual(proc.returncode, 1)
        self.assertEqual(kv_of(proc.stdout)["STATUS"], "FAIL")
        self.assertEqual(self.results()["internal_counts"]["failed"], 1)
        self.assertTrue(any(row[0] == "FAIL" for row in self.tsv_rows()))

    def test_native_zero_exit_without_summary_fails_closed(self):
        binary = self.write("silent-unit", "#!/bin/sh\necho 'nothing to report'\n",
                            executable=True)
        proc = run_adapter("native_unit.py", [
            "--file", str(binary), "--result-tsv", str(self.tsv),
            "--result-manifest", str(self.manifest),
        ])
        self.assertEqual(proc.returncode, 1)
        self.assertIn("without a positive", self.results()["reason"])

    def test_native_tap_results_and_expected_cases(self):
        binary = self.write("tap-unit", """#!/bin/sh
echo "1..2"
echo "ok 1 - first case"
echo "not ok 2 - second case"
""", executable=True)
        proc = run_adapter("native_unit.py", [
            "--file", str(binary), "--result-tsv", str(self.tsv),
            "--result-manifest", str(self.manifest),
            "--expected-cases", "first-case", "--expected-cases", "second-case",
        ])
        self.assertEqual(proc.returncode, 1)
        data = self.results()
        self.assertEqual(data["cases"]["executed"], ["first-case", "second-case"])
        self.assertEqual(data["internal_counts"]["checks"], 2)
        self.assertEqual(data["internal_counts"]["failed"], 1)

    def test_native_list_and_fail_closed_when_unsupported(self):
        binary = self.write("list-unit", """#!/bin/sh
if [ "$1" = "--list" ]; then echo '["case/one","case/two"]'; exit 0; fi
echo "2 checks, 0 failed"
""", executable=True)
        proc = run_adapter("native_unit.py", ["--list", "--file", str(binary)])
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(json.loads(proc.stdout)["cases"], ["case/one", "case/two"])

        gtest = self.write("gtest-unit", """#!/bin/sh
if [ "$1" = "--gtest_list_tests" ]; then
  printf 'MathTest.\\n  Adds\\n  Subtracts\\n'
  exit 0
fi
echo "2 checks, 0 failed"
""", executable=True)
        proc = run_adapter("native_unit.py", ["--list", "--file", str(gtest)])
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(json.loads(proc.stdout)["cases"],
                         ["MathTest.Adds", "MathTest.Subtracts"])

        unsupported = self.write("no-list-unit", "#!/bin/sh\necho '2 checks, 0 failed'\n",
                                 executable=True)
        proc = run_adapter("native_unit.py", ["--list", "--file", str(unsupported)])
        self.assertEqual(proc.returncode, 2)
        self.assertIn("does not support case discovery", proc.stderr)

    def test_native_missing_bin_env_fails_closed(self):
        proc = run_adapter("native_unit.py", ["--bin-env", "VB_MISSING_BIN",
                                              "--result-tsv", str(self.tsv)])
        self.assertEqual(proc.returncode, 2)


if __name__ == "__main__":
    unittest.main()
