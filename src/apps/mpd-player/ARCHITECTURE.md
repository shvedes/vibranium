# MPD Player architecture

The MPD Player is a standalone Qt application (`org.vibranium.MpdPlayer`)
with a native Music Player Daemon protocol client. QML owns presentation
and persisted settings. The backend owns MPD connections, server requests,
artwork acquisition and caching, and lyrics resolution. Playback remains
under MPD's authority.

Path resolution uses `vb::paths` and the host `VbPaths` singleton;
`Paths.qml` only forwards those values. Icons load from
`VbPaths.asset("icons")` under `<generation>/share/vibranium/icons`, never
from a checkout.

## Application lifecycle

The GUI loads `qml/MpdPlayer/` using the Qt host and a pinned
`Vibranium.Common` bundle. It maintains a single window and exposes
`AppControl1` with `busy=false` and `dirty=false`; `GracefulClose` closes
the window. D-Bus activation uses the service definition in `share/`.

Settings reside in `apps/org.vibranium.MpdPlayer/state.json`. Session
checkpoints record window geometry and the selected page, not playback
state. Connection settings are passed to the backend through `configure`
on readiness and reconnection. Closing the window does not interrupt MPD
playback. The backend launches no subprocesses.

## Process and protocol

`vb-app-mpd-player` is one process: `app/mpdbackendbridge.{h,cpp}` owns
`Service` on a dedicated worker `QThread`, and `MpdPlayerBackend.qml`
talks to it through `vbMpdBackend` with protocol-1 message shapes. Ready
event: `{event:"ready", protocol:1, version, pid, commands}`. Requests
are id-correlated; `ping` answers before any MPD connection exists. The
shipped app starts no backend child, resolves no backend executable and
opens no backend control socket. Playback lives in the MPD server, so
stopping the bridge loses nothing in flight.

The test-only `tests/backend_harness.cpp` target `backend-harness`
speaks protocol 1 over stdin/stdout via the shared `src/lib/ipc`
channel for fixtures. The backend starts with the player window
(controller lifecycle in `MpdPlayerController.qml`) and stops on
teardown. `shutdown` (or stdin EOF in the harness) closes all MPD
connections, cancels queued worker jobs, and exits.
`--cache-dir <path>` is a test seam for the artwork cache.

Queue/library requests and replies are typed in-process. `src/backendtypes.h`
defines `QueueLibraryRequest`, `QueueLibraryReply` and `MpdRecord`;
`Service::handleQueueLibrary` in `src/queue_library.cpp` fills the typed reply,
and `app/mpdbackendbridge.cpp` converts QML arguments with
`queueLibraryRequestFromVariant` and builds the `QJSValue` reply once on the GUI
thread. `src/backendtypes.cpp` and the test harness are the only JSON adapters.
The unit suite includes the queue/library parity set through both adapters.

## Connections and lanes

Four connections run at once, all owned by the single Qt event thread
(`src/mpdclient.cpp`, `vb::mpd::Client`):

- **Control.** Mutations, playback commands and authoritative snapshot
  reads. A FIFO (MPD answers in order on one connection);
  `command_list_ok_begin/end` batches use this queue (or the Query
  queue — never split across lanes). Dependent chains (`playPos`,
  `insertId`, playlist replace/load/play) stay on Control end-to-end.
- **Query.** Bulk read-only work: search/find, library browsing and
  lists, queue pages and `plchanges` sync, stored-playlist reads, folder
  browsing, artwork URI resolution, lyrics metadata lookups,
  `readmessages`. Requests may carry a `replaceKey`; enqueueing a new
  request with the same key cancels still-queued predecessors (settled
  `cancelled`) and marks an active predecessor suppressed — its response
  drains and is discarded, never dropping protocol synchronization.
- **Idle.** Blocks in `idle player playlist options mixer output database
  update stored_playlist partition sticker message replay_gain`. Real
  servers answer wakeups as `changed: <subsystem>`; the client normalizes
  at the protocol boundary. Unrecognized subsystems are pruned at
  runtime when the server ACKs them.
- **Artwork.** Binary `albumart`/`readpicture` chunk loops, so bulk
  binary transfers never sit ahead of control or query commands. After
  greeting+auth the client negotiates `binarylimit 4194304` (tolerating
  ACK on servers without it): the MPD default chunk is 8192 bytes, which
  would cost ~145 round trips per megabyte on remote servers.

Routing is explicit in `Service::handle`:
transport/options/queue mutations/stored-playlist mutations/output &
partition & mount mutations/sticker writes/`sendMessage`/DB-update
triggers → Control; searches/lists/queue reads/stored-playlist
reads/output & partition & neighbor & mount & channel listings/sticker
reads/`readMessages`/`stats`/`serverInfo` → Query; artwork resolution
finds → Query, binary → Artwork; lyrics find leg → Query.

`rawCommand {line}` is the restricted compatibility interface: known read-only
verbs route to Query, mutations and unclassified verbs to Control.
Connection-local verbs that would break group state (`idle`, `noidle`,
`password`, `partition`, `binarylimit`, `command_list_*`, binary verbs,
`close`, `kill`) are refused. Its response is wire-bounded (8 MiB);
exceeding the bound fails the operation and drops that lane.

### Generations and partition transitions

Every pending operation is stamped with the endpoint generation and the
partition generation. Bumping a generation settles affected work exactly
once (error codes distinguish `cancelled`, `stale-partition`,
`stale-endpoint`, `timeout`, `response-too-large`, `mpd-error`,
`unavailable`) and late responses are drained and discarded, never
applied. Preferences-only `configure` calls that do not change the
connection target do not bump the endpoint generation.

Partition selection is connection-local in MPD. `switchPartition`
queues the switch on Control; on its ACK the client bumps the partition
generation, settles Query/Artwork work as stale, and reconnects
Query/Idle/Artwork (close + reopen, applying `partition` after
greeting+auth before readiness). No partition-sensitive work is admitted
to a lane until its partition is applied. On failure the previous
selection stands and lanes are not reconnected. Control readiness alone
publishes `connected`; Query/Idle/Artwork failures degrade independently
(reported in the snapshot `lanes` object) without blanking playback
state. Control failure is a group failure (all lanes close, backoff
1 s doubling to 30 s, reset on greeting+auth).

### Capability detection

No minimum MPD version is declared. After Control becomes ready the
client fetches the server's `commands` list once per endpoint generation
and caches it. Features are gated individually with bounded fallbacks:
`plchanges` → windowed `playlistinfo` refetch; `searchadd` → paginated
find + batched adds; `binarylimit` → default chunk loop; server-side
`sort` for recent tracks → unsorted page (reported `sorted:false`).
Command presence does not prove argument-form support, so ACKs still
surface as ordinary command errors. Verified on MPD 0.25.2: `plchanges`
and `plchangesposid` with windows, `search` sorting including `added`,
`list` windowing, `count` grouping, `searchadd`, `binarylimit`, multiple
implicitly-ANDed filter arguments, `!=`/`!contains`/`=~`/`!~` operators.
Not verified there: `exists`, numeric comparisons, `or` composition.

## Snapshot coordination

One `changed` event shape carries everything the window renders, and is assembled by a single-flight coordinator (`Service`, fragment bits):

- Fragments: status (incl. options/mixer/replay-gain), currentSong,
  nextSong, queue version/length, outputs, stats (+db update state),
  stored-playlist invalidation, partition state.
- Idle wakeups map subsystems to fragments (player → status/current/next;
  playlist → +queue version; options/mixer/replay_gain → status; output
  → outputs; database/update → stats; stored_playlist → playlist
  invalidation event; partition → full; message → `readmessages` on
  Query, no snapshot; sticker → nothing). Mutations dirty only their
  fragments, and only after their ACK.
- Coalescing is bounded: the first dirty event starts an 80 ms window;
  later events accumulate without extending it, so sustained activity
  cannot starve updates. At most one refresh is in flight; wakeups
  during flight accumulate for one immediate follow-up. The coalescing interval can delay visible mutation results by up to
  80 ms. Shorter intervals must preserve partition isolation.
- The refresh batch contains only subsystems the dirty fragments need
  (`status`/`currentsong`/`replay_gain_status`/`outputs`/`stats` in
  `command_list_ok_begin`), plus the `playlistid` next-song lookup when
  status/next is refreshed. Crossfade is read from `status.xfade`; a bare `crossfade`
  command fails on MPD 0.25 and aborts the batch. Partial batches (ACK mid-list) apply the fragments
  that returned, keep last-good values for the rest, mark failures in
  the snapshot's `degraded` list, and retry the missing fragments once.
- Every fragment carries a revision counter (`snapshot.revs`); the
  frontend replaces only changed fragments and re-anchors playback
  position only when status/current-song revisions advance.

## Queue synchronization

`queueWindow {offset, limit}` reads `status` + `playlistinfo` in one
command list (MPD never interleaves another client inside a list), so
`{songs, version, length, currentId, currentPos}` label exactly the rows
returned — a window refetch is one round trip with no verify read; later
pages must carry the same version or the window is refetched. Bulk
edits are single commands: `queueClear {keepCurrent}` (status, then at
most two range deletes, tail first), `queueRemove {ids}` (one
`deleteid` batch) and `queueMove {songId, to}`. The controller applies
removes/moves/clears optimistically in the same frame and reconciles on
the playlist wakeup (version check bypassed for reconciliation); a failed mutation
reloads the window.

The controller keeps a bounded loaded window plus the queue version and
length from `status` (`playlist`/`playlistlength`). On playlist
invalidation: unchanged version+length → skip; same length with an
advanced version → incremental sync; length change, version
discontinuity, unsupported capability or partition/endpoint change →
bounded window refetch via windowed `playlistinfo` pages. Version
bracketing is strict: `playlistChanges` reads `status` and `plchanges`
in one server-side batch on the Query lane (status first, so the
committed label is never fresher than the data), and a window refetch
captures its version/length *before* paging and verifies with a
`playlistChanges` bracket on completion — a later status response is
never used to label older records as current. If the queue moves
mid-sync the controller retries boundedly (≤2) and otherwise stays
explicitly stale with no version committed. The whole queue is never
fetched because one entry changed.

Album/artist playback uses server-side `searchadd` where available
(complete results, no client-side 500-track truncation), resolving the
first added song via a one-entry playlist page; the fallback pages
`find` in batches of 500 through `addMany`. Collection browsing pages
without truncation (`loadMoreCollection`).

## Recently played

MPD has no play-history API, so the backend tracks play starts itself:
whenever a published snapshot shows `state: play` at a fresh position
(elapsed ≤ 10 s) for a song key (file + songid) different from the last
recorded one, it prepends a bounded record (file, title, artist, album,
duration, timestamp; deduped by file, newest first, capped at 50) and
persists it atomically (debounced) to `recently-played.json` beside the
artwork cache directory — history survives backend restarts, at most
the last two seconds of starts are lost on abrupt exit.
`recentlyPlayed {limit}` (≤50) answers from that history, refreshing
metadata with one Query-lane `find` batch and falling back to the
fields captured at play time for files that left the database. Each
song carries `playedAt` (ISO). Mid-song snapshots (reconnects, seeks)
never record. The frontend loads it alongside the server-sorted recent
tracks on Home entry and on track changes while Home is visible.

## Resident frontend bounds

Page-size caps are not resident-model caps; the controller additionally
bounds what stays loaded: search results and library tracks stop growing
at 5,000 entries (further access via a refined search / library search,
announced by toast, never silent), collections and the loaded queue
window at 10,000 (the queue panel is a windowed view over the first
loaded segment; incremental `plchanges` sync operates inside it).
Album/artist/genre name lists, folder entries (one directory level) and
stored-playlist lists are server-bounded collections of strings/rows
with no client-side accumulation beyond the server's own answer.
Artwork URL/failure caches are bounded (4096-entry LRU / pruned
failure marks); scroll-restoration state is a fixed key set.

## Library index

The backend keeps a read-only in-memory projection of the database
(`src/library.{h,cpp}`, `LibraryIndex`), built on connect and on the
`database` idle event (250 ms debounce) from paged
`search "(base '')" window` reads of 1000 songs on the Query lane — one
page at a time, so an interactive read waits at most one page. The
build is generation-fenced, cross-checked against `count "(base '')"`
before commit (a short page can never publish a partial index), and
swapped in whole; the previous index keeps serving during a rebuild
(same endpoint only — an endpoint change drops it). Failures retry with
1/2/4/8 s backoff; libraries over 250,000 songs stay on the MPD paths.
Commit emits `{event:"library", ready, building, revision, songs,
albums, artists, genres, buildMs, error?}`; `libraryStatus` returns the
same object.

Song JSON comes from the same `entriesToObject` the direct paths use.
Search folds case, compatibility forms, combining marks and a few
non-decomposing letters (ø æ œ ł đ ð þ ß), splits on whitespace and
requires every token to match some field of the scope (`any` = all
textual tags + path, `artist` = artist + album artist, or one of
album/albumartist/title/genre/composer/performer/file). Ranking: title
prefix, then phrase by field priority, then spread tokens; ties keep DB
order. Albums are keyed by (album, AlbumArtist), or (album, directory)
without an AlbumArtist tag; their artist is the AlbumArtist, else the
common track artist, else "Various Artists". Artists include album-artist
credits.

Commands (index first, MPD fallback with the same shape and
`source:"mpd"`): `librarySearch {query, tag, offset, limit, sort, desc}`
→ `{songs, total, offset, sorted, source}` (fallback: one `any`+`file`
batch merged here, `total:-1` when unknown); `libraryTracks` (adds
`sort`/`desc`/`total`); `libraryAlbums {filter}` → `{albums:[{key, album,
artist, year, tracks, duration, addedMs, uri}]}` (fallback `list album
group albumartist`); `libraryArtists`/`libraryGenres` → `{name, tracks,
albums}`; `collection {kind: album|artist|genre, name, key?, artist?,
offset, limit, sort?, desc?}` → `{songs, total, albums?}` (albums in disc/
track order; artists/genres default to date order; artist replies carry
the discography newest first); `recentTracks` (newest `Added`). Sort keys:
title, artist, album, duration, added, date/year, track; descending
reverses the primary key only, album order stays ascending.

Measured on a real MPD 0.25 with 6,999 songs (local): build ≈ 0.2–0.4 s;
search 1.5–2.6 ms (compared with two server scans at ~63 + 75 ms); albums with
artists 9 ms for 1,941 albums (avoiding a separate `find` per tile); collection
≤ 0.1 ms; sorted 300-row library page 2.9 ms. Raw MPD costs that shaped
the fallbacks: `(file contains '')` 36 ms vs `(base '')` 6 ms for the
same 300 songs; recent-by-`added` 34 ms vs 3.3 ms.

## Search and library

`search`/`find`/`searchExpression`/`libraryTracks` build filter
**arguments** (MPD ANDs multiple filter arguments; `(a) and (b)` in one
argument is ACKed by real servers). The frontend's dual `any`+`file`
search keeps independent per-half pagination cursors and exhaustion
flags; the merged deduped count is never used as an offset. Direct MPD library reads use server-side windows; the in-memory index
is a read-only projection, not a persistent database mirror.
“Recent” tracks come from the index; without it, server-side
`sort "-added"` over `(base '')` when the server accepts it, with a
truthful unsorted fallback (`sorted:false`). Match-all reads use
`(base '')`, never `(file contains '')` (a per-path string match, ~6×
slower).

## Artwork

`artwork {uri, edge, priority, fresh, requestKey}` and
`artworkForAlbum {album, albumArtist, edge, priority, fresh, requestKey}`
return **file paths**, never bytes. Resolution separates source
resolution, original download, publication and thumbnails:

- **Identity**: remote originals are `v2/<sha1(endpointKey|uri)>.<ext>`
  where `endpointKey` is `host:port` or the Unix socket path (never the
  password). Partition is not part of the key (albumart/search are
  partition-independent, verified). URI-only cache entries are not eligible for lookup because they lack
  endpoint provenance; maintenance removes them under the same budgets. Local files are served in place; their
  thumbnails key on source path + mtime + size. `local-first` checks the
  local source before the remote cache.
- **Lookup** is a deterministic probe over known extensions (no
  directory enumeration on the hot path; ~0.01 ms vs ~6.9 ms scanned at
  20k files). Originals publish atomically (`QSaveFile`); thumbnails
  render to a temp file in a worker and rename into place, validated by
  header probe on reuse and regenerated when corrupt. A header probe is
  not treated as full decodability proof; frontend decode failures
  trigger one bounded `fresh` refetch per key.
- **Deduplication**: concurrent requests for one original share a single
  fetch (flight key = identity, independent of edge); concurrent
  requests for one thumbnail share one generation job. Track-specific
  artwork is preserved (per-URI originals).
- **Transfer**: explicit `ArtState` chunks with no self-owning callback
  cycle; the 32 MiB cap is enforced on **actually accumulated** bytes
  (not just the advertised total), with progress/stall checks and a
  30 s deadline. `albumart` falls back to `readpicture`. Album
  resolution tries up to three representative tracks and remembers the
  working URI in a bounded (256) resolver cache keyed by
  endpoint+album+artist.
- **Decode safety**: newly fetched originals are probe-validated in the
  publication worker before any path is returned: undecodable bytes are
  discarded as corrupt (not negatively cached), and sources over
  36 MP (≈144 MB at 4 bytes/px before decoder overhead — a dimension
  budget, not a universal decoded-memory bound; the 32 MiB compressed
  cap and ≤1600px thumbnail edges bound the rest) are rejected as too large
  (negatively cached per identity) — neither ever reaches the frontend
  decoder. Thumbnails reuse is probe-validated the same way; transient
  worker failures fall back to the (already dimension-bounded)
  original. Per-flight subscribers are capped at 64.
- **Negative cache**: definitive server absence only, 1024 entries,
  10-minute TTL, in memory. Transient busy/disconnect/cancel/decode
  failures are never negatively cached. Disk maintenance (512 MiB /
  20,000 files, oldest-mtime eviction) runs in the background pool at
  startup and again whenever more than 64 MiB of new originals or 2,000
  files have been stored since the last sweep, off the hot path.
  Budgets are eventual, not strict: overshoot is bounded by in-flight
  publication work (≤64 MiB budget + one 32 MiB job). Eviction may
  remove a displayed file; the frontend recovers via its one-shot
  decode-failure `fresh` refetch (allowance resets on success), never a
  loop. Stale staging files (`*.tmp*` older than an hour) are swept
  with the same pass.

## Workers

Protocol and authoritative state stay on the bridge worker event thread.
Two bounded `QThreadPool`s do blocking work: **interactive**
(current-track lyrics local extraction; priority cache
publication/thumbnails — 1 thread below 4 CPUs, up to 2 at ≥4) and
**background** (visible/speculative thumbnails, cache publication,
maintenance sweep — 1 thread). The process sets libvips concurrency to
1 before first use, so parallelism comes from the pools, not nested
oversubscription (the shared image
library remains usable by other consumers with their own policy).
Jobs carry shared cancellation flags keyed by logical identity; queued
jobs are removed on cancel, running jobs check between stages, and
completions re-enter through generation-fenced, `QPointer`-guarded
callbacks. Shutdown stops admission, clears both queues, and drains only
already-running jobs — queued thumbnails are never executed during
destruction.

## Artist banners

Optional wide artist artwork for Artist-page headers, from
[fanart.tv](https://fanart.tv) (`artistbackground`, else `musicbanner`;
album covers are never substituted). The backend is the sole acquirer:

- **Identity**: MusicBrainz Artist ID from track tags when present
  (direct fanart.tv lookup); otherwise a MusicBrainz search requiring
  exactly one exact normalized-name match — ambiguous names resolve to
  no banner rather than a wrong artist. A session alias map
  (name → MBID, ≤1024) prevents re-resolution within a session.
- **Auth**: fanart.tv requires an API key. The key is user-supplied in
  Settings (persisted like the MPD password, sent only as an `api-key`
  header, never logged); no credential is embedded. Without a key the
  backend falls back to TheAudioDB's public test key
  (`artist-mb.php` by MBID, `search.php` by exact name;
  `strArtistFanart`, else `strArtistWideThumb`) — no signup, but a
  shared ~30 req/min/IP quota and the provider's terms apply, so a
  user key is the recommended configuration. Disabled ⇒ zero external
  requests. 401/403 settles as an invalid-key error.
- **HTTP gate**: all banner HTTP (MusicBrainz, fanart.tv metadata, image
  CDN) is serialized through one gate on the existing
  `QNetworkAccessManager` — never through the MPD lanes — with ≥350 ms
  spacing (≥1.1 s for MusicBrainz), 15 s deadlines, streamed body caps
  (1 MiB metadata, 16 MiB image), and bounded 429 handling
  (`Retry-After`, ≤2 retries, never negatively cached).
- **Selection**: from metadata only — highest `likes`, tie-broken by
  width — then exactly one image download.
- **Cache**: `v2/banners/<sha1(provider|identity)>.<ext>`, identity =
  `fanart.tv|mbid:<id>` or `fanart.tv|name:<normalized>` (no endpoint,
  no partition, no credentials). Atomic publication and the shared
  36 MP probe gate apply (oversized/corrupt results return bounded
  errors and never reach the frontend decoder); thumbnails reuse the
  shared thumb pipeline under a `banner:` identity. Banner files count
  toward the same maintenance budgets as other cached originals.
  Negative cache (shared 1024/10 min) covers definitive absence only
  (404, no candidates, ambiguous name, oversized).
- **Lifecycle**: demand-driven by the active Artist page only; flights
  dedupe by identity, cancel via `cancelRead`
  (`banner:<requestKey>`), and are fenced by identity/generation.
  Disabling the feature cancels in-flight work and hides banners but
  preserves cached files.

The settings toggle (default off) and API-key field live in the
Artwork settings section; the key commits on edit (debounced), on
Enter, on Apply, and when the page hides. The pane-side state is
driven by `artistBannerUrl` in the controller; the window renders the
banner behind the collection header with a `background_0` scrim
gradient and a motion-policy opacity fade, never affecting layout.

## Lyrics

The backend is the sole acquisition owner for this application; the
shared `LyricsPane` runs in its `externalLyrics` mode here (pending /
ready / none / error driven by the controller) and issues no provider
request of its own. Other pane consumers are unchanged.

Precedence: `embedded-first` — first synced
embedded candidate, else first plain embedded, else API;
`api-first` — API candidate, else embedded fallback on miss *or*
transport failure; `embedded` — embedded only; `api` — API only;
`off` — nothing. Embedded source order is MPD tags (forwarded), server
`find` record, sidecar `.lrc`/`.txt`, then in-file tags via the shared
libmediainfo full dump. Work is skipped where precedence allows: `api`
performs no find/local extraction; `api-first` extracts locally only as
fallback; once a synced candidate exists, later embedded stages are
skipped. Local extraction and classification run in the interactive
worker pool.

Results are `{source, reason?, synced, lines:[{t,x}], text}` where a
definitive absence is `source:"none"` (the producing mode is `reason`),
seeded into the shared `NowPlaying.js` cache as a negative entry.
Cache identity is endpoint + uri + title/artist/album/duration + mode;
the cache is bounded (128 entries / 8 MiB) LRU and survives
preferences-only configures. Identical concurrent requests deduplicate
onto one acquisition; a new track cancels the previous track's queued
job and aborts its HTTP reply. LRCLIB HTTP requests use `QNetworkAccessManager`. Response bodies are capped at 4 MiB while
streaming, with an approximately 8 s deadline; transport failures are not
cached.

The LRC parser (native and `NowPlaying.js`) shares global
`[offset:]` semantics (last tag shifts every stamp), stable ordering for
equal timestamps, multi-stamp lines, enhanced word-stamp stripping, and
the native plain-text rules (metadata-header rows dropped, ` / `-joined
lines split).

## Resource limits

Explicit bounds (protocol violations settle the operation and drop only
the affected lane; recovery is reconnect, never mid-response resync):

- Greeting line ≤ 4 KiB; any protocol line ≤ 8 MiB; receive buffer
  ≤ 16 MiB per socket.
- Protocol lines ≤ 8 MiB (enforced before materialization); text
  responses ≤ 16 MiB materialized wire bytes by default, ≤ 8 MiB for
  typed page reads, and ≤1M entries; `rawCommand` ≤ 8 MiB, rejected
  with `response-too-large` and a lane drop. Typed pagination
  (≤5000/page ≈ 1.2 MB) sits far below these caps.
- Binary chunk ≤ 8 MiB (negotiated 4 MiB); accumulated artwork ≤ 32 MiB
  actual bytes; artwork transfer deadline 30 s.
- Per-turn parsing ≤ 8192 lines, then a scheduled continuation yields
  the event loop without losing state. The budget is checked *before*
  a line is consumed to preserve record boundaries and terminal replies across yields.
  A 32k-line burst covers this invariant in regression tests.
- Absolute operation lifetime 120 s (queued or active); per-request
  inactivity timeout from settings (minimum 1 s).
- Frontend admission caps (controller): artwork ≤16 registered backend
  requests (+ current-track priority), search/library/queue reads
  generation-superseded via owner release, leaving the bridge's
  128-pending budget headroom for interactive commands.

## Dependencies

Required: Qt6Core, Qt6Network, libvips (shared `src/lib/image`).
Optional: libmediainfo through the shared `src/lib/mediainfo` archive
(`HAVE_MEDIAINFO`; without it in-file
lyric tags are skipped and every other command is unaffected).

## Tests

`make test` builds `tests/unit_main.cpp`: pure-helper checks (quoting,
filter-argument building, ACK parsing, record splitting, LRC/scoring
rules incl. global offset) plus a fake-MPD integration test over a
loopback `QTcpServer` speaking the **real** wire shapes (`changed:`
idle prefixes, multi-argument filters): greeting+auth, snapshot batch +
fragment revisions, normalized idle subsystems, chunked `albumart`
assembly, `artworkForAlbum` with album+artist, missing-artwork
settlement, embedded-lyric resolution through `find`, raw-command and
capability error mapping, `playPos`/`insertId` chains, partitions, and
disconnect. Protocol behaviours a fake cannot establish (partition
isolation, `plchanges` semantics, filter grammar, sorting, `searchadd`,
`binarylimit` chunk sizes) were verified against a private real MPD
0.25.2 with a generated 53,000-song library.

Standalone application probes `--probe-open` and `--probe-drive` are
covered by `qml/mpd-player-standalone` using a loopback MPD fixture.

## Limitations

- No MPRIS publication: bar now-playing surfaces that watch MPRIS
  players do not see this client. The window's own now-playing panel is
  the application playback surface. `mpd-mpris`, if installed, remains
  the MPRIS publisher.
- `mixrampdelay` and replay-gain preamps are write-only on servers that
  do not report them; the settings sliders show 0 until a report lands.
- Capability fallbacks are bounded, not identical: on servers without
  `plchanges`, queue sync refetches the loaded window; without
  `searchadd`, album playback pages through `find`+`addMany`; without
  `binarylimit`, artwork chunks at the server default size.
- In-file lyric tags depend on what libmediainfo surfaces for the format;
  MPD tags and sidecars are the reliable embedded paths.
