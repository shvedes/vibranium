# vb-paths

One run-time path resolver shared by native components (`src/lib/paths`):
C++23, standard library and POSIX only, so the Qt-free daemon and clipboard
link it directly.

## Contract

| Function | Value | Environment override |
| --- | --- | --- |
| `home()` | `$HOME`, else `getpwuid` | `HOME` |
| `configHome()`, `stateHome()`, `cacheHome()`, `dataHome()` | XDG base directories with their spec defaults | `XDG_*_HOME` |
| `runtimeBase()` | `$XDG_RUNTIME_DIR`; missing or relative is an error (`std::nullopt`), never `/tmp` | `XDG_RUNTIME_DIR` |
| `vibraniumState()` | `stateHome()/vibranium` | `VIBRANIUM_STATE` (names the Vibranium state directory itself) |
| `vibraniumRuntime()` | `runtimeBase()/vibranium` | `VIBRANIUM_RUNTIME` (names the Vibranium runtime directory itself) |
| `vibraniumCache()` | `cacheHome()/vibranium` | `VIBRANIUM_CACHE` (names the Vibranium cache directory itself) |
| `appState(appId)` | `vibraniumState()/apps/<appId>` | — |
| `generationRoot()` | parent of the canonical executable's `bin/` | — |
| `asset(relative)` | `generationRoot()/share/vibranium/<relative>` | — |

`generationRootForExecutable(executable)` and
`assetForGeneration(root, relative)` expose the same derivation for tests
and synthetic inputs.

No function reads the checkout, the cwd or `~/.local/share/vibranium`.
A process keeps its generation assets when `current` moves. The `VbPaths`
QML singleton in `src/lib/host` exposes the same values to QML; host and
daemon unit tests compare all three resolvers over an environment table.

## Build integration

Include `build.mk`; link `$(VB_PATHS_OBJECTS)` or
`$(VB_PATHS_LIBRARY)`. Development builds stage
`shell/assets/icons` into `build/share/vibranium/icons` through
`src/build/component.mk`; `vb-native` stages the same tree into each
generation at `<gen>/share/vibranium/icons`.

## Tests

`make -C src/lib/paths test` runs the standalone unit checks, including
the XDG defaults, override semantics, missing/relative runtime base,
generation derivation and asset paths.
