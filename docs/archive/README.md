# Documentation archive

Repository-only home for **clearly superseded research, investigations and
engineering notes** that are no longer authoritative and are not part of any
accepted contract. It is excluded from the published MkDocs site and search
index alongside `docs/design/` and `docs/decisions/`, per
[0001 — Documentation publication](../decisions/0001-docs-publication.md).

## Policy

- **What belongs here:** dated research, rejected options, and notes whose
  conclusions were implemented, replaced by a decision, or otherwise retired.
  Each archived page must keep its original title/date, name the authority
  that superseded it (a numbered decision, a `docs/design/` page, or an
  issue/PR), and preserve its relative links.
- **What does not belong here:** accepted decisions (they stay as history in
  `docs/decisions/`, amended only by a new numbered decision), active design
  and baseline records (`docs/design/`), published user documentation
  (`docs/index.md`, `docs/user/**`, `docs/understanding/**`,
  `docs/internals/**`), committed specs or handoffs (forbidden by
  [AGENTS.md](../../AGENTS.md); use GitHub issues/PRs and gitignored `.work/`).
- **Move rules:** a move into `docs/archive/` is a documentation change only.
  Update every inbound relative link in the same change and verify with
  `mkdocs build --strict` plus a link/path check over repository-only docs;
  do not leave an archive page as the sole owner of a live contract.
- **Adding or removing entries:** update the index below in the same change.

## Index

No files are archived yet as of the M16-P4 docs-layout preparation. The
existing `docs/design/` pages (baseline, shell guidance, transport inventory,
package-session-paths, text-editor pilot, yt-music status and design notes)
and `docs/decisions/` pages are active records, so none were moved. This
directory establishes the archive home and policy without inventing moves.
