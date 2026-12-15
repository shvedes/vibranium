# vb-file-manager backend

This document is the map for changing the native file manager. It describes
the process boundary, the thread model, the ownership rules, and why the hot
paths look the way they do. When in doubt, optimize for the invariants here
before adding a cache or a thread.

## Reusing native app startup and IPC

The shared components live in `qs.common`. Instantiate one
`AppWindowLoader` in the app facade. Bind its `presented` flag to the app's
visibility, point `contentSource` to the main QML view, and provide an
`AppWindow` as its `surfaceComponent`.

```qml
AppWindowLoader {
  id: loader
  presented: app.visible
  contentSource: Qt.resolvedUrl("ExampleView.qml")
  surfaceComponent: AppWindow {
    id: surface
    title: "Example"
    width: 900
    height: 600
    presented: app.visible
    contentComponent: loader.contentComponent
    contentProperties: ({ host: surface })
    onCloseRequested: app.hide()
  }
}
```

In this example, `ExampleView.qml` declares a `host` property and parents
its content to `host.contentItem`. The loader keeps compiled content across
visits and releases the surface when the app closes. A cold view can use the
surface's loading label while compilation finishes. A warm view attaches
before its first frame. Apps can bind `firstFrameReady` to a short, bounded
data preparation step while the view already issues native requests.

Use one `NativeBackend` client per executable. A view can call `release(view)`
on destruction to detach its read callbacks. Set `cancelReadCommand` when the
backend supports cancellation by `replaceKey`. File Manager starts its process
when shown. An approved close sends `shutdown` and closes stdin. Reopening
queues requests for a fresh handshake if the previous process is still exiting.

Build the C++ transport, `libvb-native-ipc.a`, with
`make -C native/lib/ipc`. Apps include `<vb/ipc/jsonchannel.h>` and
`<vb/ipc/reply.h>` from `native/lib/ipc/include` and link the archive
statically. The library provides nonblocking JSON-lines I/O, output pressure
notifications, event delivery, and response framing. The app supplies command
routing and worker policy. Qt6Core and the optional system libraries remain
dynamic dependencies; there is no private shared library or `$ORIGIN` runpath.
The installed File Manager generation contains one executable. The backend
uses `/proc/self/exe` to launch worker mode from the running executable even
if a rebuild has replaced its path.

## FileManager1 service mode

`vb-file-manager --filemanager1` is a separate, activation-only mode
(`filemanager1service.{h,cpp}`, QtDBus adaptor mirroring the media
player's MPRIS publisher): D-Bus starts it on the first
`org.freedesktop.FileManager1` call, it claims the name without
replacement (another manager's ownership is respected), forwards
ShowFolders/ShowItems into the shell via detached `vb-shell app call`
invocations, and quits after 120 s idle for re-activation. No
filesystem backend, dispatcher or worker runs in this mode. The
service file (`share/org.freedesktop.FileManager1.service`) is
installed by migration `1797400000.sh` against the generation's
stable `current/bin` path. QtDBus is an optional build dependency
like GIO: without it the mode is unavailable and browsing is
unaffected.

## Process and protocol

`vb-file-manager` is a child of the shell. It reads one JSON object
per line on stdin and writes one JSON object per line on stdout. The first
write is a `ready` event with `protocol: 1`, `version`, `pid` and the thumbnail
worker count and mutation cancellation capabilities. Every command has an
`id`, and every answer carries it back. Directory and device events are
broadcasts. Progress carries the request id, phase and a `notice` boolean;
the event stream is independent of whether the window shows a card. A terminal
reply contains `ok` and follows the worker's cleanup.

The window is free to have many requests in flight. Answers may arrive out of
order and are correlated by id. A request without `"interactive": true` is a
fence: it waits for every earlier request and later requests wait for it. The
shell always sets `interactive`, but scripts and tests rely on the fence for
read-after-write ordering.

### Local identity

A local name is an arbitrary non-NUL byte sequence, so the backend never
round-trips one through `QString`. Enumeration, path joining, `statx`,
symlink reads, watchers, staged outputs and every local mutation carry the raw
`QByteArray` produced by `readdir`. The display string exists only for the
window.

Every local entry carries `pathKey`: the unpadded base64url encoding of the
raw absolute path (`pathkey.h`). It is stateless and is not a capability or a
path-traversal defense; the handlers still resolve and validate the path.
Requests accept it where a scalar identity is needed (`pathKey`, `rootKey`,
`destinationKey`) and inside array items as `{"pathKey": ...}`. A plain
display path must be canonical UTF-8. A path containing U+FFFD needs a key
because it may display multiple byte spellings. A malformed key fails the
request even when display text is supplied.

QML selection actions publish keys before display paths. External path-only
writes resolve once against their pane. Each pane derives row indices by key
and by unambiguous display path, so selection and keyboard steps can resolve
the current row without scanning the listing. Watcher patches and selected
local rows use raw path keys when present. The window retains selected and
clipboard identities across navigation for scalar and array requests. Remote URIs
and unkeyed virtual paths stay strings. Relocating cached rows across the
Root Mode boundary drops keys until the destination supplies its own.

When the shell starts the backend with `--control`, it also listens on a
private Unix socket at `$VIBRANIUM_RUNTIME/file-manager.sock`. The socket is
mode 0600 and is removed on exit. `vb-file-manager --ping` connects to it and
prints `idle` or `busy: <operations>` from `Dispatcher::activity()`, which
reports active and queued mutations registered by the dispatcher. A probe
or test that starts the binary without `--control` does not open the socket.
The update and native install tools use this query to refuse replacing the
runtime or restarting the shell while a mutation would be discarded.

## Threads

One event thread owns stdin/stdout, admission and the reply queue. A job runs
on one worker lane, with thumbnail decoding using a bounded pool.

| Lane | Work | Why it is separate |
| --- | --- | --- |
| Browse | `list`, `stat`, `trashList`, watcher | Newest list supersedes the old one; a stale walk stops at the next entry. |
| Search | `search` | Must never wait behind a folder-size walk. |
| Usage | `usage` | Properties on a huge tree must not delay a search. |
| Metadata | `mediaInfo` | Media probing runs independently of navigation. |
| Files | ordinary mutations | Copies on this lane serialize. |
| Archives | compression and extraction | Codec and archive I/O work uses one background-priority lane. |
| Archive checks | codec discovery and destination checks | A slow destination check is independent of browsing and running archives. |
| Launch | open a local file or terminal | Launch can run during long mutations. |
| Applications | desktop entry catalog, MIME associations, "Open with" launching | A first-run catalog scan and D-Bus activation must not hold up browsing or mutations. |
| Print | printer discovery, capabilities, job submission, listing and cancellation | cupsd may stall; printing must never delay browsing, menus or the window. |
| Inventory | `locations`, `places` polling | Standard folders can arrive without probing disks or starting GVfs. |
| Devices | mount/unlock/unmount, admin I/O | Owns the process's single GIO admin mount. |
| Network | remote browsing and open | Remote reads run independently of local browsing. |
| Thumbnail and cache | decode, inspect and clear thumbnails | Codec and cache work stays outside listing and mutation lanes. |

Each thumbnail lane reuses one child process, started with
`--thumbnail-worker image` or `--thumbnail-worker media`. The child sets its
address-space limit and loads the selected codec stack by its versioned
library name. It reports an unavailable codec in its reply. The backend can
kill a stalled child, and an unavailable codec leaves the
other mode usable. Only encoded thumbnails cross the worker pipe. The backend
owns the disk cache and returns paths to the shell. Before decoding, a
render also cross-reads (read-only) the Media Player's caches under its
fingerprint formulas — image thumbs at the same bucket, and its 192px
first-frame posters for video buckets it can cover — so a raster either
app already produced serves both; each app still owns, counts and evicts
only its own namespace.

`usesAdminSession` selects Devices for both reads and mutations. An elevated
Files mutation reserves both lanes in submission order so a pending transfer
cannot be overtaken by a local transfer or an unmount. Its operation descriptor
still determines cancellation and close protection.

Only the event thread touches the pending deque or a lane's `active` slot. A
worker receives one job at a time and reports completion by posting a lambda
back to the dispatcher. No mutex protects scheduler state.

`FsBackend` itself is stateless for file operations. The one stateful member is
`DeviceService` (GIO monitor + admin mount); the lane table above is what makes
that safe. The directory watcher is created on the event thread, then moved to
Browse before any job is accepted. It keeps named watch slots (one per
pane per window, namespaced by the owning window) and shares the
underlying inotify descriptor when several slots watch one directory.
The event thread initializes the GIO volume monitor on the first inventory
snapshot. The window requests this snapshot after its initial folder loads.
The facade requests `locations` when opening, so standard folders can load
alongside the first directory without triggering the monitor. It keeps the
latest Places and devices in memory for subsequent opens.

## Job lifecycle

1. `JsonChannel` parses a line and calls `Dispatcher::submit`.
2. Control commands (`ping`, `cancel`, `cancelRead`) answer immediately, even
   while every lane is busy. `ping` also returns `busy` and the active
   `operations`, the same payload the control socket serves.
3. Admission rejects a 129th pending job or more than 16 MiB of queued wire
   bytes with `busy`.
4. An interactive read with a `replaceKey` supersedes older jobs with the same
   key: pending ones get `superseded` at once, active ones have their
   `CancelToken` cancelled. The running handler stops at its next check; its
   reply is replaced with `superseded`.
5. `schedule()` starts the first runnable job for each free lane. Ordered jobs
   use a sequence-number fence.
6. The worker handles the request, frames the reply with its id, and posts
   the bytes back for the event thread to write.
7. When input is closed and no job is active or pending, the channel drains and
   the process exits.

`Dispatcher::_operations` defines each mutation's lane, cancellation policy
and control-socket description. The dispatcher uses the same descriptor for
admission, activity, targeted cancellation, and shutdown. `shutdown` removes
queued background requests, cancels running background work, and drains any
remaining mutations. Plain stdin EOF drains the queue for scripted clients.
Codec cancellation is cooperative. A codec call or filesystem syscall already
in progress returns independently of the event thread.
`stop()` on SIGTERM or a broken pipe stops admission, cancels every job,
clears the queue, asks each thread to quit and joins them. No worker ever needs
the event thread to finish: the GIO volume snapshot is a queued handoff with a
one-second deadline, external commands are polled, and every walk checks its
token. If the event loop is already gone, the snapshot returns empty instead
of deadlocking the join.

Blocking external services are bounded rather than trusted. CUPS runs in
process on the Print lane over an explicit `http_t` connection. `httpConnect2`
bounds connection establishment; `httpSetTimeout` installs a 250 ms read/write
callback that aborts the operation when the job's cancellation flag is set or
the monotonic request deadline expires. Non-mutating reads use a 1.5 s budget
and submission uses 20 s. The callback is cooperative: it runs on the Print
lane, never terminates a thread and never introduces a helper process. A
healthy shutdown therefore joins within a few milliseconds, and a blocked
print lane releases SIGTERM within its deadline. `cupsEnumDests` was rejected:
on CUPS 2.4.20 it ignored both its `msec` argument and a silent endpoint and
did not return within 20 s, so discovery uses one bounded Get-Printers request
instead. Userspace cannot bound a thread stuck in uninterruptible kernel I/O;
no such join is claimed to be interruptible.

## Backpressure

The channel pauses scheduling when 4 MiB of replies are queued and resumes
below 1 MiB. While paused, the channel disables stdin, coalesces directory
and device changes, and drops intermediate progress. The listing worker can
have two stream frames pending in Qt's event queue and waits for room in the
channel before posting more. Cancellation wakes that wait. Non-streamed
requests can still produce one complete response per active worker.
`JsonChannel` discards request lines larger than 8 MiB.

Admission is enforced on both sides. `NativeBackend.qml` allows 128 ordinary
pending requests, including pre-handshake requests queued up to 16 MiB of
serialized UTF-8. Live cancellation has bounded reserved reply slots. A
refused request calls its failure callback with `busy` before the backend ever
sees it. A request cannot migrate from the backend's bounded queue into an
unbounded QML queue, and the window stays closable while saturated. The
mutation helpers remove their operation card when admission returns no id, so
a mutation is never silently dropped or left as a permanent spinner.

## Hot paths

### Archive operations

Compression reports preparation while validating and enumerating sources and
opening the archive writer. The first accepted data or finished entry starts
running progress, including archives whose entries have no payload. Archive
tasks run at lower CPU priority on Linux. Automatic codec parallelism reserves
capacity for other work, and the dispatcher bounds the archive queue. I/O
buffers are reused across members. Archive password and destination conflicts
stay with the archive workflow, including cleanup of staged extraction.

### Window operations

Submit file and storage mutations with `FileManagerBackend.mutate`. It
registers each operation before sending it, applies progress by request id,
and removes it after its terminal reply and completion callback. Every entry
starts with `notified: false`; the first progress event whose backend policy is
eligible latches it true, and only then does the window create a card. Silent
operations still own a registry entry, so cancellation, concurrency limits and
the close guard behave exactly as they do for a visible one. Rename and undo
use the same registry without a policy channel.

An archive password retry or destination conflict always retains its
continuation in the settled notice, even when progress stayed silent.

The operation cards use projections of the registry and its last results.
Ordinary read requests stay with their window or viewport owner.

The window close guard uses the registry's busy state. An intercepted close
expires when it becomes idle. A confirmed Stop and close targets every
cancellable request together and waits for all terminal replies before ending the
session. The dispatcher then stops background work, joins the worker threads,
and releases their child thumbnail processes.

### Listing

`_list` opens the folder once, reads names with `readdir`, and stats each child
with `statx(dirfd, name, AT_SYMLINK_NOFOLLOW)` relative to that descriptor.
`d_type` is not needed for listing because statx carries type, mode, size,
uid/gid, timestamps and birth time in one call.

Each request keeps at most 250 000 raw names and returns one page of
20 000 rows by default. Both reply formats use the same directories-first
partition so a plain refresh can continue with streamed pages. A reply
carries `hasMore`, an opaque `cursor` (the path key of the last name), and
a `snapshot` fingerprint of the open directory's device, inode, mtime,
size and hidden-file policy. A continuation must match the path and
fingerprint before enumeration. It resumes after the cursor or fails with
`stale-listing` if that name disappeared. The fingerprint detects directory
changes between requests but cannot provide transactional isolation.

Both panes own their own continuation state. A page shares the pane's
replacement key with navigation and refresh. The pane buffers the page's
frames until success, so a failed read leaves the previous rows intact and
retrying cannot duplicate partial results. A stale cursor restarts the
listing. Beyond the enumeration bound the reply sets `truncated`.

The previous path built a `QFileInfo` per entry, asked it for `isDir`, `size`,
`permissions`, `ownerId`, `birthTime` and `isReadable/Writable/Executable` (the
last three each call `access(2)`), cleaned the path string, and matched a mime
glob. On a 5,000-file folder that was ~196 ms. The statx path is ~42 ms.

Important pieces:

* `describeAt` returns a plain `EntryFacts`; `appendEntryBody` writes compact
  JSON directly. Building one `QJsonObject` per row and serializing the
  document cost ~50 ms per 5,000 rows by itself.
* Permission bits, not ACLs, drive the read/write/execute badges. The badges
  are computed from the mode and the process's real credentials, so a listing
  makes no `access(2)` calls. POSIX ACLs are the known approximation.
* Mime facts are cached per file name in a bounded thread-local map. Qt's
  extension match also honors literal globs (`CMakeLists.txt`), so caching by
  suffix alone would be wrong; a refresh of the same folder gets hash hits.
* A child that disappears between `readdir` and `statx` is skipped rather than
  emitted as a zeroed row.
* Listings and watch updates inspect a 256-byte header for executable
  regular files to classify scripts and binaries. Nonblocking open and
  descriptor validation keep a replacement FIFO from stalling Browse.
* `countChildren` defaults to false. The status bar's single-selection stat
  still asks for it and gets the exact number (100 000 children: ~25 ms);
  ordinary navigation, the tab restore and the listing itself never enumerate
  a folder just to label it. A count is therefore either absent or exact,
  never approximate.

### Streaming a listing

A navigation `list` sets `"stream": true`. The backend describes entries
in the same order used for a plain refresh. The first batch holds up to 256 rows; later batches
close once their encoded rows reach 256 KiB or 1 024 rows, whichever comes
first. A single oversized row is still emitted as its own frame, so framing
cannot be broken by a long path or unexpected metadata. Each batch is
`{"id":...,"event":"entries","entries":[...]}`. The final reply is the same
object without `entries` and with `"streamed": true`. Batches carry the id, so
the QML backend hands them to that request's `onEvent` and keeps the request
pending until the final `ok`.

The window can paint the first batch while the worker describes the rest.
The final reply carries the totals without repeating the rows. Superseding a
listing cancels its worker and drops queued batches.

QML paints the first batch immediately and coalesces later batches at the
frame boundary. The target batch grows with the displayed listing to avoid
rebuilding a large projection for every small batch. A partial batch is
published once it reaches 90 ms of frame time, even if the stream has
stalled. The terminal reply synchronously flushes any pending rows.
Only the active request can publish. Each merge uses
`FilePickerModel.mergeRows`, which shares the full-sort comparator. Each pane
synchronizes a structural `ListModel` by stable row identity. Insertion and
removal runs preserve all surviving delegates.

The local directory watcher batches inotify events for 250 ms and reads
metadata for the affected names. A `changed` event carries existing entries
in `entries` and raw path keys of vanished names in `removed`. A File Manager
pane with a complete listing merges the entries into its sort order and
drops removed identities. A pane with a continuation reloads because its
directory snapshot can be stale. The File Picker reloads membership so its
Tree and paging projections use the same listing. An unavailable directory,
hard-link alias, watch retirement or overflow, more than 128 changed names,
or blocked IPC output requests a full refresh. Existing rows remain
available until the replacement arrives.

Writers that stage local outputs register a descriptor with Browse while they
work. The watcher samples active stages for the displayed folders and sends
`stagedOutputs` snapshots with the usual entry metadata and MIME detection
from a bounded header read. The window merges these rows into the active sort
order. Selection and filesystem actions use the published entries.
Compression, extraction and staged replacements keep their private paths
and publish through their existing commit paths. The
normal directory watch brings those items into the actionable listing.
Their icons and names use 50% opacity while staged and fade to the regular
entry opacity on publication under the shell motion policy.

### Search and usage

`Directory` owns `fdopendir` and exposes its descriptor. `sortedEntries` keeps
the smallest `limit` names with a heap, so a folder larger than the visit budget
never materializes a full vector. Search classifies a child from `d_type`,
stats only matches and `DT_UNKNOWN` entries, and recurses with `openat` from
the parent descriptor. This is why search went from ~46 ms to ~6 ms on the
10,000-file fixture. The window sorts the final result itself, so
`searchDirectory` streams names with `readEntries` instead of `sortedEntries`:
no per-folder heap or final sort is paid for order the reply discards. On a
120,040-file fixture that cut the walk from 75.4 ms to 52.2 ms median with the
same visit count.

The query is tested against each entry's path relative to the search root, so
a folder name in the middle of the path selects the entries beneath it. The
absolute root prefix is deliberately excluded: otherwise a query that occurs
in the root itself would select the whole tree. A match whose relative path
crosses a dotfile folder is marked hidden even when its own name is plain, so
the window's local hidden filter drops the whole subtree and the toggle stays
honest during a search. `adminSearch` applies the same relative-path and
hidden-ancestor rules for Root Mode.

A streamed search (`"stream": true`) publishes matches while it walks. The
first match is its own batch so the window can paint a result at the earliest
possible moment; later batches are bounded by 160 rows or 60 ms. The dispatcher
only hands a `ChunkSink` to lanes that can stream, which now includes Search.
Each batch is an `entries` event carrying that request's id. The terminal reply
reports `count`, `truncated` and `visited` with an empty `entries` array and
`streamed: true`; a client that did not ask to stream still receives the
complete array in one reply. A superseded search is cancelled by `replaceKey`,
and both the backend and the window drop batches whose generation no longer
matches, so a slow walk cannot repaint newer results.

`measureTree` is the single traversal engine for `usage`, copy planning and
trash sizing. It counts from `d_type`, stats regular files for their size, and
never follows symlinks. Visit/depth limits and the `CancelToken` are parameters,
not globals.

### Applications and Open with

`ApplicationService` runs only on the Applications lane and reads the same
desktop entry database the system menus use. Its dependency is reported in the
Settings > Diagnostics card as `glib`, with the runtime library version next to
the thumbnail and archive rows. The inventory comes from
`g_app_info_get_all()`, filtered by the desktop entry rules a user-facing list
needs: `Hidden`, `NoDisplay`/`OnlyShowIn` (through `g_app_info_should_show`),
an Exec that exists without D-Bus activation, and a `TryExec` that resolves on
`PATH`. Entries are sorted by display name with the desktop id as the tie
break, so filenames never leak into the menu.

MIME types are resolved per selected path: folders map to `inode/directory`,
files go through `QMimeDatabase` (shared-mime-info, so local magic beats the
extension), and a missing or untypeable path returns `unknown: true` with no
candidates. Compatible applications come from `g_app_info_get_all_for_type()`,
which already honours `mimeapps.list` added/removed lists, desktop `MimeType`
keys and type inheritance. A multi-selection keeps the intersection: an
application must be registered for every selected type, because "open these"
means one process receives them all. The default application for the first
type is sorted first and flagged `default`; the UI uses that flag for the
separator above the picker, not to change any association.

The same reply carries the recently used applications and a `sharedDefaultId`.
History is a shell preference keyed by MIME type, but the request hands the
whole map to the backend, which resolves the ids for the primary type against
the catalog it already has. That keeps a second application inventory out of
the window and makes "exclude unavailable applications" a property of the same
registry the menu lists. `sharedDefaultId` is non-empty only when every
selected type resolves to the same default application; the menu uses it for
the `Open` row's icon and leaves folders and mixed selections with the generic
glyph. Recent history is capped at three per MIME type, moves a reused
application to the front, and is written only after a successful launch.

Launching resolves the desktop id again at request time rather than trusting
the cached record, so an application removed between discovery and launch
replies `unavailable` instead of silently doing nothing. `g_app_info_launch()`
expands the `Exec` field codes, passes argv without a shell, honours
`Terminal=true` and routes `DBusActivatable` entries through D-Bus activation;
local files may reach `%u`/`%U` as paths or `file:` URIs, which the desktop
entry specification allows. A spawn failure is a `failed` reply carrying
GLib's message, which the window shows as a notice.

The picker only renders what the host already resolved. Its categories are
ordinary rows in one flat `ListModel` with stable ids (`__header:Recommended`),
not Qt section delegates, and every row has the same height. Qt's section
bookkeeping keeps a separate content estimate that moves as section headings
are realized; the moving height re-clamps `contentY` and interrupts motion near
the list ends. Uniform ordinary rows keep `contentHeight` exact from the first
frame. The headings themselves are the shared settings `SettingsSection`
component, the scrollbar gets a reserved column derived from its width plus
`Ui.s` so it never overlaps a row and never changes row width when the thumb
fades, and the status bar reads the selected desktop id rather than a hint.
The context menu's icon column has one authoritative source: a resolved
`iconSource` suppresses the themed glyph, so exactly one icon is painted and
asynchronous resolution replaces one with the other instead of stacking them.

The catalog caches the inventory, per-type association lists and default ids
for the life of the Applications thread. Its destructor disconnects and
releases monitors and their context on that lane. A private `GMainContext` holds `GFileMonitor`s for
the XDG application directories, the user and system `mimeapps.list` files and
`mimeinfo.cache`. Each read drains that context without blocking, and a change
marks the catalog dirty; the next lookup rebuilds it from GIO, so an install,
removal or association override is visible to the very next request rather
than on a timer.

### Diagnostics

`diagnostics` is a cache-free Inventory-lane read that returns one check per
dependency and capability. Each check carries its id, category, description,
version, state (`healthy`, `degraded`, `missing`, `blocked`), message, technical
details, functional impact, resolution where one is known, and whether the
capability is optional. `cause` separates a missing dependency, an
initialization failure, an unreachable service, missing configuration and a
partially working component. `blocked` marks a check that could not run because
a check it depends on is unavailable: GVfs MTP without GVfs, and the CUPS server
and default printer without the client library.

`DeviceService::diagnostics` defines the four functional groups (Printing,
Filesystem & Devices, Media, Archives) beside the checks' categories, and
derives the summary from the same rows: total, counts per state, and whether a
required check failed. Required failures make the application degraded;
failures confined to optional capabilities make it partially operational. The
card renders the contract as given and never infers a success, a failure reason
or an impact. The flat `daemons` array is kept for older consumers.

### Printing

CUPS is an optional runtime capability. The binary is linked with `-ldl` only;
`CupsService` resolves the versioned `libcups.so.2` ABI through `dlopen` and a
symbol table at first use. A build with CUPS headers therefore still starts on
a machine without the library: `printStatus` answers `available: false` and
`library: false`, the context menu omits the print rows, and the same process
can browse, copy and archive normally. `diagnostic()` is cache-free and
reports the three independent failures (missing client library, unreachable
server, no default printer) as structured checks; the default printer is
`blocked` rather than degraded when the server itself is unreachable.

All CUPS work runs on the Print lane, over a single owned `http_t` that is
reused until a transport failure. `printStatus` sends one Get-Printers request
carrying every queue's state and supported formats, then one Get-Default; that
snapshot is cached for two seconds. Capability attributes are cached per queue
for ten seconds, so consecutive Print as… opens do not re-read the queue. A
failed connection is closed and the next request reconnects to the current
`CUPS_SERVER`, without restarting the backend. The caches are invalidated when
a queue's state signature changes. libcups' cancellation parameter is a plain
flag owned by the job's `CancelToken`; `cancel()` publishes it with an atomic
store on the worker's cooperative path.

`httpConnect2` carries an explicit connect deadline and the cancellation flag.
Every request then re-arms `httpSetTimeout` with the current deadline and token
before `cupsDoRequest` or a job call. This matters because libcups applies the
socket timeout to inactivity, not to a whole operation; the monotonic deadline
is therefore checked again on every timeout tick. A server that continuously
trickles data can keep a single read alive beyond the deadline until the next
idle window; that is the remaining libcups limitation, and it never affects
browsing or shutdown because both are checked on the Print lane.

Discovery is one Get-Printers request rather than `cupsEnumDests` (see job
lifecycle). `cupsConnectDest` and `cupsCreateDestJob` were evaluated but not
used: they need a `cups_dest_t`/`cups_dinfo_t` snapshot from destination
enumeration and target the destination URI, while this contract expresses
named queues through `cupsCreateJob` on the explicit scheduler connection.

Except for `diagnostic()`, the connection, discovery snapshot and capability
cache are touched only on the Print lane. `diagnostic()` builds a local,
cache-free `Impl` with its own 1.2 s deadline, so the Inventory lane never
observes or mutates the Print lane's connection state.

The window never waits for cupsd while building a context menu: it matches
each selected entry's serialized `mime` against the formats cached by the last
`printStatus`, and refreshes that snapshot asynchronously when the menu opens,
the dialog opens, or a job is submitted. The two menu entries are derived from
the same cache: `Print` needs a default printer whose
`document-format-supported` list accepts every selected type, while
`Print as…` needs at least one queue that does. Folders, devices, broken
entries, non-local paths and entries without a MIME type never get the
entries. Raw queues (`application/octet-stream`,
`application/vnd.cups-raw`) accept anything.

`printCapabilities` reads Get-Printer-Attributes once with a single
multi-value `requested-attributes`. The reply contains only the controls the
printer advertises and the currently valid values, including constraints
derived from `media-col-database` by matching its dimensions against the
queue's media keywords. It also returns `mediaSizes`, the millimetre width and
height parsed from each concrete media keyword, so the dialog's schematic
preview can keep the selected paper's aspect ratio without parsing IPP names
in QML. Options with no IPP representation (PPD-only color or scaling keys,
for example) are not guessed. The dialog validates stored values against that
same reply before showing them, so a capability change invalidates old
preferences without writing to the system queue.

The dialog's preview is a native QML skeleton, not a renderer: text, PDF and
image layouts each exist in portrait and landscape form, and the selected
orientation and paper ratio pick one. A MIME selection made only of images
marks page ranges, pages per sheet, two-sided and finishing inapplicable; the
controls stay visible but disabled, and `Print as…` drops their values before
submission. Neither preference persistence nor the queue's defaults are
changed by that gate.

Submission uses one `cupsCreateJob` plus a `cupsStartDocument` /
`cupsWriteRequestData` / `cupsFinishDocument` sequence per selected path, so a
multi-selection becomes one CUPS job with several documents and is accepted
or rejected as a unit. The regular `Print` action sends no options at all;
`Print as…` sends the dialog's values. Page ranges are never persisted.
A cancellation or deadline after Create-Job attempts Cancel-Job on a fresh
short-budget connection. If that is not confirmed, the reply says the job may
still print and is never retried automatically. A Create-Job timeout is
likewise reported as uncertain, never as a confirmed cancellation. On CUPS
2.4, `cupsFinishDocument` and `cupsCancelJob2` can both return `IPP_OK` after
the timeout callback aborted their HTTP read, with `cupsLastError()` still
zero. Submission and cancellation therefore treat success as confirmed only
while the monotonic deadline has not expired; an expired deadline is
uncertain even when the return status looks successful. The mock regression
fixture exercises the confirmed, unconfirmed and timed-out terminal paths.
`printJobs` reads Get-Jobs and returns active rows plus recent finished ones
(the Queue surface shows the four most recent); `printCancel` calls
`cupsCancelJob2` for an active job. The queue is a separate surface launched
from the footer, with the card disabled while it or the option chooser is
open; input cannot leak back to the configuration pane. A failed connection, a
missing queue and a submission error are reported as distinct replies, and the
window shows acceptance as "Sent" rather than as a printed page.

### Mutation

Operation summaries reuse facts the operation already collected. Delete and
empty-Trash use the sizing pass they perform before removal, and trash/restore
count files and bytes from the `stat` they already take. A folder whose
contents were not measured sets `"exact": false` instead of reporting zero
folders and bytes as if they were authoritative. No summary adds a traversal
purely to fill a cosmetic field.

Bulk rename gates every candidate on the kernel's own answer (`fileaccess.h`)
rather than mode arithmetic: `faccessat(AT_EACCESS)` applies the effective uid,
gid, supplementary groups and ACLs, `fstatvfs` reports a read-only mount, a
sticky parent narrows the answer to the entry owner, the directory owner or
root, and `FS_IOC_GETFLAGS` reports the immutable attribute through a
descriptor opened for reading. That last point matters: an `O_PATH` descriptor
supports only the `*at()` family and `fstat`, so the ioctl fails on it with
`EBADF` and an immutable entry would look writable. An entry the kernel refuses
is excluded with its own status and reason without consuming a sequence number.
The plan is deliberately stricter than the listing's writability badge.

`removeTree` recurses with `unlinkat(parentFd, name, ...)` instead of resolving
a full path per node. `copyTree` tries `copy_file_range` for data (which can
reflink on CoW filesystems) and falls back to a buffered read/write loop at
the same offsets on `EXDEV`, `ENOSYS`, `EOPNOTSUPP`, `EINVAL`, or a zero return.
The zero case matters on virtual filesystems that decline a range before EOF or
report a size that does not describe their readable content; treating it as EOF
would truncate the copy. Metadata is applied
with `fchmod`/`futimens` on the open descriptor. The mode is copied whole,
including the special bits, because ownership is not copied and an unprivileged
copy therefore cannot gain privilege from them. A mount that rejects the source
mode falls back to the ordinary permission bits instead of failing a completed
transfer; metadata application is best-effort by policy, while the data copy is
not. A partial target is removed by
`copyTree` on failure and cancellation is checked between chunks. Local
overwrites stage the incoming entry on the destination filesystem. The
backend exchanges it with the existing entry after the replacement is ready,
then removes the displaced entry. Filesystems without exchange support use
ordinary rename for compatible targets. A failed move rollback retains the
staging directory and reports the surviving source as `recoveryPathKey`.
Trash reserves each metadata record with exclusive creation. A collision with
either a record or a payload selects another byte-preserving name.

`OperationProgress` is the one channel local, archive, remote and elevated
operations use for progress and the terminal notice decision. It keeps a
per-request clock and a 60 ms throttle; phase transitions publish immediately.
Progress is always streamed so cancellation and close protection do not depend
on visibility, but each event carries `notice`, the policy's answer.

`NotificationPolicy` owns that answer and latches it for the rest of the
operation. Preparing work is silent for 700 ms. Running work is silent for the
first 450 ms, then promotes when at least 4 MiB or 64 entries remain, or when
the observed rate gives an ETA of at least 600 ms. A run with no usable totals
promotes on elapsed time at 1,200 ms, and `settle()` applies the same elapsed
fallback when no progress was ever observed. A card that would only live
through the final 600 ms is suppressed. Once promoted, later calls cannot
reverse the decision. Local and remote copies, moves, trash, delete, restore,
empty-trash, archives and elevated operations all wrap their terminal reply
with `withNotice`, so the QML layer never re-derives eligibility.

Notification text has its own reading-time policy in
`shell/features/apps/fileManager/NotificationTimeout.js`. It strips markup and
decodes entities, then charges a 2.6 s baseline plus the larger of 160 ms per
word or 8 ms per character, 280 ms per line, 320 ms per extra detail line, and
an importance multiplier (1.2 warning, 1.35 error, 1.1 cancelled) plus 900 ms
for an interactive notice. The result is clamped to 2.6-16 s. The window uses
it for plain notices and for settled operation cards; active progress has no
dwell, and prompts are persistent.

### Remote facts, permissions and thumbnails

`networkUsage` is a batched read on the Network lane: each URI is queried with
`g_file_query_filesystem_info`, and the reply names only the locations that
reported a usable total and free size. A backend without capacity information
is omitted rather than filled with zeroes, so the sidebar never invents a bar.

`setExecutable` is a registered mutation. Root Mode uses the Devices lane,
while local and remote changes run on Files. Only regular files are eligible.
The operation never follows links and sets or clears all three execute bits.

Each entry carries `executableEditable`. Local files require ownership or root
privileges. Remote and elevated files must expose a POSIX mode through GIO.
The window dims the checkbox and puts the reason in a tooltip when the
capability is missing. The filesystem has final authority over the write.

A `thumbnail` request carries `remoteMaxBytes` and `localMaxBytes`. For a
remote path, zero means remote thumbnails are off (`disabled`); a negative
budget is the window's explicit "Infinite" choice and skips the per-file size
check, leaving the download cache bound as the only limit. A positive budget
rejects a remote file whose announced size or actual transfer exceeds it
(`too-large`). Otherwise it downloads the source to a stable cache key derived
from URI, size and mtime under `<thumbnail root>/remote`, prunes that cache to
128 MiB after decoding, and skips eviction while readers hold the input.
Cache hits check the actual download size and skip the eviction scan. Only
the remote subtree counts toward this budget. Clearing fences download
commits, scan adoption and eviction by generation. The budget check therefore happens before
network I/O and before a decoder is scheduled, not in the window.

A local path uses `localMaxBytes` instead. Zero and negative both mean no
finite limit (the settings zero is the user's unlimited choice), a value above
the 250 MiB settings ceiling normalizes to unlimited, and a regular file whose
`stat` size exceeds a positive budget is refused with `too-large` before the
cache is consulted or a decoder is scheduled. Enforcing it before the cache
lookup is deliberate: lowering the limit must retire already-cached previews
of larger files from the view, and the request identity includes the budget so
the window re-requests when the setting changes.

Thumbnail work is cancellable at every stage. `thumbnail` participates in the
dispatcher's `replaceKey` supersession under the window's viewport key, and
`cancelRead` with that key cancels a queued or running decode. A running
decoder's child is killed and reaped when nobody still subscribes to its
fingerprint; the next request starts a replacement, so obsolete navigation
never holds a worker slot for the old deadline. The parent applies its own
deadline to process start, the input write and the image read, so a child that
never answers cannot hang the lane. Results are cached by fingerprints of raw
path bytes plus size and mtime; a clear or source replacement bumps the
cache generation and stale replies are dropped.

Each viewport subscription belongs to a specific job. Unsubscribing or
settling a retired job cannot delete a same-key replacement. A request still
queued for the handshake is withdrawn locally.

Cache accounting is initialized without holding the cache mutex for a whole
directory walk: `thumbnailCacheInfo` sets a scanning flag, walks the tree
outside the lock and adopts the counts only when no publication overlapped
(the publication marks them dirty instead of guessing). A concurrent read sees
an explicit `pending` flag and the last adopted value. Clearing drops the
path-provenance index with the generation; that index is capped at 16 384
paths so `forget()` never scans an unbounded map under the lock.

Phone identity comes from USB metadata, not the display name:
`DeviceService` parses the `[usb:BUS,DEV]` suffix of an MTP or gPhoto2 root,
matches `busnum`/`devnum` under `/sys/bus/usb/devices`, and reads `idVendor`,
`manufacturer` and `product`. The documented vendor set and `afc://` mark a
smartphone; other MTP/PTP devices stay generic portable devices. Every network
snapshot row carries `smartphone`, `icon`, `usbVendor` and `usbProduct` so the
sidebar, tab title and path field agree.

### Capabilities and multi-window sharing

Every filesystem capability the window offers comes from this backend;
the window never derives writability from mode bits. Answers are
tri-state — `supported` (confirmed), `denied` (confirmed refusal with a
reason), `unknown` (the protocol cannot report this operation; the
action stays enabled and execution arbitrates). The `capabilities`
command answers one location with
`{create, createState, createReason, rename, renameState, renameReason,
remove, removeState, removeReason, readable, traversable, writable,
writableState, writableReason, isDir}`. Booleans keep their legacy
meaning (true = supported or unknown) so older readers degrade safely;
`unknown` never disables an action:

* Local: `directoryCapabilities` (`fileaccess.h`) asks the kernel —
  `faccessat(AT_EACCESS)` for read/traverse/create, `fstatvfs` for a
  read-only mount, `FS_IOC_GETFLAGS` for immutability. Rename/remove are
  judged by the parent (`entryRemovable`: parent create capability,
  sticky-bit ownership, immutability), never by the entry's own write
  bit, because unlink never opens the entry. Bulk rename keeps its
  deliberately stricter per-entry gate on top of this.
* Remote: GIO's facts — `filesystem::readonly` wins, then the
  directory's `access::can-write`. FTP reports can-write=false from
  synthesized mode bits while STOR/MKD work, so for that scheme a false
  can-write without a read-only filesystem stays optimistic and the
  mutation arbitrates. Remote listings carry the same derivation in
  `writable`/`writableReason` (previously hardcoded true, which left
  every network share create-capable in the UI).
* Root Mode: the admin mount's own facts through the Devices lane.

Listings carry `writable` + `writableReason` for the displayed folder;
the window caches them as its directory capability and quotes the
reason in disabled menu entries and create/paste notices. Entry-level
facts a listing cannot judge (a search row's parent) are probed with
`capabilities` when the row menu opens and patched in asynchronously —
never synchronously during menu construction. Execution always
revalidates in the backend, so a stale UI answer can only over-offer,
never corrupt.

Several File Manager windows share this one backend process. Jobs are
stateless and correlated by request id, so lanes and the GIO admin
mount serve every window; what must stay per-window lives in the
client: facade-issued window keys namespace every `replaceKey` and
`watchSlot`, and operations carry their owning window's key for
close protection and cancellation. The directory watcher therefore
keeps named slots (`<window>-main`, `<window>-split`) instead of two
fixed ones, sharing one inotify descriptor per distinct path. The
process stops when the last window closes.

### Multi-window shell ownership

`FileManagerApp` (facade) owns the window list, per-window pending
requests, preferences and stored sessions, and starts/stops the backend
session by counting open windows — the window list is the authority, no
parallel boolean. Each window is an `AppWindowLoader` over one shared
compiled content component (`sharedContent`), so compilation happens
once per shell session. Operations/notices are owner-tagged end to end:
stop-and-close marks and cancels only the owning window's work, and
unowned legacy operations fall back to every window so close protection
never loses work on missing attribution. Sessions are stored per window
(`{windows:[{id,snapshot}]}`) with a synchronous in-memory live map so
two windows saving in the same turn cannot read-modify-write past each
other; a legacy single-window snapshot restores into the first window
that asks, closing the last window keeps its snapshot for
reopen-restore, and every write prunes snapshots of dead processes.
`present()` is the single launch action: every invocation adds exactly
one window (or one tab under the "open new tabs instead of windows"
preference, which explicit Ctrl+N/toolbar gestures bypass with
`forceWindow`). Split view is per-window state seeded from the shared
preference. Preview media info is probed immediately on selection
change into a bounded per-window cache (path+mtime+size key, neighbour
prefetch); GIFs play via an asynchronous uncached `AnimatedImage`.

External drag-and-drop is native `text/uri-list` (CRLF, per-segment
percent-encoded), Copy only. The drag preview card is presentation
only: a lazy per-output click-through `vibranium:hud` surface with an
empty input region, owned by an owner-tokened singleton with exactly
one publisher at a time (the hovered File Manager window, or Hyprland's
`cursorpos` outside FM windows) in global logical coordinates.

Desktop integration: migration `1797400000.sh` installs the desktop
entry, refreshes `mimeinfo.cache`, repairs the `inode/directory`
default only when it is missing or dangling (a valid user choice is
never replaced), and registers `org.freedesktop.FileManager1`
activation against the generation's stable `current/bin` path,
verifying the name is activatable afterwards. Fresh installs run the
same migration from `install/post-install/43-native.sh`.

## Memory and ownership rules

* No `new` outside the dispatcher's per-lane `QObject` context and the watcher.
  Both are handed to their owning thread and destroyed with it.
* `DeviceService::Impl` owns the GVolumeMonitor, the admin `GFile`/`GMount`, and
  the event sink. It lives on the event thread and is destroyed after the
  dispatcher has stopped.
* Bounded caches include 256 passwd/group ids, 1,024 MIME labels, and 32,768 MIME
  name/kind/label triples per thread. They clear rather than grow without
  limit. The thumbnail path-provenance index is capped at 16 384 paths and is
  dropped with the cache generation it describes.
* A large view is driven by `ListModel` plus a diff, not an integer count.
  Count changes on an integer model reset the delegates, and a reset reloads
  every row icon.
* Every recursive walk takes a depth cap, a visit cap where the protocol
  exposes one, and a cancellation token.
* Per-job data is a `shared_ptr<Job>` owned by the deque or the active slot.
  Copy the pointer before erasing from the deque; a reference is invalidated by
  `erase`.

## Adding a command

1. Decide its lane. Reads go to Browse, Search or Usage; mutations to Files;
   anything touching GIO mounts to Devices; desktop entries and launching to
   Applications; CUPS to Print. `places` is Inventory.
2. Add the handler to `FsBackend::handle` and return a `Reply`.
3. For a bulk read, write the result JSON directly (`Reply::okJson`) and use
   `EntryFacts`/`appendEntryBody`. For a small object, `Reply::ok(QJsonObject)`
   is shorter and fine.
4. Take `const CancelToken &` and check it in every loop that can exceed a
   frame. Never add a global cancellation flag. Do not block on the event
   thread from a worker: use a bounded handoff like `onMonitorThread`.
5. If the command needs new process-lifetime state, put it in `DeviceService`
   or a new lane-owned service, and document the lane.
6. Extend `tests/shell/suites/static/file-manager-contract-test.sh` with both
   a wire behavior check and a static ownership check.

## Verifying a change

```sh
vb-native build
tests/shell/suites/static/file-manager-contract-test.sh   # protocol + build
tests/shell/suites/qml/file-manager-ui-test.sh            # window probe
```

For a performance change, measure the real binary over stdin/stdout on a
synthetic tree rather than timing a helper in isolation. The contract suite's
1 GiB sparse-file test also exercises cancellation and partial-target cleanup.
