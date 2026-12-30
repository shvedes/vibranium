# tools/checks

Policy-plane checks. The policy plane is the only plane allowed to inspect
repository source text; behavior tests must not (proposal-v5 §2.3).

Run all registered checks from the repository root:

```sh
python3 tools/checks/harness.py --root .
python3 tools/checks/harness.py --root . --list
python3 tools/checks/harness.py --root . --json          # structured violations
python3 tools/checks/harness.py --root . --selftest      # registered non-vacuity fixtures
python3 -m unittest discover -s tools/checks/selftests -v
```

Each registry entry declares `id`, `owner` (resolved in `governance.toml`),
`scope`, `entrypoint`, `args`, `description` and `non_vacuity`. Checks emit
machine-readable violation rows as `VB_POLICY_VIOLATION <json>` (check, rule,
file, detail, optional module/owner); the harness collects them in `--json`
output. Checks never mutate the checkout: mutation fixtures live in private
scratch (`tools/checks/selftests/policy_fixture.py`).

## Migrated architecture and static policy checks

| Check | Replaces | Shared analysis |
| --- | --- | --- |
| `architecture/imports` | `tests/shell/suites/architecture/imports-test.py` | `policy/source_analysis.py`, `policy/shell_graph.py` |
| `architecture/layers` | `tests/shell/suites/architecture/layers-test.py` | `policy/source_analysis.py`, `policy/shell_graph.py` |
| `architecture/qmldir` | `tests/shell/suites/architecture/qmldir-test.py` | `policy/source_analysis.py`, `policy/shell_graph.py` |
| `architecture/common-tiers` | `tests/shell/suites/architecture/common-tiers-test.py` | private scratch probes (qmltestrunner/qmllint) |
| `architecture/harness` | `tests/shell/suites/architecture/harness-test.sh` | `tests/shell/lib/harness.sh` via `selftests/harness_kit_suite.sh` |
| `static/no-workarounds` | `tests/shell/suites/static/no-workarounds-test.sh` | allowlist ratchet + built-in scanner controls |

Exact file/type-count inventories were replaced with relational invariants and
small ratchet allowlists. The 19 remaining static policy-candidate suites are
now promoted to named registry checks (`static/*`) executed through
`policy/run_suite_check.py` and their duplicate behavior targets are retired.
Every converted check has delta-based mutation fixtures in
`tools/checks/selftests/test_policy_checks.py` and
`test_no_workarounds.py`.

## `source_coupling.py` (permanent guard)

Inventories product-source reads in behavior tests across Bash, Node, QML and
Python and enforces a shrink-only exemption ledger. Legacy suites are expected
to have exemptions until converted or retired; new call sites, moved sites,
duplicates, unknown fields, stale entries or expired entries fail the check.
The detector is permanent; only exemptions retire (proposal-v5 §2.2/§2.5).

```sh
python3 tools/checks/source_coupling.py --root .
python3 tools/checks/source_coupling.py --root . --json
python3 tools/checks/source_coupling.py --root . --ledger tools/checks/source-coupling-ledger.toml --check
python3 tools/checks/source_coupling.py --root . \
  --write-baseline <ledger.toml> --owner <owner> --reason <why> --expires YYYY-MM-DD
```

Exemption ledger: **0** directly scanned entries. The permanent detector
scans behavior test entrypoints; 136 catalog wrappers still delegate their
implementation to `tools/checks/policy/legacy-suites/`. Running this
detector over those delegated implementation files yields **2,459 matches
in 136 files** (an upper estimate: some flagged lines are harmless). That
is real Phase 4/6 migration debt, not a clean result: the wrappers are
thin and the detector does not currently follow them, while
`tools/checks/static-triage.toml` classifies every static suite in the
manifest-generated catalog. New direct call sites fail immediately; the
legacy implementation files must be converted or retired before the
ledger can truthfully reach zero.
