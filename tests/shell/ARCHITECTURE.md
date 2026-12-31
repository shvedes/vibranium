# Test infrastructure architecture

This document describes the testing system implemented by
`tests/shell/run-all.sh` (a thin launcher over the Python package in
`tests/shell/runner/`). It is the durable record for the
architectural refactor that replaced the Bash orchestration monolith;
`README.md` covers day-to-day usage and coverage.

## Ownership model

```text
Public test CLI (run-all.sh -> runner.cli)
    |
    v
Catalog validation and selection (runner/catalog.py)
    |
    v
Dependency-aware execution plan (runner.scheduler.Scheduler)
    |
    +-- Native artifact preparation (runner/artifacts.py)
    |
    +-- Resource-aware scheduler
            |
            +-- Per-target supervisor (runner/supervisor.py)
                    |
                    +-- Private execution environment (runner/isolation.py)
                    +-- Specialized test harness (suites, qmlprobe, assert.mjs)
                    +-- Owned descendant processes
    |
    v
Authoritative result collector (runner/collector.py)
    |
    +-- Human-readable status lines (stdout, immediate)
    +-- Structured JSONL results (results.jsonl)
    +-- Retained diagnostic logs (logs/)
    +-- Aggregate exit status
```

| Concern | Owner |
| --- | --- |
| Selection, planning, scheduling, isolation, supervision, classification, aggregate status | Scheduler + collector |
| Test identity and execution requirements | `catalog.toml` (validated before anything runs) |
| Assertions and observations | Suites and their harnesses (unchanged TSV transport) |
| Native compilation rules | Production Makefiles via `make metadata` / `make fingerprint` / `BUILD_DIR` |
| Test-scoped artifact preparation, publication, reuse, lifecycle | `runner/artifacts.py` |
| Presentation and final accounting | Collector (single writer) |

Suites never decide global CI policy, scheduling or cache semantics.

## Runner package

| Module | Responsibility |
| --- | --- |
| `runner/cli.py` | Public CLI, profiles, selection entry, exit-code contract |
| `runner/catalog.py` | TOML catalog loading/validation, `--only` resolution, expected-failure registry validation |
| `runner/scheduler.py` | Execution plan, LPT scheduling under weighted budgets, per-target private D-Bus service, cancellation, run-level fallback sweep |
| `runner/supervisor.py` | Per-target process supervision (see below) |
| `runner/isolation.py` | Private per-target environments from an explicit allowlist |
| `runner/artifacts.py` | Native artifact identity, build-once preparation, atomic publication, leases, pruning |
| `runner/collector.py` | TSV parsing, terminal-status classification, JSONL + human lines, aggregate exit |

Standard library only (Python ≥ 3.11 for `tomllib`). No third-party
packages.

## CLI contract

```
run-all.sh [--only PATTERN[,PATTERN…]] [--profile NAME] [--ui]
           [--jobs N] [--list] [--baseline]
           [--cache-mode reuse|cold|off] [--results-dir DIR]
           [--artifact-cache DIR] [--keep-work] [-v] [--quiet] [--no-color]
```

- `--only` patterns resolve in this order: exact target id; unique
  short name (exact-short wins over substring neighbours — `--only
  menu` is `js/menu`); a group name (`architecture`, `js`, `qml`,
  `static`, `cli`, `native`, `compositor`) or id prefix ending in
  `/`; a unique id prefix or unique substring. Ambiguous or unmatched
  patterns are an error (exit 2) **before** anything runs; a bad
  selection never falls back to the whole suite.
- Profiles: `headless` (default automated gate; compositor and
  manual targets are reported `SKIP` with the reason, never as
  passes), `compositor`, `all`, `benchmark`, and `clean-build`
  (the native-compilation verification set; see Native artifacts).
  `--ui` is the legacy spelling of `--profile all`.
- `--list` and `--baseline` are discovery-only: no compilation, no
  services, no execution.
- `--jobs N` caps concurrent targets. The default is the effective
  CPU count (affinity ∩ cgroup quota, bounded 1..16). Weighted
  resource units (heavy targets weigh 2, exclusive targets take the
  whole budget, native builds are serialised) always apply; an
  explicit `--jobs` may oversubscribe at most 2× effective CPUs, so
  the override never silently disables resource protection.
- `--cache-mode reuse` (default) may reuse a validated artifact from
  the persistent local cache; `cold` always builds fresh into
  run-private staging (and discards it after the run); `off` is the
  same without any cache reads or writes. `--no-cache` = `off`.
- `--results-dir` defaults to
  `~/.local/state/vibranium/test-runs/<timestamp>-<pid>`. It receives
  `results.jsonl`, per-target `logs/<id>.log` (+ `.results.tsv`),
  and (with `--keep-work`) the per-target private work roots.
- Color: status tokens are colored only on a TTY; `NO_COLOR` and
  `--no-color` disable.

### Exit status

| Code | Meaning |
| --- | --- |
| 0 | all required execution contracts satisfied |
| 1 | assertion failure, or unexpected pass of an expected failure |
| 2 | infrastructure failure: blocked required target, timeout, malformed/empty result, crash, invalid plan/selection/catalog |
| 130 | interrupted by SIGINT |
| 143 | interrupted by SIGTERM |

Signal cancellation takes precedence; infrastructure-class statuses
beat assertion failures. A selected required target that never
executes prevents exit 0.

### Terminal statuses

`OK FAIL SKIP BLOCK TIMEOUT ERROR CANCELLED EMPTY XFAIL XPASS
MALFORMED CRASH QUARANTINED_FAIL QUARANTINED_PASS` — see
`runner/collector.py: classify` for the exact precedence. `EMPTY` (no
meaningful assertions) is a failure class, so a suite that asserts
nothing can never pass silently. Expected failures live in
`expected-failures.toml`: exact target + assertion label +
failure-signature regex, with reason, owner and expiry. No entry is
currently registered.

Quarantine lives separately in `quarantine.toml`: exact target +
platform + adapter + image digest, owner, evidence, issue URL, created
and expiry (default <=14 days; 15–30 days requires `approved_by`).
Quarantined targets still execute in their scheduled shard and retain
all logs/attempts; results are reported as `QUARANTINED_FAIL`
(non-blocking, visible) or `QUARANTINED_PASS`. Expired entries fail
before execution. Exit requires N=5 consecutive scheduled full-gate
passes in the same environment recorded in the `test-history` branch
plus the §6 approval/self-review rule. No entry is currently
registered.

## Catalog

`catalog.toml` is the single authoritative registry. Validation
rejects, before execution: duplicate ids, duplicate artifact
`env_var`s, missing entry points, unknown fields (meta, target,
artifact and profile tables are strict), invalid
category/mechanism/capability/service/isolation values, unknown
artifacts/dependencies/profiles, dependency cycles, impossible
profile dependencies (a headless-profile target needing a
compositor-profile or manual target, which cannot run headless),
forbidden target `env` keys (see below), compositor targets in the
headless profile, manual targets in the headless profile, and
**unregistered executable suites** (every `*-test.sh` /
`*.test.mjs` / `*-test.py` under module `tests/` trees must be registered;
helpers, probes, fixtures, benches and demos are not suites).

Identity is the stable `id` (`<group>/<short-name>`, path-derived at
creation time but thereafter explicit — it does not change when a
file moves). Category (what contract), mechanisms (how it runs) and
capabilities (what it needs) are separate axes. `estimate_s` is a
scheduling hint only; it never affects correctness, and the catalog
is never rewritten after a run.

Execution-policy fields bind only where the scheduler consumes them:
`needs` creates real (transitive) plan dependencies — a needed target
must run and pass before its dependent starts; `exclusive` runs its
target alone (nothing else running, and nothing else starts, while
it runs); `env` adds target variables (with `{REPO}` substituted) to
the private environment, except keys that would override isolation:
the `runner/isolation.py` DROP set, `LD_*`/`DBUS_*` prefixes,
`PATH`/`QT_QPA_PLATFORM`, runner-pinned variables, and any artifact's
published env var. `self_build` has been removed: it was parsed but
never read. No suite compiles production components itself any
more: `static/text-editor-native` and
`static/audio-settings-native` declare the same prepared artifacts
as their QML/unit consumers (`text-editor`, `audio-settings`) and
fail closed (BLOCK) if the artifact plan did not provide them.

`mechanisms`, `capabilities` and `isolation` are descriptive
metadata only. They are validated against fixed vocabularies, but
selection, scheduling and isolation do not consume them: every target
receives the same private-environment construction from
`runner/isolation.py` regardless of its declared `isolation` value,
so none of these fields gates execution or grants protection.

## Scheduling

Ready tasks start longest-processing-time-first (estimate
descending, id tie-break), with backfilling: a ready task that does
not fit the remaining weighted budget is skipped in favour of later
ready tasks, so no ready task is head-of-line blocked by a heavy
one. The resource quantities are kept separate (`budgets()` in
`runner/scheduler.py`):

- **Slots** — maximum concurrently executing tasks. Default: the
  effective CPU count (bounded 1..16); an explicit `--jobs`
  replaces it. Slots are also the memory bound: at most this many
  supervised suite trees exist at once (measured peak sampled PSS
  ≈3.5 GB at 16 slots, ≈1.9 GB at 4, ≈1.4 GB at 2 on the reference
  host).
- **Weighted budget** — estimated simultaneous CPU consumption.
  A task's `weight` is the cores it plausibly saturates *while
  running*, not its duration: most suites wait on animation clocks,
  polls and protocol handshakes and weigh 1 however long they run.
  Only measured multi-core workloads weigh 2
  (`static/media-player-native`: ffprobe/ffmpeg encode threads,
  ≈1.5 cores average). Artifact builds weigh their compiler
  parallelism. An explicit `--jobs` may raise the budget to at most
  2× effective CPUs, never disabling the accounting.
- **Compiler parallelism** — `make -j` for artifact preparation
  only: 1 on ≤2 effective CPUs, 2 on ≤4, 4 above. Artifact builds
  are additionally serialised (one at a time), and are plan nodes,
  so independent tests run while an unrelated artifact builds.
- **Exclusive** targets (catalog `exclusive`) run alone.

Effective CPUs come from affinity ∩ cgroup quota, never bare
`nproc`, and are validated under real `taskset` constraint (2 and
4 CPUs), not only via `--jobs` on an unrestricted host.

Every target and artifact record in `results.jsonl` carries
`started_at`/`finished_at` (ISO-8601 UTC, ms resolution) and
`wait_ms` (ready-to-start latency), so concurrency, waiting time
and utilization are derivable directly from the record stream.
Descendant CPU time and sampled peak PSS for a whole run are
measured with `tests/shell/bench/measure.py` (subreaper wait4
rusage aggregation; PSS sampled 1/s — sampled live-PID counts are
not process-creation counts).

## Process supervision

Each scheduled task (targets and artifact builds) runs under its own
`runner/supervisor.py` process:

- The supervisor calls `prctl(PR_SET_CHILD_SUBREAPER)`. Orphaned
  descendants — daemonized, double-forked, `setsid`'d,
  environment-scrubbed — reparent to it and to no one else. Cleanup
  therefore cannot kill another concurrent target's descendants
  (the cross-target regression is `runner/supervisor` test 08/09).
- The worker runs in its own session; the supervisor tracks the
  worker by **pidfd** and every known descendant by (pid, start-time)
  identity verified from `/proc` before signalling, so a recycled
  pid is never signalled.
- Termination is bounded escalation: SIGTERM to the group and owned
  pids, a grace period, SIGKILL, then an adoption sweep of anything
  reparented to the supervisor. A target is not clean until no live
  owned descendant remains.
- Signals (SIGINT/SIGTERM/SIGHUP), per-target deadlines, spawn
  failure and normal completion all funnel through the same cleanup.
- If a supervisor itself dies without writing a result, the
  scheduler classifies CRASH and performs a bounded run-level sweep
  of only what this run demonstrably owns (recorded worker pgid +
  the target's unique run token). It never kills by executable name
  or broad process-table matching.

Guarantees and limits: uncatchable termination (SIGKILL of the
supervisor, host failure/power loss) can orphan descendants beyond
any userspace boundary; the fallback sweep covers the supervisor
SIGKILL case only for processes still carrying the run token or in
the recorded pgid. No stronger claim is made.

## Isolation

Per-target environments are built from an allowlist
(`runner/isolation.py`): private `HOME`, `XDG_*_HOME`,
`XDG_RUNTIME_DIR`, `TMPDIR`, Vibranium state/cache/runtime roots, a
private session D-Bus endpoint (started and owned by the scheduler
per target), `QT_QPA_PLATFORM=offscreen`, deterministic locale and
`TZ=UTC`. Session variables (`WAYLAND_DISPLAY`, `DISPLAY`,
`HYPRLAND_INSTANCE_SIGNATURE`, `DBUS_*`, `QT_QPA_PLATFORMTHEME`,
PipeWire/Pulse/CUPS/GVFS discovery inputs, native-binary overrides,
`LD_*`, Qt plugin paths) never reach a target. The native root
inside the environment is an empty private directory; real binaries
resolve only through this run's artifact plan (`VIBRANIUM_*_BACKEND`
env vars) and `VIBRANIUM` points at the checkout for source-relative
catalog reads. The checkout's own `src/commands/` is the only non-system PATH
entry; host-home PATH directories, including the installed
`~/.local/bin/vibranium`, are dropped. QML probes additionally get a per-probe mirror config
and portal socket (`lib/qmlprobe.sh`).
Private work roots live under a short `/tmp/vb-run-*` scratch prefix rather than the results directory, so Unix socket paths created by tests (Quickshell IPC, D-Bus, portal) stay under the 107-character `sun_path` limit; results and logs remain in `--results-dir`.

Environment hygiene is **not** a filesystem, network or process
sandbox: a test process can still open absolute paths or sockets it
constructs itself. The local runner executes trusted repository
tests; CI must provide external containment for untrusted code. No
privileged facilities are required.

## Native artifacts

Identity is the production fingerprint (`make fingerprint`:
component-relative source hashes incl. shared libraries, compiler,
flags, package versions, all `src/build/*.mk`, make version)
plus the artifact's declared make variables/targets — different
configurations never merge. Preparation builds into private staging
on the cache filesystem, validates declared outputs, and publishes
by rename; entries are then read-only. Concurrent requests for one
key serialise on an flock and re-check under the lock. Per-run
leases (pid + start-time) pin entries against pruning by other
runs; stale leases are discarded only when their recorded process
identity no longer matches a live process. A cache hit is reported
as a hit (never as a fresh compile) in the JSONL artifact records.
No suite compiles production components itself: the two former
self-building suites (`static/text-editor-native`,
`static/audio-settings-native`) consume the declared
`text-editor` / `audio-settings` artifacts under the runner
(fail-closed BLOCK when the plan did not provide them) and, when run
standalone, copy the same prepared artifact through
`lib/nativebuild.sh`. Their layout/readelf/protocol contracts are
unchanged; the audio suite's duplicate unit-test compilation was
removed (the prepared unit binary is asserted by
`native/audio-settings-unit`).

For the text-editor and audio-settings components the production
executable and the unit-test binary are **one artifact** built by a
single make invocation (`make_targets = ["all", "@BUILD@/tests/<unit>"]`,
unit binary published through the artifact's `output_env`). The
component Makefiles link the unit binary from the same
translation-unit object files as the service binary, so each shared
source is compiled exactly once per build, warm runs compile
nothing, and cold runs compile each unit once. (The bench/grapheme
manual targets keep their standalone single-shot rules; they are
not part of the regression artifact graph.)

Clean compilation is verified explicitly, through the same
preparation infrastructure with reuse disabled:

```sh
bash tests/shell/run-all.sh --profile clean-build --cache-mode cold
```

The `clean-build` profile selects the six targets whose contracts
include native compilation (`native/text-editor-unit`,
`native/audio-settings-unit`, `static/text-editor-native`,
`static/audio-settings-native`, `static/file-manager-backend`,
`static/media-player-native`); the runner rejects the profile
combined with `--cache-mode reuse`, since a cache hit would void
the verification. A preparation failure BLOCKs every dependent
target; there is no unmanaged-executable fallback under the runner.
The persistent cache defaults to
`~/.cache/vibranium/test-artifacts` (`--artifact-cache` /
`VB_TEST_ARTIFACT_CACHE` override) and is test-scoped: it never
touches installed generations, production locks or user binaries.
A cancelled or killed build cannot publish, so its staging tree
remains; preparation collects staging trees older than two hours
(well past the 15-minute build deadline) for that component.
Remote executable-cache reuse is deferred; CI builds from the
tested revision.

## QML probes

One Quickshell process per probe (no persistent multi-probe runtime,
no production reset APIs). Protocol: `##KV## key=value` observations,
exactly one `##DONE##`, optional `##ERROR##`. `qp_run` validates the
completion record (one DONE, no malformed KV, no observation after
DONE, no `##ERROR##`) and writes a `.meta` completion record.
`qp_get` on a missing key returns a sentinel that satisfies no
assertion (present-but-empty still returns empty; `qp_probe_ran`
distinguishes presence). Probes step on observable completion
boundaries — listing loaded, animation settled on target, export
retired, transfer row landed — with bounded polls, never fixed
sleeps as synchronisation.

When `qp_run` completes, the observation stream is parsed **once**
(pure bash, no subprocess) into associative arrays
(`_QP_VALS`/`_QP_PRESENT`, last emission wins, same structural
rules as the completion validation). `qp_get` and `qp_probe_ran`
then read from memory and launch no external process per lookup;
values are stored as data only — never eval'd or written as shell
code. Measured on `qml/textinput` (546 assertions): 727 → 162
execve calls under strace, the remainder being one `qs` start, the
completion-validation awk, and the pre-existing DONE poll loop
(grep+sleep per 50 ms poll while the probe runs — not a lookup).

## Result accounting

Each target record separates the harness rows from the checks
executed inside wrapped binaries/suites, using structured fields
(never counts scraped from human-readable detail text):

- `passed`/`failed`/`skipped`/`assertions` — harness TSV rows.
- `internal_kind` (`native` | `template` | `selftest` | ""),
  `internal_checks`, `internal_failed`, `internal_skipped` — checks
  executed inside a wrapped native unit binary
  (`wrappers/native-unit.py`, kinds `native`), the template-engine
  suite (`wrappers/template-engine.sh`, `template`), or a runner
  self-test (`selftests/*-test.py`, `selftest`; unittest cases run).
- `wrapper_rows`/`wrapper_failed_rows` — harness rows a wrapper
  emitted only to report that internal summary (native wrapper:
  summary row plus one row per reported failure line).
- `total_checks`/`total_failed`/`total_skipped` — underlying
  verifications executed:
  `assertions − wrapper_rows + internal_checks` (likewise failures;
  wrappers emit no skip rows), so wrapper summaries are never
  double-counted with the checks they summarize.
- Target-level outcomes remain the `status` counts; the run summary
  record carries both the harness assertion totals and
  `internal_checks`/`verifications` breakdowns.

Wrappers report counts through a JSON sidecar next to the TSV file
(`runner/collector.py: write_internal_counts`); the scheduler
validates it before use. Accounting is fail-closed: a malformed
sidecar, wrapper rows exceeding the TSV rows they claim to
summarize, or a wrapped suite reporting zero internal checks
(wrapped suites and self-test mains also fail themselves in those
cases) yields `MALFORMED`/`EMPTY`, never a silent pass.

## Compositor-dependent suites

`menu-nested-live`, `menu-result-fade`, `menu-result-geometry`,
`menu-dropdown-scrolloff`, `menu-lib-live`, `launcher-keys-live`,
`menu-dynamic-flow-live` are registered under the `compositor`
profile. The headless profile reports them `SKIP` with the reason.
Explicitly selecting them (or `--profile compositor`/`--ui`) reports
`BLOCK`: the isolated runner has no private compositor automation
(deferred to a separate assignment) and never attaches to the user's
resident shell. They are not deleted and not counted as passed.

## Known limitations (deferred)

Accepted limitations of the current infrastructure, recorded so they
are not mistaken for regressions:

- At full 16-slot concurrency, aggregate descendant CPU (~590–603 s
  on the reference host) exceeds the 550 CPU-second aspiration; the
  same tree measures ~380–410 CPU-s at ≤4 slots. The remainder is
  per-probe Quickshell startup plus higher system CPU under full
  concurrency; no required target was excluded to meet the number.
- The QML completion poll loop still launches `grep`+`sleep` per
  50 ms poll while a probe runs. It is a wait mechanism, not a
  per-lookup cost (`qp_get` itself launches nothing).
- `static/file-picker-portal` showed one idle/kill timing failure
  under load that has not recurred; the fixture carries poll-detail
  diagnostics (`idleKeptAliveWhilePresentedDetail`,
  `killSurfacedDetail`) for a recurrence.
- Some suites remain in Bash where measurement showed no
  proportionate migration benefit (`static/media-player-motion`
  in-process string work, `static/ipptool`,
  `static/file-manager-backend` wait-bound wall time).
- Fingerprint residuals (see `src/build/component.mk`): external
  `-I` directories contribute only direct `*.h` files (512-entry
  cap, non-recursive); symlink-directory sources contribute entry
  names only; a tool swap preserving its first `--version` line is
  not detected.
- TextInput caps: frame coalescence beyond ~220 ms can still defeat
  the same-turn discriminator; documented in the driver
  (`src/ui-kit/Vibranium/Common/Ui/tests/component/textinput-test.sh`).
- Supervisor containment beyond the token/pgid fallback sweep
  (see Process supervision) and private compositor-based testing
  (see Compositor-dependent suites) remain deferred.

## CI

`.github/workflows/test.yml` runs one automated headless job
(`Headless (Arch, cold)`) on a GitHub-hosted Ubuntu runner.
Dependency provisioning and test execution are separate privilege
domains: the workflow builds a disposable Arch dependency image
locally in the run — `ci/Dockerfile` pins the official base image by
full digest, the Arch Linux Archive snapshot date, and the complete
package manifest (`README.md` "CI" holds the inventory, the update
procedure and the exact local reproduction command) — and then starts
a fresh container from it as an unprivileged UID/GID with dropped
capabilities, `no-new-privileges`, no network, a read-only checkout
and writable scratch/results mounts only. No token or host
environment enters the test container; checkout credentials are not
persisted; permissions are `contents: read` under standard
`pull_request` semantics.

The Python runner remains the sole authority for selection,
execution, resource management and classification: CI invokes
`bash tests/shell/run-all.sh --cache-mode cold` with an explicit
`--results-dir`, so every native artifact is compiled from the tested
revision in the run (the cold headless profile already exercises all
five artifact definitions and their output contracts; no separate
compilation job exists). The runner's init-style stdout is the live
log, fenced with the runner's `::stop-commands::` mechanism (a
host-generated per-step token that never enters the container) so
test output cannot become workflow commands in any form — a leading
`::` text filter is bypassed by leading whitespace (the runner trims
it), the legacy `##[name]` form anywhere in a line, and bare-CR line
splits; the raw stream is kept unmodified in the artifact. Because
the runner's numeric UID/GID normally has no passwd/group entry in
the image and `dbus-daemon` refuses to start for an unresolved uid
(rootless Podman's keep-id synthesis masks this locally; Docker does
not synthesize one), the workflow materializes the image's
passwd/group plus an entry for the runner identity and binds them
read-only over `/etc/passwd`/`/etc/group`. Symlinks under the result
and diagnostic directories are scrubbed host-side before upload
(`upload-artifact` dereferences symlinks). `ci/summary.py` —
stdlib-only, consuming the authoritative
`results.jsonl` records and escaping every result string — runs
inside the same disposable container to produce the job summary;
missing/malformed/incomplete results are reported as such, never as
a fabricated pass. The `test-results` artifact (14-day retention)
carries results, logs, TSVs and recorded package/platform
diagnostics, including for provisioning failures.

Isolation limits are unchanged: the runner's per-target environment
hygiene is not a sandbox, and CI containment is the VM plus container
boundary. A successful local container run does not by itself prove
hosted Docker behaviour (rootless Podman with `--userns=keep-id`
locally vs rootful Docker with the runner's UID/GID on the VM).
