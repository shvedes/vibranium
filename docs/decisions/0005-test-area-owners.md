# 0005 — Test-area owners

**Status:** Accepted (Phase 0, 2026-12-30)

## Context

Vibranium has a sole maintainer (`@shvedes`), so CODEOWNERS cannot provide
review separation. Decision 9 in #35 still requires one accountable owner per
test area before target owners are assigned in later steps.
`governance.toml` resolves every owner key to real handles; module manifests
currently use `owner = "default"` (except `tools/test-runner` using
`test-infrastructure`).

## Decision

1. **One owner per test area.** Each test area below has exactly one
   governance owner key; all currently resolve to `@shvedes` in
   `governance.toml` and are reassigned only by changing that file and this
   record. Ownership is never split between two keys for one area.

   | Test area | Governance key | Covers |
   | --- | --- | --- |
   | Test architecture and policy contracts | `test-governance` | manifest/ownership/CODEOWNERS/lineage contracts, policy-plane rules and test-architecture decisions (policy check code remains in the `test-infrastructure` module until split) |
   | Runner, adapters and test infrastructure | `test-infrastructure` | `tools/test-runner/**`, `tools/checks/**`, `tests/shell/runner/**`, wrappers/harness, provenance/history tooling, the `test-infrastructure` module |
   | Shell and QML/JS suites | `test-shell` | `shell/common`, `shell/boot`, `shell/features`, `shell/services`, `src/ui-kit/Vibranium/Common/**` tests; unit catalog/golden reconciliation ([0004](0004-unit-generation-reconciliation.md)) |
   | Native app/service/tool tests | `test-native` | C++ unit/contract tests under `src/apps/*`, `src/services/*`, `src/tools/*`, `src/lib/**`, and native build adapters |
   | Integration, package and session tests | `test-integration-session` | `tests/integration/**`, `tests/package/**`, `tests/session/**`, provider fixtures and VM/container scenarios |
   | Product modules | `default` | product source and module-owned tests when no test-area override applies; module owner remains the product maintainer |

2. **Manifest ownership:** a target's `owner` field may select one of these
   test-area keys; without an override the target inherits its module owner
   (`default`). Module `owner` stays the product owner for the module source.
   Existing targets keep their inherited owner until the M4/Step 4 owner
   assignment work; this decision fixes the names, areas and single-owner
   rule so assignments can be made mechanically.
3. **Buckets:** global non-module paths continue to use the existing
   `bucket/*` owner keys (`bucket/ci`, `bucket/docs`, `bucket/test-infrastructure`,
   etc.) in `governance.toml`; buckets are path ownership, not test areas, and
   do not replace the single test-area owner.
4. **Changes:** adding, removing or renaming a test area is a new decision
   plus `governance.toml` change. A target owner must resolve to a governance
   key; an unknown key fails manifest validation.

## Consequences

- Every test area has a named accountable owner while preserving sole
  maintainer reality; later per-target owner assignment can use these keys.
- Product ownership and test-area ownership remain separate facts and cannot
  silently diverge.
