# vb-layer-shell: QtWaylandClient layer-shell integration

This library puts a `QWindow` on a `zwlr_layer_surface_v1` instead of an
xdg toplevel, through a `QWaylandShellIntegration` plugin named
`vb-layer-shell`. It exists for the clipboard history overlay, which must
appear above fullscreen windows with exclusive keyboard focus. The overlay
window itself is not here; that is separate clipboard work. This directory is the
standalone proof: plugin, typed contract header, vendored protocol, and
a QtQuick proof harness under `tests/`.

## Pieces

| Piece | Role |
| --- | --- |
| `include/vb/layershell/layershell.h` + `src/layershell.cpp` | The contract (below) as a typed `Config`, `apply()` for C++, `configFromWindow()` for the plugin, and `clipboardOverlayConfig()`. No Wayland and no private headers. |
| `src/layershellqml.cpp` | The QML face: `Vibranium.LayerShell` singleton with `apply(window, namespace, layer, anchors, keyboardInteractivity, exclusiveZone)`. Register once from `main()` with `vb::layershell::registerQmlTypes()` before loading QML. |
| `src/plugin/` | The plugin `.so`: shell integration, layer surface wrapper, plugin registration, and one stub symbol (below). Links only QtCore/QtGui/QtWaylandClient and libwayland-client. |
| `protocol/wlr-layer-shell-unstable-v1.xml` | Vendored wlroots protocol. Generated at build time with `wayland-scanner`. Local changes: the `namespace` argument is renamed `namespace_str` because the scanner would emit a C++ keyword (argument names are not on the wire), and the copyright sign is spelled `(c)` for plain ASCII. |
| `build.mk` | The pattern other `src/lib` libraries use, plus the plugin target. A component includes it with `BUILD_DIR` set and takes `$(VB_LAYER_SHELL_LIBRARY)` (the archive) and `$(VB_LAYER_SHELL_PLUGIN)` (the `.so`). Private-header include paths are derived from the installed Qt version and added as `-isystem`. |
| `tests/` | Proof harness and `run.sh`. Not installed, not registered in any catalog. |

## Window contract

A window requests a layer surface by carrying dynamic properties that
the plugin reads once, when Qt creates the platform window (first
show). `vb::layershell::apply()` sets them from C++; the QML singleton
sets the common subset. Setting the properties directly is equally
valid; the property names are the contract.

| Property | Type | Meaning | Default |
| --- | --- | --- | --- |
| `vbLayerShellNamespace` | QString | Required. Non-empty means "layer window". | (none: plain toplevel) |
| `vbLayerShellLayer` | int | 0 background, 1 bottom, 2 top, 3 overlay | 3 |
| `vbLayerShellAnchors` | int | Bitmask: 1 top, 2 bottom, 4 left, 8 right | 15 |
| `vbLayerShellKeyboardInteractivity` | int | 0 none, 1 exclusive, 2 on-demand (needs protocol v4; downgraded to exclusive with a warning on older compositors) | 1 |
| `vbLayerShellExclusiveZone` | int | Passed to `set_exclusive_zone` verbatim, including -1 (ignore) | -1 |
| `vbLayerShellMarginTop/Right/Bottom/Left` | int | `set_margin` values | 0 |
| `vbLayerShellOutputName` | QString | `wl_output` name from `QWaylandScreen::name()`. Empty means the output containing the pointer at open time, else the first output, else null (compositor decides) | empty |
| `vbLayerShellInputRegion` | int | 0 full surface (no region set), 1 empty region (no input), 2 window mask (Qt applies the `QWindow` mask) | 0 |
| `vbLayerShellSize` | QSize | Requested size. Empty means the window content size, except an axis anchored to both opposite edges is sent as 0 so the compositor assigns the span | empty |

Invalid enum values never reach the compositor: the parser clamps them
to the defaults above and the plugin logs one warning line per problem.
The exclusive zone is deliberately not clamped; -1 and positive values
are both meaningful.

The clipboard overlay contract is `clipboardOverlayConfig()`:
namespace `vibranium:clipboard`, layer OVERLAY (3), anchors 15,
keyboard exclusive, exclusive zone -1, full input region.

## Loading and fallback semantics

Load with the environment set before `QGuiApplication` is created:

```text
QT_WAYLAND_SHELL_INTEGRATION=vb-layer-shell
QT_PLUGIN_PATH=<dir containing wayland-shell-integration/libvb-layer-shell.so>
```

Qt splits `QT_WAYLAND_SHELL_INTEGRATION` on `;` and tries each name in
order until one plugin initializes. This plugin's `initialize()`
returns true even when `zwlr_layer_shell_v1` is absent, for two reasons:
returning false with only `vb-layer-shell` configured would leave the
process with no shell integration at all, and per-window fallback is
more precise than either/or. Semantics per window:

- No namespace property: the window is delegated to the stock
  `xdg-shell` integration, created internally through
  `QWaylandShellIntegrationFactory::create("xdg-shell", display)`.
  Plain windows in the same process keep full toplevel behaviour
  (popups, activation, decorations). This is the "never break plain
  windows" requirement, and the proof harness runs a plain second
  window beside the overlay to show it.
- Namespace set, global advertised: a `VbLayerShellSurface` is created.
  No `xdg_surface` or `xdg_toplevel` object exists for that window.
- Namespace set, global absent: one `degraded: no-layer-shell` warning
  per process, then the xdg delegation above. The overlay opens as a
  plain toplevel and stays usable on foreign compositors.
- Plugin fails to load entirely (for example a Qt version mismatch):
  Qt logs the loader error and moves to the next name in the list.
  Production launchers should therefore set
  `QT_WAYLAND_SHELL_INTEGRATION=vb-layer-shell;xdg-shell` as a belt on
  top of the internal delegation.

Popup and tooltip windows that carry a namespace are delegated to
xdg-shell with a warning. A real xdg popup parented to a layer surface
needs the `zwlr_layer_surface_v1.get_popup` handoff plus the xdg popup
machinery; that is future work, not silently dropped behaviour.

## Surface lifecycle

- Creation order in the wrapper constructor: `get_layer_surface`,
  then `set_anchor`, `set_exclusive_zone`, `set_margin`,
  `set_keyboard_interactivity`, `set_size`, then the input region.
  Qt's initial `wl_surface.commit` without a buffer follows in
  `QWaylandWindow::initWindow`, which is exactly the initial commit
  the protocol asks for.
- `configure` events are stored pending. The first one applies inline
  (ack, resize, expose); later ones go through
  `applyConfigureWhenPossible()`. `isExposed()` stays false until the
  first configure is acked, so Qt cannot attach a buffer early. A zero
  configure dimension keeps the current window size for that axis.
- A configure with size 0 for an axis means "client decides"; the
  initial `set_size` uses 0 for any axis anchored to both opposite
  edges, so an all-anchors surface takes the full output span.
- `closed` from the compositor is forwarded as a close event on the
  `QWindow`. Window close destroys the layer surface in the wrapper
  destructor, which Qt runs before the `wl_surface` is destroyed.
- `setWindowSize` and `propagateSizeHints` re-send `set_size` with the
  contract size; commits happen on Qt's next frame.
- `nativeResourceForWindow` answers `zwlr_layer_surface_v1` and
  `layer_surface` with the role object, and forwards everything else
  to the xdg fallback.

The protocol is bound at most at version 4 (adds on-demand keyboard
interactivity and the shell `destroy` request). Version 5
(`set_exclusive_edge`) is not requested; the exclusive zone contract
here is edge-agnostic, matching the all-anchors overlay.

The generated wlr-layer-shell protocol code references the C symbol
`xdg_popup_interface`, which `libQt6WaylandClient` does not export.
`build.mk` therefore generates the stable `xdg-shell` client header
and private code from `wayland-protocols` with `wayland-scanner` and
links the generated protocol object into the plugin. There is no
hand-written interface stub; `get_popup` uses the real stable
xdg-shell protocol object.

## Private-API risk and rebuild trigger

This plugin is built against `QtWaylandClient` private headers
(`QWaylandShellIntegration`, `QWaylandShellSurface`, `QWaylandWindow`,
`QWaylandDisplay`, `QWaylandScreen`, the factory and plugin headers).
Those headers are explicitly unstable across Qt releases. The failure
mode we want is loud, not silent: a Qt upgrade that changes the
private ABI either fails this build, or the installed `.so` fails to
load (undefined symbol), in which case Qt falls back per the loading
semantics above and the `degraded` path keeps windows usable while
the log shows why.

Consumer components must put `Qt6WaylandClient` in their `PKG_DEPS`
(and `wayland-client`) so the component fingerprint in
`src/build/component.mk` hashes the package version: a qtwayland
update then changes the fingerprint, forces a rebuild of the plugin,
and a build break fails the install visibly instead of shipping a
stale-binary plugin. That is the ADR-09b containment argument. The
proof was built and run against Qt 6.12.1 private headers; treat any
Qt minor bump as a rebuild-and-rerun-`tests/run.sh` event.

## Production install location

Do not write into the system Qt plugin directory. Stage
`libvb-layer-shell.so` under the clipboard bundle at
`plugins/wayland-shell-integration/` and have the clipboard launcher
(unit `Exec=` start, or the binary itself before `QGuiApplication`)
pin:

```text
QT_PLUGIN_PATH=<bundle>/plugins
QT_WAYLAND_SHELL_INTEGRATION=vb-layer-shell;xdg-shell
```

Constrain both variables to the clipboard process only; other
Vibranium processes must not inherit them. `$ORIGIN`-relative plugin
paths are brittle with `QT_PLUGIN_PATH` (it is a plain path list), so
resolve the bundle directory from `/proc/self/exe` in the launcher
wrapper, as the generation layout already requires for other pinned
paths. The `;xdg-shell` tail is cheap insurance against a
fingerprint-skipped rebuild after a Qt update.

## Size versus the estimate

The 06-helpers.md estimate for ADR-09b was 600-900 lines for
integration plus window wrapper plus configure and keyboard handling.
Actual counts (excluding the vendored protocol XML and the test
harness): plugin and wrapper 528 lines, contract library and headers
323 lines, 851 total; build integration (`build.mk` and the standalone
`Makefile`) adds 131. The plugin core alone sits inside the estimate;
the contract library is the part the estimate did not itemise. The
vendored `wlr-layer-shell-unstable-v1.xml` is 411 lines of upstream
protocol text and is not counted as written code.

## Proof

`tests/run.sh` builds everything clean, then runs the QtQuick proof
app (plain QtQuick, no Vibranium.Common) in nested Hyprland: the
overlay gets `get_layer_surface` at layer 3 with no `get_toplevel`,
typed keys reach the text field, Esc (injected with `wtype`) dismisses
before the env-timer fallback, the surface is destroyed on close, and
the process exits 0. It also checks a plain second window beside the
overlay, the plugin-disabled toplevel fallback, and a headless
gamescope lane. It exits non-zero when the nested lane cannot run, so
a missing compositor reads as pending, never as a pass.
