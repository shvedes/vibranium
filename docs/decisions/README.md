# Engineering decisions

These files record lasting engineering decisions for the Vibranium refactor
tracked in issues #35 and #38. Decisions are repository-only engineering
records: they are excluded from the published MkDocs site and search index
(see [0001](0001-docs-publication.md)). The baseline evidence they build on is
in [`docs/design/phase-0-baseline.md`](../design/phase-0-baseline.md) and
[`docs/design/transport-inventory.md`](../design/transport-inventory.md).

Format: one page per decision, numbered in creation order, with **Status**,
**Context**, **Decision**, and **Consequences** where useful. Accepted
decisions are changed by a new numbered decision that supersedes the old one;
the old page stays as history. Do not edit an accepted decision in place when
the meaning of a contract changes.

## Index

| Decision | Status | Scope |
| --- | --- | --- |
| [0001 — Documentation publication](0001-docs-publication.md) | Accepted | MkDocs publication/exclusion policy, docs deploy, Material/Zensical |
| [0002 — `shell/common` home and ownership](0002-shell-common-home.md) | Accepted | `shell/common`, `shell/assets`, `shell/scripts` home and ownership |
| [0003 — Manifest schema delta](0003-manifest-schema-delta.md) | Accepted | `api`/`uses`, source/produces globs, builders, move/retirement lineage |
| [0004 — Unit generation reconciliation ownership](0004-unit-generation-reconciliation.md) | Accepted | `gen-units.mjs` / `*.unit.json` vs `module.toml` reconciliation |
| [0005 — Test-area owners](0005-test-area-owners.md) | Accepted | One owner per test area and governance keys |
| [0006 — Test seams, selectors, accessibility and i18n](0006-test-seams-accessibility.md) | Accepted | `TestHost`, `*UnitHooks`, selectors, AT-SPI mask, English-only |
| [0007 — Transport and API contracts](0007-transport-contracts.md) | Accepted | Inventory ownership and versioning rules for existing transports |

Phase 0 baseline and status: [`docs/design/phase-0-baseline.md`](../design/phase-0-baseline.md).
Transport and API inventory: [`docs/design/transport-inventory.md`](../design/transport-inventory.md).
