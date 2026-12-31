# 0004 — Unit generation reconciliation ownership

**Status:** Accepted (Phase 0, 2026-12-30)

## Context

Shell unit registration uses a second generator beside `module.toml`:

- `shell/scripts/gen-units.mjs` and `shell/scripts/lib/unit-manifest.mjs`
  discover `*.unit.json` declarations under `shell/common`, `shell/features`,
  `shell/services` and `shell/boot`.
- At baseline there are 48 production `*.unit.json` declarations and 12
  `*UnitHooks.qml` hook modules (the 100 tracked `*.unit.json` include 52
  isolated fixture declarations under `tests/shell/fixtures/unit-generation/`).
- The generator emits six tracked outputs: `shell/boot/Units.catalog.js` and
  `shell/boot/generated/{floor,services,features,bar,demand}/*Handlers.qml`.
  The golden comparison fixture is
  `tests/shell/fixtures/unit-catalog/golden.json`.
- `node shell/scripts/gen-units.mjs --check` currently reports six matching
  outputs and 48 declarations with digest `62aeb02b`; `shell/boot` contract
  tests verify generation, catalog and hook inertness.
- `module.toml` separately owns targets, source globs and test metadata, and
  the shell boot group calls the generated readiness/teardown hooks in
  production. The two registrations can drift.

## Decision

1. **Owner:** `test-shell` (governance key in `governance.toml`, currently
   `@shvedes`) is the single accountable owner for reconciling
   `shell/scripts/gen-units.mjs` / `*.unit.json` / hook files with
   `module.toml`. `test-governance` owns the manifest validator and schema
   contract and reviews any manifest field change, but accountability for the
   reconciliation and its schedule stays with `test-shell`.
2. **Target contract:**
   - `module.toml` is the source of truth for module identity, source
     ownership, targets and build declarations. Every shell unit declaration,
     hook file and generated output must be reachable from its owning module
     manifest (`source` globs) and must not be an orphan outside the
     ownership partition.
   - Reconciliation either moves unit declarations into `module.toml`-driven
     generated data or explicitly retains `*.unit.json` as validated
     per-module data referenced by the manifest; it must remove duplicate
     hand-maintained registration (including the shell unit catalog/handlers,
     systemd/launcher/`vb-shell` entries where they duplicate the same fact)
     only after equivalence tests prove the generated output is unchanged.
   - Hooks stay adjacent to their owning module's declarations and remain
     pure readiness/teardown contracts; generated outputs stay under
     `shell/boot/generated/` and `shell/boot/Units.catalog.js` owned by
     `shell-composition` (see [0002](0002-shell-common-home.md)). Generated
     files are never hand-edited; changing the golden is a reviewable
     generator output change.
   - No `qs.*` URI, hook path or production boot behavior changes without an
     equivalence test and explicit review; `module.toml` source globs and the
     `shell-common`/`shell-composition` manifests must cover every moved or
     retained path.
   - The drift command (`gen-units --check` today, or its manifest-driven
     successor) stays in the headless gate until retired in favour of
     `manifest.py --check`-style drift checking with equivalent coverage.
3. **Sequencing:** Phase 0 makes no product moves. The reconciliation is
   scheduled by `test-shell` before Step 4 (Text Editor pilot) or the first
   shell module move, whichever comes first, and lands as its own reviewed
   change with tests and updated golden fixtures.

## Consequences

- Unit-generation changes have one owner instead of being split between
  shell and test tooling; manifest schema changes still go through the
  manifest owner.
- The existing generator, declarations, hooks and outputs remain in place and
  green during Phase 0; the contract and ownership are settled before later
  shell restructuring depends on them.

## Implementation (M16-P1)

`test-shell` selected the second branch: `*.unit.json` stay validated
per-module data explicitly referenced by the owning `module.toml` `source`
arrays. No manifest schema field changes, no `qs.*` URI, hook path or
generated-output changes: the 48 declarations, 13 hook paths (12
`*UnitHooks.qml` plus `shell/services/screenshots/ScreenshotsProxy.qml`) and
six generated outputs remain byte-identical, at digest `62aeb02b`.
`node shell/scripts/gen-units.mjs --check` and publication now refuse any
declaration or hook path not claimed by exactly one `module.toml`, any stale
unit-data manifest reference, or any generated output outside
`shell-composition`'s source globs. Isolated fixture roots without manifests
stay declaration-driven.
