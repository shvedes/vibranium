# CI architecture (proposal-v5 §5)

`.github/workflows/test.yml` is the single trusted orchestrator. Repository
code never runs on the runner host: policy checks, builds, shards and
`ci/summary.py` execute inside the pinned, offline, unprivileged Arch
container from `ci/Dockerfile` or inside a disposable QEMU VM.

## Build-once image and artifacts

* `ci/Dockerfile` pins the Arch base image by full digest and the Arch Linux
  Archive snapshot; its sha256 is the cache key.
* `prepare-image` builds the image only on a GitHub Actions cache miss,
  exports it as an OCI archive (`docker save`), records its digest and
  uploads the archive as a same-run artifact. Only `master` writes the
  Actions cache. Consumers `docker load` the archive — no registry, no
  external tokens, never a per-shard image build.
* `ci/build_bundle.py` delegates artifact preparation to the single runner
  (`--prepare-artifacts --cache-mode cold`) once, stages an immutable test
  bundle with a build manifest digest, emits `case-manifest.json` and
  collects any built packages. Shards mount the restored bundle with
  `--reuse-only` and never compile or write compiler caches.

## Frozen plan and aggregate

* `ci/plan_freeze.py` merges `tools/test-runner/manifest.py --json` (whose
  generated runner view is `tests/shell/catalog.toml`) with the build case
  manifest and records trusted event provenance (`gate_kind`, `base_sha`,
  `head_sha`, `merge_group_sha`, `source_sha`, image/bundle/package digests).
* Shards consume the frozen plan with `--shard I/N`;
  `tests/shell/runner/aggregate.py` / `python3 -m tests.shell.runner --aggregate`
  is the sole authority for the exact-once aggregate verdict.
* `ci/summary.py` only renders runner records and the runner's aggregate
  JSON; it never re-classifies assertions or targets.
* Shard and provider result artifacts include `github.run_attempt`;
  `ci/select_artifacts.py` selects the highest attempt per shard/provider for
  the aggregate, and the history job records only shards from the current
  attempt so a re-run cannot be shadowed by stale results or double-count them.

## Providers (Phase 5)

* `tools/providers/package/` — `container.sh` executes `fresh`, `upgrade`,
  `from-generation`, `remove` against same-run packages in a disposable
  offline container (podman/docker). Missing runtime or package inputs
  report `BLOCK` (gate debt), never `SKIP` or pass.
* `tools/providers/session/` — QEMU Arch qcow2 provider: pinned image
  sha256, `-snapshot` ephemeral overlay, `virtio-vga-gl` + `egl-headless`,
  SSH port-forward and real hook execution over SSH (`boot`,
  `install-packages`, `run-compositor`, `collect-evidence`, `shutdown`).
  Missing image/KVM reports `BLOCK`, never `SKIP` or pass.
* `ci/setup_github.sh` — idempotently creates the orphan `test-history`
  branch with its initial history files and configures the `master` ruleset
  requiring the aggregate gate. When the repository plan does not support
  merge queues, the script records the proposal-v5 fallback: the full
  required gate runs on every PR (never affected-only).

## test-history orphan branch and quarantine

`ci/test_history.py` maintains schema v1 raw per-target timing/flakiness
records (90-day retention), rolling 12-month p50/p95 aggregates and
consecutive full-gate pass streaks for N=5 quarantine recovery. Only
trusted `master`/`nightly` workflows may call `update --trusted`;
PRs read the branch read-only for scheduling hints. History is never
embedded in manifests. `tests/shell/quarantine.toml` is the separate,
environment-scoped (platform/adapter/image) quarantine registry; active
quarantined results are visible non-blocking `QUARANTINED_FAIL`/
`QUARANTINED_PASS`, and expiry fails the runner before execution.

## Security boundaries

* `pull_request` only (never `pull_request_target`); `contents: read` for
  all jobs except the trusted master/nightly history update.
* No host-side PR binaries, no secrets/tokens inside containers,
  unprivileged UID/GID with `--network none`, `--cap-drop ALL`,
  `no-new-privileges:true`, read-only checkout.
* Repository-controlled stdout is fenced with `::stop-commands::` and a
  host-generated token; artifact uploads scrub symlinks; artifact
  downloads are pinned to the same `github.run_id` and verified by digest.

## Selftests

```sh
python3 -m unittest discover -s ci/selftests -v
python3 -m unittest discover -s tools/providers/selftests -v
python3 tests/shell/selftests/summary-test.py
```
