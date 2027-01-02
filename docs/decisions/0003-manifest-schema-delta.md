# 0003 — Manifest schema delta

**Status:** Accepted (Phase 0, 2026-12-30). The delta is published here before
implementation. Phase 0 does not implement the delta: `api`/`uses` stay empty
and the validator's schema/behavior for module fields is unchanged. The same
Phase 0 branch carries unrelated manifest-adjacent changes: plan
`interface_version`, git-aware file discovery, the `AGENTS.md` module-map
generator/check, CODEOWNERS bucket paths, and the yt-music `source` entry
removed when its handoff moved to `docs/design/yt-music.md`.

## Context

`tools/test-runner/manifest.py` validates 60 `module.toml` manifests and
generates the deterministic plan, `tests/shell/catalog.toml` and
`.github/CODEOWNERS`. Schema 1 accepts module fields `schema`, `id`, `kind`,
`root` or `paths`, `summary`, `owner`, `api`, `uses`, `source`, `data`,
`tests`, `fixtures`, `build` and `[[target]]`. Required fields are `schema`,
`id`, `kind`, `summary`, `owner`, `source` and `tests`; unknown fields fail.

At baseline all 60 manifests have empty `api` and `uses`, 14 have `[build]`
with `builder = "make"`, 269 targets exist, and `tests/retirement.toml` has
the target/case retirement ledger. Known gaps are recorded in
[`docs/design/phase-0-baseline.md`](../design/phase-0-baseline.md); the
schema delta below is the contract M4 (guards) and M8 (Text Editor pilot)
implement against.

## Decision

Schema 1 stays the schema version for this additive delta. A manifest may not
use a field or builder before the validator, drift checks and selftests
accept it in the same change. Unknown fields and unknown builders still fail.
Incompatible renames/removals would bump the schema version.

### 1. `api` and `uses`

- **`api`** is a list of repository-relative paths or globs within the
  module's `source` that other modules may use. A directory entry claims its
  descendants; globs use the same `*`, `?` and `**` rules as `source`.
  `api = []` means the module publishes no cross-module files: other modules
  may not import/include its files (the composition root and the explicit
  exemption ledger below are the only exceptions).
- **`uses`** is a list of module `id`s (exact, case-sensitive) that this
  module may depend on. It is not inferred by hand: M4 populates it from the
  graph scanner for the pilot subgraph. Unknown ids, self-use and cycles fail
  validation as they do today.
- **Rule 1 enforcement (M4):** static C++ `#include`, QML/JS imports and
  Bash `source vb-lib-*` must resolve to a module whose `uses` entry is
  declared and to a file covered by that module's `api`. QML module URI
  imports (`Vibranium.Common.*`, `qs.*`) resolve to the owning manifest via
  its `paths`/`kind` and `qmldir` declaration. Exemptions for dynamic loads
  (`Qt.resolvedUrl`, `Loader`, `Qt.createQmlObject`/`createComponent`
  strings), generated headers, Makefile `-I`, PATH-resolved Bash sources and
  the composition root (`shell/boot`) live in one explicit exemption ledger;
  each entry records owner, scope, reason and retirement condition, and the
  ledger retires to zero. Evasion fixtures are required before the ledger is
  considered meaningful.

### 2. `source` and `produces` globs

- **`source`** globs are the ownership claim for tracked module files. They
  support repository-relative `*`, `?`, `**` and directory paths (directory =
  descendants), exclude `tests`/`fixtures`/`data` roles, and must be disjoint
  from every other module and global bucket. A move updates the old and new
  manifests' `source` globs in the same change; every tracked file stays
  owned exactly once.
- **`build.produces`** accepts repository-relative exact paths and the same
  glob syntax, describing every output of the module's builder (including
  staged/ignored binaries, QML bundle files and test harnesses). `produces`
  must not overlap another module's `source`, `data` or `produces`, and an
  `output_env` value must name a produces path or match a produces glob.
  Generated outputs are not claimed as `source`; produces move with the owning
  module. M4 adds the overlap/glob validation and tests; currently only unsafe
  paths are rejected.

### 3. `[build]` and the CMake/adapter builder

Common build fields stay `component`, `env_var`, `entry_env_var`,
`produces`, `output_env` and `description`. `builder` is an enum:

- `builder = "make"` (current, and default when omitted): requires a
  `Makefile` in `component`; `make_targets` and `make_vars` are valid only for
  this builder. It remains accepted until the Text Editor pilot proves CMake
  and the Makefile is retired for that module only.
- `builder = "cmake"` (added by the M8 Text Editor pilot): requires
  `CMakeLists.txt` in `component`; common fields and `produces`/`output_env`
  have the same meaning; `make_targets`/`make_vars` are invalid, and the
  optional `cmake_targets` list names targets (empty means the default build).
  The pilot must register the QML module with `qt_add_qml_module`/
  `QML_ELEMENT`, generate `qmldir`/`.qmltypes`, keep qmllint scope, pass the
  deployed-tree cold smoke, and move the CodeQL build loop to the new build in
  the same change.
- The runner and gate read build behavior only through the `[build]` adapter
  declaration; no second build declaration is introduced. Any further
  builder/adapter is published in this decision before use. `manifest.py`
  rejects unknown builders until the matching validator and selftests land.

### 4. Move and retirement lineage

`tests/retirement.toml` stays the append-only ledger. Its existing
`[[retired]]` entries keep `kind` (`target`/`case`), `id`, `owner`, `reason`,
`successors`, `no_successor_reason` and `removed_at`; retired ids cannot be
reused. M4 adds successor validation: successors must resolve to live ids (or
an explicit terminal no-successor reason), with date/owner checks and no
cycles.

M4 adds an additive `[[moved]]` array to the same ledger:

```toml
[[moved]]
kind = "file"                 # "module" | "target" | "file"
from = "old/path.ext"
to = ["new/path.ext", "new/other.ext"]  # list; one item for rename/move
owner = "default"             # governance owner key
reason = "split by responsibility"
moved_at = "2027-01-05"
```

- **`module`:** `from`/`to` are module ids (one destination); all target ids
  with the old module prefix are renamed or retired in the same change, and
  the ownership globs move with the module.
- **`target`:** `from`/`to` are target ids; the old id cannot be reused.
  Targets that disappear entirely use `[[retired]]`.
- **`file`:** `from`/`to` are repository-relative file paths. `from` must no
  longer be claimed or tracked after the change; every `to` path must exist
  and be source-owned. Multiple `to` paths record a split. For the M4 size
  ratchet, a path resolves through lineage to its lineage root: a move
  preserves the root baseline, and all live descendants of a split share the
  root baseline cap collectively (combined lines shrink-only). A split
  descendant is exempt from the 800-line new-file limit only within that
  inherited cap; new files with no lineage stay under 800 lines.
- Lineage entries are append-only, have unique `from` values per kind, and
  chain to the earliest root. Validation must reject missing/duplicate
  lineage, reused ids, cycles, invalid dates/owners and destinations that are
  still claimed elsewhere.

### 5. Ownership and governance

- Module `owner` and target `owner` are keys in `governance.toml [owners]`;
  handles resolve only there. Test-area keys and their areas are recorded in
  [0005](0005-test-area-owners.md). A target may override its module owner
  with a test-area key; otherwise it inherits the module owner.
- `.github/CODEOWNERS` remains generated from manifests and governance.
  GitHub uses last-match-wins, so broad buckets must be emitted before
  module/specific paths; the current generator ordering is fixed in M4 before
  owners diverge. Every tracked path maps to exactly one owner partition
  (`ownership.py`); manifests, CODEOWNERS and the plan digest update in the
  same change as a move.

## Consequences

- M4 can implement dependency checks, size ratchet, builder migration and
  lineage validation without inventing contracts; M8 can introduce the CMake
  builder under a published contract.
- **Phase 1 implementation status:** `manifest.py` now validates strict
  numeric types, IDs, API subsets, symlink containment, cross-module role and
  `produces` overlaps, retirement successor chains/cycles and `[[moved]]`
  lineage; `static/size-ratchet` enforces the 800-line/new-file rule
  (pinned in the check), exact snapshot totals against the committed
  shrink-only baseline, and — when `GITHUB_BASE_SHA` is set, as the CI
  policy job does — base-relative cap/entry comparison (local runs
  without the variable apply the snapshot rules only);
  `architecture/dependencies` enforces declared
  `uses`/published `api` for the pilot subgraph with a legacy-module/exemption
  ledger. `builder = "cmake"` and remaining module migrations stay in later
  phases as documented in the baseline gaps.
- Phase 0 leaves module schema validation, catalog generation and
  CODEOWNERS ownership behavior unchanged apart from the file-move and
  `AGENTS.md` map updates noted in Status; `api`/`uses` remain empty until
  the pilot populates them.
- The known validator gaps (weak `api` subset check, numeric boolean/negative
  acceptance, id charset, symlink containment, retirement successor
  existence/cycles, CODEOWNERS ordering and case mismatch) are tracked for M4
  rather than silently fixed here.
