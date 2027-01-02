# 0002 — `shell/common` home and ownership

**Status:** Accepted (Phase 0, 2026-12-30)

## Context

`shell/` is the Quickshell configuration root (`QS_CONFIG_PATH=<generation>/shell`),
so the `qs` namespace is path-derived: `shell/common/qmldir` declares
`module qs.common`, `shell/services/qmldir` declares `module qs.services`, and
the `qmldir` files under `shell/features/<name>/` declare the feature package
URIs (for example `qs.features.<name>`; nested packages are declared by their
own `qmldir`). Moving `shell/common` without a URI map would break
`import qs.common` across the shell. The directory and
its siblings are also referenced by the `qs.*` imports, `*.unit.json` hook
paths and `shell/scripts/gen-units.mjs` discovery roots.

At baseline, `shell/common/` has 141 tracked files (101 excluding tests).
The `shell-common` manifest currently owns the paths `shell/common`,
`shell/assets`, `shell/scripts` and `shell/services/qmldir`. Generated shell
unit outputs live under `shell/boot/` and are tracked source files there.

## Decision

1. **`shell/common` is the permanent home of the shared shell QML library
   (`qs.common`).** It is not relocated in Phase 0 or in the M16 shell
   cleanup. Keeping the repository path preserves the `qs.common` URI,
   relative `hooks` paths in `*.unit.json`, and the generator discovery
   roots. The public surface is the types and files exported by
   `shell/common/qmldir` plus the contracts in `shell/common/ARCHITECTURE.md`
   and `docs/design/shell.md`; internal refactoring may happen inside that
   home without changing the URI or the hook-path contract.
2. **`shell/common`, `shell/assets` and `shell/scripts` stay owned by the
   `shell-common` module manifest** (`owner = "default"` in `governance.toml`,
   currently `@shvedes`). `shell/assets/icons` remains the shell/daemon icon
   root consumed by the shell and daemon. `shell/scripts` remains under
   `shell-common` until the unit-generation reconciliation owner
   ([0004](0004-unit-generation-reconciliation.md)) decides whether the
   generator moves; any later move updates the manifest source globs, the
   generator discovery roots, the golden fixture and this decision.
3. **`shell/services/qmldir` stays with `shell-common`** as the module
   registration file for `qs.services`; individual service directories remain
   in their own `shell-service/*` manifests. `shell/services/qmldir` is
   therefore shared metadata, not a second owner of the service source.
4. **Preserve the other `qs.*` homes.** `shell/features/<name>/` stays the
   home of the feature package URIs (`qs.features.<name>` and nested
   packages), and `shell/services/<name>/` stays the home of service
   implementations registered by `shell/services/qmldir` (`qs.services`). The
   generated
   `shell/boot/Units.catalog.js` and `shell/boot/generated/**` outputs stay
   owned by `shell-composition` (`shell/boot/module.toml`); their generator is
   `shell/scripts/gen-units.mjs` and their golden fixture is
   `tests/shell/fixtures/unit-catalog/golden.json`.
5. **Packaging paths are separate.** The installed location of icons and
   other assets (the three-root resolver and package layout) is M6/M7/M10
   work; this decision fixes only the repository home, the `qs.*` URI
   preservation and the ownership keys. If a future move is still needed for
   packaging, it must stage a URI-compatible alias or update every `qs.*`
   import and hook path in the same change.

## Consequences

- No M16 relocation is needed for `shell/common`; the "unresolved shell move"
  is closed by declaring its home permanent.
- `qs.common`/`qs.services`/`qs.features.*` URIs and existing `*.unit.json`
  hook paths stay stable through later module work.
- `*.unit.json` declarations and `*UnitHooks.qml` files remain owned by their
  containing module manifest (`shell-common`, `shell-composition`,
  `shell-feature/*`, `shell-service/*`), not by a separate generator-owned
  module.
