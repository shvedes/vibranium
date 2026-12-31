---
name: cpp-writing
description: >-
  Write or review C++ in Vibranium's src/ tree: native apps, services, tools,
  and reusable src/lib components. Covers component Makefiles, C++23/Qt6 style,
  QObject ownership, JSON-lines backend contracts, path/library reuse, and the
  no-workarounds policy. Use for .cpp/.h files and Makefiles under src/. Don't
  use for QML or Bash scripts.
---

# C++

Read `src/ARCHITECTURE.md`, the component's `ARCHITECTURE.md`, its `Makefile`,
and `tests/shell/fixtures/no-workarounds.allow` before editing. Update both
architecture docs when a contract or component internal changes.

## Layout and build contract

```
src/apps/<app>/   app/ (Qt host, main.cpp, QML bridges, D-Bus/plugin glue)
                  src/ (backend state/protocol), qml/, share/, tests/
src/services/<name>/    long-lived services (e.g. vibranium daemon)
src/lib/<name>/         include/vb/<name>/, src/, build.mk
src/tools/<name>/       native helper executables
src/build/              shared build rules and dependency helpers
```

- Keep backend logic in `src/`, presentation/host glue in `app/`. `vb-native` discovers components from `src/apps/*/Makefile`; do not add app-specific branches to orchestration scripts. New components need a `module.toml` manifest and real component Makefile. No CMake.
- Component Makefile contract:

```makefile
COMPONENT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
COMPONENT_ID := apps/my-app
COMPONENT_PROTOCOL := 1
COMPONENT_PROBE := 1
COMPONENT_EXECUTABLES := vb-app-my-app
COMPONENT_SOURCE_PATHS := . ../../lib/ipc ../../lib/paths
PKG_DEPS := Qt6Core Qt6Gui Qt6Qml Qt6Quick
include ../../build/deps.mk
include ../../build/component.mk
include ../../lib/ipc/build.mk
```

- Call `vb_require_pkg_config`/`vb_require_command`/`vb_require_file` for build deps. Keep `metadata`, `fingerprint`, `build-fingerprint`, `clean`, and staging goals working without dev packages. Optional deps use `pkg-config --exists` plus `-DHAVE_*` flags and keep fallbacks.
- Defaults: `VB_CXX_STD ?= c++23`, `-Wall -Wextra -Wpedantic`, `-O2`/`-Os` per component, hardening (`-fstack-protector-strong`, `_FORTIFY_SOURCE=3` optimized, `-Wl,-z,relro,-z,now`). Do not change flags without measurement. Do not commit `build/` output.
- Reusable libs use `src/lib/<name>/build.mk`, register outputs via `vb_shared_output`, and list the lib in `src/build/shared-libs.mk`. Static archives live under `OBJ_DIR` or `$(BUILD_DIR)/static` (`LIB_DIR` override), never staged `LIB_DIR`; consumers include `build.mk` and list the source dir in `COMPONENT_SOURCE_PATHS`. New files outside existing `module.toml` globs must be added to its `source` list.

## Style

- 4-space indentation (configured for C/C++ in `.editorconfig`), LF, final newline. Makefile recipes use tabs; CMake files (if present) use 2 spaces. Match surrounding code; do not reformat unrelated lines.
- Headers: `#pragma once`; forward-declare Qt types (`class QTimer;`) when pointers/references suffice. Include order in `.cpp`: own header, other local/project headers, Qt, C/POSIX/std headers, blank groups. Public headers live at `src/lib/<name>/include/vb/<name>/`; match component include form (`<vb/...>` or `"vb/..."`). `src/lib/host/src/vbhost.cpp` includes GIO first because GLib's `signals` field conflicts with Qt's macro.
- Braces: function opening brace on next line; `class Foo : public QObject {` and `namespace vb::x {` on same line; close namespaces with `} // namespace`. Single-statement `if`/`for` may omit braces. Constructor initializer `:` on next line.
- Naming:

| Item | Form |
| --- | --- |
| Types/classes | `UpperCamelCase` |
| Files | lowercase (`filemanagerservice.cpp`, `jsonchannel.cpp`) |
| Methods/functions/locals | `lowerCamelCase` |
| Private members | `_lowerCamelCase` (`_bus`, `_idleTimer`, `_lines`) |
| File-local constants | `kUpperCamelCase` (`kIdleQuitMs`) |
| Namespaces | `vb::<subsystem>`; file locals in anonymous namespace |

- Follow external casing at boundaries: D-Bus slots `ShowFolders`, QML properties/invokables `capsLock`/`showFolders`. `Q_PROPERTY(... READ ... WRITE ... NOTIFY ...)`, `Q_INVOKABLE`, `Q_SIGNALS:`/`public slots:` (or `Q_SLOTS:`) matching the component; emit with `Q_EMIT` or `emit` matching the file.
- Use `QStringLiteral("...")` for literals, `QLatin1String` for Latin-1 comparisons, `QString::fromLatin1/fromUtf8/fromStdString` for conversions, and `QString::arg`. QML boundary values use `QVariant`/`QVariantMap` as the existing bridge does.
- Ownership/lifetime: parent-child QObject ownership (`QObject *parent = nullptr`), `QPointer` for guarded non-owning references, `deleteLater()` for async teardown, `~X() override`, copy deletion where needed, RAII for fds/locks/temporary OS state. If a `Q_OBJECT` class is defined in a `.cpp`, include its generated `.moc` at the end (e.g. `src/apps/file-manager/app/filemanagerservice.cpp`).
- Modern C++23: `std::optional`, `std::string_view`, `constexpr`, range-for, structured bindings, `auto` when obvious. Native code avoids exceptions (only one `throw` in the tree); return `bool`/`std::optional`/result structs like `Reply::fail(...)` and check fallible calls. Do not introduce exception-based control flow.
- Comments use `//` (block comments rare). State ownership, lifecycle, threading/queue rules, protocol limits, invariants, and accepted tradeoffs; justify non-obvious constants. ASCII in code/comments; do not narrate obvious assignments.

## Runtime contracts

- **JSON-lines backends:** stdout is protocol only; stderr is diagnostics. Reuse `src/lib/ipc` (`vb::ipc::JsonChannel`, `Reply`, request framing); correlate by `id`; honor `COMPONENT_PROTOCOL` handshake. Do not block the GUI/event thread; preserve worker lanes, cancellation tokens, and generation/ownership checks. Backend owns authoritative state; QML sends intentions. Window-scoped backends stop with the window; a facade-owned backend (Audio Settings) may outlive it only by documented design.
- Publish busy/dirty via `org.vibranium.AppControl1.Status` (or portal `Busy`); `vb::*_busy` guards in `src/commands/vb-lib-core` expect that. Dev override is `VIBRANIUM_<APP>_BACKEND`; do not hardcode checkout paths. In-process services (yt-music) must keep bridge ownership explicit and avoid unintended background activation.
- **Paths:** use `vb::paths` (`home`, `configHome`, `state/Cache/Runtime`, `appState`, `generationRoot`, `asset`). Missing/relative `XDG_RUNTIME_DIR` is an error, never `/tmp`. Never read checkout/cwd/`~/.local/share/vibranium` at runtime or hardcode `shell/assets`/`catalog.jsonc`; installed generations are sealed and immutable. Use `vb-native` locking/activation/cleanup; do not bypass with manual symlinks or edits.
- Reuse `src/lib/{host,paths,session,ipc,image,mediainfo,worker,daemonclient,portalclient,cli,lyrics,layershell}` or extend it instead of duplicating path, transport, session, or image logic. Keep app policy in the app; preserve real concurrency/isolation boundaries.

## No-workarounds policy (`static/no-workarounds`)

Scans non-test C++ under `src/` and app QML under `src/apps/*/qml/`. Every match needs an exact entry in `tests/shell/fixtures/no-workarounds.allow` (`<path>:<rule>:<tag>`); new matches, stale or malformed entries fail. Do not extend the allowlist without explicit approval.

| Rule | Forbidden | Use instead |
| --- | --- | --- |
| `shell-out` | `QProcess`/`setProgram(QStringLiteral(...))`/`start(...)`, `posix_spawn*`, `exec*`, literal tool commands (`hyprctl`, `gsettings`, `git`, `systemctl`, `ffmpeg`, ...) | Link the library (GIO, Qt DBus, libcups, etc.) or shared C++ API |
| `runtime-loading` | `dlopen`, `dlsym`, `QLibrary` (except `QLibraryInfo`) | Link directly; only existing document-viewer exception |
| `checkout-discovery` | `probeVibraniumHome`, hardcoded `shell/assets`, `.local/share/vibranium`, unguarded `catalog.jsonc` | `vb::paths`/generation assets |
| `sleep` | `msleep`, `usleep`, `sleep_for`, `sleepMs` | Event loop/timers/readiness/condition variables |
| `self-env` | `qputenv("VB_...")`, `setenv("VB_...")` | Pass configuration via APIs/arguments |
| `qml-vbprocess` | `VbProcess` in app QML | Shared `NativeBackend`/`Exec` |

## Format

No `.clang-format` exists and `clang-format`'s defaults (2-space, attached braces) conflict with this repo, so do not run it blindly on existing files. Follow `.editorconfig` (4-space, LF, final newline) and the style rules manually; `unfk fix <files>` (if installed) can normalize generic EditorConfig whitespace/EOL/encoding without touching C++ syntax. If adding a `.clang-format`, derive it from the style rules above first and run it only on the touched files or hunks.

## Build and verify

```sh
make -C src/apps/<app>                  # component-local build
./src/commands/vb-native build                   # build live tree, no install
./src/commands/vb-native install                 # build/install/activate live tree
systemctl --user restart vibranium-shell  # apply native changes
./src/commands/vb-native verify --required       # validate installed generation
```

- Use `install`, not `prepare`/`commit`/`reconcile`/`vb-update`, for uncommitted work. Direct backend dev builds live under the component `build/`; temporary override uses `systemctl --user set-environment VIBRANIUM_<APP>_BACKEND=...` and remove it afterward.
- Build logs live in the native cache's `logs/`; inspect the actual log and raw protocol output on failure. Run relevant component tests from `tests/` and `module.toml` targets. Shared-lib changes require rebuilding/verifying consumers; keep fingerprints/source paths accurate. A successful build does not replace a running process—restart it.
- Policy: `python3 tools/checks/harness.py --root . --only static/no-workarounds,manifest-validation,ownership-partition`.
- Never delete the active generation to fix a failure; preserve validation, locking, pending state, and recovery. Do not claim runtime/compositor behavior from static inspection.
