# File Manager architecture

## Application and backend

File Manager (`org.vibranium.FileManager`) is a standalone Qt application.
Its interface lives in `qml/FileManager/` and uses a pinned copy of
`Vibranium.Common`.

Path resolution uses `vb::paths` and the host `VbPaths` singleton;
`Paths.qml` only forwards those values. Icons load from
`VbPaths.asset("icons")` under `<generation>/share/vibranium/icons`, never
from a checkout.

The native backend runs in-process inside the GUI: `app/filemanagerbackendbridge.{h,cpp}`
hosts `FsBackend` and `Dispatcher` on a dedicated worker
`QThread`, and `FileManagerBackend.qml` talks to it through
`vbFileManagerBackend`. It handles file metadata, directory listings,
filesystem mutations, thumbnails and printing. The app's
`AppControl1.Status` reports busy state from `Dispatcher::activity()`
for update coordination. The shipped GUI starts no backend child and
resolves no backend executable. Thumbnails run in a bounded in-process
`QThreadPool`; a codec crash is not isolated and ends the app process.
The same binary also keeps a headless `--vb-backend` protocol-1 stdio
entry (no window, no session bus name, no control socket) for the picker
portal's dedicated backend session.
The test-only `tests/backend_harness.cpp` target `backend-harness`
drives that same entry for fixtures.

## Typed in-process boundary

The listing family (`list`, `unwatch`) is typed end-to-end in
`src/backendtypes.h` and `src/listing.cpp`.

| Command | Request fields (typed) | Result and events | Error codes |
| --- | --- | --- | --- |
| `list` | path identity (`path`, `pathKey`), `showHidden`, `username`, `password`, `stream`, `watchSlot`, cursor/snapshot, `limit`, order (`sortKey`, `sortDescending`, `foldersFirst`, `hiddenLast`, `filterPatterns`, `minSize`, `maxSize`), `replaceKey`, `interactive` | `ListingResult` (local, remote, admin); streamed `ListingBatch` as `ListingBatchEvent` (`entries`); watcher `ListingChangedEvent` (`changed`) and `ListingStagedOutputsEvent` (`stagedOutputs`) | `invalid-path`, `invalid-argument`, `not-found`, `not-directory`, `unreadable`, `cancelled`, `stale-listing`, `superseded`, `busy`, `backend-stopping`; remote `auth-required`, `network-error`; admin `mount-failed` |
| `unwatch` | `watchSlot`, `replaceKey`, `interactive` | `UnwatchResult` | `superseded`, `busy`, `backend-stopping` |

`FsBackend::handleListing` and `handleUnwatch`, `RemoteService::list` and
`DeviceService::adminList` fill these typed values; `DirectoryWatcher` emits
typed watcher events. `Dispatcher::submitListing` keeps the Browse, Network and
Devices lanes, replacement keys, supersession, cancellation, queue bounds and
stream backpressure. `listingCommandFromJson`, `listingResultToJson`,
`listingBatchEventJsonLine` and `listingServiceEventToJsonObject` are the JSON
boundary used by `--vb-backend` and tests. The app bridge parses QML arguments
once with `listingCommandFromVariant`, receives typed replies, batches and
events on its worker thread, and builds the `QJSValue` directly on the GUI
thread. Other File Manager command families still use JSON in the bridge.

## System access

Block devices and filesystems come from UDisks2 on the system bus through
QtDBus. The `deviceservice*.cpp` translation units share
`deviceservice_internal.h`, `deviceservice_types.h` and
`deviceservice_common.h`; the public `deviceservice.h` contract is unchanged.
`deviceservice_udisks.cpp` inventories `org.freedesktop.UDisks2` with
`ObjectManager.GetManagedObjects` and mounts, while
`deviceservice_types.h` keeps it current with `InterfacesAdded`/
`InterfacesRemoved` through `udiskswatcher.{h,cpp}`; there is no polling
loop. `Filesystem.Mount`, `Filesystem.Unmount`,
`Encrypted.Unlock`, `Encrypted.Lock` and `Drive.PowerOff` are cancellable
requests in `deviceservice.cpp`. The passphrase is sent only as the
`Encrypted.Unlock` argument; it is never written to a file.
`/proc/self/mountinfo` is parsed directly by `mountinfo.h` (kernel octal
escapes decoded) and watched with a `QSocketNotifier::Exception` notifier,
so no `udisksctl`, `lsblk` or `findmnt` subprocess runs.

Drive properties combine `deviceInfo` with on-demand SMART reads through
the same UDisks2 connection. `deviceInfo` stays on the inventory snapshot;
`deviceHealth`, `deviceHealthAttributes` and `deviceHealthRefresh` resolve a
partition or unlocked LUKS volume to its physical drive through the UDisks
block relationships, use `Drive.Ata` for ATA and `NVMe.Controller` for NVMe,
and return unavailable when more than one physical target matches. ATA reads
send `nowakeup=true`; Refresh uses `SmartUpdate` with non-interactive
authorization, and `deviceHealthSample` remains as the backend sampling
command for tests. The window loads health once on open and only Refresh
re-reads it: there is no QML timer, polling or live sample control. Counters
stay exact decimal strings, missing readings are null, and service health
failures become sleeping, permission-denied, unsupported or unavailable
states while General stays usable. `SettingsSection.qml` can show an optional
status after a dot with a hover tooltip and an optional trailing action whose
rule stops before the action. The Disk properties page uses it for the General,
Drive Health and SMART Attributes headings; SMART Attributes is a separate
sub-section with its own separator, a two-column attribute grid and Refresh as
the trailing action. The popup title names the accent-coloured disk label
followed by Properties, or the raw device path when no label is available.

GVfs locations mount and unmount through GIO
(`g_file_mount_enclosing_volume`, `g_mount_unmount_with_operation` and a
`GVolumeMonitor` mount-added wait) in `deviceservice_network.cpp`. Default opening uses GIO
`g_app_info_launch_default_for_uri` with the activation token launch
context; the terminal action launches `xdg-terminal-exec` detached.
Admin `admin:///` mounts, read paths and mutations live in
`deviceservice_admin*.cpp`; mount-point persistence (fstab/systemd) lives in
`deviceservice_mountpoint*.cpp`. All device/mount/admin work remains confined
to the scheduler's Devices lane as declared in `deviceservice.h` and
`dispatcher.cpp`, while stateless places/locations/diagnostics reads run on
the Inventory lane.
Image thumbnails use `vb::image` (linked libvips) and video thumbnails
use the build-linked ffmpegthumbnailer/libav libraries when present.
Printing uses linked libcups when built with `HAVE_CUPS`; otherwise the
print dialog reports it unavailable.

A local folder whose direct child is a `.git` folder is marked `isGitRepo`
in listing and stat replies. Properties reads its branch, upstream, status,
ahead/behind, last commit and origin remote with libgit2 in-process
(`gitservice.cpp`, `GIT_REPOSITORY_OPEN_NO_SEARCH`); no `git` subprocess runs
and a parent repository never marks a plain child folder.

Entries inside a repository also carry `gitStatus`, a `GitSignBit` mask
defined in `gitservice.h`: Conflict, Deleted, Modified, Renamed, Added and
Untracked. `probeGitSigns` opens the repository containing the listed folder
(searching upward through canonical raw paths), builds a libgit2 status list
with a pathspec scoped to that folder and a 2-second deadline, and fills exact
file bits plus per-folder aggregate bits for changed descendants. Renames use
the new visible path, and the probe also returns whole-folder totals including
deleted, hidden and filtered-out entries. The loop aborts on cancellation or
deadline; a failed, cancelled, non-repository or no-libgit2 probe leaves every
entry clean and never fails a listing. `handleListing` no longer blocks on the
status scan; it reports `inGitRepo` from the cheap repository membership probe
and leaves entry status fields zero. The window then requests the `gitSigns`
command on the Metadata lane (replace-key superseded per pane), which returns
a pathKey-keyed map of status/staged/unstaged fields and counts plus the
folder summary; QML patches base, search and tree-cache rows and re-sorts when
Git is the active sort. Watcher events similarly patch membership first and
trigger the async status refresh. `_search` still annotates streamed results
using a raw-byte relative path; the QML search request sets `gitSigns` from the
signs preference so an interactive search does not wait on the probe when signs
are off, and callers that omit the flag keep the probe.
The probe also counts changed entries per category for every folder
traversed so the repository status popover can show per-folder summaries
without walking the tree again. The Metadata lane request is queued behind
listing work, and stale replies carry their request identity so a newer
selection discards them.

## Window presentation split

`qml/FileManager/FileManagerWindow.qml` remains the single owner of
navigation, selection, listing, dialog and operation state; internal QML
types under the same directory render focused surface areas and route
intents back through `window`. `FileManagerHeader.qml` renders the toolbar
and dual breadcrumb/path bars, `FileManagerPromptCard.qml` renders the modal
prompt and disk-properties overlay, and `FileManagerNoticePile.qml` renders
operation progress notices and drag feedback and owns the `NoticeEntry`
type, the backend task lifecycle Connections and the notice stack geometry
functions. The window keeps the authoritative `notices`, row mirror, stack
offsets and text-notice properties and forwards its notice entry points to
the pile; split components keep no parallel state store. The pure
bottom-anchored stack-offset arithmetic lives in `FileManagerNoticeLayout.js`
and is covered by `tests/unit/file-manager-notice-layout.test.mjs`.
`FileManagerSidebar.qml` renders the places, bookmarks, networks, disks and
resize/scroll chrome and owns the `SidebarRow`, `DeviceColumn` and
`BookmarkColumn` aliases; the window owns every inventory, preference,
compact reveal and bookmark drop fact and forwards `_bookmarkDropAt` to the
sidebar. The pure width clamp and bookmark insertion-line geometry live in
`FileManagerSidebarLayout.js` and are covered by
`tests/unit/file-manager-sidebar-layout.test.mjs`.
`FileManagerDialogs.qml` renders the bookmark, network, settings, diagnostics,
archive, shred, mount-point and Open with overlays plus the cold-loaded bulk
rename and print loaders and their backend Connections. The window keeps the
authoritative `_activeDialog` claim, drafts, reveal values and print status,
and forwards each dialog handle through a read-only alias so all state reads
and writes go through `window`.
`FileManagerDragRouting.qml` holds the pointer hit resolution, tab dwell
timer, destination validation, native drag payload and conflict-checked drop
routing; `FileManagerDragFeedback.qml` renders the z-94 drag card. The window
stays the single owner of all `_drag*` facts and forwards its drag entry points
to the router. Pure rect, nesting, pane, destination and URI payload rules
live in `FileManagerDragDrop.js` and are covered by
`tests/unit/file-manager-drag-drop.test.mjs`.
