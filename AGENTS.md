# AGENTS.md — Vibranium

Always-read guide for contributors and coding agents. Paths are relative to the
repository root unless a linked guide says otherwise. This file is the only
always-read guide; module details, design notes and decisions are read on
demand.

## Ground rules

- Inspect the current implementation, manifests and linked guides before
  editing. Preserve unrelated behavior and keep changes focused.
- Give every fact one authoritative owner and route inputs through the action
  that owns that state. Prefer shared mechanisms over parallel state stores or
  frameworks.
- Verification follows what changed: run the narrowest tests that cover the
  behavior, then the policy checks below. State exactly what was run; never
  claim compositor or performance behavior from static inspection alone.
- **No committed specs or handoffs.** Specs and plans in progress live in
  GitHub issues/PRs; finished work leaves lasting facts in `docs/design/` or
  `docs/decisions/`. Agent scratch goes in `.work/` (ignored); `specs/` is
  private and ignored. Use `HANDOFF.md` only for untracked local scratch, never
  commit it.
- Docs must stay true: every link and named path resolves, and descriptions
  match the code. Legacy policy suites read some `ARCHITECTURE.md` files, so
  keep the stubs they require.
- Generated files are never edited by hand. Refresh them with the generator
  and let drift checks pass.

## Layout and module contracts

Native components live under `src/apps/`, `src/services/`, `src/tools/` and
`src/lib/`; `src/ARCHITECTURE.md` describes the native build and runtime
contracts. The Quickshell/QML desktop lives in `shell/` and the reusable QML
modules in `qml/Vibranium/`. Legacy user-facing commands are in
`src/commands/`; repository data homes in `data/{hypr,templates,skel,system}`;
user documentation in `docs/`.

Each module owns a `module.toml` (identity, root, owner key, API, `uses`,
source/test globs, build declaration and test targets). `governance.toml`
maps owner keys to maintainers. The generated module map at the bottom of this
file is produced from those manifests and must not be edited.

- Native component Makefiles and `src/build/*` define discovery, build,
  fingerprints and staging.
- Test target discovery and the generated legacy catalog come from
  `tools/test-runner/manifest.py`; ownership partitioning and CODEOWNERS come
  from `tools/test-runner/ownership.py` and the same manifest data.
- Accepted Phase 0 contracts and decisions are recorded in
  `docs/decisions/`; the baseline counts and inventories are in
  `docs/design/`.

## Shell and QML work

The shell is Quickshell/QML with strict reactive, lifetime and compositor
rules. Before changing `shell/`, `qml/Vibranium/` or app QML, read
[`docs/design/shell.md`](docs/design/shell.md) and the relevant
`ARCHITECTURE.md`. The non-negotiables are: one authoritative progress value
for synchronized animation (never timers, guessed delays or matching
durations), one state owner per fact, readiness/completion edges instead of
arbitrary waits, request identity that retires stale results, and explicit
cleanup on close, unload or output removal.

`qml/Vibranium/Common` is a versioned QML module surface
(`Vibranium.Common.*`); preserve URIs and module boundaries. `src/lib` and
shared shell primitives are consumed through their declared APIs, not by
reaching into another module's internals.

## CI and trust boundary

`.github/workflows/test.yml` runs host-side gate entrypoints from the trusted
base ref (`ci-base/`) with fail-closed artifact handling; PR-controlled
test/build code runs in unprivileged, offline containers or disposable VMs.
Push-to-master updates to test history require
`--github-ref refs/heads/master`. See [`ci/README.md`](ci/README.md) for the
current boundary, selftests and the recorded residual trust gap (the
PR-controlled workflow file and `ci/Dockerfile`).

Documentation builds with MkDocs (`mkdocs build --strict`) and deploys from
`master` with pinned actions and direct package pins. See
[`docs/decisions/README.md`](docs/decisions/README.md)
for the publication policy.

## Local verification

Run from the repository root:

```sh
python3 tools/test-runner/manifest.py --root . --check
python3 tools/test-runner/manifest.py --root . --check-codeowners .github/CODEOWNERS
python3 tools/test-runner/manifest.py --root . --check-catalog tests/shell/catalog.toml
python3 tools/test-runner/manifest.py --root . --check-agents AGENTS.md
python3 tools/test-runner/ownership.py --root .
python3 -m unittest discover -s tools/test-runner/selftests -v
python3 -m unittest discover -s ci/selftests -v
mkdocs build --strict
```

Use the targeted suites listed in `tools/checks/README.md`,
`tools/test-runner/README.md`, `tests/shell/README.md` and the relevant module
`ARCHITECTURE.md` for behavior changes. Refreshing generated output:

```sh
python3 tools/test-runner/manifest.py --root . --agents AGENTS.md
python3 tools/test-runner/manifest.py --root . --codeowners .github/CODEOWNERS
python3 tools/test-runner/manifest.py --root . --catalog tests/shell/catalog.toml
```

## Generated module map

<!-- BEGIN GENERATED MODULE MAP -->
<!-- Generated by tools/test-runner/manifest.py from module manifests and
     governance.toml. Run with --agents to refresh; --check-agents checks drift. -->

| Module | Kind | Owner | Root | Targets | Uses | API | Summary |
| --- | --- | --- | --- | ---: | --- | --- | --- |
| `app/audio-settings` | app | @shvedes | `src/apps/audio-settings` | 6 | — | — | app/audio-settings module |
| `app/canvas` | app | @shvedes | `src/apps/canvas` | 4 | — | — | app/canvas module |
| `app/document-viewer` | app | @shvedes | `src/apps/document-viewer` | 5 | — | — | app/document-viewer module |
| `app/file-manager` | app | @shvedes | `src/apps/file-manager` | 16 | — | — | app/file-manager module |
| `app/media-player` | app | @shvedes | `src/apps/media-player` | 9 | — | — | app/media-player module |
| `app/mpd-player` | app | @shvedes | `src/apps/mpd-player` | 2 | — | — | app/mpd-player module |
| `app/paint` | app | @shvedes | `src/apps/paint` | 4 | — | — | app/paint module |
| `app/text-editor` | app | @shvedes | `src/apps/text-editor` | 6 | `lib/host`, `lib/ipc`, `lib/paths`, `lib/session`, `qml-common/context`, `qml-common/core`, `qml-common/io`, `qml-common/ui` | — | app/text-editor module |
| `app/yt-music` | app | @shvedes | `src/apps/yt-music` | 12 | — | — | app/yt-music module |
| `lib/cli` | lib | @shvedes | `src/lib/cli` | 0 | — | — | lib/cli module |
| `lib/daemonclient` | lib | @shvedes | `src/lib/daemonclient` | 0 | `lib/paths` | `src/lib/daemonclient/include/vb/daemonclient/vbdaemonclient.h` | lib/daemonclient module |
| `lib/host` | lib | @shvedes | `src/lib/host` | 1 | `lib/daemonclient`, `lib/paths`, `lib/portalclient`, `lib/session` | `src/lib/host/include/vb/host/vbhost.h`, `src/lib/host/qmlmodule/qmldir` | lib/host module |
| `lib/image` | lib | @shvedes | `src/lib/image` | 0 | — | — | lib/image module |
| `lib/ipc` | lib | @shvedes | `src/lib/ipc` | 0 | — | `src/lib/ipc/include/vb/ipc/reply.h` | lib/ipc module |
| `lib/layershell` | lib | @shvedes | `src/lib/layershell` | 1 | — | — | lib/layershell module |
| `lib/lyrics` | lib | @shvedes | `src/lib/lyrics` | 0 | — | — | lib/lyrics module |
| `lib/mediainfo` | lib | @shvedes | `src/lib/mediainfo` | 0 | — | — | lib/mediainfo module |
| `lib/paths` | lib | @shvedes | `src/lib/paths` | 0 | — | `src/lib/paths/include/vb/paths/paths.h` | lib/paths module |
| `lib/portalclient` | lib | @shvedes | `src/lib/portalclient` | 2 | — | `src/lib/portalclient/include/vb/portalclient/vbchooser.h` | lib/portalclient module |
| `lib/session` | lib | @shvedes | `src/lib/session` | 0 | — | `src/lib/session/include/vb/session/appcontrol.h`, `src/lib/session/include/vb/session/applicationadaptor.h`, `src/lib/session/include/vb/session/launchintent.h`, `src/lib/session/include/vb/session/scope.h`, `src/lib/session/include/vb/session/sessionservice.h` | lib/session module |
| `qml-common/context` | qml-module | @shvedes | `src/ui-kit/Vibranium/Common/Context` | 0 | — | `src/ui-kit/Vibranium/Common/Context/qmldir` | qml-common/Context module |
| `qml-common/core` | qml-module | @shvedes | `src/ui-kit/Vibranium/Common/Core` | 8 | — | `src/ui-kit/Vibranium/Common/Core/qmldir`, `src/ui-kit/Vibranium/Common/Core/collections/BoundedCache.js`, `src/ui-kit/Vibranium/Common/Core/math/Color.js`, `src/ui-kit/Vibranium/Common/Core/math/Range.js`, `src/ui-kit/Vibranium/Common/Core/text/Duration.js`, `src/ui-kit/Vibranium/Common/Core/text/EditUtils.js`, `src/ui-kit/Vibranium/Common/Core/text/FileUri.js`, `src/ui-kit/Vibranium/Common/Core/text/Format.js`, `src/ui-kit/Vibranium/Common/Core/text/StringUtils.js` | qml-common/Core module |
| `qml-common/graph` | qml-module | @shvedes | `src/ui-kit/Vibranium/Common/Graph` | 3 | — | — | qml-common/Graph module |
| `qml-common/io` | qml-module | @shvedes | `src/ui-kit/Vibranium/Common/Io` | 1 | `lib/host`, `qml-common/context`, `qml-common/core` | `src/ui-kit/Vibranium/Common/Io/qmldir` | qml-common/Io module |
| `qml-common/menu` | qml-module | @shvedes | `src/ui-kit/Vibranium/Common/Menu` | 4 | — | — | qml-common/Menu module |
| `qml-common/music` | qml-module | @shvedes | `src/ui-kit/Vibranium/Common/Music` | 0 | — | — | qml-common/Music module |
| `qml-common/ui` | qml-module | @shvedes | `src/ui-kit/Vibranium/Common/Ui` | 26 | `qml-common/context`, `qml-common/core` | `src/ui-kit/Vibranium/Common/Ui/qmldir` | qml-common/Ui module |
| `service/clipboard` | service | @shvedes | `src/services/clipboard` | 2 | — | — | service/clipboard module |
| `service/vibranium` | service | @shvedes | `src/services/vibranium` | 8 | — | — | service/vibranium module |
| `shell-common` | qml-module | @shvedes | `shell/common` | 40 | — | — | shell-common module |
| `shell-composition` | composition | @shvedes | `shell/boot` | 39 | — | — | shell-composition module |
| `shell-feature/annotations` | shell-feature | @shvedes | `shell/features/annotations` | 2 | — | — | shell-feature/annotations module |
| `shell-feature/bar` | shell-feature | @shvedes | `shell/features/bar` | 23 | — | — | shell-feature/bar module |
| `shell-feature/clipboard` | shell-feature | @shvedes | `shell/features/clipboard` | 7 | — | — | shell-feature/clipboard module |
| `shell-feature/colorpicker` | shell-feature | @shvedes | `shell/features/colorPicker` | 4 | — | — | shell-feature/colorPicker module |
| `shell-feature/launcher` | shell-feature | @shvedes | `shell/features/launcher` | 9 | — | — | shell-feature/launcher module |
| `shell-feature/lock` | shell-feature | @shvedes | `shell/features/lock` | 0 | — | — | shell-feature/lock module |
| `shell-feature/lyrics` | shell-feature | @shvedes | `shell/features/lyrics` | 3 | — | — | shell-feature/lyrics module |
| `shell-feature/menu` | shell-feature | @shvedes | `shell/features/menu` | 13 | — | — | shell-feature/menu module |
| `shell-feature/notifications` | shell-feature | @shvedes | `shell/features/notifications` | 2 | — | — | shell-feature/notifications module |
| `shell-feature/osd` | shell-feature | @shvedes | `shell/features/osd` | 1 | — | — | shell-feature/osd module |
| `shell-feature/pass` | shell-feature | @shvedes | `shell/features/pass` | 1 | — | — | shell-feature/pass module |
| `shell-feature/pickers` | shell-feature | @shvedes | `shell/features/pickers` | 5 | — | — | shell-feature/pickers module |
| `shell-feature/polkit` | shell-feature | @shvedes | `shell/features/polkit` | 1 | — | — | shell-feature/polkit module |
| `shell-feature/powermenu` | shell-feature | @shvedes | `shell/features/powerMenu` | 1 | — | — | shell-feature/powerMenu module |
| `shell-feature/privacy` | shell-feature | @shvedes | `shell/features/privacy` | 1 | — | — | shell-feature/privacy module |
| `shell-feature/wallpaper` | shell-feature | @shvedes | `shell/features/wallpaper` | 0 | — | — | shell-feature/wallpaper module |
| `shell-feature/wallpaperpicker` | shell-feature | @shvedes | `shell/features/wallpaperPicker` | 1 | — | — | shell-feature/wallpaperPicker module |
| `shell-service/audio` | shell-service | @shvedes | `shell/services/audio` | 3 | — | — | shell-service/audio module |
| `shell-service/media` | shell-service | @shvedes | `shell/services/media` | 1 | — | — | shell-service/media module |
| `shell-service/power` | shell-service | @shvedes | `shell/services/power` | 1 | — | — | shell-service/power module |
| `shell-service/privacy` | shell-service | @shvedes | `shell/services/privacy` | 0 | — | — | shell-service/privacy module |
| `shell-service/screenshots` | shell-service | @shvedes | `shell/services/screenshots` | 1 | — | — | shell-service/screenshots module |
| `shell-service/session` | shell-service | @shvedes | `shell/services/session` | 3 | — | — | shell-service/session module |
| `shell-service/system` | shell-service | @shvedes | `shell/services/system` | 4 | — | — | shell-service/system module |
| `shell-service/tools` | shell-service | @shvedes | `shell/services/tools` | 3 | — | — | shell-service/tools module |
| `shell-service/weather` | shell-service | @shvedes | `shell/services/weather` | 2 | — | — | shell-service/weather module |
| `test-infrastructure` | bucket | @shvedes | `tools/test-runner` | 7 | — | — | test runner, policy checks and their self-tests |
| `tool/file-picker-portal` | tool | @shvedes | `src/tools/file-picker-portal` | 5 | — | — | tool/file-picker-portal module |
| `tool/screenshot` | tool | @shvedes | `src/tools/screenshot` | 1 | — | — | tool/screenshot module |
<!-- END GENERATED MODULE MAP -->
