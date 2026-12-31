# Extending the YouTube Music backend

This guide describes how to extend the backend while preserving its existing architecture.
Read this before changing `src/`. Related documents:
- [ARCHITECTURE.md](ARCHITECTURE.md): the design and every IPC contract.
- [MAINTENANCE.md](MAINTENANCE.md): repairs when YouTube changes something.
- [Implementation notes](../../../docs/design/yt-music.md): status and open work.
- [PROVIDER-RESEARCH.md](PROVIDER-RESEARCH.md): evidence, and the
  access boundary.

## 1. Architecture overview

```
                 IPC (JSON lines, local socket)  ·  MPRIS (D-Bus)  ·  tray
                                   │
        ┌──────────────────────── Service (main thread) ───────────────────────┐
        │ the only IPC endpoint: validates, dispatches, settles replies,       │
        │ owns settings, publishes snapshots/events, decorates pages (actions)  │
        ├── PlaybackCoordinator ── Decoder thread ── PcmRing ── PipeWireOut RT  │
        │     queue, play state, recovery, preparation, resume                 │
        ├── Provider (InnerTube | Fixture) ── HttpScheduler ── parse pool      │
        │     innertube_client.h  innertube.cpp  innertube_player.cpp          │
        │     innertube_write.cpp (pure: wire contracts)                       │
        ├── Store (SQLite thread)        browse cache, queue, settings         │
        ├── ArtworkCache (+ worker pool) artwork_source.cpp identity          │
        ├── TrackCache (+ 1 worker)      whole tracks for current/next/prev   │
        ├── DownloadManager (+ pool)     remux.cpp                            │
        ├── LyricsManager (+ thread)     lyrics_worker.cpp, src/lib/lyrics │
        ├── ArtistInfoService            Wikipedia / MusicBrainz              │
        └── AccountManager + SecretStore signed-in session (keyring)          │
```

## 2. Architectural requirements

1. **Single ownership of state.** Each piece of state has exactly one writer:
   - the queue and play state: `PlaybackCoordinator`;
   - the session: `AccountManager`;
   - the download index: `DownloadManager`;
   - the cached tracks: `TrackCache`;
   - settings and IPC: `Service`.

   Other code asks the project maintainer, or listens to its signal.
2. **The main thread never blocks.** No disk scans, decoding, remuxing,
   large JSON parsing or `waitFor*` on it. Use the right worker:
   - CPU work: a pool (the provider's `_parsePool`);
   - blocking I/O: a dedicated worker (Store, TrackCache, downloads);
   - realtime audio: only the PipeWire callback.

   Post results back with `QMetaObject::invokeMethod(owner, ..., Qt::QueuedConnection)`.
   An owner's destructor drains the work that can post to it.
3. **Every async completion is fenced.** Compare a generation, serial or
   ticket captured at the start. A stale completion is dropped silently,
   never applied. See `pendingCurrent`, `_generation`, `Job::serial`,
   `session->generation`.
4. **Pure parsing is separate from I/O.** Anything that reads YouTube
   shapes or builds request bodies is a pure function in `innertube*.cpp`
   (or `actions.cpp`, `artwork_source.cpp`), with a unit test against a
   synthetic fixture. Orchestration calls these; it never walks JSON
   itself.
5. **YouTube specifics live in four files.** `innertube_client.h`
   (identities and opaque values), `innertube.cpp`, `innertube_player.cpp`
   and `innertube_write.cpp`. Nothing else names renderers or endpoints.
6. **The access boundary (the research notes).**
   - Playback uses only the plain URLs the playback client returns,
     except the signed age-restricted path below.
   - No deciphering, PO tokens or client hopping after a refusal,
     except signed `age-restricted` playback: one TVHTML5 request,
     probe-verified session, `signedPlayback` setting on, one selected
     format. That setting is standing approval: foreground playback
     retries automatically (the explicit confirm is the manual
     fallback), and known age-restricted track ids are cached in memory.
     There is no anonymous client hopping and no sequence of signed
     clients.
   - No bypassing age, region, sign-in or bot checks. A signed
     `AGE_VERIFICATION_REQUIRED` refusal is final.
   - Downloads, prefetch, preparation and the track cache stay anonymous
     and never use the decipher path; only foreground playback
     resolutions enable the automatic signed fallback.
- A 4xx on media is final, except one fresh resolution after
     an at-open denial before the first byte (same profile, delayed,
     counted in `diagnostics.media.openRetries`).
   - Downloads, prefetch and the track cache reuse the playback path
     under the same rules.
7. **Keep credentials and sensitive identifiers within their owning component.** Cookies, media URLs and visitor
   ids never go into logs, diagnostics, IPC replies, SQLite, settings or
   test artifacts.
8. **Everything from outside is validated first.** IPC arguments are
   size- and shape-checked in `Service::handle` before any work. Ids are
   checked by kind before any request. Writes go through
   `planMutation`.
9. **Backend state determines action availability.** If the UI would need to reason about
   whether something is possible, add an action (actions.h) or a state
   field instead.
10. **Explicit resource limits.** Queues, caches, page sizes, response bytes,
    retries and timeouts all have explicit limits. Retries are at most
    one and only for idempotent work.

## 3. Implementation patterns

### Add an IPC command
1. Decide whether it is immediate or async:
   - **Immediate** (reads owned state): return `ok(...)` in
     `Service::handle`.
   - **Async** (network or worker): register a `Pending` with a ticket
     (see the account-writes block), then settle with
     `settle(key, ticket, ...)` or `failPending(...)`. Make it
     cancellable via `setPendingCancel`.
2. Validate every argument first. Fail with `invalid-argument` before any
   side effect.
3. Document it in ARCHITECTURE.md "Frontend-facing contract" with its
   arguments, reply and error codes.
4. Add a driver section in `tests/shell/fixtures/static/fixtures/yt-music-native.py`
   that runs the real daemon against a loopback fake.

### Add a browse kind (a new page)
1. **Validate the id:** in `acceptableBrowseId` (provider.cpp), and in
   the service's `needsId` list if it needs an id.
2. **Build the request:** in `InnerTubeProvider::browse`. For multi-step
   pages, write a dedicated function like `browseTrack` that composes
   existing reads.
3. **Parse:** reuse `parsePage` when the response has shelves. Otherwise
   add a pure parser in `innertube.cpp` plus a synthetic fixture in
   `fixtures/` and a unit test.
4. **Header actions:** add them in `actions::pageActions` if the page has
   any.
5. **Document it** in the browse-kinds table in ARCHITECTURE.md.

### Add an item field ("extra")
Add it in `parseRow` (innertube.cpp) as `item.extra.insert(...)`.
Extras are browse-only, so queue entries stay compact. Cover it in a
unit test and list it in ARCHITECTURE.md ("Page and item extras").

**Whenever the parser's output shape changes** (new fields, renamed
fields, new sections), bump the version string in `browseCacheKey`
(service.cpp: `browse-vN`). Otherwise pages cached by the previous build
keep being served, without the new fields, for up to an hour, and longer
as the offline fallback.

### Add an account write
1. Add the command to `isWriteCommand` and `planMutation`
   (innertube_write.cpp). Set:
   - endpoint and body;
   - `idempotent` (false for anything that creates or reorders);
   - `invalidates` scopes.
2. If the server returns something the caller needs, extend
   `parseMutationResult`.
3. If it needs a new scope, map it in `Service::invalidateAccountScopes`.
4. Add an action id in actions.cpp: the catalog, plus where it applies.
5. Test it: a unit test for the body, plus a check in
   `section_account_writes`. Never test against a real account.

### Add a UI action (menu entry)
Add it to `kActions` (id, what it needs, command) and emit it from
`itemActions` / `pageActions` where structurally valid. Availability is
automatic from `Needs`. Add it to the Actions table in ARCHITECTURE.md.

### Add a setting
1. **Read it** in `Service::applySettings`, with a default and bounds.
2. **Validate it** in the `settingsSet` branch.
3. **Report it** in `settingsGet`.
4. **Push it** to its owner (for example `setBudgetBytes`).

Never store secrets in settings.

### Add a background job or cache
Follow `TrackCache`:
- a main-thread manager owns the index;
- a private `QThreadPool`, declared last in the class so it is drained
  first;
- serial-fenced completions;
- `.part` files with unique names, renamed when complete;
- a byte budget with LRU eviction;
- `diagnostics()` counters exposed in Service diagnostics.

### Add a diagnostics counter
Keep it secret-free. Expose it through the user's `diagnostics()` and
insert it in the `diagnostics` command. For realtime code (PipeWireOut),
use atomics only; see the glitch journal.

## 4. Test coverage and commands

| Level | What | Command |
|---|---|---|
| Unit | pure parsers, planners, rules | `make -C src/apps/yt-music test` (set `VB_YT_TEST_TONE1`) |
| Driver | the real daemon against loopback fakes | `bash tests/shell/run-all.sh --only static/yt-music-native` |
| Audio | private PipeWire graph | the same, with `VB_YT_TEST_PIPEWIRE=1` |
| Full | every suite in the repository | `bash tests/shell/run-all.sh --profile headless` |
| Live | real YouTube, paced, isolated | MAINTENANCE.md; never the user's account |

Isolation for anything that starts the daemon: private HOME, XDG and
runtime directories; no live socket, compositor or audio graph. Any
private D-Bus must be started with a stripped environment.

## 5. Where things are persisted

| What | Where | Lifetime |
|---|---|---|
| Queue, resume position | SQLite `queue_state` (state dir) | until changed |
| Settings | `$VIBRANIUM_STATE/shell.jsonc`, section `ytMusic` (ShellSettings; never secrets) | until changed |
| Local library tag cache | `<stateDir>/local-library.json` | rebuilt by rescans |
| Browse pages | SQLite `browse_cache` (cache dir), keyed by provider + account + request | 1 h fresh; older copies are kept as a fallback when the network fails |
| Artwork | `<cache>/artwork` (identity + size class) | LRU, 256 MiB / 16,384 files |
| Whole tracks | `<cache>/tracks/<id>.<ext>` | LRU, `trackCacheMiB` (default 1024) |
| Downloads | the user's `downloadDir`, plus `downloads.json` in the state dir | until removed |
| Lyrics sidecars | next to downloads (`Song.lrc`) | until removed |
| Session cookie | Secret Service keyring | until sign-out |
