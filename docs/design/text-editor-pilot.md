# Text Editor pilot (M8/M9)

This record covers the Phase 2 pilot on `app/text-editor`: the CMake build,
generated QML module metadata, typed bridge API, behavior checks, mutation
sample, and the measured evaluation. The baseline is commit `da8541e7` (the
Phase 2 branch base, before the CMake/typed bridge changes).

## Pre-registered method

The method was written before collecting the post-change measurements:

* **Behavior and key screens:** the existing Text Editor suites must pass, plus
  the standalone component probe (window mapped, tabs, status path, dirty
  prompt, session restore) and the package-path launch smoke. A pixel/screenshot
  diff is not used; the external appearance is covered by the existing window
  tests and reference screenshots owned by the UI kit.
* **Build and typing:** a cold CMake artifact build must produce the app, the
  C++ unit binary and the stdio backend harness; `qt_add_qml_module` must emit
  `qmldir`/`.qmltypes`; the generated `.qmltypes` must contain the typed
  `TextEditorNativeBackend` methods; `qmllint` must run over the module without
  errors; Makefiles stay in place until the proof moves to packaging.
* **Startup and memory:** five `--probe-open` runs against a copied deployed
  tree with an empty HOME and no `VIBRANIUM`/`QML_IMPORT_PATH` environment. The
  run fails unless the KV `open` line reports `backend_ready:true`.
  Continuation requires the median startup and peak child RSS to stay within
  +10% / +5 MB of the baseline.
* **Reading cost:** report-only static counts over tracked
  `src/apps/text-editor` files (lines, bytes, and whitespace-delimited tokens
  using Python `str.split()`), split into QML/JS, app C++, service C++, and
  build configuration. No blind held-out reading tasks or time-to-change
  measurement are available in this change, so those are reported as not
  measured rather than turned into a gate (`#35` §5 allows report-only reading
  cost with continuation on build/test/typing evidence).
* **Mutation budget:** 12 single-point mutants selected before execution
  (six pure-JS projection mutants run by the Node model suite and six
  C++ document/history mutants run by the compiled `te-unit` suite) under
  `tools/mutation/text_editor.py`. Kill rate, not exhaustive coverage, is
  reported.

## Baseline and results

Baseline artifact: `da8541e7`, Make build, same host toolchain (Qt 6.12.1,
clang).

| Check | Baseline (`da8541e7`) | M8 (`refactor/phase-2`) |
| --- | --- | --- |
| Start median (5 runs, copied tree) | 0.760 s | 0.764 s (+0.4%) |
| Peak child RSS | 128,736 KB | 129,424 KB (+0.5%) |
| Launched from copied tree, no checkout/env | pass | pass |
| C++ unit checks | (baseline suite) | 24,737 checks, 0 failed |
| Model unit checks | (baseline suite) | 117 passed |
| Component suite | (baseline suite) | 37 passed |
| Contract suite | (baseline suite) | 440 passed |
| Native contract suite | (baseline suite) | 94 passed |

Build and typing evidence on the M8 tree:

* Cold CMake artifact preparation (`runner.artifacts --mode cold --builder
  cmake`) builds `vb-app-text-editor`, `te-unit`, `te-backend-harness`,
  `te-bench` and `te-grapheme`; it completed in about 123 s on this host
  (phase 0 baseline numbers stay in `phase-0-baseline.md`).
* `cmake --build <build> --target check` runs `check_qml_module.cmake` and
  `te-unit`; the check verifies generated `TextEditor/qmldir`, generated
  `TextEditor/vb-app-text-editor.qmltypes` containing `TextEditorNativeBackend`
  and typed `openDoc`/`editDoc`/`saveDoc`, the absence of string `request("`
  calls in the QML facade, and the absence of the backend context property.
* `cmake --build <build> --target all_qmllint` exits 0. The remaining 71
  warnings are the repository's existing unqualified/implicit-import noise
  (mostly `Vibranium.Host` lacking `.qmltypes` and script JS imports); none are
  on the typed backend methods.
* Deployed-tree cold smoke: copying `src/commands/`, `qml/`, `share/` under a temp
  prefix and running `vb-app-text-editor --probe-open` with no `VIBRANIUM`,
  `QML_IMPORT_PATH` or checkout path exits 0 and reports `KV DONE=open` with
  `backend_ready:true` and the icon count.

Reading-cost counts:

| Group | Baseline files/lines/tokens | M8 files/lines/tokens |
| --- | --- | --- |
| QML/JS | 13 / 8,452 / 33,714 | 13 / 8,434 / 33,564 |
| App C++ | 5 / 1,770 / 5,038 | 5 / 2,131 / 6,121 |
| Service C++ | 12 / 8,016 / 28,722 | 12 / 8,016 / 28,722 |
| Build config | 1 / 171 / 724 | 3 / 408 / 1,254 |
| **Total** | **43 / 20,919 / 79,725** | **45 / 21,503 / 81,232 (+1.9%)** |

Mutation sample (`python3 tools/mutation/text_editor.py --json`):
**12/12 killed (kill rate 1.000, 0 invalid, 0 survived)**. The sample covers
line-ending normalization, 1-based line lookup, offset/line mapping, UTF-8 byte
length, font stepping, buffer cache invalidation, surrogate byte accounting,
newline counts, Fenwick prefix sums, slice offsets, replay verification and
transaction validity. It is a sampled budget, not an exhaustive mutation
score.

## M9 outcome

The pre-registered criteria applied:

* **Behavior / key screens:** pass (all listed suites pass; no regression in
  the standalone window/lifecycle probes).
* **Startup / memory:** pass within the pre-registered +10% / +5 MB bound.
* **Build / typing:** pass (CMake build, generated module metadata, typed
  methods, qmllint exit 0, deployed cold smoke).
* **Reading cost:** report-only; static tokens increased 1.9% (the typed
  bridge adds C++ argument marshalling while the QML facade shrinks slightly).
  Held-out reading/task measurements and time-to-change were not run; this is
  not converted into a hard gate.
* **Selection rate:** 5 Text Editor targets out of the 269-target catalog are
  run for this module; the gate still uses the full frozen plan, so
  affected-subset selection is not claimed here.
* **Decision:** continue with CMake + the typed registered bridge. Keep the
  per-module Makefile until packaging proves the package build; carry the
  remaining `Vibranium.Host` qmllint type-information gap and full reading-task
  study as later-milestone work, not as hidden gate failures.

## Files changed by the pilot

* `src/apps/text-editor/CMakeLists.txt` — standalone CMake proof; QML module
  registration, tests, QML/icon staging.
* `src/apps/text-editor/app/texteditorbackendbridge.{h,cpp}` — typed methods,
  `QML_NAMED_ELEMENT`/`QML_SINGLETON` registration.
* `src/apps/text-editor/qml/TextEditor/TextEditorBackend.qml` — uses the typed
  singleton; no string command builder.
* `src/apps/text-editor/app/main.cpp` — CMake path obtains the registered
  singleton; the retained Make build registers the same singleton instance
  until it retires.
* `src/apps/text-editor/module.toml` — `builder = "cmake"` with declared
  `produces`/`output_env`.
* `tests/shell/runner/{artifacts,catalog,scheduler}.py` and
  `tools/test-runner/manifest.py` — generic CMake builder support and catalog
  generation.
* `tools/mutation/text_editor.py` — named mutation budget/tooling.

## Retained Make build during the pilot

The per-component Makefile stays until packaging proves the CMake package
build. While both exist, the standalone Text Editor suite prepares and runs
against both the declared CMake artifact and the retained Make build (the
latter through the same artifact manager, with `--builder make` semantics),
so the two `main.cpp` registration paths stay covered and cannot drift.
