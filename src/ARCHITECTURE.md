# Native architecture

This directory contains Vibranium's compiled application backends and reusable native libraries. Quickshell/QML remains responsible for application presentation and integration. The native layer provides a common build, validation, installation and update lifecycle, not a separate package manager.

This document describes the reported implementation and its intended contracts. When changing a contract, inspect the corresponding scripts and Makefiles and update this document alongside the code.

## Repository layout

```text
src/
  ARCHITECTURE.md
  build/component.mk          # Shared component metadata and fingerprint rules
  build/deps.mk               # Build-dependency checks with install hints
  apps/
    file-manager/
      Makefile                # Component declaration and compilation rules
      ARCHITECTURE.md         # Application-specific architecture
      src/                    # C++ sources
      build/                  # Ignored local development output
    paint/
      Makefile
      ARCHITECTURE.md         # Painting frontend backend
      src/
      build/
    canvas/
      Makefile
      ARCHITECTURE.md
      src/
      build/
    text-editor/
      Makefile
      ARCHITECTURE.md
      src/
      build/
    document-viewer/
      Makefile
      ARCHITECTURE.md         # MuPDF document rendering and editing frontend
      src/
      build/
    media-player/
      Makefile
      ARCHITECTURE.md         # Metadata/previews/export/MPRIS/encode backend
      src/
      build/
    audio-settings/
      Makefile
      ARCHITECTURE.md         # PipeWire graph/routing/links/equalizer backend
      src/
      build/
    mpd-player/
      Makefile
      ARCHITECTURE.md         # MPD protocol client: queue/library/artwork/lyrics backend
      src/
      build/
    yt-music/
      Makefile
      ARCHITECTURE.md         # YouTube Music backend: in-process FFmpeg+PipeWire service hosted by the app
      PROVIDER-RESEARCH.md    # provider feasibility (Kopuz/InnerTube findings)
      fixtures/
      src/
      build/
  services/
    clipboard/
      Makefile
      ARCHITECTURE.md         # vb-core-clipboard: history store, D-Bus, data-control capture
      src/
      build/
    vibranium/
      Makefile
      ARCHITECTURE.md         # The single-writer settings daemon, CLI client and one-shot writer
      src/                    # core/ store/ domains/<name>/ transport/ cli/
      share/                  # systemd unit and D-Bus activation template
      tests/
      build/
  tools/
    file-picker-portal/
      Makefile
      ARCHITECTURE.md         # Portal backend: protocol, lifecycle, validation
      src/
      share/                  # Portal descriptor and D-Bus service template
      build/
    screenshot/
      Makefile
      ARCHITECTURE.md         # One-shot screenshot capture tool
      src/
      protocols/              # wlr-screencopy protocol
      share/                  # Desktop entry and template
      build/
  lib/
    cli/                      # Shared CLI parsing and usage rendering
    daemonclient/             # Client for org.vibranium.Daemon1
    host/                     # Vibranium.Host QML plugin and host plumbing
    image/                    # libvips image engine (probe/thumb/tile/compose)
    ipc/                      # Reusable static IPC build rules
    layershell/               # QtWaylandClient layer-shell integration
    lyrics/                   # Shared lyrics parsing/resolution
    mediainfo/                # libmediainfo wrapper (facts + full JSON)
    paths/                    # Single run-time path resolver
    portalclient/             # Async org.freedesktop.portal.FileChooser client
    session/                  # Shared single-instance/activation wiring
```

Related infrastructure outside this directory:

| Path | Responsibility |
| --- | --- |
| `src/commands/vb-native` | Discover, build, validate, install and clean native components |
| `src/commands/vb-lib-core` | Common paths, locking and legacy environment translation |
| `src/commands/vb-update` | Production update orchestration |
| `data/system/uwsm/env` (staged to `default/uwsm/env`) | Session environment and native executable PATH |
| `data/system/install/post-install/43-native.sh` | Fresh-install native build and validation |

## Component discovery and contract

`vb-native` discovers components by scanning component Makefiles under `src/apps/`, `src/services/`, and `src/tools/`. There is no central application registry to maintain. A new directory alone is insufficient: its Makefile must implement the component contract and actual build rules.

Each component includes `src/build/component.mk`, which exposes `make metadata` and `make fingerprint`. Metadata describes the component and its artifacts; the fingerprint describes the inputs that determine whether an existing build remains valid.

Example starting point for a new IPC-based application:

```makefile
COMPONENT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
COMPONENT_ID := apps/my-app
COMPONENT_PROTOCOL := 1
COMPONENT_PROBE := 1
COMPONENT_EXECUTABLES := vb-my-app
COMPONENT_SOURCE_PATHS := . ../../lib/ipc
PKG_DEPS := Qt6Core

include ../../build/component.mk
include ../../lib/ipc/build.mk

TARGET := $(BIN_DIR)/vb-my-app
# Define sources, objects, compilation and linking rules here.
all: $(TARGET)
```

This is a skeleton, not a complete Makefile. Follow the existing component for actual rules, target ordering and flags. Do not copy application-specific dependencies or enable a protocol probe unless the new executable implements that protocol.

| Declaration | Purpose |
| --- | --- |
| `COMPONENT_ID` | Unique component identifier |
| `COMPONENT_EXECUTABLES` | Public required executables |
| `COMPONENT_OPTIONAL_EXECUTABLES` | Optional helper executables |
| `COMPONENT_LIBRARIES` | Private runtime libraries to install and validate |
| `COMPONENT_SOURCE_PATHS` | Source inputs, including shared libraries; `build-fingerprint` hashes only compile inputs |
| `COMPONENT_REQUIRED := 0` | Allow component build failure without failing the whole installation |
| `COMPONENT_PROBE` / `COMPONENT_PROTOCOL` | Enable and define the ready-handshake validation |
| `PKG_DEPS` / `PKG_DEPS_OPTIONAL` | Package dependencies and fingerprint inputs |
| `VB_FINGERPRINT_CPPFLAGS` | Select relevant preprocessor flags for fingerprinting |

Discovery automates build and deployment only. QML integration, desktop entries, IPC routes and installer package provisioning remain explicit responsibilities. Use unique executable names.

Component Makefiles include `src/build/deps.mk` and call its helpers for their build dependencies. The helpers run only for build goals, so `make metadata`, `make fingerprint`, `make build-fingerprint`, `make clean` and the staging goals keep working when development packages are missing. A build stops before any compiler starts and prints the missing pkg-config modules, the Arch packages that provide them and the command that installs them.

## Build and installation paths

Default runtime layout (environment overrides may change these paths):

```text
~/.local/lib/vibranium/
  current -> generations/<gid>
  previous -> generations/<oldgid>
  generations/<gid>/          # immutable, read-only after install
    bin/                      # every executable, once
    lib/
    qml/                      # app QML modules (COMPONENT_BUNDLE_QML), merged
      <AppModule>/            # each program owns distinct top-level names
      Vibranium/Common/       # one copy per generation
    qmlcache/                 # compiled QML, written at install (--vb-precompile)
    shell/                    # Quickshell config, staged from shell/ (G5)
    scripts/                  # src/commands/vb-* scripts the shell and units execute (G5)
    libexec/<program>/        # program-private helpers, when any
    plugins/<type>/           # Qt plugins, when any
    metadata/                 # per-component env, incl. qml_roots=
    components
    target
    id
    fingerprint               # tree hash before qmlcache/ is added
  .lock
  .staging/

~/.cache/vibranium/build/       # Reconstructible build cache, stages and logs
~/.local/state/vibranium/native/native-pending.json
~/.local/state/vibranium/native/trial          # trial generation id (G6)
~/.local/state/vibranium/native/shell-failures # failed starts while on trial (G6)
~/.local/bin/vibranium/<exe> -> ~/.local/lib/vibranium/current/bin/<exe>
```

A generation is one self-contained tree built from one checkout. Program independence comes from the generation path: a process resolves its QML (`<exe-dir>/../qml`), compiled cache (`<exe-dir>/../qmlcache`) and helpers through `/proc/self/exe`, so it keeps them while `current` moves, and pruning skips any generation a process still uses. There are no per-program copies (the former `bundles/<program>/` tree duplicated Vibranium.Common ten times and every binary twice). The shell configuration and the `src/commands/vb-*` scripts the shell and units execute are staged in `shell/` and `scripts/`. `vb-native` rewrites `~/.config/systemd/user/vibranium-shell.service.d/generation.conf` with the resolved generation's `QS_CONFIG_PATH` and `QML_IMPORT_PATH` on every switch and rollback, then runs `systemctl --user daemon-reload`. `data/system/uwsm/env` adds `$VIBRANIUM_NATIVE_ROOT/current/scripts` to PATH. A running shell keeps its environment until `vb-cmd-reload` restarts it, so an update may move the checkout and run data migrations without mixing versions under it. Every successful switch marks the new generation as the trial generation; `Boot.qml` calls `vb-native confirm` when the played entrance fires the trace endpoint, and the unit's `ExecStopPost` hook runs `vb-native shell-exit`. Three failed starts within two minutes roll back to `previous`, including activation links and the shell drop-in, and schedule one shell restart. Install-time rules:

- **Sharing.** Before a new generation is placed, every file byte-identical to the same path in `current` or `previous` becomes a hardlink to it, so an update stores only what changed. Generations stay complete trees: `rm` of one never affects another.
- **Seal.** All generation files are made read-only after install, because an inode may be shared by several generations. Nothing edits a generation in place.
- **Compiled QML.** At the generation's final path (Qt keys its disk cache by source path), each program's binary runs `--vb-precompile <its qml roots> qml/Vibranium` offscreen in a throwaway environment, writing `qmlcache/`. `vb::host::run()` selects that cache unless `QML_DISK_CACHE_PATH` or `QML_DISABLE_DISK_CACHE` is set, so the first launch after an update loads compiled units and nothing is written to `~/.cache`. A precompile failure only costs run-time compilation. Every component fingerprint includes the `Qt6Qml` (`qt6-declarative`) package version, so a Qt declarative upgrade changes the generation id and builds a fresh cache. The one-time `migrations/1798900000.sh` removes the retired per-path caches under `${XDG_CACHE_HOME:-~/.cache}`.
- **Legacy.** `frontends/` snapshots from the retired `vb-app-runtime` prototype are pruned like unused generations. Old generations with a `bundles/` tree still run (the host falls back to their bundle QML).

`VIBRANIUM_NATIVE_ROOT`, `VIBRANIUM_NATIVE_CACHE` and `VIBRANIUM_NATIVE_STATE` select native paths. Use the existing path helpers rather than duplicating path resolution. `vb-lib-core` translates legacy checkout-local environment values.

`vb::paths` (`src/lib/paths`) is the single run-time resolver for `HOME`, XDG base directories, the Vibranium state/runtime/cache directories and generation assets. `VIBRANIUM_STATE`, `VIBRANIUM_RUNTIME` and `VIBRANIUM_CACHE` name the Vibranium directories themselves; a missing or relative `XDG_RUNTIME_DIR` is an error, never `/tmp`. `generationRoot()` comes from `/proc/self/exe`, and `asset(relative)` resolves `<generation>/share/vibranium/<relative>`. The host exposes the same values to QML as the `VbPaths` singleton. No runtime code reads the checkout, the cwd or `~/.local/share/vibranium`. Development builds stage `shell/assets/icons` under `build/share/vibranium/icons`; `vb-native` stages the same tree into `<gen>/share/vibranium/icons`, where hardlink dedup shares identical icons across generations.

Local `vb-native build` output lives in the component's ignored `build/` directory. Installed builds use the external cache. Never commit generated binaries or use checkout-local build output as the normal installed runtime.

PATH configuration belongs to session defaults and migrations, not a standalone native PATH command. Do not reintroduce `vb-native-path`. Existing running processes do not acquire environment changes retroactively. The installer's old shell drop-in (`99-vibranium-native-path.sh` and its zsh/fish variants) is retired by migration `1796850000.sh`; the cleanup only removes a file whose first line carries the Vibranium managed marker, so a user file with a similar name survives.

## Build lifecycle

For each discovered component, `vb-native` reads metadata and computes two path-independent fingerprints from source files, declared dependencies, architecture, compiler identity, relevant flags, package versions/presence, shared build rules (all `src/build/*.mk`) and the make version. Source hashes are relative to the component directory so equivalent archived and working-tree sources can match. `make fingerprint` is the full component identity for generation ids and test artifacts: every source file except documentation (`*.md`), bytecode caches and `.gitignore`, plus QML, icons, shared QML and the systemd units named by the component's activation files. `make build-fingerprint` covers only compile inputs: C/C++ sources and headers, Makefiles and build fragments, generated-code inputs (`*.xml`, `*.qrc`, assets outside `qml/`), the same systemd units and the toolchain. It decides build reuse, so documentation, QML and test-data changes do not recompile an unchanged component.

A cached build is reusable only when its build fingerprint matches and declared artifacts are present; a changed payload fingerprint with the same compile inputs only refreshes the staged files. Any compile input change rebuilds the component cleanly, and the artifacts are checked before the fingerprints are recorded. Parallel compilation uses `VB_NATIVE_JOBS`.

Shared library changes must invalidate consuming components through `COMPONENT_SOURCE_PATHS`. Do not rely solely on timestamps or Git commit IDs to detect changes.

Component builds keep `-O2` as the measured default and add hardening that does not change the generated hot path: `-fstack-protector-strong`, `_FORTIFY_SOURCE=3` in optimized builds, and `-Wl,-z,relro,-z,now`. PIE remains the distribution default. A sanitizer or `-O0` build keeps its own flags; the FORTIFY override is skipped there. Do not add architecture-specific instruction sets or enable LTO/PGO without a measurement that justifies them.

### Generations

A generation is an installed snapshot of the entire native component set, not a separate version pointer for each application.

Installation follows this sequence:

1. Build components and collect runtime artifacts and metadata.
2. Create and validate a staged generation under the installation root's `.staging/<gid>` from the components, `shell/` and `src/commands/vb-*`; remaining copies use `--reflink=auto`.
3. Record pending installation state.
4. Validate and move the staged generation into the generations directory.
5. Check public executable-link ownership and collisions.
6. Record the previous generation and atomically switch `current`.
7. Validate the installed generation, update public links and the shell unit drop-in, record the new trial generation, clear pending state and prune unused generations.

Validation checks declared artifacts, dynamic dependencies, metadata and configured protocol probes. A probe expects a ready event with the declared protocol. A failed post-switch validation invokes rollback to the previous generation. A generation that passes validation stays on trial until the shell reaches its played entrance and calls `vb-native confirm`; three failed starts within two minutes trigger rollback to `previous` and one shell restart.

Never overwrite unrelated files or links in the public executable directory. Preserve current, previous and in-use generations. Cleanup checks process references (including executable, working directory, mappings and open descriptors) so running applications can continue using their original runtime files. A generation switch does not restart existing processes.

Use existing locking and pending-state mechanisms; do not bypass them with manual copies or symlink changes. Atomic generation switching is not equivalent to an atomic rollback of the entire Git checkout or frontend.

## Development workflow

Run from the Vibranium checkout, normally `~/.local/share/vibranium`. If the session has not exported `VIBRANIUM`, set it to the checkout path.

```sh
./src/commands/vb-native install
systemctl --user restart vibranium-shell
```

This is the normal development loop after changing C++. `install` builds the live working tree, including uncommitted and untracked source inputs, validates it and activates the installed generation. It does not restart Quickshell itself. If no backend is running, opening the application is sufficient to launch the new version.

| Command | Behavior |
| --- | --- |
| `vb-native build [--force]` | Compile live sources into component-local build directories without installing |
| `vb-native install [--force]` | Build and install live sources; force bypasses build reuse |
| `vb-native status` | Show paths, current/previous generations and pending state |
| `vb-native verify [--required] [TARGET]` | Validate installation; required mode also checks public links |
| `vb-native clean` | Discard pending state, clear external cache and prune unused generations |
| `vb-native prepare [TARGET]` | Build and stage committed sources from a Git archive |
| `vb-native commit [--defer-checkout] TARGET` | Activate a prepared generation; requires matching HEAD unless the update will advance the checkout next |
| `vb-native confirm` | Clear the trial marker when the current generation is the trial generation |
| `vb-native shell-exit` | Unit stop hook: count a failed start on trial and roll back after three failures within two minutes |
| `vb-native reconcile [TARGET]` | Prepare and commit a committed revision, refreshing links if unchanged |
| `vb-native help` | Display usage |

Use `install`, not `prepare`, `commit`, `reconcile` or `vb-update`, to test uncommitted work. Production commands cannot see uncommitted files.

For direct backend testing:

```sh
./src/commands/vb-native build
printf '%s\n' '{"id":1,"cmd":"ping"}' |
  src/apps/file-manager/build/bin/vb-app-file-manager
```

For a temporary development binary override:

```sh
systemctl --user set-environment \
  VIBRANIUM_FILE_MANAGER_BACKEND="$PWD/src/apps/file-manager/build/bin/vb-app-file-manager"
systemctl --user restart vibranium-shell
```

Remove the override when testing installed generations:

```sh
systemctl --user unset-environment VIBRANIUM_FILE_MANAGER_BACKEND
systemctl --user restart vibranium-shell
```

The override bypasses installation validation. For QML-only changes, use `vb-cmd-reload` or restart the shell; native recompilation is unnecessary.

## Runtime integration

The shared QML client counts a pre-handshake request once, including its
serialized UTF-8 bytes in the 16 MiB queue budget. It rejects payloads over
the channel's 8 MiB line limit locally so the original callback can settle.
Applications that handle cancellation outside native job admission can set
`cancelReadCommand` and `cancelOperationCommand`. After the handshake, read
cancellation can use one extra queue's worth of reply slots and operation
cancellation has a further reserve even if read cancellation is saturated.

Most standalone apps speak JSON Lines over stdin/stdout with a native backend executable resolved through `VIBRANIUM_<APP>_BACKEND` or the native root's `current/bin/` path (the `NativeBackend.qml` transport). The frontend queues requests until the ready handshake, correlates responses by request ID and handles unsolicited events. Protocol versions must agree. Keep stdout reserved for protocol messages and use stderr for diagnostics. Reuse the common transport instead of implementing another ad hoc IPC system.

Two apps differ deliberately:

- The File Manager hosts its backend in-process inside the GUI
  (`app/filemanagerbackendbridge.{h,cpp}` on a dedicated worker `QThread`,
  `FileManagerBackend.qml` via `vbFileManagerBackend`). It starts no backend
  child for the GUI and resolves no backend executable. The same binary keeps
  a headless `--vb-backend` protocol-1 stdio entry for the picker portal's
  dedicated backend session. See `src/apps/file-manager/ARCHITECTURE.md`.
- YouTube Music also runs its backend in-process through
  `app/ytmusicbackendbridge.{h,cpp}`; see `src/apps/yt-music/ARCHITECTURE.md`.

The File Manager lifecycle is multi-window in the GUI: one in-process shared
backend serves every window, starts with the first and stops when the last
closes. File-modifying operations carry their owning window's key, so
busy-state and close-protection rules are per-window. Do not generalize
window ownership to applications that legitimately require background
services (Audio Settings' backend is facade-owned for exactly that reason).

The Text Editor runs its document service in-process on a dedicated worker `QThread` inside the GUI process: `TextEditorBackendBridge` is registered as the typed `TextEditorNativeBackend` QML singleton by the `TextEditor` QML module, and `TextEditorBackend.qml` calls its typed methods instead of building command strings. The app is built by the module's CMake project (`qt_add_qml_module` generates `qmldir`/`.qmltypes`; the legacy Makefile remains until packaging proves the package build). Presentation uses the shared `AppWindowLoader`: a lightweight `TextEditorSurface` maps while the retained, precompiled editor content attaches, so backend readiness never gates the first frame. The service is the authoritative owner of every document (text, history, Vim state, saved snapshot, file identity, journal and cursor positions) and speaks protocol 2 internally; the window keeps a rendering projection, sends revision-checked editing intentions through one ordered pipeline, and applies the authoritative changes replies carry back. See `src/apps/text-editor/ARCHITECTURE.md` and `docs/design/text-editor-pilot.md` for the protocol, limits and pilot evidence.

The File Manager, Text Editor, Media Player and File Picker portal report busy state through their existing session-bus interfaces: each app's `AppControl1.Status` carries `busy`/`dirty`/`detail`, and the portal's `FileChooser` adaptor exposes a read-only `Busy` property. The File Manager reports mutations in flight from `Dispatcher::activity()`; the Text Editor reports unsaved documents and writes in flight from `Service::busy()`; the Media Player reports exports/encodes in flight and unsaved edits from `Dispatcher::busyDetail()`; the File Picker portal reports a presented or queued request. `vb::file_manager_busy`, `vb::text_editor_busy`, `vb::media_player_busy` and `vb::file_picker_busy` live in `src/commands/vb-lib-core`, and `vb::all_busy` in `src/commands/vb-lib-busy` (sourced by the core library) adds the remaining apps and the daemon; all query those interfaces without activating an app (`busctl --user --auto-start=no`). `vb-update-packages` checks them before changing the runtime and again before reloading the shell. No owner on the bus means that application is not running; an unexpected D-Bus error is reported as busy (`busy: unknown`) so the guard fails closed.

The Media Player follows the same shape with `vb-app-media-player` (protocol 1): `MediaPlayerBackend.qml` resolves it through `VIBRANIUM_MEDIA_PLAYER_BACKEND` or the native root's `current/bin/vb-app-media-player`, the controller starts it lazily with the window and stops it on teardown (encode jobs are retained inside the backend until they land). Playback, navigation and interactive editing stay in QML/Qt Multimedia; the backend owns metadata/artwork, video previews, export composition, trim encodes and the derived MPRIS publisher. Its `AppControl1.Status` reports exports/encodes in flight and unsaved edits from `Dispatcher::busyDetail()`. See `src/apps/media-player/ARCHITECTURE.md`. MediaInfo facts and the full JSON dump are shared as `src/lib/mediainfo`; libvips probing/thumbnail/tile/compose primitives are shared as `src/lib/image` (the File Manager keeps its dlopen-based thumbnail decoder for now). Static archives from shared libs live under each component's obj dir, never the staged `lib/` dir, so generation staging cannot collide.

The MPD Player follows the same shape with `vb-app-mpd-player` (protocol 1): `MpdPlayerBackend.qml` resolves it through `VIBRANIUM_MPD_PLAYER_BACKEND` or the native root's `current/bin/vb-app-mpd-player`, and the controller starts it lazily with the window and stops it on teardown. The backend owns four MPD connections on its event thread (Control for mutations and authoritative snapshots, Query for bulk reads and incremental queue sync, a blocking `idle` connection whose normalized wakeups drive a single-flight snapshot coordinator, and a dedicated binary artwork connection with negotiated `binarylimit`), generation-fenced by endpoint and partition; it also owns the endpoint-keyed atomic artwork cache, bounded worker thumbnail/lyrics pools, and sole-owner lyrics resolution (embedded tags/sidecars/libmediainfo off-thread, then LRCLIB over QNetworkAccessManager) feeding the shared `LyricsPane` in external mode. Playback itself stays in the MPD daemon, so the backend is stoppable with the window. It spawns no process. See `src/apps/mpd-player/ARCHITECTURE.md`.

YouTube Music runs its backend in-process: `vb-app-yt-music` (protocol 1) hosts the `Service` on the GUI main thread through `app/ytmusicbackendbridge.{h,cpp}`, and `YtMusicBackend.qml` talks to it through `vbYtMusicBackend` without a socket or child process. Playback lives in the app process and ends when it exits; closing the window only detaches the facade. The bridge configures `vb::image` through `vb::image::configure(1, 0)` instead of setting environment variables. Without an attached frontend, activation is unavailable (`CanRaise` is false) and no shell activator is spawned. The service owns the queue, playback clock, provider access, SQLite state, artwork and PipeWire output. Provider access is isolated behind an adapter: a deterministic fixture catalog by default, anonymous InnerTube metadata when selected, and no account credentials anywhere. See `src/apps/yt-music/ARCHITECTURE.md`.

Audio Settings follows the same shape with `vb-app-audio-settings` (protocol 1): `AudioSettingsBackend.qml` resolves it through `VIBRANIUM_AUDIO_SETTINGS_BACKEND` or the native root's `current/bin/vb-app-audio-settings`. One deliberate difference: the facade owns the backend rather than the window, because the equalizer and the persistent loopback route outlive the window. The facade starts it lazily (first window open, equalizer activation, or loopback enable) and stops it only when the window is closed and neither persistent owner needs it; the equalizer's DSP stays in the separate `vibranium-equalizer` systemd user unit. The backend owns the PipeWire graph facts Quickshell cannot express (ports, device profiles/routes, routing targets, link creation, monitor/loopback link ownership) and the whole equalizer lifecycle, while the shell-shared `PipeWireState` observation keeps serving the bar island, OSD and privacy indicators. See `src/apps/audio-settings/ARCHITECTURE.md`.

## Reusable libraries

Put reusable native code under `src/lib/<name>/`. Follow `src/lib/ipc/build.mk` for build integration and add the library to the include list in `src/build/shared-libs.mk`. Consumers include the library's build rules and declare its source directory in `COMPONENT_SOURCE_PATHS`.

Prefer static linking for internal reusable code when appropriate, as with the IPC archive. Static archives are build artifacts, not necessarily installed runtime files. System libraries remain dynamic. If a private shared library is necessary, build it into `LIB_DIR`, declare it in `COMPONENT_LIBRARIES` and configure an appropriate executable-relative RUNPATH (for example `$ORIGIN/../lib`). Do not introduce a global `LD_LIBRARY_PATH`.

Library objects are compiled once for all components, not once per component. `src/build/shared.mk` runs `src/build/shared-libs.mk` with one flag set for every consumer, keeps the objects in `VB_SHARED_DIR` and copies the finished archives into the component's `OBJ_DIR`, so a build directory stays self-contained. The default directory is the ignored `src/lib/build`; `vb-native install` uses `shared-libs` in its build cache. Objects are separated by compiler, flags and package versions. Library code therefore cannot see a component's private defines or include paths; an option a library needs belongs in its own `build.mk`. `src/lib/layershell` has no component consumer and still builds on its own.

Libraries are not independently discovered applications merely because they contain a Makefile under `src/lib/`.

## Production updates

`vb-update` coordinates the existing update workflow: prepare and validate incoming committed native sources before merging, activate the prepared generation afterward, run migrations, verify required artifacts and reload. Its up-to-date/recovery path reconciles committed sources. Required component build failures must prevent activation of an invalid runtime; optional components follow their declared policy.

Keep production update orchestration in the updater and native build/deployment logic in `vb-native`. Do not add application-specific compilation commands to the updater when the component contract can express them.

## Diagnostics and recovery

```sh
./src/commands/vb-native status
./src/commands/vb-native install
./src/commands/vb-native verify --required
journalctl --user -u vibranium-shell -f
```

Build logs are under the native cache's `logs/` directory (for example `logs/apps/file-manager.log` and `logs/apps/text-editor.log`). Inspect the actual log and protocol output before attempting repairs. If an interrupted installation leaves pending state, `clean` followed by `install` can reset the cache and stage. Do not delete the active generation to fix a build failure. Resolve executable ownership collisions explicitly rather than forcing replacement.

Existing regression entry points reported by the implementation:

```sh
tests/shell/run-all.sh --only native-lifecycle
tests/shell/run-all.sh --only file-manager-contract
tests/shell/run-all.sh --only text-editor-native
tests/shell/run-all.sh --only text-editor-contract
```

Run relevant application and lifecycle tests after changes to shared infrastructure. Verify both development installation and committed-source preparation when modifying deployment contracts.

## Architectural rules for future agents

- Keep native application code under `src/apps/` and reusable code under `src/lib/`.
- Extend the component contract rather than adding hardcoded application branches to orchestration scripts.
- Keep source, cache, persistent state and installed runtime separate.
- Preserve validation, locking, atomic activation, recovery and process-aware cleanup.
- Keep application-specific policy inside the application; share genuinely common mechanisms across applications.
- Within applications, prefer authoritative lifecycle state, reusable contracts and declarative operation characteristics over scattered special cases. Preserve real concurrency and isolation boundaries.
- Do not introduce abstractions solely to reduce line count or executable count. Evaluate actual maintenance, runtime and safety costs.
- Do not assume a successful build means an already-running process has been replaced.
- Update this document when changing native-wide contracts and the component's own architecture document when changing its internals.
- Inspect the implementation before modifying it. Do not treat historical proposals as proof of current behavior.
