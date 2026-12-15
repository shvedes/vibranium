# UI handoff: shared music UI kit + MPD Player Queue panel

For the agent implementing the UI. The backend and controller work is
done: read "What changed underneath you" first, then do the work in the
order given. Follow `shell/AGENTS.md` throughout (one owner per fact, no
timer-synchronized animation, stable delegate identity, verify with
offscreen probes).

## Goals

1. **Replace the MPD Player's right "Now Playing" panel with the YT Music
   Queue panel** (same look, same behaviour: hide strip, title with count,
   Clear, reorderable rows, Load more, empty state, hover peek when
   closed, resizable, forced-hidden when narrow).
2. **Extract a shared music UI library** used by both `ytMusic/` and
   `mpdPlayer/`, cutting duplicated code from both apps. The MPD window
   is 4,654 lines because it re-implements, as inline components, what
   YT Music already has as files.
3. **Fix the UI-side causes of MPD Player sluggishness** listed below.

## What changed underneath you (already implemented and tested)

Backend (`native/apps/mpd-player`, see its ARCHITECTURE.md "Library index"):
an in-memory library index answers search, albums, artists, genres,
collections, sorting and "recent" in about 1–3 ms (search was ~140 ms).
Queue reads are one atomic `queueWindow`; bulk edits are single commands.
(Snapshot coalescing is still 80 ms; see the backend ARCHITECTURE note.
That is why the queue edits are optimistic: never wait on the snapshot
to paint a user action.)

Controller (`MpdPlayerController.qml`). Every name the window used still
exists. New members you should build on:

| Member | Meaning |
| --- | --- |
| `queueEntries` | `[{entryId, track, queueIndex}]`, the **same shape YtMusicController exposes**. `entryId` = MPD song id (string) |
| `queueLength`, `queueLoading`, `queueHasMore`, `currentEntryId` | same semantics as YT Music |
| `loadQueue()`, `loadMoreQueue()`, `playQueueEntry(id)`, `removeQueueEntry(id)`, `moveQueueEntry(id, toGlobal, toLocal)`, `clearQueue()` | same signatures as YT Music. Remove, move and clear are **optimistic**: the model changes in the same frame |
| `queuePanelPref`, `queuePanelWidthSetting`, `toggleQueuePanel()`, `closeQueuePanel()`, `queuePanelOpen`, `noteQueueVisible(bool)` | panel intent (persisted as `showRightPanel` / `rightPanelWidth`) |
| `toTrack(song)` | normalized track row: `{id, title, artist, artists:[{name}], album, albumArtist, durationSec, trackNumber, year, songId, pos, local:true, song}` |
| `albumEntries` | `[{key, album, artist, year, tracks, duration, addedMs, uri}]`; `albums` stays a name list |
| `artistEntries`, `genreEntries` | `[{name, tracks, albums}]` |
| `recentAlbums` | newest-added albums (24) for Home |
| `artistAlbumEntries` | discography of the open artist, newest first |
| `openAlbum(name, artist?, key?)`, `openAlbumEntry(entry)` | open one exact album (same-named albums no longer merge) |
| `collectionTotal`, `searchTotal`, `searchHasMore`, `libraryTracksTotal`, `libraryTracksHasMore`, `libraryTrackTotal` | real totals: show counts, hide "Load more" correctly |
| `libraryStatus`, `libraryIndexed` | index state (`building`, `songs`…); optional "Indexing library…" hint |

Removed: nothing public. `ensureAlbumArtist` is now a no-op for listed
albums, so album tiles no longer fire one request each.

## Part 1: Queue panel in the MPD Player (do this first, it is self-contained)

Current MPD panel: `MpdPlayerWindow.qml` `id: rightPanel` (~L2613–3030),
`panelResizer` (~L3029), `panelPeek` (~L3075), and the inline
`component PanelQueueRow` (~L4163). It mixes a now-playing card with a
queue list fed by `controller.queueModel`.

Target: render `QueuePanel` (moved to the shared kit, see Part 2) inside
the existing panel host. Keep the host's resize, peek and forced-hidden
logic (`panelShown`, `_panelDragWidth`, `setPanelForcedHidden`,
`noteQueueVisible`); it is MPD's and it works. Delete the now-playing
card and `PanelQueueRow`. The player bar already shows the current track.

Wiring notes:
- YT's `QueuePanel` calls `controller.setSetting("queuePanelShown", false)`
  from its hide strip. Change it to `controller.closeQueuePanel()`; both
  controllers implement it.
- Its rows are YT `TrackRow` in `queueMode`, which reads `modelData.track`.
  MPD's `track` comes from `toTrack()`. Anything YT-only (likes, downloads,
  explicit, plays) must be behind capability flags (Part 2), not
  `controller.accountAuthenticated` checks.
- Drag reorder uses the shared `ReorderableColumn`; `onMoved` →
  `moveQueueEntry(entryId, toGlobal, to)`. MPD applies the move optimistically,
  so there is no snap-back on release.
- After switching, `queueModel` / `_syncQueueModel` / `_queueMirror` in
  the controller become unused. Delete them (they only fed PanelQueueRow).
- Current-row highlight: `entryId === controller.currentEntryId`.
- Tests: `tests/shell/suites/static/mpd-player-contract-test.sh` asserts
  window strings (e.g. no `_embeddedLyricsText`, demand-loaded views).
  Update it deliberately, and add a probe modelled on YT's
  `yt-music-*` probes for: open/close via hide strip, reorder,
  remove, clear-keeps-current, empty state.

## Part 2: shared music UI kit

Location: `shell/common/music/` (module `qs.common.music`, own `qmldir`;
register it in the architecture qmldir test). Components must take
**data plus an adapter**, never a concrete controller type: today YT
components declare `property YtMusicController controller`, which is why
nothing can be shared.

### Adapter contract (`MusicAdapter`)

Define the duck-typed surface both controllers already (mostly) have.
Components bind only to these:

- Playback: `currentTrack`/`currentSong`, `isPlaying`, `position`,
  `durationSec`, `volume`, `togglePlay()`, `nextTrack()`, `previousTrack()`,
  `seekTo(s)`, `setVolume(v)`, `toggleMute()`, `fmtTime(s)`.
- Queue: the table in "What changed".
- Artwork: `ensureArtwork(...)`/`releaseArtworkDemand(key)` with a
  `artworkReady(key,url)` signal. MPD has `ensureSongArtwork(song, edge)` /
  `ensureAlbumArtwork(album, artist, edge)` / `cachedArtwork(key)`; YT has
  `artworkSourceForTrack/Url` + `ensureArtwork`. Add one thin method per
  controller, `artworkFor(track, edge) -> {key, url}`, instead of
  branching in components.
- Navigation: `openArtist(name|id)`, `openAlbum(...)`, item menu request.
- Capabilities (bools, default false): `canLike`, `canDownload`,
  `canDislike`, `hasPlays`, `canEditPlaylist`. YT sets them from account
  state; MPD leaves them false. Components hide features by capability.

Two small additions per controller are fine (`artworkFor`, capability
bools). Do not move business logic into the kit.

### Components to extract (YT file → kit), and what MPD deletes

| Kit component | Source | MPD code it replaces |
| --- | --- | --- |
| `TrackRow` | `ytMusic/TrackRow.qml` (1,280 lines: split the YT-only bits — plays column, episode line, like/download — into capability-gated sub-parts) | inline `component TrackRow` (~L3951–4160) and `TrackHeader` (~L3819) |
| `QueuePanel` | `ytMusic/QueuePanel.qml` | `rightPanel` contents + `PanelQueueRow` |
| `MediaCard` | `ytMusic/MediaCard.qml` | `AlbumCard`, `QuickCard`, `ArtistTile` (round variant) |
| `ArtistLine` | `ytMusic/ArtistLine.qml` | `component ArtistList` (~L3902) |
| `SectionHeading`, `StickyPageTitle`, `DetailsHeader`, `LoadMoreCard` | same-named YT files | ad-hoc headings and "Load more" buttons across MPD views |
| `PlaybackBar` | `ytMusic/PlaybackBar.qml` (1,042 lines; like/dislike/download/sign-in behind capabilities) | `playerBar` (~L3119–3470) |
| `LyricsPanel` | `ytMusic/LyricsPanel.qml` (both use shared `LyricsPane`; MPD in `externalLyrics` mode) | MPD lyrics view wrapper |
| `ArtImage` | MPD `component ArtImage` (~L3694): has decode-failure refetch + demand release; YT has equivalent logic inside cards | per-card artwork code in both apps |

Expected result: the MPD window drops by roughly 2,000+ lines; YT files
shrink to page compositions. Do it incrementally: extract one component,
switch both apps to it, run both apps' probes, then continue. Keep
`objectName`s that probes rely on (`queueHideStrip`, …).

## Part 3: UI-side performance fixes (MPD)

These live in the window, so they are yours:

1. **JS-array models reset every delegate on each change.** Search,
   library tracks and collections bind `model:` to arrays that are
   replaced on every "load more" (`concat`), so the whole ListView
   rebuilds and loses scroll. Use the incremental-mirror pattern already
   in the controller (`_syncQueueModel`: prefix/suffix diff into a
   `ListModel`), or append-only `ListModel`s owned by the controller.
   Measure delegate creation before and after (AGENTS.md: measure,
   don't guess).
2. **Home slices** (`albums.slice(0, 8)`, `artists.slice(0, 12)`, …)
   allocate new arrays on every change. Use `recentAlbums` for Home's
   album row (truly "recently added") and bounded Repeater models.
3. **AlbumCard** still has a `Connections { onAlbumArtistReady }` in every
   tile (fan-out to all live tiles per signal). Album rows now come from
   `albumEntries` with `artist`. Bind the subtext directly and drop the
   Connections.
4. **Album grid** should render `albumEntries` (object rows), not names,
   so cards get `artist`, `year`, track count and `uri`, and open with
   `openAlbumEntry(modelData)` (exact album, no same-name merge).
5. **Artist page**: use `artistAlbumEntries` (newest first, with years)
   for the discography shelf.
6. **Counts and "Load more"**: show `searchTotal` / `collectionTotal` /
   `libraryTracksTotal`; hide "Load more" via the `*HasMore` flags
   (today it can show on exhausted lists).
7. Optional: a subtle "Indexing library…" hint while
   `libraryStatus.building && !libraryIndexed` (first ~0.3 s after
   launch; everything still works via MPD fallback during that time).

## Verification checklist

- `make test` in `native/apps/mpd-player` (212 checks) still passes.
- `bash tests/shell/run-all.sh --only static/mpd-player-contract,qml/mpd-lyrics-external,qml/construction`
  plus every `qml/yt-music-*` probe after each extraction step.
- New probes for the MPD Queue panel (Part 1) and for any kit component
  whose behaviour changed.
- For a live check without touching the user's MPD: run a private MPD
  with `database { plugin "proxy" host "localhost" port "6600" }`, a
  `null` audio output on another port, and `VIBRANIUM_STATE` pointed at a
  temp dir whose `shell.jsonc` sets `mpdPlayer.port` to that port.
- Report what was verified offscreen versus in the real compositor (resize,
  peek hover and keyboard focus need the real one).
