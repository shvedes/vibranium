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
QtDBus. `deviceservice.cpp` inventories `org.freedesktop.UDisks2` with
`ObjectManager.GetManagedObjects` and keeps it current with
`InterfacesAdded`/`InterfacesRemoved` through `udiskswatcher.{h,cpp}`;
there is no polling loop. `Filesystem.Mount`, `Filesystem.Unmount`,
`Encrypted.Unlock`, `Encrypted.Lock` and `Drive.PowerOff` are cancellable
requests. The passphrase is sent only as the `Encrypted.Unlock` argument;
it is never written to a file. `/proc/self/mountinfo` is parsed directly
by `mountinfo.h` (kernel octal escapes decoded) and watched with a
`QSocketNotifier::Exception` notifier, so no `udisksctl`, `lsblk` or
`findmnt` subprocess runs.

Drive properties combine `deviceInfo` with on-demand SMART reads through the
same UDisks2 connection. `deviceInfo` stays on the inventory snapshot;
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
`GVolumeMonitor` mount-added wait). Default opening uses GIO
`g_app_info_launch_default_for_uri` with the activation token launch
context; the terminal action launches `xdg-terminal-exec` detached.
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
(`gitCounts`, a comma-separated six-counter string in the same category order;
a file counts as one in each category it carries) plus staged and unstaged
split counts. Deleted tracked files have no directory entry, so their bit
aggregates onto the containing folder rather than synthesizing a ghost row.
`_stat` and mutation replies stay unannotated; the watcher refreshes visible
rows. Beyond the listed folder, `DirectoryWatcher`
watches each slot's gitdir and loose `refs/heads` directories (for worktrees
and nested branch refs); an event there marks every slot in that repository
as a relist, so an external `git add`, reset, branch switch or commit emits a
`changed` event that reloads the listing and recomputes signs without a manual
refresh. Each entry also carries `gitStaged` and `gitUnstaged` masks split by index
and worktree side, plus separate `gitStagedCounts` and `gitUnstagedCounts`
for the staged-pill counters; folders aggregate both sides per category. The
listing result carries `inGitRepo` from the probe availability so the window
hides the Git column and column-menu item outside a repository (or union
across split panes). The standard entry JSON (`appendEntryBody`,
`listingEntryToJsonObject`, `listingEntryToJsValue`) carries these fields;
admin and remote entries default them to zero/empty.

Git write actions (`gitStage`, `gitUnstage`, `gitRestore`, `gitDiscard` and
their `*All` folder-wide variants) are local-only JSON commands on the Files lane, implemented in `gitservice.cpp` with
libgit2: stage uses `git_index_add_all` plus `git_index_update_all` with
escaped literal pathspecs (`\[`, `\]`, `\*`, `\?`, `\\` and leading `\!`),
including both a folder's literal path and `/*`, and include the old path of
detected renames only when that path is still absent in the worktree; unstage
calls `git_reset_default` against HEAD (or clears
the index on an unborn branch); discard resets the index to HEAD then
force-checks out the index with `REMOVE_UNTRACKED`, so ignored files survive.
Paths are validated as children of the request's root folder and converted to
raw repo-relative paths. Restore checks out the index into the worktree with
`GIT_CHECKOUT_FORCE | RECREATE_MISSING`, leaving staged content and untracked
files alone. Discard is guarded in QML by the
shared danger prompt with staged/unstaged/untracked summary lines; Restore
uses its own two-sentence danger prompt.
The context-menu actions read the per-entry status fields directly and are
not gated by the Show Git signs preference.

The build requires Qt6DBus, GIO, libmediainfo and libvips. CUPS, libgit2 and
the media thumbnailer are optional compile-time features; a build without
libgit2 still lists folders and marks repositories from `.git`, but skips
the repository details.

## D-Bus ownership and lifecycle

The GUI owns `org.freedesktop.FileManager1`. Its service implementation
lives in `app/filemanagerservice.{h,cpp}` and relays `ShowFolders`,
`ShowItems` and `ShowItemProperties` into the QML root. Desktop
activation and the migration start the GUI with `--dbus-activate`. The
GUI retains the bus name throughout its lifetime and releases it on exit.

A 120-second idle timer allows the application to exit only when no windows
are open.

## Window management

The application supports multiple windows with the following activation
semantics:

| Operation | Behaviour |
| --- | --- |
| `Activate` | Creates a new window, or a tab when `openNewTabInstead` is enabled. |
| `Open` | Adopts or creates a window according to the first-URI rule. |
| `Toggle` | Creates a new window, or a tab when `openNewTabInstead` is enabled. |
| `GracefulClose` | Closes idle windows and refuses the request while any filesystem mutation is running. |

## Persistence and session recovery

| State | Location or owner |
| --- | --- |
| Application state | `apps/org.vibranium.FileManager/state.json` |
| Per-folder view memory | `.directory` in each local folder (`[Dolphin] ViewMode`, KDE Dolphin compatible), only while Remember icon view per folder is on |
| Saved network locations | `apps/org.vibranium.FileManager/networks.json` |
| Session state | `session.json` |
| GTK bookmarks | `Vibranium.Common.Io.GtkBookmarkStore` |

The session records open windows and interrupted operations. Interrupted
operations are reported as named losses using `operation:<label>`.
File selection is intentionally excluded from session restoration.

## Host limitations

- **Cross-output drag previews:** `FileDragPreview` is a no-op. In-window
  drag previews remain functional.
- **Caps Lock:** state follows the physical keyboard from the first key
  event. The host provides no client API for toggling XKB Lock.

## Testing

The `--probe-open` and `--probe-drive` options provide application-level
entry points for testing. The stdio fixtures drive the test-only
`backend-harness` target; `make backend-harness` builds it. Its
`--listing-parity` mode replays the listing fixture set through the external
JSON transport and the typed transport and compares the canonical replies.
`--statops-parity` does the same for stat, capabilities, usage, mkdir, newFile,
rename, setExecutable, conflicts, copy, move, trash, trashList, restoreTrash,
emptyTrash, delete and shred, including progress events. Shred drives the GNU
coreutils `shred` executable over raw file paths with a fixed argv, one child
per file, with stderr captured for the failure row and cancellation killing the
child.
