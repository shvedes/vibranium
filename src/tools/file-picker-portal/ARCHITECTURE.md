# vb-core-file-picker-portal backend

The XDG FileChooser portal backend for Vibranium. It implements
`org.freedesktop.impl.portal.FileChooser` (the *impl* interface from
xdg-desktop-portal's `data/org.freedesktop.impl.portal.FileChooser.xml`)
behind the stock `xdg-desktop-portal` frontend, and presents requests in
its own window (window presentation, in this binary). It replaces the
GTK backend for this
one interface (see the migration); ScreenCast, screenshots, permissions
and every other portal stay with their current implementations.

Path resolution uses `vb::paths` (and `VbPaths` in QML) for host paths,
runtime/state roots and icons. Icons load from `VbPaths.asset("icons")`
(`<generation>/share/vibranium/icons`), never from a checkout.

## Process shape

D-Bus activation starts this process on demand (service file in
`share/`, pointing at the native generation's stable
`current/bin/vb-core-file-picker-portal`). It owns exactly two things:

* the bus name `org.freedesktop.impl.portal.desktop.vibranium`, exporting
  the FileChooser adaptor at `/org/freedesktop/portal/desktop`; its
  read-only `Busy` property is true while a request is presented or
  queued.

It keeps **no filesystem state**: no directory models, no workers, no
caches. The idle timer (10 s) is armed at startup, disarmed on admission
while a request is presented or queued, and re-armed when the queue
drains. It exits only when nothing is pending, queued or presented; it
never completes or kills a live request. An activated instance that
never serves a request therefore exits after the idle interval, and the
next portal call activates a fresh instance. A second instance fails
bus-name registration before touching any presenter state.

The FileChooser adaptor exposes a read-only `Busy` property
(`PortalService::hasPending()`). `vb::file_picker_busy` in
`src/commands/vb-lib-core` checks `NameHasOwner` and then reads that property with
`busctl --user --auto-start=no`; `vb-update` calls it before touching the
checkout or reloading the shell. No owner means idle; an unexpected
D-Bus error is reported as busy (`busy: unknown`).

## In-process request contract

`PickerSession` (exposed to QML as the `pickerSession` context property)
carries typed `Q_GADGET` values between `PortalService` and the QML
host. `PortalService` calls `present(PickerRequest)` and `dismiss(id)`;
the session emits `present(PickerRequest)` / `dismiss(int)` to QML.
QML builds a default `PickerResult` with `newResult()`, fills its typed
fields, adds choice values with `addChoice(id, value)` and calls
`settle(PickerResult)`; the session emits `settled(PickerResult)` back to
the service. Stale settles are ignored.

Options are normalized once in `portaloptions.cpp` with typed D-Bus
extraction (`QList<PortalFilter>`, the choices tuple, `QList<QByteArray>`
for `files`): generic `QVariant` extraction from demarshalled
`QDBusArgument` holders is unsafe, and malformed advisory options are
dropped rather than failing the call.

## Request lifecycle

The frontend passes a request handle path with each call. The service
exports an `org.freedesktop.impl.portal.Request` object there (version
2, `Created` emitted once registered, `Close` completes the request
itself), holds the method call open with a delayed reply, and queues
callers FIFO behind the one presented request: 1 active + 31 queued.
The 33rd concurrent request is rejected with response 2 before admission.
Every path completes the held call exactly once with `(response, results)`:

* presenter result 0/1/2 -> validated (see below) and forwarded;
* frontend `Close` -> the presented dialog is dismissed and the call
  completes with 2 (the GTK backend's convention); a late result for
  that id is dropped as stale;
* SIGTERM -> pending calls complete with 2 during service teardown.

## Validation and URIs

Before completing a successful call the service revalidates the
selection against current filesystem state with plain `stat(2)` — this
is portal-specific validation, not a second filesystem backend:
Caller-provided byte-string options are validated before presentation:
an interior NUL (anything past the terminator) rejects the whole request
with response 2 — a truncated reinterpretation could name a different
destination — and list-shaped options are capped (64 filters/patterns,
32 choices, 4096 files). OpenFile paths must exist (a broken symlink
counts as an existing selectable leaf; its target is the caller's
problem) and match the directory/file kind requested; SaveFile's parent
must be a directory and its target must not be one
(nothing is created, truncated or overwritten — the document portal
grants the caller access to the returned path); SaveFiles expands the
caller's file names under the chosen folder, uniquifying collisions as
`name (1).ext` and refusing names that would escape the folder.

Result URIs are `file://` with per-byte percent-encoding of the raw
path. The presenter returns each selection's display path plus a
`pathKey` (base64url of the raw absolute path bytes); the service
prefers the key so non-UTF-8 names survive to a correct URI.

`writable` is reported for OpenFile from the presenter's result (the
picker always answers true; there is no read-only toggle). `choices`
and `current_filter` are marshalled with registered metatypes
(`portaltypes.h`) so their signatures are exactly `a(ss)` and
`(sa(us))`. In window presentation mode the standalone
`current_filter` name is also carried as `PickerRequest.currentFilter`
and preselects `currentFilterIndex` by name match against `filters`.

## What the window does with a request

FilePickerWindow drives a dedicated `vb-app-file-manager` process
(FilePickerBackend.qml — same executable and protocol as the File
Manager, separate process, no control socket, no root/admin mode)
for streamed listings, stat probes, places/devices, `mkdir`, `mount`/
`unmount`/`unlock`, `mediaInfo` and thumbnails. The sidebar, preview
pane and context menus share the File Manager's components
(`FileSidebarRow`, `FileSidebarHeader`, `FileThumbnail`,
`FilePreviewVideo` in `shell/common/file/`; the File Manager wraps the
same implementations), including DISKS/REMOVABLE DISKS sections with
usage meters and mount-on-click for unmounted volumes. Listings page
lazily (5,000-entry first page, more on scroll — measured ~3× faster
first presentation at 100k entries than 20,000, with filter/sort/hidden
changes loading the remaining pages before judging completeness).
For portal requests the picker instead sends sort/filter fields the
backend applies *before* paging (`_list` server-order path in
`fsbackend.cpp`, snapshot-stamped so continuations stay consistent,
one-entry snapshot cache on the Browse lane): first pages are globally
correct under any portal filter/sort at ~1 s per 100k-entry
materialization in C++ (~60 ms per cached continuation), instead of
frontend load-all. Network locations and portable devices come from
the same `networks` inventory the File Manager merges with its saved
drives (read from shared shell state, not a second configuration);
connecting mounts via GIO and navigates to the fuse path, whose
selections portal-return as ordinary `file://` URIs.
`FilePickerWindow.qml` keeps the request visit, navigation history, preview
and footer refresh, view preferences, keyboard/rubber-band interaction,
notices and the window contract; the places/devices/networks sidebar
(`PickerSidebar.qml`) and its inventory state (`PickerPlacesController.qml`,
`PickerPlacesLogic.js`), the path-field completion popup
(`PickerPathPopup.qml`, `PickerPathController.qml`, `PickerPathLogic.js`),
folder loading and streamed listing projection
(`PickerListingController.qml`, `PickerListingLogic.js`), and selection with
the stat-validated accept path (`PickerSelectionController.qml`,
`PickerSelectionLogic.js`), modal dialogs (`PickerDialogsController.qml`,
`PickerDialogs.qml`) and context menus (`PickerMenusController.qml`,
`PickerContextMenus.qml`) are extracted siblings staged alongside it. The
window's visual chrome is split into four sibling components that take
`picker: root`: `PickerHeader.qml` (navigation buttons, path bar, view
controls), `PickerListingView.qml` (the three view projections, delegates,
column headers, rubber-band surface and scrollbars), `PickerPreviewPane.qml`
(thumbnail/video, metadata, media and text preview) and `PickerFooter.qml`
(status totals, choice controls, path/filter fields and action buttons).
Geometry ids are exposed through window aliases so the existing wheel,
reveal, focus and scroll plumbing keeps one owner. The
listing controller owns the generation-guarded `list` stream, backend
sort/filter parameters, tail-aware `ListModel` projection and directory-change
patches; the selection controller owns the authoritative selection and
save-target probe/accept gates, calling the window's navigation, notice,
preview and settlement edges. The dialogs controller owns the shared appear
progress state, delete/new-folder/network-drive/properties actions while
`PickerDialogs.qml` renders the six cards over one scrim; the menus controller
owns menu entries, targets, choice state and the escape path while
`PickerContextMenus.qml` renders the four `ContextMenu` instances and their
dismiss scrim (menu geometry is emitted through signals handled by the
window). Every probe-visible property and function stays aliased or forwarded
on the window root, so the window is still the one authority for navigation,
notices and settlement.
All requests (portal and internal alike) filter and sort in the
backend before paging: portal patterns verbatim (exact globs with
character classes, case-sensitive, MIME patterns), legacy internal
globs pre-normalized by `FilePickerModel.legacyFilterPatterns` into
case-insensitive backend patterns (plus the size gate), so there is
one ordering/filtering pipeline and the window only projects loaded
pages. The window stat-validates the
final selection before settling; the service stat-validates again
before replying. Sandboxed callers keep the standard document-portal
grant flow in the frontend — this backend neither bypasses nor
recreates it.

## Helper scope and teardown

`PickerHost.qml` builds the helper path from the generation root:
`VbPaths.generationRoot + "/bin/vb-app-file-manager"`, pins it when
`VbHost.statPath` reports an existing file, and takes precedence over
the environment/native-root fallback used by direct probes. The helper
is never guessed from the cwd, `PATH`, a sibling of the portal binary or
a bundle search.

One presentation owns one helper process group. `FilePickerBackend`
starts the helper only when a request is presented (`PickerHost` on the
present edge; `FilePickerWindow._begin` for direct probes) and never
while the portal is idle; an idle portal builds no window and starts no
helper. The helper runs as its own process-group leader
(`VbProcess.processGroup` -> `setpgid(0, 0)`). When the presentation ends
(result, cancel, `Close`, caller loss or queue drain), the portal
completes the call and hides the window first, closes the helper's
stdin, and starts a 2 s timer. At expiry the helper process group is
killed with `SIGKILL` (`kill(-pid, SIGKILL)`), so a helper blocked in a
filesystem call cannot hold the portal reply or survive the visit. A
second request starts a fresh helper; each portal call completes once.

`cli/portal-impl` covers this with a scratch generation under
`$ROOT/gen` (copies of the hooks binary, `vb-app-file-manager` and the
staged QML): the idle portal has no helper/window, a fake helper that
ignores stdin is killed as a group within 3 s while `Close` completes in
under 1 s, and a FUSE stall fixture (`fixtures/fuse_stall.py`, whose
`getattr` on `/stall` sleeps 60 s) exercises the same path against a
blocked real helper. The stall assertions use `fusepy` when importable
and `/dev/fuse` plus `fusermount3`/`fusermount` are available; otherwise
the suite records an explicit `t_skip` with the reason and stays green.

## Parent window, modality, focus

The portal's Makefile generates the `xdg-foreign-unstable-v2` client
protocol with `wayland-scanner`. `PickerParent` binds `zxdg_importer_v2`
from the registry of Qt's existing `wl_display` on the first presentation
and filters expose/surface events on the picker window. After the window
is exposed, it takes the `wl_surface` through
`QNativeInterface::QWaylandApplication`/`QWaylandWindow`, imports the
`wayland:<handle>` toplevel, calls `set_parent_of(surface)` and flushes.
The imported object is destroyed when the presentation ends or when the
protocol's `destroyed` event arrives; in that case the picker stays
unparented with one debug line instead of a warning per request. `x11:`
handles are ignored with one debug line, and an offscreen/no-Wayland
display is a silent no-op. Hardware verification is still owed: a GTK4 caller
with `GTK_USE_PORTAL=1` must show the picker transient for it.

The picker is a regular toplevel in this process (no shell, no
`FilePickerHost` boot requirement). The requesting application's own
output cannot be derived from the opaque parent handle, so focused-output
placement is the approximation used.

## Local verification with real applications

Automated coverage drives the frontend in a private bus against the
test-driver variant window; for a live session (after installing the
generation and running the migration), verify with:

```sh
# GTK (zenity uses the portal when GTK_USE_PORTAL=1)
GTK_USE_PORTAL=1 zenity --file-selection --multiple --title="Pick"
GTK_USE_PORTAL=1 zenity --file-selection --save --filename="$HOME/out.txt"

# Transient parenting: with a live Hyprland session, run the
# GTK4 chooser above and, while it is open, inspect the read-only client
# list; the picker client must show the caller as its parent.
hyprctl -j clients

# Qt: any Qt app using QFileDialog::getOpenFileName / getSaveFileName /
# getExistingDirectory (portal-backed under QT_QPA_PLATFORM=wayland)

# Firefox: Settings or any <input type=file> (uses the portal on Wayland)
# Chromium/Electron: any <input type=file> upload dialog

# Flatpak (document-portal grants): pick a file, then confirm the app
# can read it and the file appears under /run/user/$UID/doc/
flatpak run <app-id>

# Fallback check: temporarily point Exec at a missing binary (or move
# the service file away), restart xdg-desktop-portal, and confirm the
# GTK chooser appears instead of an error.
```

Sandboxed callers receive document-portal URIs from the frontend as
usual; this backend returns plain `file://` URIs of host paths, and the
frontend's grant flow is untouched.

## Session-bus registration gotcha

`dbus-broker` only watches service directories that existed when it
started. If the migration creates `~/.local/share/dbus-1/services/`
fresh, the running broker never registers the new name: activation
returns "The name is not activatable" and every portal call fails
instantly with response 2 while all synthetic tests (fresh private
buses) pass. The migration therefore reloads the broker
(`systemctl --user reload dbus-broker`, a notify-reload unit — rescans
service dirs without dropping the bus) whenever it changes files. The
same applies to any future D-Bus-activated component.

Test harnesses use a per-run driver socket (`VB_PICKER_TEST_DRIVER`), so
offscreen probes never reach the production service at all. The test
driver calls `PickerSession` directly with typed requests and results and
settles through `settle(PickerResult)`.

`main.cpp` loads `PickerHost.qml` in this process and exposes the
`PickerSession` owned by `PortalService` as `pickerSession`. `PortalService`
presents through that session (`present(PickerRequest)` / `dismiss(id)`
out, `settled(PickerResult)` in). No shell and no `FilePickerHost` boot
are required; the window, its backend session and its lifetime are owned
by this binary.

## Preferences

`FilePicker.qml` is the sole writer of the `filePicker` ShellState
section, independent of the File Manager's preferences (the network
drive inventory in shared state is the one deliberate sharing). Stored
values are validated and clamped on read: view mode (legacy `"tree"`
maps to details), sort, `hiddenLast`/`foldersFirst`, zoom -3..6,
sidebar width 140-360 (default 202, seeded at declaration), column
widths 64-320, per-caller last folders sanitized. Null/boolean stored
values fall back to defaults rather than coercing to minima. No portal
request parameter is ever persisted, and a portal request's
`currentFolder` always wins over the remembered folder. The updater
refuses while a request is presented (`vb::file_picker_busy` reads the
FileChooser `Busy` property, checked before changing the checkout and
again before reloading the shell).

## Configuration

`migrations/1798900000.sh` configures the FileChooser backend preference; the generation links `share/vibranium.portal` and the
D-Bus service file under the user data dir and sets
`org.freedesktop.impl.portal.FileChooser=vibranium;gtk` in whichever
user portal configuration would be read first, seeding it from the
effective system default when the user has none so other interfaces
keep resolving as before. The GTK backend remains the fallback.

Environment: `VB_FILE_PICKER_PORTAL_IDLE_MS` (0 disables idle exit),
`VB_FILE_PICKER_PORTAL_DEBUG`.
