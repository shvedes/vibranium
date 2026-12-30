# 0001 — Documentation publication and tracking policy

**Status:** Accepted (Phase 0, 2026-12-30)

## Context

The docs workflow previously targeted `main`, used unpinned actions and
unpinned MkDocs dependencies, and built without `--strict`, so three links to
two missing internals pages did not fail the build. The repository also mixed
end-user documentation with in-progress engineering material, nested
`AGENTS.md` files and handoff files. Upstream Material for MkDocs is in
maintenance mode: version 9.8.3 (2026-12-17) is the latest pin and upstream
critical maintenance ends **2027-05-05**; Zensical is the same team's
maintained successor and reads `mkdocs.yml`.

## Decision

1. **Published site:** `docs/index.md`, `docs/user/**`,
   `docs/understanding/**` and `docs/internals/**` are published through
   MkDocs Material and the `nav` in `mkdocs.yml`.
2. **Repository-only records:** `docs/design/**` and `docs/decisions/**` are
   excluded from the MkDocs build, site and search via `exclude_docs` in
   `mkdocs.yml`. They still live in this repository and must keep their
   relative links and named paths true; they are reviewed in normal code
   review, not by MkDocs strict link validation (no guide path checker exists
   yet; see `docs/design/phase-0-baseline.md`). `AGENTS.md` is the root
   repository guide and is not part of the published site.
3. **Tracking policy:** no committed specs or handoffs. In-progress specs and
   plans live in GitHub issues/PRs; known bugs live in issues; agent scratch
   lives in `.work/` (gitignored); lasting facts live in `docs/design/` or
   `docs/decisions/`. There is one committed `AGENTS.md` at the repository
   root. Nested `AGENTS.md` and `HANDOFF.md` files are not committed. Legacy
   suites read some `ARCHITECTURE.md` files, so those stay in place (stubs
   are acceptable) until their consumers are updated; see `AGENTS.md`.
4. **Docs CI:** `.github/workflows/docs.yml` runs a build-only
   `mkdocs build --strict` job on pull requests touching `docs/**`,
   `mkdocs.yml` or the workflow itself, with `contents: read` and no Pages
   permissions. Deployment runs only from `master` on the same paths (plus
   manual `workflow_dispatch`, which the job guard skips unless the ref is
   `refs/heads/master`), with `contents: read`, `pages: write`, `id-token:
   write`, the `github-pages` environment, a non-cancelling `pages`
   concurrency group, `persist-credentials: false`, full-SHA action pins,
   Python 3.12, and exact direct package pins `mkdocs==1.6.1` and
   `mkdocs-material==9.8.3`. The build runs `mkdocs build --strict` before
   uploading the Pages artifact. The transitive dependency closure is not
   locked yet (pip resolves it from PyPI at install); a lockfile is deferred
   until the Zensical evaluation so the pinned set stays small.
5. **MkDocs stack:** stay on the pinned MkDocs 1.6.1 + Material 9.8.3 pair
   while it receives upstream critical fixes. Evaluate Zensical alongside
   MkDocs (it is designed to read the existing `mkdocs.yml`) and migrate
   before the 2027-05-05 Material end-of-life date. A migration must preserve
   the strict build, navigation and search behavior, and the Pages artifact;
   the migration change updates the pins here and in the workflow. Do not
   adopt an unpinned theme or an unmaintained fork without a new decision.
   Upgrades inside the Material 9.8 line are limited to upstream
   security/critical fixes and update this record.

## Consequences

- Internal design pages can name source paths and issue/PR history without
  exposing them on the user site; broken links in those pages are caught by
  review rather than MkDocs.
- `docs.yml` validates published links, nav and strict builds on PRs and
  fails deployment on broken links or unpinned drift; the workflow no longer
  runs on the obsolete `main` branch.
- The documentation toolchain has an explicit expiry date and a named
  successor to evaluate instead of silently running past upstream EOL.
