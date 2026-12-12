# vb-file-picker-portal backend

The XDG FileChooser portal backend for Vibranium. It implements
`org.freedesktop.impl.portal.FileChooser` (the *impl* interface from
xdg-desktop-portal's `data/org.freedesktop.impl.portal.FileChooser.xml`)
behind the stock `xdg-desktop-portal` frontend, and presents requests in
the running shell's existing File Picker window. It replaces the GTK
backend for this one interface (see the migration); ScreenCast,
screenshots, permissions and every other portal stay with their current
implementations.

## Process shape

D-Bus activation starts this process on demand (service file in
`share/`, pointing at the native generation's stable
`current/bin/vb-file-picker-portal`). It owns exactly two things:

* the bus name `org.freedesktop.impl.portal.desktop.vibranium`, exporting
  the FileChooser adaptor at `/org/freedesktop/portal/desktop`;
* a private Unix socket (`$XDG_RUNTIME_DIR/vibranium/file-picker-portal.sock`,
  mode 0600) that the shell connects to. This process hosts the socket so
  a request that arrives before the shell is ready can wait for the
  shell's reconnect instead of failing against a socket nobody owns.

It keeps **no filesystem state**: no directory models, no workers, no
caches. The idle timer (10 s) is arbitrated solely by the service: it
exits only when nothing is pending, queued or presented **and** no shell
is connected. While the shell is connected it stays resident (one idle
event loop, ~3 MiB PSS measured), and a presented dialog therefore
survives the idle boundary indefinitely — the timer never completes or
kills a live request. Wiring the timer straight to app quit bypassed
that arbitration and closed presented dialogs at exactly the idle
interval; do not reintroduce it. After shell loss the countdown re-arms
and the process exits promptly; the next portal call activates a fresh
instance. A second instance fails bus-name registration before touching
the socket, and `listen()` refuses a socket already served by a live
predecessor instead of unlinking it.

`vb-file-picker-portal --ping` is a client mode for the updater's busy
guard (`vb::file_picker_busy` in `bin/vb-lib-core`, checked by
`vb-update` before touching the checkout or reloading the shell): it
connects to the bridge socket, asks `pending`, and prints `idle` or
`busy: ...`. Ping connections are answered and dropped without ever
displacing the registered shell connection (only a hello handshake
promotes a connection to "the shell").

## Wire protocol (shell bridge)

JSON Lines over the private socket:

| Direction | Message |
| --- | --- |
| shell → backend | `{"type":"hello","protocol":1}` |
| backend → shell | `{"type":"request","id":N,"method":"OpenFile\|SaveFile\|SaveFiles","title":…,"acceptLabel":…,"multiple":bool,"directory":bool,"currentFolder":…,"currentName":…,"currentFile":…,"filters":[{"name":…,"patterns":[{"type":0\|1,"pattern":…}]}],"currentFilterIndex":N,"choices":[{"id":…,"label":…,"options":[{"id":…,"label":…}],"selected":…}],"files":[…],"appId":…,"parentWindow":…,"modal":bool}` |
| backend → shell | `{"type":"cancel","id":N}` |
| shell → backend | `{"type":"result","id":N,"response":0\|1\|2,"uris":[…],"pathKeys":[…],"choices":{id:selected},"currentFilterIndex":N,"writable":bool}` |

Options are normalized once in `portaloptions.cpp` with typed D-Bus
extraction (`QList<PortalFilter>`, the choices tuple, `QList<QByteArray>`
for `files`): generic `QVariant` extraction from demarshalled
`QDBusArgument` holders is unsafe, and malformed advisory options are
dropped rather than failing the call.

## Request lifecycle

The frontend passes a request handle path with each call. The service
exports an `org.freedesktop.impl.portal.Request` object there (version
2, `Created` emitted once registered, `Close` forwarded as a bridge
`cancel`), holds the method call open with a delayed reply, and queues
callers FIFO behind the one presented request — a newer request never
replaces a pending one, and the queue is capped at 32 with a
deterministic error beyond that. Every path completes the held call
exactly once with `(response, results)`:

* shell result 0/1/2 → validated (see below) and forwarded;
* frontend `Close` → shell is cancelled and the call completes with 2
  (the GTK backend's convention); a late shell result for that id is
  dropped as stale;
* shell disconnect while presented → the presented call completes with
  2 instead of hanging the application; queued requests wait for a
  shell reconnect inside their own budget;
* no shell handshake within `VB_FILE_PICKER_PORTAL_SHELL_WAIT_MS`
  (default 20 s) → response 2;
* SIGTERM → pending calls complete with 2 during service teardown.

The shell side (FilePicker.qml) mirrors this: one presented request,
a small FIFO for portal arrivals while an internal visit is open, and
disconnect retires the presented portal visit and the queue.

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
path. The shell returns each selection's display path plus the native
backend's `pathKey` (base64url of the raw absolute path bytes,
`native/apps/file-manager/src/pathkey.h`); the service prefers the key
so non-UTF-8 names survive to a correct URI.

`writable` is reported for OpenFile from the shell's result (the picker
always answers true; there is no read-only toggle). `choices` and
`current_filter` are marshalled with registered metatypes
(`portaltypes.h`) so their signatures are exactly `a(ss)` and
`(sa(us))`.

## What the shell does with a request

FilePickerWindow drives a dedicated `vb-file-manager` process
(FilePickerBackend.qml — same executable and protocol as the File
Manager, separate process, no `--control` socket, no root/admin mode)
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

## Parent window, modality, focus

`parentWindow` is carried on the request record but not acted on.
Quickshell 0.3.2's `Window` has no transient-parent property (checked
against `quickshell-core.qmltypes`), and a layer-shell surface cannot be
a Wayland transient child, so genuine parent modality is not available
to this window architecture. What it does get: the host requests
activation when the loader arms (`FilePickerHost`), the window is a
layer surface above normal windows, and it opens on the output holding
keyboard focus (`Hyprland.focusedMonitor` matched to the Qt screen by
name, primary-screen fallback). Focus returns to the previous surface
when the layer window unmaps. Simulating modality with compositor
rules or a second dispatch was deliberately rejected. The requesting
application's own output cannot be derived from the opaque
parent-window surface id, so focused-output placement is the reliable
approximation.

## Local verification with real applications

Automated coverage drives the frontend in a private bus with a fake
shell; for a live session (after installing the generation, running
the migration and reloading the shell), verify with:

```sh
# GTK (zenity uses the portal when GTK_USE_PORTAL=1)
GTK_USE_PORTAL=1 zenity --file-selection --multiple --title="Pick"
GTK_USE_PORTAL=1 zenity --file-selection --save --filename="$HOME/out.txt"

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

Shell disconnects no longer complete a presented request: the backend
arms its handshake budget, re-presents on the next hello, and sends a
`sync` line so a restarted shell can retire visits that already died.
Only budget expiry completes the request (response 2). Ownership is
first-hello-wins: a second hello from another process (a stray test
instance) is ignored rather than displacing the registered shell; a
legitimate restart always arrives after the old connection dropped, so
it still takes over cleanly. Test harnesses additionally point the
shell-side socket path at a per-run throwaway endpoint
(`VB_FILE_PICKER_PORTAL_SOCKET` in `tests/shell/lib/qmlprobe.sh`), so
offscreen probes never reach the production service at all.

The picker is presented by `FilePickerHost` through the shared
`AppWindowLoader`: a lightweight `FilePickerSurface` maps first (stable
title `Vibranium File Picker`, `firstFrameReady` skeleton fade) while
the retained, precompiled window content attaches, so backend readiness
never gates the first frame. A Hyprland window rule in
`default/hypr/window-rules.lua` floats and centers that title (Hyprland
tiles toplevels by default, ignoring the requested 1220x700), so the
requested geometry is what renders. The rule keys on the stable title
because every Quickshell window shares one app class. The host owns the
backend session: `startSession()` at request acceptance (spawn overlaps
content compile), `endSession()` once the surface is gone, so no
backend process is retained after close. Retaining the compiled
component costs ~7 MB open / ~12-17 MB retained and a warm interactive
present of ~40 ms, in exchange for a cold presentable time of ~67 ms
instead of ~340 ms; that trade is accepted.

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
refuses while a request is presented (`vb::file_picker_busy` over the
service's `--ping`, checked before changing the checkout and again
before reloading the shell); ping connections never displace the
registered shell connection.

## Configuration

`migrations/1797200000.sh` installs `share/vibranium.portal` and the
D-Bus service file under the user data dir and sets
`org.freedesktop.impl.portal.FileChooser=vibranium;gtk` in whichever
user portal configuration would be read first, seeding it from the
effective system default when the user has none so other interfaces
keep resolving as before. The GTK backend remains the fallback.

Environment: `VB_FILE_PICKER_PORTAL_SOCKET` (socket path override),
`VB_FILE_PICKER_PORTAL_IDLE_MS` (0 disables idle exit),
`VB_FILE_PICKER_PORTAL_SHELL_WAIT_MS`, `VB_FILE_PICKER_PORTAL_DEBUG`.
