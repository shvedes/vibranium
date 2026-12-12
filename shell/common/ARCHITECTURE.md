# Shared QML library architecture

`shell/common/` is the shared primitive layer every feature consumes:
motion policy and animated primitives (`motion/`, `ui/Glide.qml`,
`ui/ColorAnim.qml`), the component library (`ui/`), the native-backend
transport client (`process/NativeBackend.qml`), window hosting
(`window/AppWindow*.qml`), requests/bus/state contracts, and the shared
file-presentation components (`file/`). The design rules these
primitives implement are stated in `shell/AGENTS.md` and
`specs/00-reactive-design.md`; this document records the concrete
contracts consumers depend on.

## Motion gate

`Glide` and `ColorAnim` carry the `MotionPolicy` gate internally:
`duration: MotionPolicy.duration(root.ms)`. Consumers request pace with
`ms:` — never `duration:` — because assigning `duration:` replaces the
gate binding and animates with motion off. `glide-gate-test.sh` enforces
zero `duration:` overrides outside the primitives themselves. `Ui`
duration tokens stay pace-only (ungated) by deliberate decision: several
read them as real delays (debounce/grace), and gating lives in the
primitives instead. Dependent animations share one progress value or
bind live geometry; timers are never used to synchronize them (see
`AGENTS.md`). `SlideSwap` exposes `settled()`/`animating`/`totalMs` so
hosts release on its completion edge, including the snap path.

## Marquee

`motion/Marquee.js`: `legMs(overflow) = max(250, round(overflow * 24))`
— a constant ~42 px/s reading pace, no floor hundred, no cap.
`returnMs` keeps the same linear pace at a 0.08 fraction with a 120 ms
floor; `endpointPauseMs` is 400 ms. `ScrollLabel` and the idle
`InputField` URL scroll consume it; very long texts therefore take
proportionally long legs by design.

## Component contracts (changed shapes consumers must know)

- `InputField.value` is always live: it binds `fieldInput.text` by
  construction with a guarded push, so consumer bindings on `value`
  stay alive. `clear()` routes through the clear-button action
  (`edited` + `cleared`, no focus grab). `PasswordBox` has the same
  bridge and a deferred, generation-guarded `submitted`; its dead
  `arrowNavigation`/`navigate` were removed. `CapsChip` was replaced by
  `CapsEcho` (shared by both fields).
- `ConfirmStage.advance()` returns an enum (`armed|confirmed|ignored`)
  and keys stages by stable ID; `ConfirmSlot` is pointer-clickable
  through the same host action as keys (opt out per site); the dead
  `cancelled` signal is gone. A signal named like a property's notify
  (`armedChanged`) once made the type unavailable and killed two boot
  chains — never reintroduce that collision.
- `Button` has a `selected` model with precedence
  not-live > pressed > selected > hovered > base. `IconButton` gained
  `selected`/`tabStop`, lost its `radius` alias, and soft-disables via
  `live`. `CheckBox.interactive` and `Toggle.focusable` are opt-in so
  visual-only uses keep zero hit items.
- `SliderRow` gained `commitOnRelease`, `jumpOnPress`, `unityAt`,
  `muted`, `hitHeight` and a focus ring; `ratio` is readonly (the
  writable mirror is `_shownRatio`).
- `Dropdown` popup options (`hoverDisabled`, `wheelFallthrough`,
  `accentMarking`, `isSelectable`, external cursor) all default off;
  `fitAnchor` (opt-in) sizes the panel to the trigger's exact width for
  compact fields whose trigger already fits the longest label;
  `ContextMenu` entries gained `shortcut`. Surface hosts resolve
  anchors through `AnchorMap.js` (parent-origin mapping, anchor scale
  excluded by construction) instead of per-host copies.
- `List.replaceModel(next, opts)` is the transactional replacement
  API; production still uses the `swapRun` adapter. Public seat actions
  replaced private pokes (`inSwap` mirrors the private swap state).
- `ReorderableColumn.rowContent` is the declarative delegate path;
  the data-only path keeps its documented `_rowY` contract for existing
  consumers. `ScrollBar.insetNeeded`/`targetKind` state the gutter
  contract. `ZebraRow.rowIndex` is required. `ScrollLabel.opticalCenter`
  defaults false (reliant sites pin it explicitly).
- `DropdownSlot` publishes `latchedH` (the destination held through a
  close) and `held` (the destination-hold state) so hosts never read
  its private latch fields.

## AppHost laziness (startup invariant)

`AppHost` facades are materialized lazily by `_ensureFacade(id)`, which
touches exactly one facade per dispatch. There must be no eager
`*FacadeReady` bindings naming the facades: materializing all of them
from `_list`/`_status`/boot refresh cost ~1.5 s on the GUI thread during
the adoption window (measured heartbeat gap 1580 ms, now <=156 ms).
Discovery verbs (`list`, `status`, describe) read Registry state only
and never ensure a facade. Audio Settings and Media Player verbs rely
on their boot units instead — an accepted asymmetry; if a boot unit is
unresolved they report unavailable rather than materializing.

## NativeBackend

`process/NativeBackend.qml` is the one JSON-lines transport: queued
requests are generation-tagged at flush (a superseded launch's queue
fails instead of replaying), a same-turn double start keeps requests
alive with the next generation, and per-app clients may set
`cancelReadCommand`/`cancelOperationCommand` for native-side
cancellation. Consumers go through its public API; probes that read its
privates are the de-facto private surface and break loudly on rename.

## Shared file presentation (`file/`)

One presentation contract serves the File Manager and the File Picker:
artwork/tile rows (`FileArtTile`, `FileRowArtwork`, `FileListRow` with
required `entry`/`engine`/`iconSize`/`fontSize` and label slots),
sidebar rows/header/reorder column, preview video, selection outline,
drag preview, and `FileListLayout.js`, which owns zoom column geometry
for both apps (zero pixel deltas at all zooms). Per-app row wrappers
keep app-specific responsibilities (inline rename, search rich text,
split-pane semantics) local; details-view rows stay app-local on shared
subcomponents. FM-specific object names are caller-passed props, not
defaults in the shared components.

## Deferred, with reasons

- Seekbars (Now Playing/lyrics) stay local: preview state is
  island-owned and their wheel semantics differ from `SliderRow`.
- Canvas painted-glyph cells and the opacity strip cannot use
  `IconButton`/`SliderRow` without changing preview semantics.
- The equalizer preset list is not `List`: a search field owns Tab
  focus there. `NumberPicker` keeps its centred digit/unit viewport.
- `List.clampY` still scans delegates per frame; unchanged by evidence
  of no measured need.
- `LauncherPanel` and probes must use public mirrors (`inSwap`), not
  `List` privates.
