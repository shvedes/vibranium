# vb-core-clipboard architecture

One non-Qt C++23 binary owns clipboard history **and every fact about
the files a history row names** (stat, folder size, image size, git
card, file preview). A single poll() loop serves the signal pipe, the
D-Bus connection, the Wayland connection, capture read pipes,
selection send pipes, the in-flight D-Bus Offer fd, the command socket
and the probe worker's eventfd. Blocking filesystem, git and media
probes run on one on-demand worker thread (see Probes); every SQLite,
Wayland and D-Bus access stays on the loop. There is no window: the QS
overlay in `shell/features/clipboard` renders the panel, runs no
process and only draws what the stream carries.

## CLI

Coreutils-style flags; the program name in diagnostics is the
basename of argv[0].

```
Usage: vb-core-clipboard [options]

Vibranium's clipboard history deamon.

  -h, --help        Show this help and exit
      --version     Print version and exit
  -v, --verbose     Log capture events to stderr
      --test-mode   Do not connect to Wayland; captures arrive via Offer
```

- Default (no flags) runs the service and prints one `ready` line.
- `--version` prints `vb-core-clipboard 1.0`.
- Unknown options print `unrecognized option` plus a `--help` hint
  to stderr and exit 2. `--` ends option parsing; any argument after
  it is an error.
- `-v` logs capture kinds, ids and byte counts to stderr, never
  payload bytes.
- `--test-mode` (or `VB_CLIPBOARD_TEST_MODE` set) skips the Wayland
  connection; captures arrive only through the D-Bus Offer method.

## Identity and lifecycle

The process owns the bus name `org.vibranium.Clipboard`
(`DBusNameFlagDoNotQueue`): a second instance exits nonzero. In live
mode it connects to Wayland and requires a data-control protocol
(exit 75 when neither is advertised). Data devices are created once,
after the initial registry roundtrip has fixed the protocol choice
(ext preferred), never created and then replaced. A Wayland display
error (protocol error or broken socket during dispatch) is fatal: the
service logs `Wayland connection failed (...); exiting` and exits 1
so `Restart=on-failure` brings up a fresh connection. SIGINT/SIGTERM drain through a
signal pipe and exit 0 after wiping in-memory secrets.

## D-Bus contract

Object `/org/vibranium/Clipboard1`, interface
`org.vibranium.Clipboard1`:

| Method | Signature | Notes |
| --- | --- | --- |
| List | `(s) -> s` | JSON array, one bucket (`pinned` or anything else) |
| Activate | `(u) -> b` | Promotes the row and re-offers it as the selection |
| Pin | `(u,b) -> b` | Toggles the pinned flag |
| Delete | `(u) -> b` | Removes the row |
| Clear | `(s) -> u` | Removes a bucket, returns the count |
| Offer | `(s,h) -> b` | Deferred reply, see below |
| OfferAndSelect | `(s,h) -> u` | Deferred reply; stores, selects and returns the row id, see below |
| Preview | `(u) -> s` | Absolute preview path, or empty |

Signal `Changed(u)` carries the store revision after every mutation.
A minimal Introspectable reply and Peer Ping are answered.

Offer holds the caller's message until the fd settles (EOF, error,
oversize, or the 2 s deadline), then replies `true` iff the entry was
stored, counting a deduped re-copy as stored. A second Offer while
one is in flight is refused immediately with `false`
(single-flight).

OfferAndSelect has the same validation, size limit, deadline and
single-flight rule as Offer. After storing the capture it makes the
entry the current selection through the same selection path Activate
uses, and replies with the stored row id (`0` on rejection, oversize,
timeout or a second call while one is in flight).

## Shell stream (command socket)

`<runtimeDir>/clipboard.sock` (mode 0600, bound under umask 0177) is
the shell's only channel: Quickshell cannot speak D-Bus, so the proxy
holds one persistent socket. Client lines are ASCII, one command each,
and every line gets exactly one ack, in order:

```
sub <epoch|-> <rev>        subscribe to the row stream
activate <id> | pin <id> <0|1> | delete <id> | clear <pinned|normal>
probe <id> [<tag>]         look at a row's files (panel selection)
copy <percent-encoded>     store text as a row and take the selection
```

Server frames are one JSON object per line:

```
{"t":"ack","ok":bool[,"removed":n][,"error":"bad-command"]}
{"t":"sync","epoch":"<hex>","rev":N,"full":bool,"order":[ids],"rows":[...]}
{"t":"preview","id":N,"tag":"<hex>","data":{...}} | {..,"same":true}
```

Mutations run the same store call and change fan-out as the D-Bus
method of the same name. `copy` commits a `text/plain;charset=utf-8`
payload through the capture path (dedupe, caps, history rules) and
offers it as the selection; the EmojiPicker bridge uses it instead of
spawning `wl-copy`.

**Row deltas.** Rows are versioned by content. After any mutation the
stream is marked dirty and flushed once at the end of the loop turn
(a capture that also trims history is one frame): the row set is
serialized (small and capped, see below), each row hashed (FNV-1a 64),
and rows whose hash moved are stamped with the next stream revision.
A subscriber holding revision R receives the full id `order` (which
carries deletions and moves) plus only the rows stamped after R; the
proxy reuses every other entry it already imported, so a capture
re-derives one row in QML, not the whole history. Versions live in
memory under a random per-process `epoch`: `sub` with another epoch,
`-`, or a revision ahead of the server's answers `full:true`. A delta
naming a row the client never imported makes the proxy resubscribe
full. No subscriber, no serialization: versions are assigned at the
next refresh. Writes are queued per client and drained on POLLOUT; a
client more than 32 MiB behind is dropped and resyncs on reconnect.
At most 16 clients; command lines are capped at 256 KiB.

**Stream rows** carry the List shape minus `raw` and `offers`, with
default-valued fields omitted (`pinned:false`, empty `filePaths`,
`git:null`, zero image size, ...) and `preview` capped at 16 KiB on a
UTF-8 boundary, read through the incremental blob API so a 30 MiB
capture costs one page read. Secret rows are tombstones (`id`, `ts`,
`type`, `mime`, `pinned`). The proxy's `entryFromStored` reads `raw`
from `preview` when a row has none.

**Probe requests.** `probe <id>` schedules an interactive job for the
row (see Probes): its anatomy is refreshed, a folder's git card is
revalidated, and a single file gets a preview frame (`textfile` with
`content`, `binary`, or `mediainfo` with `mi` or `null`). Rows with
nothing on disk answer `{"kind":"inline"}` at once. `tag` is the
validator of the file the preview described (inode, device, size,
mtime); sending it back answers `same:true` without rereading.

The listener is created after startup and unlinked on shutdown; if it
cannot be created the service logs `socket listen failed; D-Bus
only` and carries on. There is no publication file any more; startup
removes `<runtimeDir>/pub/clipboard.pub.json` left by older builds.
Image preview files live in `<runtimeDir>/clipboard-previews/` (mode
0600) and are materialized at capture.

Runtime resolution: `VB_CLIPBOARD_RUNTIME_DIR`, else
`vb::paths::vibraniumRuntime()` (`VIBRANIUM_RUNTIME`, else
`$XDG_RUNTIME_DIR/vibranium`; a missing or relative base without an
override is an error, never `/tmp`).

List rows share the exported shape: `id`, `ts`, `type`, `mime`,
`pinned`, `filePaths`, `imageFile`, `imageDataFile`, `imageSha`,
`git`, optional `fileSize`, `fileMeta`, optional `totalSize`, optional
`folderCount`, `foldersCount`, `allFolders`, `imageW`, `imageH`,
`missing`, `missingText`, `preview`, `raw`, and optional `offers`
(secondary `{mime,data}` payloads). For a captured image payload,
`imageFile` and `imageDataFile` are the runtime preview path and `raw`
is `image:<previewpath>`. For a path image, `imageFile` is the source
path and `imageDataFile` is empty.

## Capture and replay

Regular selection only, first seat only. `ext-data-control-v1` is
preferred over `zwlr-data-control-v1` v2. For each external offer,
payloads are read newest-priority first: `text/uri-list`, then
`image/png|jpeg|webp`, then `text/plain` (both spellings, parameters
stripped), then `text/html` — at most three typed payloads. Markers
(`x-special/gnome-copied-files`, `x-special/mate-copied-files`,
`application/x-kde-cutselection`), the password-manager hint and
credential mimes are always read and do not count toward the three.

Every entry has one 2 s deadline and a 32 MiB total cap; exceeding
the cap rejects the whole entry. Reads stream in 64 KiB chunks into
staging files (or memory for secret material); completed payloads
commit, partial ones at the deadline are dropped. The hint payload
is read first when present so secret routing is decided before any
textual payload is staged.

Classification follows the shell library shapes: kinds `text`,
`file`, `folder`, `archive`, `files`, `folders`, `network`, `image`,
`url`, `secret`. URI lists classify by path stat (image/archive/
folder/file extensions, one file gets its size); a bare image path
in text promotes to an image row; captured image payloads are sized by
the header sniffer below over the whole (mmap'd) payload. Everything
slower than one stat runs after the row is committed, on the probe
worker (see Probes), and lands in the row through the stream.

The captured set is re-offered as this process's own data source so
it survives the original source exiting, except secrets, which are
never re-offered at capture time. Activate re-offers the stored set.
Deleting or clearing the row currently serving the selection
re-offers the newest remaining row, or clears the selection when
none remains. Source sends stream from database blobs in chunks.
Echo suppression matches the advertised mime list once per seat
device for offers this process made itself.

## Probes

The shell used to run `sh`/`find`/`awk`/`stat`, `identify`, `file`,
`head`, `mediainfo` and `git` from QML. All of it is now native
(`probe.h`) and runs on the probe worker (`worker.h`):

| Fact | How | Lands in |
| --- | --- | --- |
| path stat | `statx` (birth time when the FS keeps one) | `fileMeta`, `fileSize`, `missing` |
| folder size | bounded walk, below | `folderCount`, `fileSize` / `totalSize` |
| path image size | header sniff, below | `imageW`, `imageH` |
| git card | discovery natively, then libgit2 status and one-step revwalk | `git` |
| text/binary preview | native classifier, below | preview frame |
| media card | `libmediainfo` via `vb::mediainfo`, parsed natively | preview frame |

- **Anatomy** follows the projection the shell applied: a single
  folder corrects a plain-file guess to `folder` with its file count
  and size; a multi-selection gets `foldersCount`, `allFolders`,
  `folderCount` and `totalSize` (kind `files` unless image/archive);
  a single path gets `fileMeta {created, modified}`. `missing` is set
  when every local path is gone (`missingText` "File not found" / "N
  files not found"). Verdicts for a path set the row no longer has are
  dropped. Stored in SQLite, so restarts keep them.
- **Folder walk**: `find -xdev -type f` semantics without a fork. An
  explicit-stack DFS over directory fds (`openat` relative to the
  parent, `O_NOFOLLOW` below the root, one shared 32 KiB `getdents64`
  buffer, `statx(STATX_SIZE, AT_STATX_DONT_SYNC)` per regular file).
  Each directory is listed completely before any child is entered, so
  only pending subdirectory names are held per level and fds are
  bounded by depth (cap 64). Caps: 20 000 files or 10 s of active
  time; a capped walk reports no count rather than an undercount. The
  walk is resumable in 512-entry slices.
- **Image header sniff**: PNG, GIF, BMP, WebP (VP8/VP8L/VP8X), JPEG
  (marker walk to the SOF at any depth), TIFF (IFD0) and ISO-BMFF
  stills (AVIF/HEIC `ispe`, largest wins), by `pread` seeks: a JPEG
  with 120 KiB of EXIF costs a few reads.
- **Text classifier** (replaces `file --mime` + `isTextMime`): known
  binary signatures and NUL bytes mean binary; UTF-8 (a sequence cut by
  the 24 KiB cap tolerated, BOM stripped) and UTF-16 with a BOM
  (transcoded) are text; other 8-bit text is read as Windows-1252;
  control bytes beyond TAB/LF/CR/FF/VT/BS/ESC above 1 % mean binary.
  Only regular files are opened, `O_NONBLOCK`, so a FIFO cannot hang
  it. Output is always valid UTF-8.
- **Git**: discovery walks up without crossing a filesystem boundary,
  honours `.git` files and `commondir` (worktrees, submodules), and a
  non-repository costs a few stats. The remote comes from the config
  natively (`[remote "origin"] url`, last value, reduced to host/path).
  A fingerprint over HEAD, index, logs/HEAD, packed-refs, FETCH_HEAD
  and config (ino, size, mtime) answers "unchanged" without reopening
  the repository; unstaged worktree edits move none of those files, so
  a selection forces a recheck once the verdict is 15 s old. Otherwise
  `libgit2` opens the repository (`git_repository_open_ext` with no
  cross-filesystem search), reads the head through `git_repository_head`
  (branch, detached and unborn cases), looks up the configured upstream
  with `git_branch_upstream` (falling back to `git_branch_upstream_name`
  when the tracking ref is gone), computes ahead/behind with
  `git_graph_ahead_behind`, lists status with `git_status_list_new`
  including untracked files and ignoring submodules, and walks one
  commit with `git_revwalk` for the short hash, author, committer time
  and summary. A changed HEAD is the only case that needs the revwalk.
  `git_libgit2_init` runs once per process on the worker thread.
- **Media**: files matching the shell's `MUSIC_EXTS + VIDEO_EXTS` go
  through `vb::mediainfo::mediaInfoTextDump` (libmediainfo in-process,
  same default Details dump the CLI printed, 512 KiB cap); the existing
  parser emits only the keys the card reads. A missing library, an
  empty dump or a dump without a General Duration answers `mi: null`
  (the shell's summary card).
- **In-process probes** run no helper process and no shell. A 5 s
  deadline and the worker's cancel token are checked between git steps
  (open, head, upstream, ahead/behind, status, revwalk) and around the
  media dump; a timeout or cancellation returns the same empty / `mi:
  null` shape as an ordinary miss.

**Worker scheduling.** One thread, started on the first job and
exiting after 30 s without work (its exit schedules the idle trim), so
an idle service has one thread. Interactive jobs (`probe` from the
panel) occupy a single latest-wins slot: a newer one cancels a running
interactive probe at its next checkpoint and supersedes a queued one.
Background jobs (fresh captures, startup revalidation of every
file-family row, a corrected folder's first git card) wait in a FIFO
deduped by row id. Interactive preempts background: a background walk
yields between slices and resumes where it stopped, background git and
media probes are cancelled at their next checkpoint and retried
afterwards. Background work runs in the idle I/O class. Results
return through a queue and an eventfd; the worker never touches
SQLite, Wayland or D-Bus. Startup walks only folders never measured;
a selected folder is re-walked once its last walk is 60 s old.

## SQLite store

State directory: `VB_CLIPBOARD_DIR`, else
`vb::paths::vibraniumState()/clipboard`. The directory is 0700 and
`clipboard.db` is 0600. A fresh database is created with
`page_size=1024`, `journal_mode=DELETE`, `synchronous=NORMAL`,
`mmap_size=0`, `cache_size=-64`, `temp_store=FILE`, plus a soft heap
limit as a safety valve.

History rows are deleted constantly (cap trim, delete, clear), and
SQLite never shrinks a file on DELETE: freed pages go to the free list
and keep the deleted bytes. So the store runs `auto_vacuum=INCREMENTAL`
with `secure_delete=ON` (freed content is zeroed), and the idle pass
(see Memory budget) runs `PRAGMA incremental_vacuum` once 64 KiB or a
quarter of the file is free, returning those pages to the filesystem.
A file created before this (auto_vacuum NONE) is converted by a
one-time `VACUUM` on open; a 9.7 MiB history file with no rows left
measured 11 KiB afterwards.

Schema:

- `meta(key, value)` — `next_id` and `revision`.
- `entries(id, created_ms, pinned, kind, mime, preview, raw,
  file_paths_json, image_w, image_h, file_size, total_size,
  folders_count, all_folders, git_json, file_meta_json, image_sha,
  identity, folder_count, missing)` — one row per history entry
  (image payload rows carry `image_sha`). `folder_count` and `missing`
  are added by an in-place migration on open. Indexes:
  `(created_ms DESC, id DESC)` for ordering and the front row, and
  `identity` so dedupe is an indexed lookup rather than a scan. Hot
  lookups use statements prepared once (`SQLITE_PREPARE_PERSISTENT`)
  and reset after every use.
- `payloads(entry_id, mime, data)` — secondary offers, markers,
  HTML beside plain text, and primary image bytes.

History rules: newest first; dedupe by primary identity (SHA-1 over
text bytes, joined URI paths, image bytes or secret bytes, with
marker payloads included — secrets compare by their in-memory
bytes) with move-to-top on re-copy; a pinned original keeps its slot
and merges richer offers; unpinned rows are capped at 20 (oldest
trimmed), pinned rows are unbounded.

## Secrets

A capture is secret when the hint payload trims to `secret` or any
offered mime matches the credential predicate (lowercase substring
match over: password, sensitive, x-kde-pass, keepassxc, secret,
credential, keepass, 1password, bitwarden, lastpass). The
`shell.clipboard.denyApps` reader is dropped: the data-control
protocols carry no source application id, so it could never match.

Secret bytes live only in memory (`mlock`'d anonymous mapping,
wiped fallback otherwise), never in the database, staging files,
stream frames or probe jobs. List and stream rows for secrets are
tombstones (`type` secret, no `preview` or `raw`) that vanish on
restart, and the probe worker never sees a secret row (it has no
local paths).
Total secret memory is capped at 8 MiB, dropping the oldest secret.
Bytes are wiped on delete, replace, cap trim and exit. Activate may
serve a live secret through a data source carrying the
password-manager hint; capture-time ownership never re-offers one.

## Memory budget

Measured in `--test-mode` on a private bus (VmRSS / PSS, KiB) against
the 5120 KiB budget:

| State | RSS | PSS |
| --- | --- | --- |
| idle after startup (libgit2 and libmediainfo linked) | 4524 | 2647 |
| after probing a 300-file folder (worker alive, earlier build) | 2372 | 884 |
| after the worker's idle exit (earlier build) | 2372 | 884 |

The pre-probe build measured 2664 / 764 idle and never walked a
folder: the shell forked `sh`, `find`, `awk` and `stat` for that, and
`identify`, `file`, `head`, `mediainfo` and up to three `git`s for the
rest. The budget is held by static
libstdc++/libgcc, `-Os`, small SQLite caches, allocator trim settings
(`M_ARENA_MAX=1`, small trim/mmap thresholds, `malloc_trim`), a 256
KiB worker stack that only exists while there is probe work, and an
idle pass that evicts clean read-only and executable ELF pages of
shared libraries with `MADV_DONTNEED`. That pass walks `dl_iterate_phdr`
and skips writable segments (which include relocated RELRO data); it is
debounced and runs once the service has been quiet for 1.5 s after a
mutation, probe result or worker exit, plus once at startup. Evicted
pages refault from the page cache on next use.
