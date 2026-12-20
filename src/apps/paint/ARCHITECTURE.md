# Paint architecture

## Application structure

`vb-app-paint` is a standalone Qt application with the D-Bus identity
`org.vibranium.Paint`. Its QML frontend resides in `qml/Paint/` and uses
a pinned copy of `Vibranium.Common` bundled with the application.

Path resolution uses `vb::paths` and the host `VbPaths` singleton;
`Paths.qml` only forwards those values. Icons load from
`VbPaths.asset("icons")` under `<generation>/share/vibranium/icons`, never
from a checkout.

Paint has no separate backend process. The QML drawing surface owns the
raster document and editing state. The application supports Paint JSON
projects and raster exports in PNG, JPEG, WebP and PPM formats.

## Window and application lifecycle

Paint runs as a single instance, enforced through its D-Bus name, with one
monitor-sized window. The window uses the largest screen reported by
`VbHost.screens`.

The application exposes the following D-Bus interfaces:

- `org.freedesktop.Application`: `Open` loads a project or places an image
  on a fresh sheet. The `new` action creates a new document.
- `AppControl1`: the document is dirty when it contains unsaved operations
  since the last save. `GracefulClose` prompts before closing a dirty document.

D-Bus activation is provided by the service definition in `share/`.

## State and session recovery

Application state is stored in `apps/org.vibranium.Paint/state.json`.
Session checkpoints consist of a compact state record and a transparent
PNG stored at `apps/org.vibranium.Paint/session.png`.

The checkpoint has an 8 MiB budget and includes committed operations only.
If the recovery image is missing, corrupt or truncated, the restored
document remains dirty and the application displays a notice. Recovery
must not silently present an empty document as a clean, saved state.

## Testing

`--probe-open` and `--probe-drive` provide application test entry points.
Standalone application coverage is provided by `qml/paint-standalone`.
