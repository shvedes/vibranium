# CI architecture (proposal-v5 §5)

`.github/workflows/test.yml` is the single trusted orchestrator. Policy
checks, builds, and shards execute inside the pinned, offline, unprivileged
Arch container from `ci/Dockerfile` or inside a disposable QEMU VM. Host-side
gate entrypoints (`ci/plan_freeze.py`, `ci/select_artifacts.py`,
`ci/summary.py`, the runner aggregate, and the package/session providers) run
on `pull_request` from a separate checkout pinned to the PR base SHA, with PR
artifacts crossing a versioned data interface and failing closed on missing
or mismatched inputs.

## Build-once image and artifacts

* `ci/Dockerfile` pins the Arch base image by full digest and the Arch Linux
  Archive snapshot; its sha256 is the cache key.
* `prepare-image` builds the image only on a GitHub Actions cache miss,
  exports it as an OCI archive (`docker save`), records its digest and
  uploads the archive as a same-run artifact. Only `master` writes the
  Actions cache. Consumers `docker load` the archive — no registry, no
  external tokens, never a per-shard image build.
* `ci/build_bundle.py` delegates artifact preparation to the single runner
  (`--prepare-artifacts --cache-mode reuse`) once against a fresh per-run
  cache, stages an immutable test bundle with a build manifest digest
  (`GITHUB_SHA` is passed into the build container), emits `case-manifest.json`
  and collects any built packages. Shards mount the restored bundle with
  `--reuse-only` and never compile or write compiler caches. When a change
  touches build/packaging/migration inputs (including component Makefiles),
  the workflow also runs a separate cold clean-build verification whose
  decision is recorded in the frozen plan provenance as `clean_build`.

## Frozen plan and aggregate

* `ci/plan_freeze.py` merges `tools/test-runner/manifest.py --json` (whose
  generated runner view is `tests/shell/catalog.toml`) with the build case
  manifest and records trusted event provenance (`gate_kind`, `base_sha`,
  `head_sha`, `merge_group_sha`, `source_sha`, image/bundle/packages/manifest
  digests, dependency digest and `clean_build`). Provenance fields are
  required, format-checked and carried into every shard result; the runner
  aggregate compares every result's provenance to the frozen plan and rejects
  missing, malformed or mismatched values. The static plan and case manifest
  are generated inside the container and must declare the current
  `interface_version`; `ci/plan_freeze.py` fails closed on missing or
  mismatched versions. `aggregate.load_plan` rejects a mismatched value and
  accepts a missing field only as the legacy shape emitted by a pre-interface
  trusted base (still digest- and provenance-checked), so stacked PRs stay
  runnable while the Phase 0 producer awaits merge; strict presence binds as
  soon as the base emits it.
* Shards consume the frozen plan with `--shard I/N`;
  `tests/shell/runner/aggregate.py` / `python3 -m tests.shell.runner --aggregate`
  is the sole authority for the exact-once aggregate verdict. A `SKIP` for a
  target whose plan profiles include `headless` is a coverage gap and fails
  the aggregate; only non-headless profiles (compositor/benchmark) may be
  skipped and are reported as `skipped_non_gate`.
* `ci/summary.py` only renders runner records and the runner's aggregate
  JSON; it never re-classifies assertions or targets. Provider `BLOCK` rows
  are ingested from provider result files into the aggregate's explicit
  `gate_debt` table; they stay informational through Step 5 per #35 §5 and
  become blocking (or explicitly waived) before Step 8.
* Shard and provider result artifacts include `github.run_attempt`;
  `ci/select_artifacts.py` selects the highest attempt per shard/provider for
  the aggregate, and the history job records only shards from the current
  attempt so a re-run cannot be shadowed by stale results or double-count them.

## Providers (Phase 5)

* `tools/providers/package/` — `container.sh` executes `fresh`, `upgrade`,
  `remove`, `migrate`, `first-login` and `rollback` against same-run packages
  in a disposable offline container (podman/docker). `build_bundle.py` also
  builds the previous `0.0.0` package set under `packages/previous` so
  `upgrade` crosses a real version boundary. Missing runtime or package inputs
  report `BLOCK` (gate debt), never `SKIP` or pass.
* `tools/providers/session/` — QEMU Arch qcow2 provider: pinned image
  sha256, `-snapshot` ephemeral overlay, `virtio-vga-gl` + `egl-headless`,
  SSH port-forward and real hook execution over SSH (`boot`,
  `install-packages`, `run-compositor`, `collect-evidence`, `shutdown`).
  Missing image/KVM reports `BLOCK`, never `SKIP` or pass.
* `ci/setup_github.sh` — idempotently creates the orphan `test-history`
  branch with its initial history files and configures the `master` ruleset
  requiring the aggregate gate. Approval requirements follow `governance.toml`
  (`@shvedes` keeps zero approvals/Code Owner off; a second maintainer turns
  them on). A failing ruleset write is only downgraded to the merge-queue
  fallback when the API error names merge queue; otherwise it fails, and the
  applied ruleset is read back and verified. When the repository plan does
  not support merge queues, the script records the proposal-v5 fallback: the
  full required gate runs on every PR (never affected-only).

## test-history orphan branch and quarantine

`ci/test_history.py` maintains schema v1 raw per-target timing/flakiness
records (12-month retention so the rolling 12-month aggregates are computed
from the full window), rolling 12-month p50/p95 aggregates and consecutive
full-gate pass streaks for N=5 quarantine recovery. Recovery is keyed by
target+platform (image-digest churn does not reset it), preserves keys absent
from a run, advances `last_run_id`, writes atomically and tolerates/repairs
corrupt lines (`repair` subcommand). `update` requires `--trusted`, a trusted
gate kind, and `--github-ref refs/heads/master`; the workflow also gates the
job and the push on `refs/heads/master`. PRs read the branch read-only for
scheduling hints. History is never embedded in manifests.
`tests/shell/quarantine.toml` is the separate, environment-scoped
(platform/adapter/image) quarantine registry; active quarantined results are
visible non-blocking `QUARANTINED_FAIL`/`QUARANTINED_PASS`, and expiry fails
the runner before execution.

## Security boundaries

* `pull_request` only (never `pull_request_target`); `contents: read` for
  all jobs except the history update job, which is restricted to
  `refs/heads/master`.
* On `pull_request`, host-side gate entrypoints execute from a separate
  checkout pinned to the PR base SHA (`persist-credentials: false`); PR
  artifacts/plans are passed as data across the versioned interface and
  missing/mismatched inputs fail closed.
* The history job is the one host gate exception: `ci/test_history.py` runs
  from the default checkout, which is necessarily `master` because the job,
  its steps and the script's `--trusted` check all require
  `refs/heads/master`; a non-master or PR run cannot reach it.
* No host-side PR binaries, no secrets/tokens inside containers,
  unprivileged UID/GID with `--network none`, `--cap-drop ALL`,
  `no-new-privileges:true`, read-only checkout.
* Repository-controlled stdout is fenced with `::stop-commands::` and a
  host-generated token registered with `::add-mask::`; artifact uploads
  scrub symlinks; artifact downloads are pinned to the same `github.run_id`
  and verified by digest.
* Residual PR-controlled surfaces: the workflow file itself and
  `ci/Dockerfile` (built on cache miss) still execute on the runner host
  until full relocation to the container/VM. PR-produced data also crosses
  the gate: `static-plan.json` is written by the PR's
  `tools/test-runner/manifest.py` (in the `checks` container) and shard
  results are written by the PR's `tests/shell/runner` (inside the shard
  container). The base gate scripts validate the shape/interface of these
  inputs, but do not yet compare the PR plan's target ids against the base
  plan or `tests/retirement.toml` (recorded as an M4 follow-up in
  `docs/design/phase-0-baseline.md`).
* Audit convention: changes to `.github/workflows/`, `ci/`,
  `tools/test-runner/` or `tests/shell/runner/` require a recorded
  maintainer self-review/audit. CI ownership in `.github/CODEOWNERS` is a
  convention, not runtime-enforced by GitHub: `ci/setup_github.sh` sets
  `require_code_owner_review: false` and `required_approving_review_count: 0`
  for the sole maintainer (`@shvedes`), and GitHub will only enforce it once
  the ruleset requires Code Owner review and approvals.

## Gate-interface evolution

Host-side gate scripts run from the base ref against PR-produced artifacts, so
a PR that raises `interface_version` (checked by `ci/plan_freeze.py` against
the static plan and case manifest) or introduces a new gate-script flag
consumed by `.github/workflows/test.yml` is rejected by the base scripts.
Such changes require two PRs in order:

1. First land the base-ref scripts accepting both the old and new interfaces
   (and safe when fed old PR artifacts), without switching producers or the
   workflow to the new interface.
2. Then switch the producer (`tools/test-runner/manifest.py`, build case
   manifest, `tests/shell/runner`) and the workflow to the new interface.

## Selftests

```sh
python3 -m unittest discover -s ci/selftests -v
python3 -m unittest discover -s tools/providers/selftests -v
python3 tests/shell/selftests/summary-test.py
```
