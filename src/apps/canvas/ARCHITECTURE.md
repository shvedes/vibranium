# Canvas architecture

`vb-app-canvas` (`org.vibranium.Canvas`) is a standalone Qt application.
The QML implementation resides in `qml/Canvas/` and uses the pinned
`Vibranium.Common` bundle included with the application.

## Document model and assets

Canvas has no separate backend. The QML model owns document state and
serializes documents in the JSON-based `vibranium.canvas` format.

Path resolution uses `vb::paths` and the host `VbPaths` singleton;
`Paths.qml` only forwards those values. Icons load from
`VbPaths.asset("icons")` under `<generation>/share/vibranium/icons`, never
from a checkout.

Image assets are stored under `$VIBRANIUM_STATE/canvas/`. The Patrick Hand
font resides in `qml/Canvas/assets/` and is loaded by the window's
`FontLoader` using a path relative to the QML file.

## Application lifecycle

Canvas presents one window with multiple document tabs. Its D-Bus name
ensures single-instance operation. D-Bus activation uses the service
definition in `share/`.

- `org.freedesktop.Application`: `Open` opens documents in additional tabs;
  the `new` action creates a document.
- `AppControl1`: the application is dirty whenever any tab contains unsaved
  changes. `GracefulClose` prompts the user before closing a dirty session.

## Persistence and recovery

Application state is stored in `apps/org.vibranium.Canvas/state.json`.
Autosave recovery uses `$VIBRANIUM_STATE/canvas-recovery.json`.

Session checkpoints include per-tab document JSON within a 2 MiB budget.
Named documents exceeding the budget reopen from disk. Untitled documents
that cannot be recovered are explicitly identified. A session checkpoint
takes precedence over the autosave recovery copy when it is newer.

## Testing interfaces

The `--probe-open` and `--probe-drive` options expose application entry
points for automated testing.
