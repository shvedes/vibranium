---
name: qml-writing
description: >-
  Write or review QML and JS in Vibranium's shell/ and qml/ trees: component
  structure, qmldir/module boundaries, reactive state ownership, motion
  synchronization, async request lifetime, and policy checks. Use for .qml/.js
  under shell/ or src/ui-kit/Vibranium/ and app QML under src/apps/*/qml. Don't use
  for C++ backends or Bash scripts.
---

# QML

Authoritative behavior rules are in `docs/design/shell.md` and
`shell/common/ARCHITECTURE.md`; revisit them for state ownership, motion,
windows, readiness, focus, and lifetimes. Machine-enforced module/import rules
are in `tools/checks/policy/` and `tools/checks/README.md`. Older docs use
`common/...` for primitives now under `src/ui-kit/Vibranium/Common/` (paths below are
current).

## Before editing

1. Trace every input to the authoritative state write and each visible result.
2. Read the module `qmldir`, `module.toml`, and a sibling component.
3. Check the layer/tier import contract below; keep shared mechanisms in the
   owning primitive.
4. For motion, name the per-frame invariant. For async work, name the real
   readiness/completion edge and request identity.

Fix the owning mechanism, not each consumer. Preserve public contracts unless
the task requires changing them and updating all consumers.

## File shape and style

```qml
pragma ComponentBehavior: Bound

// qmllint disable uncreatable-type
import QtQuick
import Quickshell.Wayland
import qs.common
import Vibranium.Common.Ui 1.0

import "Model.js" as Model

// File header: ownership, single writer, lifecycle/readiness edges, and
// non-obvious invariants.
Item {
  id: root

  required property var model
  property bool busy: false
  readonly property bool hasItems: root.model.length > 0
  property var _cache: ({})

  signal chosen(int index)

  function _sync() { /* ... */ }

  Component.onCompleted: root._sync()
  Component.onDestruction: /* release owned resources */
}
```

- 2-space indent (`.editorconfig`), LF, final newline, double quotes, no semicolons, `//` comments (no `/* */`). ASCII in comments; non-ASCII only for literal UI glyphs.
- `pragma ComponentBehavior: Bound` on component files using bound delegates/outer ids. `pragma Singleton` files must have a matching `singleton` entry in `qmldir`; `Compat.qml`/`VbCompat.qml` are version gates with matching major/minor and `# vb-version 1.0` in `qmldir`.
- Imports: pragma, `qmllint` directives, Qt imports, Quickshell, `qs.*`/`Vibranium.*`, aliased relative JS imports. Use `id: root` for the root (277 files do); refer to `root.x` inside functions/handlers.
- Declare explicit types (`bool`, `int`, `real`, `string`, `color`); `property var` only for records/maps/opaque objects, documenting the shape. Use `required property` for caller-input dependencies, `readonly property` for derived values, `_` prefix for private state/functions.
- Publish replacement values; do not mutate nested fields of object-valued properties (`root._slots = nextSlots`, `root._colors = next`). Route keyboard/pointer/menu/IPC paths through one named action. Read-only queries must not build UI, move focus, or trigger interaction.
- Signals use `signal name(args)`; never name a signal like a property's notify signal (`armedChanged` collision broke boot chains).
- The tree is ~31% comments. Each non-trivial file gets a header block stating ownership, single writer, lifecycle, and rejected alternatives; inline comments explain invariants, frame timing, and edge cases. Use `// --- section ---` dividers in long files. Do not narrate obvious bindings.
- JS libraries: header comment, then `.pragma library`; pure functions with no Qt/Quickshell imports; `const`/`let`, `===`, double quotes, no semicolons, no input mutation. `.import` is valid only in JS, never in QML; relative imports use `import "File.js" as Alias` and the target must be `.pragma library`. Libraries used by `node-vm` tests add guarded `module.exports` (see `src/ui-kit/Vibranium/Common/Core/math/Range.js`).

## Modules, registration, boundaries

- `src/ui-kit/Vibranium/Common/<Tier>` (`Core`, `Context`, `Menu`, `Ui`, `Music`, `Graph`, `Io`) must compile alone and never import `Quickshell` or `qs.*`. Allowed module imports:

| Tier | Allowed Vibranium/Qt modules |
| --- | --- |
| `Core`, `Context` | `QtQml` |
| `Menu` | `QtQml`, `Vibranium.Common.Core`, `Vibranium.Common.Menu` |
| `Ui` | `QtQml`, `QtQuick`, `QtMultimedia`, `Vibranium.Common.Core`, `Context`, `Ui` |
| `Music`, `Graph` | `QtQml`, `QtQuick`, `Vibranium.Common.Core`, `Context`, `Ui`, own tier |
| `Io` | `QtQml`, `QtQuick`, `Vibranium.Host`, `Vibranium.Common.Core`, `Context`, `Io` |

- Common UI reads host facts through `VbContext` (`src/ui-kit/Vibranium/Common/Context/`), not shell singletons. `shell/boot/ContextBinding.qml` is the only binder of shell singletons into `VbContext`; extend the context contract instead of adding host imports.
- Shell layers: `shell/shell.qml` (composition) → `boot`; `boot` → `common|features|services`; `features` → `common|services`; `services` → `common`; `common` → `common` only. No boot imports outside `boot/` and `shell/shell.qml`; services never import features; bar and wallpaper stay isolated. Shared code goes in `common/` (or host-independent `Vibranium.Common`).
- `shell/boot/generated/{floor,services,features,bar,demand}/` are generated from `*.unit.json` by `node shell/scripts/gen-units.mjs`; do not hand-edit. Only `Boot.qml`, `BootServices.qml`, and `BootLate.qml` import their pinned handler dirs. Change `*.unit.json` and regenerate.
- Every `.qml` sibling in a module dir needs a `qmldir` entry (`Type 1.0 File.qml` or `singleton Type 1.0 File.qml`); entries use `1.0`, type name matches filename stem (only allowlisted renames: `AppState <- state/State.qml`, `Clipboard <- ClipboardProxy.qml`). Hook files named by `.unit.json` and `ContextBinding.qml` are exempt.
- Import whitelist: `Qt*`, `Quickshell*`, `Vibranium.Common*`, `Vibranium.Host*`, declared `qs.*` modules. `QtQuick.Controls` must be aliased (`import QtQuick.Controls as Ctl`), the alias must be used, and it may appear only in `shell/common/` or `src/ui-kit/Vibranium/Common/Ui/` wrappers.
- `VbProcess` is forbidden in app QML; use shared `NativeBackend`/`Exec`. Update `module.toml` `source`/`tests` lists for new files not covered by globs.

## State, motion, async, lifetime

- One fact, one authoritative owner: persisted intent → `Settings`/feature store; external facts → observing service; interaction → surface/controller; presentation → rendering component; cross-surface geometry → `shell/common/state/DesktopLayoutState.qml`. Do not copy derived state into writable properties without a documented lifecycle. Keep hot-path bindings cheap.
- **Never use timers to synchronize animations.** Animate one authoritative progress property and bind dependent visuals (`shell/features/wallpaper/WallpaperView.qml` `transProgress`); bind live geometry (`shell/common/ui/IslandHost.qml`, `src/ui-kit/Vibranium/Common/Ui/SlotGrowth.js`, `src/ui-kit/Vibranium/Common/Ui/DropdownSlot.qml`); advance discrete actions on completion/phase edges (`shell/features/menu/MenuPanel.qml` `handoff`). Use `src/ui-kit/Vibranium/Common/Ui/MotionPolicy.qml`, `src/ui-kit/Vibranium/Common/Ui/Glide.qml`, `src/ui-kit/Vibranium/Common/Ui/ColorAnim.qml`, and `Ui` duration tokens. For `Glide`/`ColorAnim` set `ms:`, never `duration:` (it replaces the motion-gate binding; `static/glide-gate` rejects it). Snapping/disabled motion/destruction are normal paths: they still complete actions and release waiters.
- Wait on real readiness edges (`Loader` status, model count/extent, transition completion, focus grant), never timers or `Qt.callLater` as readiness proof. Guard deferred results with request identity/generation (`src/ui-kit/Vibranium/Common/Core/request/RequestGate.qml` or equivalent); invalidate on close, replacement, unload, or output loss.
- Distinguish focus request from compositor grant (`src/ui-kit/Vibranium/Common/Ui/PanelFocus.qml`, `shell/common/bus/SurfaceClaim.qml`); stale closes release only their own claim. Preserve selection/scroll by stable id, not index; prefer temporary empty selection over highlighting the wrong item.
- Decide visibility and lifetime independently: use `Loader`/URL gates for heavy feature UI, keep warm state when reopen must preserve it, and release owned subscriptions, timers, claims, and geometry on close/unload/output removal. Keep delegate identity stable across reorder/resize/unrelated changes (`shell/features/bar/Zone.qml`, `src/ui-kit/Vibranium/Common/Ui/List.qml`, `src/ui-kit/Vibranium/Common/Ui/ReorderableColumn.qml`).
- Per-output windows use the current live screen set (`Ui.validScreens` filters placeholders; `Ui.primaryScreen` is first valid). Distinguish layer-shell window vs rendered content; keep the window stable when only content animates. Secrets live in `SecretStore` handles, never properties/argv/notifications; child processes use direct argv through `Exec`/`NativeBackend` (TUI exception via `vb-launch-tui`).

## Format

No repo-compatible auto-formatter is configured. Do not run `qmlformat` (defaults to 4-space indent and semicolons, and rewrites signals/object layout, producing large diffs) or Prettier on QML/QML JS (the `.pragma`/`.import` directives are not valid JS and Prettier adds semicolons). Follow `.editorconfig` (2-space, LF, final newline) manually; use `qmllint` for static validation and `unfk fix <files>` (if installed) for generic EditorConfig whitespace/EOL/encoding cleanup only.

## Verify

- QML/JS: `qmllint` or `python3 tools/checks/harness.py --root . --only static/qmllint`.
- Module/import edits: `python3 tools/checks/harness.py --root . --only architecture/imports,architecture/layers,architecture/qmldir,architecture/common-tiers,static/no-workarounds`.
- Unit/generated edits: `node shell/scripts/gen-units.mjs --check`; regenerate with `node shell/scripts/gen-units.mjs`.
- File additions: `python3 tools/checks/harness.py --root . --only manifest-validation,ownership-partition`.
- Behavior: pure JS in `node-vm`; construction/bindings/frame values in offscreen Quickshell; layer mapping, keyboard grants, exclusive zones, input regions, and hotplug only in a real compositor. Exercise reversal, replacement, disabled motion, close-during-load, output removal, and overlapping instances. Do not add behavior tests that read product source text.
- QML-only shell reload: `./src/commands/vb-cmd-reload` or `systemctl --user restart vibranium-shell`.
- Report the contract changed, checks run, and what remains unverified (especially compositor/performance claims).
