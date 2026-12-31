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
| `architecture/dependencies` | Rule 1 phase 1 | `check_dependencies.py` + `dependency-exemptions.toml` |
| `static/no-workarounds` | `tests/shell/suites/static/no-workarounds-test.sh` | allowlist ratchet + built-in scanner controls |
| `static/size-ratchet` | Rule 2 phase 1 | `check_size_ratchet.py` + `size-baseline.toml` |

Exact file/type-count inventories were replaced with relational invariants and
small ratchet allowlists. The static policy checks live under `policy/static/` and are registered
as named `static/*` checks executed through `policy/run_suite_check.py`.
The centralized `tests/shell/suites/` and `tools/checks/policy/legacy-suites/`
homes are retired; their suite implementations, probes and fixtures were
relocated into owning module `tests/` trees and `tests/shell/fixtures/`.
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

Exemption ledger: **136 delegated-suite entries** (one per catalog wrapper
under `tests/**` that delegates to an implementation in
`tools/checks/policy/static/`). The detector follows one level of
wrapper delegation and records a content-addressed `delegated-legacy-suite`
finding; a separate `retired-test-home` finding permanently forbids either
retired centralized home from returning per wrapper: changing the delegated implementation in a way that
alters its source-read sites changes the site hash and fails until the
wrapper is converted or retired. Direct call sites elsewhere still fail
immediately. `tools/checks/static-triage.toml` classifies every static suite
in the manifest-generated catalog and carries the exact per-target finding
counts. The ledger only shrinks.

## `check_dependencies.py` (Rule 1)

`architecture/dependencies` checks static C++ `#include`, QML/JS imports and
Bash `source` against each module's declared `uses` and published `api`
(plus QML URI-to-manifest mapping through the owning `qmldir`). It resolves
one level of macro/variable indirection, percent-decoded paths and wrapper
delegation, and requires dynamic/indirect cases to have a scoped entry in
`tools/checks/dependency-exemptions.toml`. The ledger lists modules whose
`uses`/`api` are not populated yet as `legacy_module` entries; those become
stale once the module declares dependencies. Phase 1 populates the
`app/text-editor` subgraph as the pilot; the rest retire module by module.
`--root . --ledger tools/checks/dependency-exemptions.toml` runs it directly.

## `check_size_ratchet.py` (Rule 2)

`static/size-ratchet` records the existing source-file baseline in
`tools/checks/size-baseline.toml` (new files are capped at 800 lines;
baseline entries are shrink-only). `tests/retirement.toml` `[[moved]]`
file lineage keeps a moved file on its original baseline root, and split
descendants share the root cap collectively. A shrink requires tightening
the baseline in the same change (`--update`); `--check` is the CI form.
