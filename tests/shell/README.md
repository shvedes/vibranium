# `tests/shell/` — the Vibranium shell test suite

Exhaustive, headless tests for the Quickshell shell in `shell/`. Every suite
runs without a compositor, a display, or a network.

```sh
bash tests/shell/run-all.sh                    # headless profile (default gate)
bash tests/shell/run-all.sh --list             # catalog targets (no execution)
bash tests/shell/run-all.sh --only menu,unitgate -v
bash tests/shell/run-all.sh --only qml/file-manager-windows
bash tests/shell/run-all.sh --only js/         # a whole group
bash tests/shell/run-all.sh --jobs 8           # bound the parallel budget
bash tests/shell/run-all.sh --profile compositor   # BLOCKs (see below)
bash tests/shell/run-all.sh --ui               # legacy spelling of --profile all
bash tests/shell/run-all.sh --baseline         # expected-failure registry (none)
bash tests/shell/run-all.sh --cache-mode cold  # rebuild native artifacts fresh
bash tests/shell/run-all.sh --profile clean-build --cache-mode cold  # verify clean native compilation (6 targets)
bash tests/shell/run-all.sh --results-dir ./test-results
bash tests/shell/suites/js/menu.test.mjs       # one suite, directly
```

The runner is the Python package in `runner/` behind that launcher;
`ARCHITECTURE.md` in this directory is its contract (catalog,
supervision, isolation, artifacts, exit codes). `--list` and
`--baseline` are discovery-only: no compilation, no services, no
execution. An invalid `--only` selection is an error before anything
runs — it never falls back to the whole suite.

The default profile is `headless`: the eight compositor-dependent
suites (`menu-nested-live`, `menu-result-fade`, `menu-result-geometry`,
`menu-dropdown-scrolloff`, `menu-lib-live`, `launcher-keys-live`,
`menu-dynamic-flow-live`, `clipboard-service`) are reported `SKIP` with the reason, and the
two manual benchmark/demo targets likewise. They are never counted as
passed. Explicitly selecting a compositor suite (or `--profile
compositor` / `--ui`) reports `BLOCK` and exits 2: the isolated runner
has no private compositor automation yet (deferred) and never attaches
to the user's resident shell.

Current state (final validation of the performance round, plus the
CI `runner/summary` self-test): **256
executed headless targets, 51,705 harness assertions passed plus
25,038 internal wrapped checks (76,734 total verifications), 0
failed** — **~65 s warm at `--jobs 16`** (591–601 descendant CPU-s,
repeated) and **174 s at `--jobs 4`** (404 CPU-s) on this 16-core
host; under real CPU constraint (`taskset`) **152 s on 4 CPUs** and
**303 s on 2 CPUs**, all five native artifacts cache hits
(0.2–0.5 s fingerprint resolution each) on warm runs. No suite
compiles production components itself any more: the text-editor and
audio-settings service+unit binaries are single prepared builds
with shared translation units, clean compilation is verified by
`--profile clean-build --cache-mode cold`, and the wall clock is
set by the native backend groups (`static/file-manager-backend`
~42 s — the backend suite is wait-bound: 40 s wall vs 5.6 CPU-s).
Descendant CPU and sampled peak PSS (≈3.5 GB at 16 slots, ≈1.9 GB
at 4) are measured with `tests/shell/bench/measure.py`; concurrency
and waiting time are derivable from the `started_at`/`finished_at`/
`wait_ms` fields in `results.jsonl` (see `ARCHITECTURE.md`).

There is no baseline waiver: `expected-failures.toml` registers **no**
expected failures, and every selected target is expected to run and
pass. Any failure is a regression (exit 1) or an infrastructure
failure (exit 2).

## What is covered

| Area | Suites | What it tests |
| --- | --- | --- |
| Pure JS libraries | 98 | every `.pragma library` file, every exported function, plus the seven drop-in launcher plugins |
| QML components, live | 99 | 28 `common/ui` components driven across event-loop turns, plus `UnitGate`, `Registry`, `Bus`, `Paths`, `FilePresence`, the split File Manager probe groups |
| Architecture | 4 | the four-layer import contract, every import edge, module declarations, and the assertion kit itself |
| Static data | 42 | the 52-unit boot catalog, the nine IPP templates, lint baseline, shipped assets, the settings catalog, the themes, the File Manager native backend |
| CLI | 11 | the node CLI over the Hyprland config editor, as a subprocess |

The pure-JS libraries are the bulk of the shell's logic — about 13,400 lines
under `shell/`, all written to be unit-drivable. They are covered exhaustively
rather than sampled: a suite asserts coverage of its own library's export list
at the end, so dropping a function makes the suite red.

## How deep is it, honestly

Measured rather than estimated. The pure-JS figure comes from instrumenting
`node:vm` to record every file the JS suites actually *evaluate* — not from
grepping the suites for a filename, which a single comment can fake.

| Subject | Covered | How |
| --- | --- | --- |
| `.js` libraries | **98%** | every exported function, in a node `vm` |
| `.qml` behaviorally exercised | **32/272 (12%)** | constructed in a live Quickshell, driven, result read back |
| `.qml` statically analysed | **272/272 (100%)** | imports, module declarations, lint, construction |
| Launcher plugins | **7/7** | through the real `PluginInstance.qml` host contract |
| Settings catalog | 32 config entries | `suites/static/settings-catalog-test.sh` |
| Themes | 44 | `suites/static/themes-test.py` |
| JS engine load | 64/64 libraries | every `.pragma library` file imported by a live Quickshell, `suites/static/js-engine-test.sh` |

**The honest headline is the QML line.** Every `.qml` file is checked for import
correctness, module-boundary correctness, `singleton` declaration agreement, and
clean construction — but only a handful are *behaviorally* exercised, meaning
something is constructed, something is changed, and the result is read back.

`common/ui` is now behaviorally covered in full — all 28 components, which is
the whole component layer. The earlier 3% was a real gap and closing it is what
found most of the defects in `KNOWN_ISSUES.md`: a `fail()` that forgets to
re-mask a password, a `wrap: false` that wraps anyway, a gridline loop that
freezes the config on a wide domain.

What is still uncovered is the *feature* layer rather than the component layer:
`features/` has 132 files, of which the JS libraries are tested but the QML
surfaces around them (the panel, island and dropdown compositions) are
structurally analysed only. That is the biggest remaining gap.

### What can still be added

Ordered by value per unit of effort:

1. **Behavioral probes for the feature surfaces.** The 132 files under
   `features/` are covered structurally and, where the logic is in a JS
   library, behaviorally through that library. The QML compositions around
   them — `features/launcher/AppLauncherPanel.qml`, the bar's island and pill
   wiring, `features/wallpaper/WallpaperView.qml`, the OSD — are not. Same
   harness, same pump; this is simply the largest untouched surface left.
2. **State-machine probes for the untested `common/` singletons.** `Exec`,
   `Idle`, `RequestGate`, `Watch`, `SecretStore`, `ProcessRegistry`,
   `AudioNodes`, `Theme`, and the QML half of `common/collections/`
   (`OptimisticSet`, `KeyedModel`, `ListFrameState`). Same shape as the
   `UnitGate` and `Registry` probes, so they are the cheapest remaining win.
3. **Real synthesised input.** Every `MouseArea`/`Keys.onPressed` handler in
   the component layer is currently untestable: QML offers no way to post a key
   or mouse event without a compositor, so the suites assert the routing
   properties those handlers read and skip the handler itself. A
   `QTest`-backed path, or a Quickshell build with a test injection point,
   would close this.
4. **`qmltestrunner` suites.** The binary and the `QtTest` module are both
   installed, so `TestCase` with async `tryCompare`/`wait` and key/mouse
   simulation is available — but only for components that avoid Quickshell's
   C++ types, because `quickshell-coreplugin` is linked into the `qs` binary and
   no other Qt app can load it. That rules out nearly every component in this
   tree, since they transitively import `Quickshell`. Worth it for new
   standalone fixtures, not for retesting the shell.
5. **Generated property tests** over the JS libraries, with a seed and a
   shrinking loop. The one thing that would find bugs the hand-written cases
   miss — at the cost of a fuzzer harness, and non-reproducible output unless
   the failing seed is pinned into the suite.

Not reachable here at any effort: rendered pixels, presentation latency, real
input routing from a compositor, second-output geometry, and anything behind a
PAM, polkit, PipeWire or CUPS daemon.

## Testing the UI headlessly

Yes — and this is the part that is easy to underestimate. `QT_QPA_PLATFORM=
offscreen` suppresses the **render** loop, not the binding, layout or animation
passes. A real component in a real scene can therefore be asserted on:

```qml
Chip { id: chip; text: "abc"; boxed: true }
// chip.implicitWidth evaluates. The layout pass ran.
```

`suites/qml/ui-test.sh` does exactly that against the real `common/ui`
components, and asserts the things a source read cannot reach:

- **Layout as a function of input.** `Chip` is `35.84` wide with the box on;
  dropping the box removes exactly `2 * Ui.s` (`16`). That is the padding term
  in the source being *measured* rather than read.
- **Derived state.** `ProgressBar.clamped` is `100` for `250` and `0` for `-40`;
  `CheckBox.boxSize` defaults to `14` and honours an explicit `size`.
- **Signals.** `Toggle.toggle()` emits `toggled` exactly once carrying the new
  value, and a disabled `Toggle` does not move.
- **An animation sampled *in flight*.** `Chip` drives its colors through
  `Behavior on color { ColorAnim {} }`. Reading the color on three successive
  event-loop turns gives three distinct values whose alpha moves monotonically
  — `0.882 → 0.765 → 0.647`. If the animation were not wired and a value were
  snapping to its target, the first sample would already equal the last, and
  that is what the assertion checks.
- **A real event loop.** The probe steps through four `Timer` turns instead of
  reading everything synchronously, which matters: the chip's width at
  `Component.onCompleted` (`35.84`) is *not* the width it actually uses
  (`37.56`), because the label's implicit width needs a layout pass first. A
  synchronous snapshot would assert a value the component never has.

That last point is the general lesson for this tree: anything driven by a
`Behavior`, a `Connections`, or a binding that depends on a font or the theme
needs an event-loop turn before it is read, and a probe that samples
immediately gets a plausible wrong answer rather than an obvious failure.

## Layout

```
tests/shell/
  run-all.sh            thin launcher -> runner package (Python 3.11+)
  ARCHITECTURE.md       runner contract: catalog, supervision, isolation, artifacts, exits
  catalog.toml          the declarative target registry (validated before execution)
  expected-failures.toml  precise xfail registry (currently empty)
  runner/               cli, catalog, scheduler, supervisor, isolation, artifacts, collector
  selftests/            runner regression suites (runner/* catalog targets)
  wrappers/             template-engine and native-unit adapters to the TSV transport
  KNOWN_ISSUES.md       verified product defects, severity-ordered
  lib/
    lib.sh              paths, the Quickshell/Qt platform gate, trap_add, and
                        the shared whole-tree lint baseline
    harness.sh          bash assertion kit, file assertions, bounded details
    nativebuild.sh      thin adapter onto the runner artifact manager
    qmlloader.mjs       node loader for QML .pragma library scripts
    assert.mjs          JS assertion kit
    qmlprobe.sh         headless Quickshell probe runner
  suites/
    architecture/       layer rules, import resolution, qmldir, the kit itself
    js/                 one .test.mjs per library area
    qml/                one probe .qml plus its driver, per component area
    static/             boot catalog, ipptool, qmllint, assets, catalog, themes,
                        js-engine (load every JS library in the engine)
    cli/                the Hyprland editor CLI
```

Registration is declarative: every `<name>-test.sh` /
`<name>-test.py` / `<name>.test.mjs` under `suites/` must appear
in `catalog.toml` (validation rejects unregistered suites before
anything runs), plus the template-engine, native-unit and runner
self-test targets that live outside `suites/`. A target's
**identity** is its stable catalog
id (`qml/context-menu`, `static/context-menu`), which keeps
same-named suites apart; the short name remains a `--only` handle
only when unique — `--only menu` is `js/menu`, and an ambiguous short
name is an error naming the qualified ids. `bench/` and `demos/` are
manual-profile targets, never regression coverage. A suite that
records **no meaningful assertions** is reported `EMPTY` and fails
the run (exit 2) — a suite that asserts nothing has not demonstrated
anything, and that must never be able to pass silently.
`suites/architecture/harness-test.sh` exists for the same reason one level up:
it tests the kit, so a broken harness cannot report a green run.

## How each kind of suite works

### JS library suites — `suites/js/*.test.mjs`

A `.pragma library` file is not a node module: it has no exports, and its
`.import "x.js" as Y` lines are QML syntax. `lib/qmlloader.mjs` reproduces
both rules, giving each library its own `vm` context the way `QJSEngine` does,
so a `var` in one library cannot collide with the same name in another.

`lib/assert.mjs` is the assertion kit, deliberately shaped like the bash one:
same `section`/`group` vocabulary, same TSV result file, same
`PASS`/`FAIL`/`SKIP` vocabulary.

### QML probes — `suites/qml/`

A QML singleton cannot be unit-tested from node, but it can be *observed* from
a live Quickshell. `lib/qmlprobe.sh` mirrors the shell tree into a throwaway
config directory, evaluates a probe that imports the real `qs.*` modules, and
kills the process as soon as the probe prints its sentinel — about 110ms per
probe.

The protocol a probe follows:

```qml
console.log("##KV## " + key + "=" + value)   // one per observation
console.log("##DONE##")                       // exactly one, last
```

`qp_run` validates the completion record (exactly one `##DONE##`, no
malformed KV, no observation after DONE, no `##ERROR##`) and writes a
`.meta` record, so a probe that fails to construct, times out, or
prints DONE from an error path is a failure, not an empty pass.
`qp_get` on a key the probe never printed returns a sentinel
(`__QP_MISSING__:<key>`) that satisfies no assertion — present-but-empty
still reads empty, and `qp_probe_ran` distinguishes the two. The last
emission of a key wins, so an initial clean error value overwritten on
a failure path reports the failure.

`Qt.quit()` and `Qt.exit()` are both no-ops in this configuration, which is why
the sentinel-and-kill protocol exists rather than a clean exit.

### Static and architecture suites

These read the tree as text. They need no Quickshell, so they run anywhere.
Every one of them resolves the edges it asserts on rather than counting files,
and several carry deliberate non-vacuity guards — a layer rule that passes
because the resolver found nothing is worse than no rule at all.

## The runner

Status lines are emitted the moment a target's result is final, one
per reportable target, and the same record goes to `results.jsonl`
(schema v1: run id, profile, status, assertion counts, duration,
exit code, reason, log path, artifact outcomes). There is no final
table and no cursor manipulation; logs stay in the results directory.

| Status | Meaning |
| --- | --- |
| `OK` | executed and passed |
| `FAIL` | assertion failure |
| `SKIP` | excluded by the selected profile, with the reason (never a pass) |
| `BLOCK` | a selected required target cannot execute here (incl. compositor suites) |
| `TIMEOUT` / `ERROR` / `CRASH` / `MALFORMED` / `EMPTY` | infrastructure-class failures (exit 2) |
| `CANCELLED` | interrupted before finishing |
| `XFAIL` / `XPASS` | precisely-authorized expected failure / its unexpected pass (exit 1) |

Exit codes: 0 satisfied, 1 assertion failure or XPASS, 2
infrastructure/blocked/timeout/malformed/empty/invalid plan, 130
SIGINT, 143 SIGTERM. Signal cancellation wins over other classes;
infrastructure beats assertion failure.

Scheduling is dependency-aware longest-processing-time-first under a
weighted budget derived from effective CPUs (affinity ∩ cgroup
quota): heavy targets weigh 2, exclusive targets take the budget,
native builds are serialised with compiler parallelism 1/2/4 by CPU
count (schedulable on 2 CPUs). `--jobs N` caps concurrent targets;
an explicit override may oversubscribe at most 2× effective CPUs in
weighted units. Every target runs under its own supervisor process
(child subreaper, pidfd-tracked worker, bounded TERM→KILL cleanup of
its own descendant tree only — see `ARCHITECTURE.md`).

## Writing a suite

Source the kit, use its assertions, and end with `t_summary`:

```bash
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"

t_init "my-thing" "what it covers"
t_section "a behavior cluster"
t_eq "a label" "expected" "$actual"
t_summary
```

`require_qs` applies the platform gate, which pins **Quickshell 0.3.2 / Qt
6.12.1** and calls `t_block` on a mismatch — an unrunnable suite is never
reported as a pass.

Three assertion kinds are worth knowing about, because they are what keeps a
suite honest:

- `t_note` records an observation that is not an assertion — a documented
  difference from the shell README, a host-dependent value. Notes are counted
  separately so they can never be mistaken for coverage.
- `t_skip` marks behavior that is explicitly unverified, with a reason. A skip
  is never a pass; it is a visible gap in the total.
- The qml helpers `qp_probe_ran <key>` distinguishes "the value was empty" from
  "the probe never got that far" — the difference between a wrong value and a
  broken singleton.

## Platform gate

Suites that need a live Quickshell are pinned to **Quickshell 0.3.2 /
Qt 6.12.1** (`lib/lib.sh`). `hasVersion()` is not accepted as a substitute: it
does not verify patch releases. A different pair fails the gate rather than
being assumed compatible.

## Performance and diagnostics

- **Failure detail is bounded, not quadratic.** `harness.sh` escapes at most
  20 lines / 4 KiB of a failing value before quoting it, so a 1000-assertion
  suite that dumps a whole source file cannot make the report grow
  quadratically. `t_no` uses the same bounded head.
- **File assertions read once.** `t_file_contains`, `t_file_not_contains` and
  `t_file_match` take a path, so a suite can check source properties without
  reloading the file per assertion.
- **Native artifacts are prepared once by the runner.** Identity is the
  production `make fingerprint` (component-relative sources, compiler,
  flags, package versions, all `src/build/*.mk`, make version) plus
  declared make variables; builds publish atomically into a read-only
  cache and resolve in ~0.05–0.27 s warm (File Manager cold build ~31 s).
  Suites receive binaries only through the run's artifact plan
  (`VIBRANIUM_*_BACKEND` env), never from a developer build dir;
  `lib/nativebuild.sh` is a thin copy adapter onto the same manager.
  `--cache-mode cold|off` disables reuse; a cache hit is reported as a
  hit, never as a fresh compile.
- **Probes are condition-driven.** Fixed `sleep`s and one-turn samples were
  replaced with bounded waits on the state under test (scroll movement, reveal
  progress, history push, focus opacity). Two animation samples that timed
  turn indices were removed or made relational; fixed geometry (pane widths,
  positions) became equal-width/adjacency invariants.
- **Isolation and cleanup.** Every suite registers cleanup with `trap_add`
  because bash keeps one EXIT trap; `qp_setup` no longer registers its mirror
  cleanup inside a command substitution; a reused `STATE_DIR` is released
  before the next section claims the variable.

## CI

`.github/workflows/test.yml` (`Tests`, job `headless`) runs the
complete cold headless profile on push/PR to `master` and on manual
dispatch. One job, no matrix: native artifacts are built cold from the
tested revision by the runner itself, except the git-ignored
`Vibranium.Host` QML plugin that the shell imports: a step before the
tests builds it in the same container and binds it read-only over
`qml/Vibranium/Host`. The compiler runs through
`ccache`, whose directory is kept in the GitHub Actions cache. Runs on
`master` write it and pull requests only read it. Hit rates are in
`diag/ccache.txt` of the `test-results` artifact.

**Environment definition.** `ci/Dockerfile` is the single
authoritative definition of the base image digest
(`docker.io/library/archlinux@sha256:0324bd70…e6c6917` — always the
full manifest digest, never a truncated prefix or floating tag), the
Arch Linux Archive snapshot (`2026/12/10`, signature verification on,
no rolling fallback), the complete package manifest, and the
unprivileged `tester` user. To update a pin: resolve the new full
digest, replace the snapshot date, rebuild, and run the full cold
profile in the new image before committing.

| Dependency group | Why |
| --- | --- |
| Python ≥ 3.11 (stdlib `tomllib`), Node.js | runner, JS suites, CLIs under test |
| Quickshell 0.3.2 + Qt 6.12.1 (`qt6-multimedia`, `qt6-imageformats`, …), `qmllint` at `/usr/lib/qt6/bin/qmllint` | platform gate (`lib/lib.sh`) |
| `clang`/`clang++`, `make`, `pkg-config`, headers per `PKG_DEPS` in each `src/apps/*/Makefile`, optional features included (gio, libmediainfo, libarchive/liblzma/libzip, vips, cups incl. `cups.pc`, libpipewire/libspa/wireplumber, libpulse, libavformat/codec/util/swscale, ffmpegthumbnailer) | native artifacts build with the same optional features as a development machine |
| `dbus`, `glib2` (`gdbus`), `gvfs`/`gvfs-mtp`, `udisks2` | private buses, portal and File Manager remote layers |
| `xdg-desktop-portal` + `-gtk` (frontend `/usr/lib/xdg-desktop-portal`), `python-gobject`, `python-dbus` | `static/file-picker-portal` fixture, D-Bus clients in `cli/vibranium-race`, `qml/media-player-standalone` and `native/host-unit` |
| `wayland-protocols` | the `file-picker-portal` and `screenshot` artifacts |
| `ripgrep` | `static/no-workarounds` source scan |
| `ffmpeg`/`ffprobe`, `gpu-screen-recorder` (`gsr-cli`), `mediainfo`, `lua`, `jq`, `git`, `file`, `tar` | assorted suites and fixtures |
| `fontconfig`, `noto-fonts` | deterministic effective font (`fc-match` recorded in CI diagnostics) |

**Provisioning vs execution.** Building the dependency image is the
only root step, and it happens at image-build time. The test container
starts with an explicit unprivileged UID/GID (the runner's), dropped
capabilities, `no-new-privileges`, no network (loopback stays up for
the local D-Bus/Unix-socket/loopback fixtures), a read-only checkout
bind mount, and writable scratch/results bind mounts only — no
token, credential or host environment is passed in, and the checkout
is fetched with credential persistence disabled. Results land in
`--results-dir` on the scratch mount, owned by the runner UID. Two
host-side details matter: the runner's numeric UID/GID usually has
no passwd/group entry in the image, and `dbus-daemon` will not start
for an unresolved uid (Podman's keep-id synthesis masks this in the
local reproduction below; Docker does none), so the workflow binds a
materialized passwd/group carrying the runner identity read-only
over `/etc/passwd`/`/etc/group`; and repository-influenced stdout
streams are fenced with `::stop-commands::` (host-generated token)
rather than a leading-`::` filter, which leading whitespace, the
legacy `##[…]` form and bare-CR splits all bypass.

**Local reproduction** (rootless Podman; on the hosted runner the
same commands run under Docker without `--userns=keep-id`, with the
runner's UID/GID passed directly):

```sh
podman build --tag vibranium-ci-deps:test --file ci/Dockerfile .
mkdir -p /tmp/vb-ci/home /tmp/vb-ci/results /tmp/vb-ci/diag \
  /tmp/vb-ci/host-plugin qml/Vibranium/Host
podman run --rm --userns=keep-id --user "$(id -u):$(id -g)" \
  --network none --cap-drop ALL --security-opt no-new-privileges:true \
  -e HOME=/scratch/home \
  -v "$PWD:/repo:ro" -v /tmp/vb-ci:/scratch --workdir /repo \
  vibranium-ci-deps:test \
  make -C src/lib/host stage-qml-plugin \
    BUILD_DIR=/scratch/host-build QML_STAGE_DIR=/scratch/host-plugin
podman run --rm --userns=keep-id --user "$(id -u):$(id -g)" \
  --network none --cap-drop ALL --security-opt no-new-privileges:true \
  -e HOME=/scratch/home -e PYTHONDONTWRITEBYTECODE=1 \
  -v "$PWD:/repo:ro" -v /tmp/vb-ci:/scratch --workdir /repo \
  -v /tmp/vb-ci/host-plugin:/repo/qml/Vibranium/Host:ro \
  vibranium-ci-deps:test \
  bash tests/shell/run-all.sh --cache-mode cold \
    --results-dir /scratch/results --no-color
```

**Results.** The job summary is generated by `ci/summary.py` from
`results.jsonl` inside the same container (repository code never runs
on the host side) and appended to the GitHub step summary; the
`test-results` artifact (14-day retention) carries `results.jsonl`,
per-target logs and TSV records, the recorded environment/package
versions, the raw test stdout and the build log. The test step's exit
status is the job result; the summary/upload steps run `always()` and
never mask it.

**Security boundaries and limitations.** `pull_request` semantics
only (never `pull_request_target`), `contents: read`, no secrets.
Isolation is the hosted VM plus this container boundary; the
runner's per-target environment hygiene is explicitly *not* a
sandbox (see `ARCHITECTURE.md`). Known environmental edges, all
covered by suite-local fixtures rather than host access: no FUSE and
no UDisks2 system service in the container (the File Manager backend
suite owns a private pair of buses for its network/diagnostics reads
and a mock IPP scheduler for functional printing), font-metric
differences (the FunctionGraph header height is asserted as a
relation to the effective font's line height, not a pinned pixel
value), and loopback-only networking (no test requires external
network). Hosted-runner behaviour is not proven by the local Podman
reproduction — the first hosted run after merge is the validation
of the Docker-on-VM path.

## What cannot be verified here

Stated so nobody reads a skip as a pass. All of it is environmental, and every
one of the 71 skipped assertions in the suite carries its reason inline.

- **No compositor, and no screens at all.** `Quickshell.screens` is *empty*
  under `offscreen` - not one virtual screen - so `Ui.primaryScreen` is `null`
  and every per-screen surface is untestable. Multi-output geometry, screen
  hotplug and nested-compositor behavior are source-level only.
- **No window backend.** `PanelWindow`-backed types cannot be constructed:
  `IslandHost` and `ScrimWindow` both fail with "No PanelWindow backend loaded",
  at component-compile time, so a probe that merely *mentions* one never
  loads. `suites/qml/host-button-test.sh` therefore reads the **real**
  `IslandHost.qml` over `XMLHttpRequest` and rewrites only the window surface -
  the root type, twelve window/layershell property lines, one handler, and the
  `HyprlandFocusGrab` block (removed so the suite can never dispatch a real
  focus grab at the user's compositor). Every function, the `Card`, the `Loader`
  and the `Connections` are the file's own bytes, and the probe self-reports
  what it dropped so a source change it no longer understands fails loudly.
  That is a real caveat: those assertions are on a modified copy, and the
  window-only behavior is not asserted at all.
- **No synthesised input.** QML offers no way to post a key or mouse event
  without a compositor: `MouseArea.clicked()` throws `Insufficient arguments`,
  and `containsMouse` / `containsPress` / `AbstractButton.pressed` are
  read-only platform state that stays false. Every hover, press, key and wheel
  handler is therefore skipped, with the *routing* properties those handlers
  read asserted instead. That is 41 skips, and it is the largest single gap in
  the component coverage.
- **No PipeWire daemon.** Tracker unbinding is unverifiable, and the audio
  service's PipeWire-dependent behavior is not exercised.
- **No PAM agent, polkit agent or credential store.** The polkit and lock
  surfaces are covered structurally, not by an actual authentication.
- **No cupsd and no printer.** The IPP suites read the request templates, the
  caller and the parser, and cross-check them. `ipptool` is never invoked:
  `services/system/ipptool/README.md` forbids sending a real request as
  verification. There is no live IPP round trip.
- **No network.** The weather provider fetches in `Weather.qml` are not
  exercised; the pure halves of its model are.
- **First-frame presentation latency is unmeasurable.** `QT_QPA_PLATFORM=
  offscreen` drives no render loop, so only a construction-to-layout proxy
  exists.
- **Binding re-evaluation timing is not measured.** The probes read singletons
  imperatively, and the runner kills the process on the sentinel, so whether a
  `readonly property var x: Singleton.latest(...)` binding re-evaluates on
  publish is out of reach. The value a read returns is covered.

## Findings

Defects and doc/code drift live in **[`KNOWN_ISSUES.md`](KNOWN_ISSUES.md)**,
severity-ordered, each with a reproduction and the suite that pins it. Every
entry there was independently reproduced before being written down; several
plausible claims from the review did not survive that and were dropped.

**38 findings: 7 high, 14 medium, 17 low.** Two thirds came from the
behavioral QML component suites, which is the argument for having them.

The high ones:

- **`PasswordBox.fail()` does not re-mask.** A user who reveals their password
  and then gets it wrong leaves it painted in the clear on the lock screen
  until they type or cancel — `LockscreenSurfaceView.qml:99-101` is the whole
  failure path and never calls `clear()`.
- **`FunctionGraph` draws one gridline per integer of domain, uncapped.** A
  wide enough domain never returns from the first repaint, which with
  `Canvas.Immediate` is a multi-second freeze per keystroke.
- **`Paths.cacheHome`** writes the drun cache where the next session will not
  read it.
- **`PrintersLib`** drops every `1setOf` attribute from real IPP output.
- **`MenuLib.guardLine`** emits `if { true;; }` for a config-authored trailing
  `;`, which breaks the guard answer for *every* row, because the guards are
  batched into one run.
- **`HyprlandEditorCli`** writes 15 lines to stderr on the usage path, so a
  caller keying on the documented one-line stdout cannot tell a usage error
  from a launch that never happened.

The suite records what it found rather than only what it asserts. `t_note`
lines carry a surprising-but-correct behavior with its reason, and the suites
pin each known defect as it currently is, with a comment saying why it is
wrong, so a fix turns a suite red and forces the record to be updated instead
of passing silently.

`shell/README.md` also documents several results that have drifted and are now
measured rather than assumed — the lint warning total (167, not 173), the
`unresolved-type` list (5, not 4; `AuthFlow` is missing from it), the weather
icon set (16, not the 15 two files claim) and the `ImageExts` table size (22,
not 21). The full list is in `KNOWN_ISSUES.md` section 16.
