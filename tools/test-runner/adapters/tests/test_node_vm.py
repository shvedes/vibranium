"""node-vm adapter tests, including adversarial escape probes.

Boundary documented in proposal-v5 §2.2: this is a convenience/reproducibility
boundary, not a security sandbox. The tests below pin down what the current
design does and does not expose (no host capabilities/fixtures reachable via
Function/constructor escapes; Function.prototype.toString source leakage is an
accepted residual covered by the permanent source-coupling policy check).
"""
from __future__ import annotations

import json
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from adapters.tests.helpers import AdapterCase, kv_of, run_adapter  # noqa: E402

API_IMPORT = "import { case_, suite, eq, ok, no, contains, throws, fixtures, blocked } from 'vibranium:test-api'\n"


class NodeVmTest(AdapterCase):
    def run_vm(self, argv, **kw):
        return run_adapter("node_vm.py", argv, **kw)

    def test_product_modules_fixtures_and_expected_cases(self):
        self.write("product/util.mjs", "export const double = (n) => n * 2\n")
        self.write("fixtures/sample.json", '{"items":[1,2,3]}')
        test = self.write("t.test.mjs", """
import { double } from '@product/util.mjs'
""" + API_IMPORT + """
suite('t')
case_('math/double', () => { eq('doubles', double(21), 42) })
case_('fixture/json', () => {
  eq('names', fixtures.names(), ['sample.json'])
  eq('items', fixtures.json('sample.json').items, [1, 2, 3])
})
""")
        proc = self.run_vm([
            "--target-id", "t/unit/x", "--file", str(test),
            "--product-dir", str(self.root / "product"),
            "--fixture-dir", str(self.root / "fixtures"),
            "--result-tsv", str(self.tsv), "--result-manifest", str(self.manifest),
            "--expected-cases", "math/double", "--expected-cases", "fixture/json",
        ])
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(kv_of(proc.stdout)["STATUS"], "OK")
        rows = self.tsv_rows()
        self.assertEqual(len(rows), 3)
        data = self.results()
        self.assertEqual(data["cases"]["executed"], ["math/double", "fixture/json"])
        self.assertEqual(data["fixtures"], ["sample.json"])

    def test_static_list_discovery_without_execution(self):
        test = self.write("t.test.mjs", API_IMPORT + """
case_('a/one', () => { ok('never executed: ' + process.exit(1)) })
case_('b/two', () => {})
""")
        proc = self.run_vm(["--list", "--target-id", "t/unit/x", "--file", str(test)])
        self.assertEqual(proc.returncode, 0, proc.stderr)
        manifest = json.loads(proc.stdout)
        self.assertEqual(manifest["cases"], ["a/one", "b/two"])

    def test_expected_case_mismatch_fails(self):
        test = self.write("t.test.mjs", API_IMPORT + """
case_('a/one', () => { ok('passes') })
""")
        proc = self.run_vm([
            "--file", str(test), "--result-tsv", str(self.tsv),
            "--result-manifest", str(self.manifest),
            "--expected-cases", "a/one", "--expected-cases", "a/missing",
        ])
        self.assertEqual(proc.returncode, 2)
        self.assertEqual(kv_of(proc.stdout)["STATUS"], "ERROR")
        self.assertIn("a/missing", self.results()["cases"]["missing"])

    def test_duplicate_case_id_fails(self):
        test = self.write("t.test.mjs", API_IMPORT + """
case_('a/one', () => { ok('first') })
case_('a/one', () => { ok('second') })
""")
        proc = self.run_vm([
            "--file", str(test), "--result-tsv", str(self.tsv),
            "--result-manifest", str(self.manifest),
        ])
        self.assertEqual(proc.returncode, 2)
        self.assertIn("duplicate case id", self.results()["reason"])

    def test_adversarial_host_capabilities_are_absent(self):
        test = self.write("t.test.mjs", API_IMPORT + """
case_('globals', () => {
  eq('no process', typeof process, 'undefined')
  eq('no require', typeof require, 'undefined')
  eq('no Buffer', typeof Buffer, 'undefined')
  eq('no global process', typeof globalThis.process, 'undefined')
})
case_('function-constructor', () => {
  throws('Function codegen blocked', () => Function('return process')())
})
case_('prototype-escape', () => {
  let escaped = 'blocked'
  try { escaped = globalThis.constructor.constructor('return typeof process')() }
  catch (e) { escaped = 'blocked' }
  eq('host constructor escape blocked', escaped, 'blocked')
})
""")
        proc = self.run_vm([
            "--file", str(test), "--result-tsv", str(self.tsv),
            "--result-manifest", str(self.manifest),
            "--expected-cases", "globals", "--expected-cases", "function-constructor",
            "--expected-cases", "prototype-escape",
        ])
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        data = self.results()
        self.assertEqual(data["cases"]["executed"],
                         ["globals", "function-constructor", "prototype-escape"])
        self.assertEqual(data["counts"]["FAIL"], 0)

    def test_adversarial_string_codegen_still_has_no_host_capabilities(self):
        # Even if vm string codegen is enabled for a boundary probe, the
        # null-prototype sandbox keeps host-realm Function out of reach.
        test = self.write("t.test.mjs", API_IMPORT + """
case_('escape-probe', () => {
  eq('no process via VM Function', Function('return typeof process')(), 'undefined')
  eq('no require via VM Function', Function('return typeof require')(), 'undefined')
  eq('no host constructor', globalThis.constructor.constructor('return typeof process')(), 'undefined')
  throws('no fs import via require', () => require('node:fs'))
})
""")
        proc = self.run_vm([
            "--file", str(test), "--allow-string-codegen",
            "--result-tsv", str(self.tsv), "--result-manifest", str(self.manifest),
        ])
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(self.results()["counts"]["FAIL"], 0)

    def test_adversarial_function_tostring_source_leak_is_documented(self):
        # Accepted residual: product source bytes enter the VM, so toString
        # can leak source text. Governance/source-coupling policy is the guard.
        self.write("product/secret.mjs",
                    "export function productFn() { return 'vb-secret-token-42' }\n")
        test = self.write("t.test.mjs", """
import { productFn } from '@product/secret.mjs'
""" + API_IMPORT + """
const leaked = productFn.toString()
case_('residual/toString', () => {
  contains('toString leaks product source text', leaked, 'vb-secret-token-42')
})
""")
        proc = self.run_vm([
            "--file", str(test), "--product-dir", str(self.root / "product"),
            "--result-tsv", str(self.tsv),
        ])
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)

    def test_disallowed_imports_and_dynamic_import_blocked(self):
        for label, body in (
            ("node-fs", "import fs from 'node:fs'\nconst x = fs\n"),
            ("node-child-process", "import cp from 'node:child_process'\nconst x = cp\n"),
            ("dynamic-import", "import { ok } from 'vibranium:test-api'\n"
                               "let rejected = false\n"
                               "try { await import('node:fs') } catch { rejected = true }\n"
                               "ok('dynamic import is rejected', rejected)\n"),
        ):
            with self.subTest(label):
                test = self.write(f"{label}.test.mjs",
                                  body + API_IMPORT + "ok('should not run')\n")
                proc = self.run_vm([
                    "--file", str(test), "--result-tsv", str(self.tsv),
                    "--result-manifest", str(self.manifest),
                ])
                self.assertEqual(proc.returncode, 2, proc.stdout)
                self.assertEqual(kv_of(proc.stdout)["STATUS"], "ERROR")
                self.assertTrue(self.results()["rows"])

    def test_fixture_cannot_escape_declared_root(self):
        self.write("outside.txt", "secret")
        self.write("fixtures/ok.txt", "allowed")
        test = self.write("t.test.mjs", API_IMPORT + "ok('probe')\n")
        proc = self.run_vm([
            "--file", str(test), "--fixture", "bad=../outside.txt",
            "--fixture-dir", str(self.root / "fixtures"),
            "--result-tsv", str(self.tsv),
        ])
        self.assertEqual(proc.returncode, 2)
        self.assertIn("escapes declared root", proc.stderr)

    def test_blocked_api_exits_77(self):
        test = self.write("t.test.mjs", API_IMPORT + """
case_('a/blocked', () => blocked('missing host capability'))
""")
        proc = self.run_vm(["--file", str(test), "--result-tsv", str(self.tsv)])
        self.assertEqual(proc.returncode, 77)
        self.assertEqual(kv_of(proc.stdout)["STATUS"], "BLOCK")
        self.assertEqual(self.tsv_rows()[0][0], "BLOCKED")


if __name__ == "__main__":
    unittest.main()
