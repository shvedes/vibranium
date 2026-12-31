# YouTube Music native backend

`vb-app-yt-music` runs a headless owner process plus a transient
`--presentation` child. The owner owns the session name, AppControl,
Application, the backend `Service` (playback, queue, provider access,
persistence, MPRIS and tray), the presentation socket and the session
and queue checkpoints. It creates only `QCoreApplication`: no QML
engine, window, item or view model. The presentation creates
`QGuiApplication` and the QML root, connects to the owner socket as its
single protocol-1 client, and exits on hide. Anonymous YouTube
Music metadata (home, search, artist, album, public playlist) and
anonymous native playback through the unofficial InnerTube player path
were live-verified on 2026-12-14. The access-control boundary and the
evidence are in [Provider research](PROVIDER-RESEARCH.md); status is in
[Implementation notes](../../../docs/design/yt-music.md).

Path resolution uses `vb::paths` and the host `VbPaths` singleton;
`Paths.qml` only forwards those values. Icons load from
`VbPaths.asset("icons")` under `<generation>/share/vibranium/icons`, never
from a checkout.

## Process and ownership

`app/main.cpp` parses the launch intent: normal arguments, `--toggle`,
`--graceful-close`, `--new`, `--dbus-activate`, `--probe-open` and
`--probe-drive` start the owner; `--presentation` is the private QML
child mode; `--probe` and `--vb-precompile` stay tool modes with no
owner, socket or forward; `--import-only` only runs the shell state
import. `app/ytmusicowner.{h,cpp}` creates the `Service` with
`setOwnerMode(true)`, owns `org.vibranium.YtMusic`,
`/org/vibranium/YtMusic`, AppControl1, Application, MPRIS, tray,
SQLite, downloads and checkpoints. It serves protocol-1 JSON Lines on
`$VIBRANIUM_RUNTIME/yt-music.sock` (directory 0700, socket 0600) through
`QLocalServer`; only the process that owns the app name binds it, after
removing a stale socket. `app/ytmusicsocket.{h,cpp}` supplies the shared
line framing, 8 MiB request-line limit and 4 MiB/1 MiB pressure
hysteresis. The owner launches at most one `--presentation` child with
`QProcess` and its own executable path (no shell), passes the pending
URI/action and activation token once, and fences a second client.

The presentation's `YtMusicBackendBridge` is the socket client with the
same QML-visible protocol-1 messages. It owns no `Service`, provider,
queue, decoder, MPRIS, tray or worker thread. On hide the QML facade
captures the session snapshot, detaches, sends the snapshot and exits;
the owner marks `engine=released windows=0` when the child exits. The
owner keeps playback, queue, transfers, MPRIS and tray alive while
hidden, and starts or focuses a new presentation for Toggle, Activate,
Open, MPRIS Raise or tray Open. The first window close shows a desktop
notification that the app is still running in the tray; the frontend
persists the one-time flag as `trayHintShown` and skips the hint when
`trayEnabled` is false. GracefulClose closes the presentation
and exits the owner only when the Service has no hold. An idle hidden
owner persists the queue and writes the clean session checkpoint after
the idle timeout (`VB_YT_MUSIC_IDLE_MS`, default 10 s). The presentation
never writes `session.json`: it sends snapshots to the owner, which
writes `clean:false` while running and `clean:true` on a clean exit.
The owner keeps the full snapshot in memory for hide/show, but strips
the Search tab query from `session.json`, so a cold launch opens Search
with an empty field.
A Toggle or action hide waits for the presentation child to exit before
it reports hidden, so `Status` reports `engine=released windows=0`
atomically; GracefulClose starts the close asynchronously. The HTTP
scheduler resolves the system proxy and loads the TLS backend once at
startup, and the owner trims glibc heap pages when the child exits (and
again 500 ms later if still hidden), so hidden idle PSS stays flat
across show/hide cycles.

The test-only `tests/backend_harness.cpp` target `backend-harness` speaks
the protocol-1 JSON-Lines transport over stdin/stdout for tests and
probes. It accepts `--state-dir` and `--cache-dir`; it has no daemonize,
detach or socket modes. `data/system/systemd/user/app-org.vibranium.YtMusic.service`
starts the owner executable with `Type=dbus`.

Service startup restores SQLite state and starts audio workers before
the protocol-1 `ready` event is delivered. The audio status can still be
initializing or unavailable when the control plane becomes ready.

Browse commands are typed end to end in the owner. `src/backendtypes.h` defines
`BrowseCommandRequest`, `BrowsePage`, `BrowseItem`, `BrowseInfo`,
`BrowseSection` and `BrowseCommandReply`. `provider.cpp` converts parsed
InnerTube fragments once at the parser boundary (`browsePageFromParsed`);
`actions.cpp` and `Service::handleBrowse` carry the typed page. The owner
converts the protocol frame with `browseCommandRequestFromVariant` and sends
the JSON reply envelope on the presentation socket. JSON conversion stays at
the socket transport, test harness and persisted browse cache. The unit suite
checks every browse fixture page through both adapters, and
`backend-harness --browse-parity` compares canonical JSON for fixture browse
replies.

| Owner | State and work |
| --- | --- |
| Main Qt thread | IPC, lifecycle, playback coordinator, queue, provider requests, HTTP scheduling, artwork subscribers and publication, MPRIS, tray |
| Decoder worker | FFmpeg demux, codec and resampler contexts, the urgent transport mailbox, PCM production |
| PipeWire owner and private thread loop | Stream lifecycle, state notification, graph processing and ring consumption |
| SQLite worker | Connection, SQL statements, job ordering and browse-cache accounting |
| Artwork pool, at most two workers | Header validation and thumbnail generation into unique unpublished files |
| Diagnostic null consumer | Paced or fast ring consumption when explicitly selected |

In owner mode the Service lives for the lifetime of the owner process
and holds while a presentation is attached, playback is active, a
resumable queue exists (playing, paused, stopped or restored), pending
IPC work exists, a download transfer is active or a tray is registered.
The presentation creates the controller and view models on present and
sends `clientDetached` plus a session snapshot before it exits on hide;
playback continues in the owner. With none of those holds, `refreshIdle()`
arms the owner idle timer; `checkIdle()` persists the queue checkpoint
before requesting shutdown, and the owner writes the clean session
checkpoint as it quits. Explicit Quit through IPC, MPRIS or tray closes
the presentation and quits the owner. MPRIS Raise and tray Open call the
owner's activate sink to start or focus a presentation.

## IPC and queue protocol

JSON Lines protocol 1 supports the handshake `ready` with a snapshot and
replies `{id, ok, result|error}`. Snapshots are also available via
`snapshot` and `changed` events. State changes coalesce over a 30 ms
window. Playback position anchors refresh every five seconds while
playing. The queue window is fetched separately from the snapshot. Other
notifications include `artworkReady` and `activateRequested`. The
owner socket and the stdio harness carry the same protocol-1 frames;
the QML facade consumes them through the socket client bridge. Internal
`presentationStart`, `presentationOpen`, `presentationFocus`,
`presentationHide`, `presentationShutdown`, `presentationState` and
`presentationSnapshot` frames are private to the owner and presentation
and never reach QML as protocol messages.

Socket and stdio transport use the same line framing and high-water
policy. Async work is capped at 64 requests per client and 128 globally.
Request identity includes the client, the typed correlation id and an
internal ticket. `replaceKey` supersession is confined to the originating
client. Disconnect, supersession and explicit cancellation detach
outstanding subscribers, and late results must match the current ticket.

Transport commands include `play`, `pause`, `togglePlay`, `stop`, `next`,
`previous`, `seek`, `setVolume`, `setMuted`, `setShuffle` and `setRepeat`.
The app has no software volume: the PipeWire stream outputs unity-gain PCM,
and the in-app slider mirrors and writes the live PipeWire stream node's
`channelVolumes` and `mute` through the graph props. PipeWire/WirePlumber
remain the volume owner; nothing is persisted in the app.
Queue actions include `playTracks`, `playQueueEntry`, `queueAppend`,
`queuePlayNext`, `queueRemove`, `queueMove`, `queueClear` and
`queueWindow`. Queue entries have stable positive JSON-safe identities
independent of provider track ids, so duplicates remain distinct. Shuffle
keeps a playback order and history. Repeat-one applies at automatic EOS.
Removing the current entry promotes its successor without autoplay.
The queue admits at most 5,000 entries and 3,072 compact JSON bytes per
track, with field and duration limits. `queueWindow` returns the revision,
total length and a bounded slice. The QML projection retains at most
500 search items, 2,000 detail items and 1,000 queue entries.

With Endless playback enabled, finishing the last track with repeat off
starts a YouTube Music radio request seeded by that track. Recommendations
append in provider order, and subsequent batches use the radio's
continuation token when available. Playback and queue revisions discard
stale replies. At the queue limit, radio entries replace the oldest
entries while retaining the current track.

Detail Play All uses `playCollection` with the collection kind and
`browseId`. The backend follows pagination and replaces the queue only
after successful collection, preserving duplicate tracks. The operation has
a 45-second deadline, 128-page bound, repeat-token detection and the usual
queue budgets. A failed or interrupted load leaves the current queue intact.
A row without a provider media id can be displayed but cannot enter the
playback queue.

`browse`, `artwork`, `settingsGet`, `settingsSet`, `cacheClear`,
`forceFetch`, `diagnostics`, `ping` and `shutdown` complete the control surface.
`playUrl` is a direct local/HTTP diagnostic seam. The frontend does not
decode remote artwork or hold the playback source URL.

- **Backend command dispatch:** `Service::handle` in `src/service.cpp`
  owns request-id validation, the pending ledger key and shutdown gate,
  `browse`/`resolveUri`, the collection-cancellation gate and final
  dispatch to private `Service` command-handler methods. Each handler
  returns `std::optional<Reply>` (`std::nullopt` = not handled, empty
  `Reply` = ticketed pending registered, otherwise the immediate
  reply) and lives in a cohesive translation unit sharing
  `src/service_internal.h` helpers and the same authoritative state:
  `service_transport.cpp` (transport + playback retries),
  `service_downloads.cpp` (downloads, offline library, local lyrics
  state), `service_library.cpp` (account, MusicBrainz disc layout,
  likes, account mutations), `service_reads.cpp` (on-demand lyrics,
  suggestions, collection walks, artwork) and `service_settings.cpp`
  (settings, maintenance, `cancelRead`). No new state store is
  introduced; every handler is a member of `Service` and uses the
  single `_pending` ticket/replace-key ledger.


### Frontend-facing contract

- **Connection**: the shipped presentation connects to the owner's
  `$VIBRANIUM_RUNTIME/yt-music.sock`; the test-only stdio harness retains
  protocol 1 for tests and probes. On connect the owner sends the
  private start frame and then `{event:"ready", protocol:1, pid,
  commands, snapshot}`. Send `clientAttached` to mark the facade as
  attached; `clientDetached` on window close/hide. The owner-mode service
  holds while a presentation is attached, playing, paused or resumable
  (queue non-empty), pending work, transfers or an active tray exist,
  and otherwise exits through its idle timer after writing the queue
  checkpoint; explicit `shutdown`, MPRIS Quit or tray Quit closes the
  presentation and quits the owner immediately.
- **Snapshot** (in `ready`, `snapshot` replies and `changed` events;
  `changed` is Latest-coalesced at 30 ms, position anchors republish
  every 5 s while playing): `state`, `wantPlay`, `track`
  (`{id,title,artist,album,artistId,albumId,durationSec,artworkUrl,kind}`
  plus validated local `artworkPath` when cached), `entryId`,
  `positionSec`, `durationSec`, `volume` (live PipeWire stream mirror,
  0..1), `muted`, `shuffle`, `repeat`
  (`off|all|one`), `queueRevision`, `queueLength`, `generation`,
  `seekable`, `bufferedMs`, `underruns`, `audioBackend`, `outputState`
  (`ok|unavailable|diagnostic-null`), `outputUnavailable` (only when
  PipeWire was requested but is unavailable), `error`/`errorCode`/
  `errorScope`/`errorRetryable` when present (see "Provider errors"),
  plus service fields `lifecycle`, `providerMode`, `authenticated`
  (true only after a signed-in session is probe-verified), `account`
  (`{state, authenticated, persistence, reason, renewal,
  sessionRefreshes, lastRefreshAgoSec, signedInForSec}`; state is
  `signedOut|verifying|signedIn|invalid`, persistence is `session`
  or `secret-service`, `reason` is `""` normally or one of
  `signed-out|verification-unknown|verification-failed|
  verification-timeout`, and no credential or account hash is ever
  published) and `capabilities` (see "Provider capabilities").
  Frontend interpolates position
  only while `state=="playing"` from the last anchor. A queue
  entry's `durationSec` is backfilled from the opened stream and
  persisted with the queue, so a restored session shows the real
  duration even when the entry was enqueued from a duration-less
  surface (tile, artist-page row).
- **Events**: `changed{snapshot}`, `artworkReady{key,url,size,path}`
  (size is the quantized tier), `activateRequested`.
- **Transport**: `play pause togglePlay stop next previous
  seek{positionSec} setVolume{volume} setMuted{muted}
  setShuffle{enabled} setRepeat{mode}` — seek rejects `not-seekable` when the source cannot
  seek. `playUrl{url,title,artist,durationSec}` is a diagnostic seam
  (http/https anywhere; `file://` only under the fixture media dir or
  with `VB_YT_MUSIC_ALLOW_LOCAL_FILES=1`).
- **Queue**: `playTracks{tracks,startIndex}`, `playQueueEntry{entryId}`,
  `queueAppend{track}`, `queuePlayNext{track}`, `queueRemove{entryId}`,
  `queueMove{entryId,toIndex}`, `queueClear`, `queueWindow{offset,limit}`
  → `{entries:[{entryId,track}], revision, length, offset,
  currentEntryId}`. Entry ids may be sent as numbers or numeric
  strings. `queueRevision` in snapshots is the freshness edge; fetch
  windows by `_queueOffset` semantics (offset = items already fetched,
  not resident count). `playCollection{kind,browseId}` (album, artist,
  playlist, podcast) pages the backend through continuations (45 s
  deadline, 128 pages) and replaces the queue only on complete
  success — superseded by any transport mutation; failures leave the
  current queue intact. Radio playback uses the initial mix page.
  A successful replacement records a playback origin `{kind,id}`
  for its queue entries. Pages with preloaded tracks can supply
  `playOrigin` to `playTracks`. Tagged replacements return
  `queueRevision`, and active snapshots carry `playOrigin` while a
  matching entry is playing, preparing, or paused.
- **Album discs**: `albumDiscs{browseId,title,artist,trackCount}` →
  `{browseId, discs:[n,...], source:"musicbrainz"}`. YouTube Music has no
  disc numbers: an album is one shelf numbered 1..N, checked live. The
  layout comes from MusicBrainz release search (`album_discs.{h,cpp}`).
  A release counts only when its normalized title and artist match and
  its media add up to exactly `trackCount`. Editions vote with their
  split; the winner needs at least two discs, at least two votes, and
  twice the votes of any rival multi-disc split; a sole matching release
  also counts (digital-only albums). Otherwise `discs` is empty. A failed
  lookup (MusicBrainz 503, network) is retried once and then replies with
  `transient:true`, which clients must not record as "no discs". Requests leave at least 1.1 s apart (MusicBrainz policy).
  Results are cached in SQLite for 30 days, "none" for 7; transport
  failures are not cached. The frontend annotates album tracks with
  `discNumber` and a per-disc `trackNumber`, so rows, the queue and
  download tags (`disc`) agree, and shows "Disc N" headings in album
  order.
- **Browse**: `browse{kind,id|browseId,query,continuation,replaceKey}`
  → page `{kind,title,sections:[{title,items}],continuation,source}`
  where items are domain objects (`kind` ∈ track/album/artist/
  playlist), optionally `explicit:true` (provider badge) and
  `playable:false` (no identity or provider-greyed: listable only,
  never queued by `playCollection`) plus `unavailableReason` for
  tooltips (`"No playable media for this entry"` or `"Unavailable"`).
  Sections keep provider shelf
  titles; `title` is the page header title (search: the query; empty
  when a page has no header). Same-client `replaceKey` supersedes (older reply settles
  `superseded`); results are generation/ticket-fenced. Continuation
  tokens are scoped to their originating kind/id/query — replay only
  with the same tuple. Cached pages may arrive with
  `source:"cache"`; there is no `browseUpdated` push — revalidate by re-browsing.

  Kinds and arguments (`BrowseRequest`, provider.h):

  | kind | id (`browseId`) | notes |
  |---|---|---|
  | `home` | — | optional `params`: a mood chip's `info.chips[].params` (or `deselectParams` to leave it). "Podcasts" is one of these chips: it is YouTube's podcast landing (`FEmusic_non_music_audio` answers 404 since 2026) |
  | `search` | — | `query`, `searchType` one of `all`, `songs` (default), `videos`, `artists`, `albums`, `playlists`, `podcasts`, `episodes` |
  | `artist` / `album` / `playlist` | UC… / MPRE… / VL… | |
  | `page` | `FEmusic_*` (explore, charts, new releases, moods & genres, categories), `MPAD*` (artist "see all" lists), `VL…`, or `UC…` **with** params | `params`: opaque, replayed verbatim (see Explore ids below) |
  | `radio` | a video id, an `RD…` seed (`item.radioId` / `info.radioId`), or with shuffle `params` any playlist id (`shuffleId`) | the `next` endpoint; infinite continuations. `params`: empty ("Start mix") or the item's `shuffleParams` ("Shuffle play"); anything else is `invalid-argument` |
  | `podcast` | `MPSP…` | a show: `info {author, authorId?, description, artworkUrl, libraryTarget, inLibrary?}`; sections hold its episodes; continues with more episodes; `playCollection`/`downloadCollection` accept it |
  | `episode` | `MPED…` (`item.episodeId`) | `info {track (the playable episode), podcast, podcastId, description (full notes), date, views, progress (0–100), savedForLater}`; no sections |
  | `credits` | `MPTC…` (`item.creditsId`) | song credits: `title`, `info {track, credits:[{title, names:[string]}]}`; no sections |
  | `playlistSuggestions` | `VL…` of an **owned** playlist | the web client's "Suggestions" under a playlist (empty ones included): two requests (the playlist, then its section-list continuation). Songs only; never cached. The reply's `continuation` is a **refresh** token: browse with it for a new batch. `info.playlistId` is the bare id `addSuggestion` targets. Verified signed-in only |
  | `track` | a video id | song page: `next` (the song and its tab ids) then a browse of its Related tab (similar songs, other performances, recommended playlists, similar artists, more from the artist). `info = {track, relatedBrowseId?, lyricsBrowseId?, actions, shareUrl}`; with no Related tab, or when it fails, the song is returned with no sections |
  | `trackMetadata` | a video id | cached `next` lookup for the matching track. Explore uses it to fill missing album, year and duration after rendering the shelf |
  | `library` | — (`sub`) | `sub` is `liked`, `songs`, `playlists`, `albums`, `artists`, `subscriptions`, `podcasts`, `channels`, `episodes` or `newEpisodes`; verified signed-in only (see Account) |
  | `history` | — | verified signed-in only (see Account) |

  Explore surfaces (all `kind:"page"`, canonical ids from
  PROVIDER-RESEARCH.md): `FEmusic_explore` (landing; no params —
  a navigation-button grid of page tiles plus titled carousels;
  section titles come only from the response, so the untitled
  navigation grid carries an empty title and no heading is shown),
  `FEmusic_charts`, `FEmusic_new_releases` and
  `FEmusic_moods_and_genres` (landings; no params needed when
  browsed by canonical id), and
  `FEmusic_moods_and_genres_category` (**requires `params`** — the
  opaque value carried by the mood tile item, replayed verbatim;
  without it the category is meaningless). Page items carry `params`
  exactly when their tile carried them (e.g. the charts and mood
  tiles do; the new-releases tile does not) — always replay an
  item's `params` verbatim when following it, and shelf `more`
  targets (`{kind:"page", id, params?}`, e.g.
  `FEmusic_new_releases_albums` from the explore landing's
  "New albums & singles" carousel) the same way. Charts sections
  are titled shelves whose ranked track rows carry `rank`/`trend`
  extras. Continuations are scoped to the exact
  kind+id+`params` tuple: replay a page token only with the same
  tuple it was issued for. Section titles are never synthesized:
  an untitled section keeps an empty title (the frontend omits the
  heading), and a shelf whose header carries only a strapline uses
  that strapline text as its title.

  Page and item extras, all taken from the same single response:
  - Sections may carry `more {kind:"playlist"|"page", id, params?}`,
    the shelf's "see all" destination.
  - Page `info`:
    - artist: `{description, descriptionSource:"youtube", monthlyListeners
      (number), monthlyListenersText, subscribersText}`;
    - album/playlist: `{type, year, trackCount, durationText, views,
      likes, likesText, description, owner, ownerId, artist, artistId,
      artworkUrl, radioId, shuffleId, shuffleParams}`;
    - artist: also `radioId` (the artist mix, `RDEM…`) and
      `shuffleId`/`shuffleParams`;
    - home: `chips: [{title, params, selected, deselectParams?}]`;
    - podcast, episode, credits, playlistSuggestions: see the kinds
      table.
    Absent fields are omitted.
  - Items may carry `itemType` (song/video/album/single/ep/playlist/
    episode), `year`, `plays`/`playsText`, `videoType` (song = audio
    track, officialVideo, userVideo, episode, upload), `trackNumber`,
    `rank`/`trend` (charts) and `params` (page items).
  - Unfiltered search: the "Top result" card's own entity (artist,
    album, playlist or song) is the first item of its section, marked
    `topResult:true`; the songs after it are that entity's top songs.
    YouTube leaves the top result out of the typed shelves below it.
  - Item kinds include `podcast` (a show, `MPSP…`, with
    `libraryTarget`) and `radio` (a mix tile). Podcast **episodes are
    `kind:"track"`** (play, queue, download and like work unchanged)
    with `itemType`/`videoType` `episode`, `episodeId`, `podcastId`,
    `podcast`, `date`, `description` and `progress` (percent played,
    when non-zero).
  - Menu facts (from the item's own "⋮" menu, matched by icon):
    `notInterestedToken` + `notInterestedUndoToken`;
    `hideArtistToken` / `unhideArtistToken` with `artistHidden` and
    `hideArtistLabel` ("Hide artist recommendations" or "Hide channel
    recommendations"); `radioId` (Start mix); `shuffleId` +
    `shuffleParams` (Shuffle play); `creditsId`; `podcastId`.
  - These extras are **browse-only**; queue entries keep the compact
    Track shape.
  - **Artist credits (every Track, including queue entries and
    `snapshot.track`):** `artists: [{name, id?}]` in display order.
    - A "feat." track lists each artist with its own channel id. Render
      them as separate links that open `browse{kind:"artist", browseId:id}`.
    - An entry without an `id` is shown as plain text.
    - `artist` / `artistId` remain the full display string and the
      primary artist.
    - Album pages use a row's own byline credits when it has one;
      the header's credits are the fallback for rows with no artist
      of their own, and album `info.artists` carries the header's.
    - A linked artist run supplies one credit with its full name and id,
      except a comma-free linked label with a spaced ampersand
      ("Josh A & Iamjakehill" on surfaces that collapse co-artists into
      one link): it splits into credits, the first keeping the id and
      the rest resolving by name. Names with a comma ("Earth, Wind &
      Fire") stay one credit. Unlinked composite bylines split on
      separator tokens. QML renders each supplied credit as one label.
    - QML list delegates deliver nested lists as QML sequences
      (`V4Sequence`), where `Array.isArray` returns false. Credit
      consumers in QML (`ArtistLine`, `TrackRow`, `BrowseItemMenu`,
      `YtMusicController` payload/current-track handling) therefore
      check `typeof list.length === "number"` and index the list; using
      `Array.isArray` there hid credits and dropped them when queueing.
- **Account state contract.** `snapshot.account.state` is one of
  `signedOut|verifying|signedIn|invalid`, always with a
  secret-free `reason` (`""` normally). `verifying` is a bounded
  episode that always ends:
  - probe SignedIn → `signedIn` (reason cleared);
  - probe SignedOut → one renewal rescue, then a re-check; a
    second SignedOut (or a failed rescue) → `invalid` /
    `signed-out`;
  - probe Unknown (transport failure, HTTP error, or a response
    with no verdict): recorded as `verification-unknown` while
    still verifying, retried up to 3 probe launches in total
    (1 s apart), then `invalid` / `verification-failed`;
  - no verdict by the episode deadline (30 s from sign-in or
    keyring restore; `VB_YT_MUSIC_VERIFY_DEADLINE_MS` overrides,
    clamped 1–300 s) → `invalid` / `verification-timeout`. The
    deadline also covers a lost probe completion (provider
    replaced or cancelled mid-episode), so `verifying` can never
    hang. A periodic (3 h) re-check on an already `signedIn`
    session has no episode: Unknown there changes nothing.
  A RotateCookies renewal failure alone never changes the state:
  it is reported in `account.renewal` only. The probe decides
  validity; renewal failure ends the session only when the probe
  also says SignedOut (after the rescue). `invalid` retains the
  session in the manager (replaceable via `signIn`) but the
  provider drops it. `signIn{cookie}` (the user's pasted `Cookie`
  header from music.youtube.com) validates and stores it and
  replies immediately `{state:"verifying", persistence:"session"|"secret-service"}`;
  the async probe verdict republishes the snapshot when it lands.
  An invalid cookie replies `invalid-cookie` and nothing is stored
  or sent. `signOut{}` replies `{state:"signedOut"}`, erases the
  stored secret, clears the browse cache, and fails outstanding
  browse/artwork pendings as `superseded`. Snapshot `account` and
  `authenticated`, plus the `authenticatedBrowse`/`privateLibrary`/
  `historySync` capabilities, flip only after the probe verifies
  SignedIn. Library/history browse without a verified session
  replies `authentication-required` locally, with no request and
  no cached page served. Playback stays anonymous in every state.
  Library liked is browse-only (`playCollection`
  is unchanged). `setLiked{trackId, liked}` likes/unlikes one song
  (exactly one signed WEB_REMIX request, no retry past a denial)
  and replies `{trackId, liked}`; without a verified session it
  replies `authentication-required` with no request sent. The
  snapshot gains `liked` (bool) for the current track only when
  verified signed-in and the state is known (a completed liked-songs
  walk, a browse `likeStatus`, or a prior `setLiked`); it is absent
  otherwise. Browse items may gain `liked:true` by the same rule;
  `capabilities.libraryModification` is true only for InnerTube
  with a probe-verified session. Live account-write verification remains outstanding.
- **Suggest**: `suggest{query}` → `{queries:[string], items:[domain item],
  history?:[{query, feedbackToken}]}` (same-client supersession by
  default; per keystroke). `history` lists the signed-in user's past
  searches among `queries`; `suggestionRemove{feedbackToken}` deletes one.
- **Actions: what the UI may offer (`src/actions.{h,cpp}`)**.
  Action eligibility is determined by the backend.
  - **UI rule:** show a menu entry or button **iff** `item.actions`
    (or page `info.actions`) contains the id **and**
    `snapshot.actions[id].available` is true. An entry with
    `hidden:true` is never shown, not even as a "sign in to …" hint;
    that applies to providers without accounts.
  - **Structural actions** come with every browse item and page header
    and never depend on the session. They are computed when the reply
    is sent, from the item's own fields and its page:
    - an owned playlist adds `removeFromPlaylist`;
    - history adds `removeFromHistory`;
    - the download index switches `download` and `removeDownload`.
  - **Availability** is published in every snapshot as
    `{id: {available, reason?, hidden?}}`. Reasons:
    `sign-in-required`, `playback-unavailable`, `downloads-unavailable`.
    Signing out flips it at once, so account entries disappear without
    any re-browse.
  - **Toggle labels** come from item state: `likeStatus`, `inLibrary`,
    `downloaded`, `subscribed`.
  - Items and pages also carry `shareUrl`, a canonical
    music.youtube.com link.

  | id | applies to | command |
  |---|---|---|
  | `open` | album, playlist, artist, page items | `browse` |
  | `play` | tracks, albums, playlists, artists | `playTracks` / `playCollection` |
  | `playNext`, `addToQueue` | tracks | `queuePlayNext`, `queueAppend` |
  | `startRadio` | tracks (not episodes); albums, playlists, artists and mix tiles; album/playlist/artist headers | `browse{kind:radio, browseId: radioId or the track id}` then `playTracks`; album and artist items resolve `info.radioId` through one browse when the card has none |
  | `shuffle` | items and headers with `shuffleId` | `browse{kind:radio, browseId: shuffleId, params: shuffleParams}` then `playTracks` |
  | `notInterested` | items with `notInterestedToken` (home, explore, mood shelves) | `recommendationFeedback{feedbackToken: notInterestedToken}`; hide the item; offer Undo with `notInterestedUndoToken` |
  | `hideArtist` | items with hide/unhide tokens | `recommendationFeedback{feedbackToken: artistHidden ? unhideArtistToken : hideArtistToken}`; label from `hideArtistLabel` |
  | `viewCredits` | items with `creditsId` | `browse{kind:credits}` |
  | `openPodcast`, `openEpisode` | items with `podcastId` / `episodeId` | `browse{kind:podcast}` / `browse{kind:episode}` |
  | `saveEpisode` | episodes, episode header (state: `savedForLater`) | `episodeSave{videoId, saved}` |
  | `addSuggestion` | rows of `playlistSuggestions` | `playlistEdit{playlistId: info.playlistId, add:[id]}` |
  | `openArtist`, `openAlbum` | items with `artistId` / `albumId` | `browse` |
  | `like`, `dislike` | tracks | `like` |
  | `songLibrary` | tracks with library tokens | `songLibrarySave{feedbackToken: inLibrary ? libraryRemoveToken : libraryAddToken}` |
  | `saveToLibrary` | albums (header), other people's playlists, podcasts (= subscribe) | `librarySave{playlistId: libraryTarget}` |
  | `addToPlaylist` | tracks | `playlistEdit{add}` |
  | `removeFromPlaylist` | tracks on an owned playlist | `playlistEdit{remove:[{videoId,setVideoId}]}` |
  | `editPlaylist`, `deletePlaylist` | owned playlist header | `playlistEdit`, `playlistDelete` |
  | `createPlaylist` | library page header | `playlistCreate` |
  | `subscribe` | artist header | `subscribe{channelId}` |
  | `removeFromHistory` | history items | `historyRemove` |
  | `download`, `removeDownload` | playable tracks, albums, playlists | `download` / `downloadCollection`, `downloadRemove` |
  | `copyLink` | items with `shareUrl` | frontend clipboard |

- **Sidebar playlists**: `libraryPlaylists{}` → `{state, source, items}`
  replies immediately. The event `libraryPlaylists{state, source, items}`
  is pushed on every change.
  - **States:**
    - `signedOut`: empty list; hide the sidebar group;
    - `loading`;
    - `ready`;
    - `error`: only shown when nothing is cached.
  - **Sources:** `cache` (the last known list, on launch before
    verification, even offline), then `network` once the session is
    verified.
  - **Items** are full browse items (`id` VL…, `title`, `artworkUrl`,
    `actions`, `shareUrl`). The "New playlist" tile is excluded; it is
    `createPlaylist`.
  - **Artwork:** each item's artwork is pre-fetched at the 160 px tier,
    so `artwork{url, size ≤ 160}` is served from disk.
  - **Refresh triggers:** sign-in verification, any write touching
    `library:playlists`, and `forceFetch`.
- **Account writes**:
  - Available only when `capabilities.accountWrites` is true, which
    needs a probe-verified sign-in. Otherwise every write fails with
    `authentication-required` and sends nothing.
  - Each reply arrives after YouTube confirms the change.
  - On success the backend drops the changed pages from the browse
    cache and broadcasts `libraryChanged{command, scopes}`. Scopes are
    `library:liked|songs|playlists|albums|artists|podcasts|episodes`,
    `history`, `home`, `playlist:VL…` and `artist:UC…`; re-browse
    anything open in them.

  | Command | Arguments | Reply |
  |---|---|---|
  | `like` | `videoId`, `status`: `like`\|`dislike`\|`none` | `{}` |
  | `librarySave` | `playlistId` (album: `info.libraryTarget`), `saved` (bool) | `{}` |
  | `playlistCreate` | `title`, `description?`, `privacy?` (`private` default\|`unlisted`\|`public`), `videoIds?`, `sourcePlaylistId?` | `{playlistId, browseId}` |
  | `playlistEdit` | `playlistId`, any of `add:[videoId]`, `addPlaylist`, `remove:[{videoId, setVideoId}]`, `move:{setVideoId, beforeSetVideoId?}`, `title`, `description`, `privacy` | `{added:[{videoId, setVideoId}]}` |
  | `playlistDelete` | `playlistId` | `{}` |
  | `subscribe` | `channelId` (artist `info.channelId`), `subscribed` (bool), `browseId?` (artist page to refresh) | `{}` |
  | `historyRemove` | `feedbackTokens:[...]` (history items' `feedbackToken`) | `{processed}` |
  | `songLibrarySave` | `feedbackToken` (the item's `libraryAddToken` or `libraryRemoveToken`) | `{processed}` |
  | `recommendationFeedback` | `feedbackToken` (an item's `notInterestedToken`, `notInterestedUndoToken`, `hideArtistToken` or `unhideArtistToken`) | `{processed}`; scope `home` |
  | `episodeSave` | `videoId`, `saved` (bool) — "Episodes for later" (playlist `SE`) | `{added}`; scopes `playlist:VLSE`, `library:episodes` |
  | `suggestionRemove` | `feedbackToken` (a `suggest` reply's `history[].feedbackToken`) | `{processed}` |

  Rating: a confirmed `like{status}` (or `setLiked`) updates the known
  rating at once. Items gain `disliked:true` and the snapshot gains
  `disliked:true` for a known-disliked current track (absent otherwise);
  a rating written this session overrides any older cached page.
  Disliking the track that is playing skips to the next one, as the
  web client does.

  Library pages: `browse{kind:"library", sub}` with `sub` one of:
  - `liked`: liked songs;
  - `songs`: saved songs;
  - `playlists`;
  - `albums`;
  - `artists`: artists of saved songs;
  - `subscriptions`: subscribed artists;
  - `podcasts`: saved (subscribed) shows;
  - `channels`: followed podcast channels;
  - `episodes`: "Episodes for later";
  - `newEpisodes`: new episodes of subscribed shows (`VLRDPN`).
    Locally marked-as-played episodes (`playedEpisodes` setting) are
    filtered from this segment and from the open `VLRDPN` playlist
    detail page in the frontend only.
  `episodes` and `newEpisodes` reply with an empty page when YouTube
  answers with no page structure (an empty auto-generated list, e.g.
  no subscribed shows), never `provider-response-incompatible`.

  - Errors: `invalid-argument` (rejected locally, nothing sent),
    `authentication-required`, `rate-limited` (5 burst, then 1 per
    second; retryable), `provider-request-rejected`,
    `provider-unavailable`.
  - Retries: `playlistCreate` and reorder (`move`) are never retried;
    the others are idempotent and may be retried once by the HTTP layer
    on 429/5xx.
  - Read-side fields the writes target, present in anonymous and signed
    responses:
    - items: `likeStatus` (`like`|`dislike`|`indifferent`), and
      `setVideoId` on playlist rows;
    - history items: `feedbackToken`;
    - album and playlist `info`: `libraryTarget`, `inLibrary`, and
      `editable` plus `privacy` (owned playlists, signed in);
    - artist `info`: `channelId`, `subscribed`.
- **Lyrics**: `lyrics{title, artist, album, durationSec}` (on demand) →
  `{lyrics:{source:"lrclib"|"sidecar"|"none", synced, lines:[{t,x}], text}}`;
  `lyrics{}` with no title → an immediate
  `{trackId, status, lyrics?}` current-state reply (not a pending
  request); `lyricsSave{force?}` → `{path}` or a typed error
  (`not-ready|exists|io-error|no-path`). Event
  `lyricsChanged{trackId, status, lyrics?}` omits the lines unless
  `status` is `ready`. A current-track change drives the
  loading→ready/none automation in `LyricsManager` (local sidecar,
  then cache, then lrclib.net through `LyricsWorker` on its own
  thread; synced first, closest duration). Error
  `lyrics-unavailable` when the lyrics service cannot be reached.
  Setting `lyricsAuto` (bool, default true) turns automation off;
  on-demand reads are always served.
- **Downloads**: `download{tracks}` → `{queued, skipped:[{id, reason}]}`;
  `downloadCollection{kind, browseId}` enumerates like
  `playCollection` (same bounded walker) and replies the same way;
  `downloads{offset, limit}` →
  `{counts:{queued, active, done, failed}, active, queued, failed,
  done:{total, items}}`; `downloadCancel{trackId?}` (all when absent);
  `downloadRemove{trackId, deleteFile}` (error `not-found` when
  absent). Event `downloadsChanged{counts, changed:[{trackId, state,
  progress}]}` is coalesced over 250 ms. Downloaded files play
  offline: the playback resolver consults the download index before
  the provider, and browse items in the index gain
  `downloaded:true`. Settings: `downloadDir` (absolute path, default
  `<Music>/YouTube Music`, created on set), `downloadQuality`
  (`best|bandwidth-conscious`), `downloadLyrics` (bool, default true:
  fetch a sidecar beside each finished download), and
  `downloadConcurrency` (integer 1–4, default 2). Invalid values are
  rejected with `invalid-argument` and nothing is persisted.
- **Retry and confirmation**: `confirmContent{}` retries the current
  track with the user-confirmed content flags only when the snapshot
  error is `content-confirmation-required`; `retryPlayback{}` retries
  it when `errorRetryable` is true. `confirmSignedPlayback{}` is the
  manual signed fallback for an `age-restricted` error when
  `signedPlayback` is on, the session is probe-verified, the provider
  reports `authenticatedPlayback`, and the snapshot error is
  `age-restricted`. Otherwise each replies `not-applicable`. Foreground
  playback already retries an age-restricted track through the signed
  profile automatically when those conditions hold, so no error banner
  appears; enabling the setting on an existing age-restricted error
  triggers the same retry. A successful retry publishes through the
  normal `changed` snapshots.
- **Artwork**: `artwork{url,size}` → `{path,url,size}` where `path` is a
  validated local JPEG (tier-quantized edge; the reply's `size` echoes
  the *requested* edge, the filesystem tier is authoritative).
  `artworkReady` broadcasts carry the quantized size.
- **Settings**: `settingsGet` → `{providerMode, audioMode,
  trayEnabled, authenticated, account, capabilities, ...stored}`
  (`authenticated`/`account` are the verified account state from
  the snapshot); `settingsSet{key,value}`
  accepts `providerMode` (`fixture|innertube`), `audioMode`
  (`pipewire|null|null-fast`), `trayEnabled` (bool), `qualityPolicy`
  (`default|bandwidth-conscious`), `downloadDir` (absolute),
  `downloadQuality` (`best|bandwidth-conscious`), `downloadLyrics`
  (bool),   `downloadConcurrency` (1–4), `lyricsAuto` (bool),
  `trayHintShown` (bool, frontend-owned first-close hint),
  `playedEpisodes` (array of episode ids, frontend-owned local
  "Mark as played" state: trimmed, deduped, newest first, capped at
  500; the frontend hides them from the New episodes library segment
  and the `VLRDPN` detail page only),
  `signedPlayback` (bool, default off: standing approval for signed
  age-restricted foreground playback), and `discordPresence` (bool,
  default off), and
  `crossfadeSec` (number of seconds 0–12, stored to 0.1 s; 0 = off, the
  default; see "Crossfade").
  Invalid values fail with `invalid-argument` and persist nothing.
  `cacheClear` clears artwork + browse cache
  only (never queue/settings). `forceFetch` clears the browse cache and
  session rating overrides, refreshes the sidebar playlist list from the
  network, and broadcasts `libraryChanged{command:"forceFetch"}` with the
  library, history and home scopes so open views re-browse (the frontend
  binds it to Ctrl+Shift+R). `diagnostics` →
  `{lifecycle,uptimeSec,state,audioBackend,bufferedMs,underruns,
  httpActive,httpQueued,artworkDiskBytes,storeError,socketListening,
  socketClients,stdoutAttached,pendingIpc,capabilities,categories}`;
  the Service keeps `socketListening:false` and `socketClients:0`; the
  presentation socket is owned by the headless owner.
  `categories` holds per-subsystem states (`pipewire` mirrors
  `outputState`); `capabilities` is the same object the snapshot
  carries.
- **Errors** are `{code,message}`; notable codes: `busy` (pending
  caps), `superseded`, `cancelled`, `not-seekable`,
  `invalid-argument`, `collection-incomplete`, `invalid-cookie`,
  `authentication-required`, and the provider
  taxonomy below for browse and playback failures.
  Exactly-once settlement per request id per connection.

## Audio and playback state

The decoder selects one audio stream with libavformat and libavcodec and
uses libswresample as needed. Supported demux formats cover AAC, MP4/MOV,
Matroska/WebM, Ogg, MP3 and WAV. Protocol whitelists distinguish trusted
files and remote HTTP(S), including no HTTPS downgrade. FFmpeg operations
use interrupt callbacks and monotonic 10-second deadlines for opening,
seeking, I/O and first PCM. Superseding urgent commands interrupt the
active operation and replace its mailbox entry. Standard error output
from FFmpeg is suppressed and failure codes are propagated through the
coordinator. Packet/frame storage is reused within a decoder pump, output
conversion size is bounded, and decoded preroll is trimmed to the seek
target. Codec and resampler drain run to EOS.

Stall tolerance is buffered as *encoded* audio, not PCM (`readahead.h`).
For a network source the decoder opens the connection through
`ReadAhead`: a reader thread pulls bytes into on-demand 256 KiB anonymous
mmap blocks, and the demuxer reads them through a custom AVIOContext
(`AVFMT_FLAG_CUSTOM_IO`). The budget is 330 s at the stream's declared
bitrate, clamped to 1–12 MiB (`readAheadBudget`), so a typical song is
fully downloaded within seconds of starting. Consumed blocks are
unmapped behind a 256 KiB read-back window, so resident memory tracks
the bytes actually buffered. Seeks inside the buffer cost no network.
Seeks outside it reopen at the byte offset (http `offset`). Transient
read errors are retried in the background by reconnecting at the first
missing byte, with backoff capped at 8 s. HTTP 4xx and non-seekable
sources park the error, which reaches the decoder only after the
buffered audio has been played. Local files bypass the read-ahead.
The bytes come from Qt's network stack, not FFmpeg's (`mediahttp.h`): the
service installs its `QNetworkAccessManager`, and a bounded 256 KiB pipe
connects the main-thread `QNetworkReply` (HTTP/1.1, bounded read buffer,
no cookies, 10 s inactivity judged only while the reader wants data) to
the blocking reader. A stalled stream therefore exerts TCP backpressure.
FFmpeg's GnuTLS path would keep a second, p11-kit-parsed CA store (~6 MiB)
alive for the whole process. The track cache and downloads remux through
the same read-ahead. Without an installed manager (unit tests), http
falls back to FFmpeg avio.

Process memory policy: `M_ARENA_MAX=2` (17 threads with a low allocation
rate), `malloc_trim(0)` 4 s after playback settles, and libvips
configured with concurrency 1 and its operation cache disabled
(`vb::image::configure(1, 0)`), because every artwork job is a one-shot
thumbnail.
Compared with the earlier 6-minute PCM rings (~126 MiB per slot when
filled), this measured 158 → 33–37 MiB of anonymous RSS on a live
414 s track while holding more audio ahead.

Audio output uses 48 kHz stereo interleaved float32. Each decoder slot's
SPSC ring holds only 2 s of decoded PCM (96,000 frames, 750 KiB), with the
producer pausing above 1.5 s. It absorbs decoder scheduling jitter.
`bufferedMs` reports the ring plus the read-ahead converted at the
stream's bitrate.
The producer publishes writes with release ordering and the consumer
acquires them. The write index never rewinds. A producer flush acquires
an atomic gate before retiring the unread range, so it cannot overwrite
bytes a consumer is copying. The consumer tries the gate once and
returns immediately if a flush owns it. Graph process work stays bounded
by the requested frame count and mapped buffer capacity. It copies PCM
into the mapped buffer, applies gain, fills any underrun with silence,
and updates atomics without allocation, logging, blocking locks or Qt
event dispatch.

The coordinator owns user intent independently of transport phases
`idle`, `resolving`, `buffering`, `playing`, `paused`, `seeking`,
`ended` and `error`. New segments and seeks increment the playback
generation. Segment retirement cancels the old resolver, discards pending
graph audio and retires the decoder operation. The decoder's matching
PCM anchor allows the coordinator to resume output if playback is wanted.
Pause prevents drain progression and media-clock advancement. The
clock is an anchor plus genuinely consumed PCM frames, excluding inserted
silence. Its position represents submitted media frames. Device latency
can shift the physical audible position.

Decoder EOS marks drain pending. Once the ring is empty, the coordinator
requests native PipeWire drain and waits for the drained signal, with a
two-second bounded fallback. The drain deadline suspends when playback is
paused or output is lost. After completion the coordinator advances,
repeats or ends according to the current queue mode. Without crossfade,
track transitions are sequential.

### Crossfade

`crossfadeSec` (0 to 12, default 0 = off) overlaps the end of a track
with the start of the next one. With 0 nothing below runs and the
sequential path above is unchanged.

- **Two slots.** The coordinator owns two decoders, each with its own
  ring. The current track plays from one slot. About 6 s before its fade,
  the next queue entry is opened on the other slot from the prepared
  descriptor (no second resolution); it fills its ring and waits there.
- **Mixer** (`mixer.h`). The output reads through `PcmMixer`, never a ring
  directly. A fade is armed as a frame-exact plan on the output timeline
  (the consumed-frame counter the clock uses): before `start` only the
  outgoing ring is read; during `[start, start+length)` the outgoing and
  incoming PCM are mixed with equal-power curves (cos/sin); after it the
  mixer makes the incoming slot primary itself. The realtime side never
  locks, waits or allocates; control and realtime meet through atomics,
  and the natural finish and a cut agree through one compare-exchange.
  Gain is applied after mixing.
- **Plan.** The fade ends where the outgoing track ends: `start =
  end - length`, with `end` from the clock and the opened duration. The
  length is the setting, capped at 40% of either track. When the outgoing
  decoder reaches EOF the true end is known (its ring's backlog), and the
  start can only move earlier; if the outgoing PCM runs dry before the
  start, the fade begins there instead of stalling.
- **Promotion.** At the fade's first frame the incoming track becomes the
  current one: queue advance, its own generation, the clock anchored at
  that frame, source and recovery state. The outgoing track becomes the
  tail; its decoder is stopped once the mixer releases its ring. The
  snapshot's `crossfading` is true while a tail is audible.
- **Interruptions.** Every transport action (seek, next/previous, play
  another track, stop, a failure on the current track, turning crossfade
  off) resolves a fade first: a tail is cut and the current track
  continues alone; an incoming track that is not yet current is dropped,
  and the normal advance opens it later. A queue change that alters the
  next entry re-targets a planned fade. If the incoming track has not
  produced PCM by the time the outgoing decoder ends, the sequential path
  runs instead.
- **Diagnostics.** `diagnostics.crossfade` = `{seconds, crossfades,
  aborted, active, incoming}`.

**Transport fades (pause/resume, manual switches).** Independent of
the crossfade setting and hardcoded at 250 ms: pausing arms a
smoothstep gain ramp to silence in the mixer (frame-exact on the
consumed timeline, composed after any crossfade mix), the snapshot
reports `paused` immediately, and the decoder pause + output stop
land when the ramp completes; the position therefore advances by up
to the fade length after the pause press. Resuming arms the reverse
ramp from the current gain, so a play pressed mid-fade-out reverses
smoothly with no click. Manual track switches (`next`, `previous`
track branch, `playEntry`, `playTracks`, `playSource`) use the same
envelope sequentially, not overlapped: the queue target changes at
once, the current track fades out, then the retire+load runs and the
new track fades in at its first anchor; rapid switches in one burst
share the first fade deadline and the latest target wins, and a
pause pressed during the fade loads the new track paused. When
`previous` restarts the current track, the same envelope wraps a seek
to the start using the active source. With
nothing audible to fade (not ready, starved, no output) pause,
resume, and switches stay immediate. Timeline seeks, automatic advance
(end-of-track/crossfade), recovery, and failures never take the
switch fade (failures cancel any envelope back to full gain).

PipeWire state events notify the coordinator. While output is active a
250 ms progress watchdog detects a stalled stream with buffered audio
after three seconds. The owner tears down that stream and retries at a
two-second interval. An unavailable graph is reflected in the snapshot
and diagnostics. The clock stops while no PCM is consumed. `null` and
`null-fast` select diagnostic sinks explicitly.

## Provider and HTTP

The InnerTube provider is the default. The fixture catalog is opt-in
(`VB_YT_MUSIC_PROVIDER=fixture`, or the Settings provider selector, which
persists `providerMode`). Fixture tracks can resolve under
`VB_YT_MUSIC_FIXTURE_MEDIA_DIR` with validated local ids, or through
`VB_YT_MUSIC_FIXTURE_URL_PREFIX`; without either, fixture playback is
reported unsupported (`fixture-media-unconfigured`).

The InnerTube adapter (`provider.cpp`) sends `WEB_REMIX`
`browse` and `search` requests for home, songs search, artist, album and
public playlist pages. When a signed-in session is installed, those
metadata requests also carry the signed account headers built in
`account.cpp`; API keys are never sent, and playback requests
(`player`, the VISIONOS profile) never carry account headers.
Response parsing lives in the pure module `innertube.cpp`, which turns
one JSON object into a typed page and is unit-tested against
`fixtures/`:

- It dispatches on renderer keys, never on positions.
- It keeps shelf sections and the header title.
- It applies the field rules of [Provider research](PROVIDER-RESEARCH.md)
- It skips unknown renderers and unsupported destinations (user
  profiles). Podcasts (`MPSP…`), episodes (`musicMultiRowListItemRenderer`,
  `MPED…`) and song credits (`MPTC…`, a dialog action) are parsed.
- A body with no InnerTube page structure is an incompatible response.
  A page is capped at 1,000 items.

**Continuation ownership.** Each page kind continues only its own
context:
- home: the section list;
- search: the result shelf;
- album and playlist: the member shelf only, never the section-list
  token that leads to related playlists;
- podcast: the episode shelf;
- playlistSuggestions: the suggestions shelf's reload token (refresh);
- artist, episode, credits: none.

Tokens carry a scope prefix derived from the typed kind/id/query tuple
and are rejected locally (`invalid-continuation`) outside it.
Anonymous tokens are bound to the visitor they were issued to. The
visitor association is kept in memory (bounded) and replayed with the
matching continuation. `VB_YT_MUSIC_INNERTUBE_BASE` supports controlled
fixtures.

**Playback resolution** (unofficial, [Provider research](PROVIDER-RESEARCH.md)) is split into three
layers:
- `innertube_client.h` names the client profiles: the anonymous
  `VISIONOS` playback profile and, for signed age-restricted playback,
  `signedPlaybackProfile()` (`TVHTML5`, client id 7, origin
  `https://www.youtube.com`, session accepted). Metadata uses
  `WEB_REMIX`.
- `innertube_player.cpp` is pure: request body, playability verdict,
  delivery boundary, pre-roll window, expiry and format policy.
- `InnerTubeProvider` orchestrates, as documented at its declaration.
- `decipher.{h,cpp}` fetches the TV player JS, extracts the signature
  timestamp and runs a bundled pure-JS solver (`assets/decipher_solver.js`,
  from yt-dlp/ejs) in an external `deno` or `node` process to decipher
  `s` and `n`.

The sequence:
1. A visitor id: captured from metadata responses or bootstrapped once
   via `visitor_id`, kept in memory only.
2. One `player` request at Critical priority.
3. The parse.
4. An optional server-enforced pre-roll wait, cancellable.
5. A `SourceDesc`: the plain googlevideo URL, the profile `User-Agent`
   header, codec facts, and an expiry of `expiresInSeconds` minus 60 s.

An `age-restricted` denial stays final unless the user enables the
`signedPlayback` setting. That setting is standing approval: with a
probe-verified session, foreground playback retries automatically
through the signed TV profile (the `confirmSignedPlayback` IPC and
banner button remain the manual fallback when automatic retry did not
run, e.g. after enabling the setting on an existing error). The
provider makes one signed player request, deciphers only the selected
audio format, and revalidates the URL through the delivery policy.
Without a usable player JS or solver runtime it fails closed with
`provider-integration-unsupported`. Track ids seen as age-restricted
are cached in memory, so a repeat play with signed playback eligible
skips the anonymous attempt. A signed refusal is final. Downloads,
cache prefetch and preparation stay anonymous.

The automatic format policy prefers Opus/WebM at 48 kHz, then AAC-LC.
Language outranks the codec/bitrate policies: on multi-language-audio
videos every itag exists once per auto-dubbed language (the dubs
often at higher bitrates than the original — e.g. Mindscape
episodes), so the original-language track (`audioTrack` displayName
containing "original", else the `audioIsDefault` track) is selected
first, descriptive-audio tracks last; untagged single-soundtrack
responses keep the previous selection. The chosen language code
appears in `diagnostics.provider.lastFormat` when tagged.
The `qualityPolicy` setting (`default` | `bandwidth-conscious`)
is persisted. Bandwidth-conscious prefers Opus itag 249, then 250, then
the lowest-bitrate Opus, then AAC. A change applies from the next
resolution without interrupting playback. `qualitySelection` is true
only for InnerTube.

Search is songs-only by default. Supported `searchType` values are
`all`, `songs`, `videos`, `artists`, `albums`, `playlists`,
`podcasts` and `episodes` (anything else falls back to `songs`). `browse{kind:"search",
searchType:"all"}` omits the filter and returns typed shelves
(songs, artists, albums, playlists); the filtered types send their
filter `params` (`innertube_client.h`: songs is the live-verified
constant; videos/albums/artists/playlists are composed exactly as
ytmusicapi's `get_search_params` — see the provenance comment there).
`podcasts` and `episodes` use the same ytmusicapi composition
(live-verified 2026-12-14). Profiles stay unsupported. The search type is part of both the
continuation scope and the cache key.
The decoder stays provider-agnostic. Resolution tokens are cancelled
through `Provider::cancelResolution`, and secret-free counters appear in
`diagnostics.provider`.

### Provider capabilities

`ProviderCapabilities` (`domain.h`) is published in every snapshot, in
`settingsGet` and in `diagnostics`. It changes only with the provider
or the account session, and those transitions publish a snapshot.
The fields describe implemented capabilities; verification coverage varies by feature:

| Field | fixture | innertube |
|---|---|---|
| `providerMode` | `fixture` | `innertube` |
| `account` | `anonymous` | `anonymous`, or `signed-in` while a session snapshot is installed (verified or not; never the account hash) |
| `authenticated` (verified session) | false | false until the probe verifies SignedIn, then true |
| `anonymousBrowse`, `anonymousSearch`, `browse`, `search` | true | true (live-verified) |
| `home`, `artist`, `album`, `playlist`, `publicCollections` | true | true (live-verified) |
| `anonymousPlayback`, `playback` | true only with fixture media | true in every account state (unofficial; live-verified) |
| `playbackReason` (when playback is false) | `fixture-media-unconfigured` | — |
| `seeking`, `backgroundPlayback` (only when playback) | true | true |
| `qualitySelection` | false | true when playback |
| `authenticatedBrowse`, `privateLibrary`/`library`, `historySync` | false | false until verified, then true |
| `signInAvailable`, `authenticatedPlayback`, `libraryModification` | false | `signInAvailable` true (signIn IPC + Settings UI); `libraryModification` true only with a probe-verified session; `authenticatedPlayback` true only with a probe-verified session and the `signedPlayback` setting (default off) |

Capabilities are provider-wide. A restriction on one track is a
track-scoped error, never a capability change. The frontend gates every
playback-starting intent (play, Play All, row activation, queue-entry
play, next/previous) on `capabilities.playback`. It explains a denial
locally and sends nothing. Queue editing stays available, because
stable identities remain valid.

### Provider errors

`ProviderError {code, message, scope, retryable}` (`domain.h`) defines the typed provider error contract. Browse failures reply with `code`/`message`; playback
failures publish `errorCode`, `error`, `errorScope` and `errorRetryable`
in the snapshot. Messages are human-readable and never carry URLs,
tokens or response bodies. Only categories the evidence supports are
produced:

| Code | Scope | Retryable | Evidence |
|---|---|---|---|
| `network-unavailable` | request | yes | transport failure other than DNS/TLS |
| `dns-failure` | request | yes | `HostNotFoundError` |
| `tls-failure` | request | no | `SslHandshakeFailedError` (certificate validation is never disabled) |
| `timeout` | request | yes | scheduler deadline or transport timeout |
| `rate-limited` | request | yes | HTTP 429 (the scheduler already retried once, honoring `Retry-After`) |
| `provider-unavailable` | request | yes | HTTP 5xx |
| `provider-access-denied` | request | no | HTTP 401/403: respected, never worked around |
| `content-unavailable` | request / track | no | HTTP 404/410; fixture track without media |
| `provider-request-rejected` | request | no | other HTTP 4xx (interface drift) |
| `provider-response-incompatible` | request | no | non-JSON, non-page body or unexpected redirect |
| `response-too-large` | request | no | size limit or more than 1,000 items |
| `busy` | request | yes | scheduler admission full |
| `invalid-continuation` | request | no | token outside its kind/id/query scope |
| `playback-unsupported` | provider | no | the provider has no playback path (fixture without media) |
| `age-restricted` / `authentication-required` | track | no | `AGE_CHECK_REQUIRED` / `AGE_VERIFICATION_REQUIRED`; `LOGIN_REQUIRED` with `desktopLegacyAgeGateReason` present or reason naming age/"inappropriate" (otherwise `authentication-required`); bot wording inside `LOGIN_REQUIRED` stays `provider-verification-required`; with `signedPlayback` on and a verified session, foreground playback retries once through the signed profile (automatic, or `confirmSignedPlayback` as manual fallback) |
| `authentication-required` | request | no | library/history browse without a probe-verified session; gated locally, no request is made (IPC envelope carries code/message only) |
| `provider-verification-required` | provider | no | `LOGIN_REQUIRED` naming a bot check: never solved or evaded |
| `region-restricted` | track | no | `UNPLAYABLE` whose reason names the country |
| `content-confirmation-required` | track | no | `CONTENT_CHECK_REQUIRED`; retried once with the content flags only on explicit user confirmation (`confirmContent`), never by default |
| `provider-integration-unsupported` | track | no | only DRM formats offered, or an age-restricted signed retry whose player JS, signature timestamp or solver could not be evaluated (fail closed) |
| `unsupported-media-representation` | track | no | no decodable audio format; live streams |
| `source-expired` | track | yes | a descriptor reached its expiry before opening |
| `resolve-failed` | track | no | a resolver that failed without a typed reason |

Subscription and authentication-expiry categories are not emitted. No
supported interface reports them, and an unexplained HTTP error is never
relabelled as one. Region and age come only from YouTube's own
playability status.

### Playback-source lifecycle

`play*` sets the queue position and calls `loadCurrent`, which
increments the playback generation, retires the old segment (cancelling
its resolver) and enters `resolving`. The provider resolves the stable
track identity. A completion whose generation is no longer current is
dropped, whether it succeeded or failed. Selecting another track and
stopping during resolution are unit-tested. Pausing during resolution
opens the source paused (unit-tested). A provider switch goes through
`stop()`.

A successful `SourceDesc` (URL, optional headers, seekability,
duration) is opened by the provider-agnostic decoder. It is never
persisted or sent over IPC; restored queues hold stable identities only.

A failed resolution sets `error` and clears `wantPlay`. The queue does
**not** auto-advance, so a queue whose every entry is unavailable
cannot loop or storm, under any repeat mode. Next/previous are explicit
user actions.

InnerTube sources expire after the `expiresInSeconds` the player
response declares (21540 s observed). The coordinator refuses to open
an expired descriptor (`source-expired`).

**Source recovery.** The decoder reports failures as a
structured `FailKind`, with the exact HTTP status taken only from
FFmpeg's `AVERROR_HTTP_*` codes. The coordinator keeps the descriptor
that is feeding the decoder and decides as follows:
- **Expiration:** established only by that descriptor's own monotonic
  deadline; an HTTP 403 or 410 alone never counts. The response is one
  **renewal**: re-resolve the same queue entry and open the new source
  at the playback position (`SourceDesc.startPositionSec`).
- **Explicit denial** (401/403/404/400/other 4xx) on an unexpired
  descriptor is the terminal error `source-access-denied` (track scope),
  with one bounded exception: a denial *before the
  first decoded byte* (open failure at position 0, no recovery used
  yet for this segment) re-resolves exactly once after a 1.5 s delay,
  same client profile, generation-fenced; a pause during the delay
  keeps `wantPlay=false`, skip/stop cancels it. Mid-stream denials
  and second refusals stay final. Downloads follow the same rule on
  an at-open denial (0 bytes transferred), sharing their single
  retry budget across causes. Both count in
  `diagnostics.media.openRetries` (playback) / job attempts
  (downloads).
- **Transport interruption** (premature end, connection loss, 5xx,
  429) on an unexpired descriptor causes one **reopen** of the same URL
  at the position. Exhaustion ends in `transport-interrupted`.

Bounds and fencing:
- Each episode allows one recovery; the budget resets after a successful
  anchor.
- Each segment (track load) allows at most three recoveries, so a
  server that keeps cutting the stream cannot cause a reconnect storm.
  The at-open retry spends from the same segment accounting and
  its flag resets when the segment retires.
- Recovery preserves the generation, queue entry, intent (a pause stays
  paused) and position. Every completion is fenced by the generation,
  so a stale renewal can never bring back a replaced track.
- Driver evidence: `source-recovery` injects real cuts at file offsets.
  Fixture URLs carry the resolution number `?r=N`, which distinguishes
  a renewal from a reopen.

**Next-track preparation.** About 30 s before the current
track's end, a one-shot timer armed from the segment anchor (no
polling) resolves the descriptor of `Queue::peekAdvance()`:
- It respects shuffle, repeat and the queue revision.
- It prepares descriptors only: no decoder initialization and no PCM.
- It holds one entry. Preparation is cancelled on any queue mutation,
  stop or replacement.
- A descriptor within 30 s of expiry is dropped.
- At advance, a still-valid preparation for the exact entry is consumed,
  so no second resolution happens; otherwise the normal resolution runs.
- Preparation failures are silent; the real advance reports errors.

### Cache freshness

A fresh browse-cache page (under one hour old) is served without
revalidation. A stale page triggers a foreground provider read and is
returned only if that read fails. Nothing refreshes in the background,
so a visible page can never be silently replaced underneath the
frontend, and a `browseUpdated` push is not needed. Cache keys include
the provider mode and the account namespace (the session account
hash, or `anon` signed out), so a private page is never served to
another identity.

### Provider capability and authorization status

Account sign-in is implemented as pasted-cookie sessions;
the session probe response was verified on
2026-12-15 (HTTP 200, `logged_in: "1"`, emptyState shelf).

- **Intake:** IPC `signIn{cookie}` accepts the user's own `Cookie`
  header from music.youtube.com (browser profiles are never read).
  Validation (`account.cpp`): at most 16 KiB, no CR/LF, and a
  non-empty `SAPISID` or `__Secure-3PAPISID` value. Invalid input
  replies `invalid-cookie`; nothing is stored or sent.
- **Storage:** the freedesktop Secret Service over QtDBus
  (`secretstore.cpp`, plain session, no new dependency), or
  session-only when no keyring is available (reported as
  `account.persistence:"session"`). The cookie is never echoed,
  logged, or written to settings, SQLite, diagnostics or fixtures;
  the truncated account hash is the only correlation id (internal
  cache/dedupe namespaces, never published).
- **Signing boundary:** the signed-header literals live only in
  `account.cpp::signingHeaders`, verified by the static suite over
  the playback-path files. `provider.cpp` applies the returned
  pairs generically, gated to profiles that accept the signed
  session, and the scheduler dedupe key includes the account
  namespace. Normal playback, downloads, cache prefetch, preparation
  and radio (`player`, VISIONOS) stay anonymous automatically, so
  playback does not depend on account authentication. Only signed
  age-restricted foreground playback (automatic when the setting is on,
  or `confirmSignedPlayback` as the manual fallback) sends the session
  to the TV playback profile. Like writes
  (`setLiked`) use the same signed WEB_REMIX path only — never the
  player profile, never anonymous — as a single attempt with
  retries disabled; the request body carries only the video id and
  the WEB_REMIX context.
- **Verification:** one signed `browse VLLM` probe at sign-in and
  once per start, classified by `classifySessionProbe` (liked-shelf
  rows = SignedIn; explicit logged-out signals = SignedOut; the
  response's own `logged_in: "1"` flag = SignedIn even when the
  shelf renders empty — the live shape of 2026-12-15, an
  `emptyState` shelf with no `contents` array; a bare "Sign in"
  label or any transport failure = Unknown). Verdicts are
  fenced by the session generation in the service. Unknown during
  the verifying episode is retried boundedly (3 launches, 1 s
  apart) inside a 30 s episode deadline, then ends as
  `invalid`/`verification-failed` (deadline: `verification-timeout`);
  Unknown on a periodic re-check keeps the signed-in session. See
  the account state contract in "Frontend-facing contract".
- **Design constraints:** (1) sign-out and invalid clear
  the *whole* browse cache with an epoch fence, because cache keys
  are SHA-256 hashes with no namespace column to delete by; (2) an
  invalid verdict retains the session in `AccountManager` (so the
  user can replace it) but the provider drops it, so capabilities
  and metadata requests are anonymous again; (3) only the base
  signing label is sent, with the 3P cookie value as the signing
  input when no 1P value exists (the 1P/3P label variants are
  unwrapped); (4) library liked is browse-only
  (`playCollection` unchanged).
- **Why cookies, not OAuth:** The documented integration does not use OAuth and no scope grants media access; session credentials are supplied explicitly by the user, and playback never depends on it.

A single `QNetworkAccessManager` reuses connections and negotiates
HTTP/2 where available. Priorities are critical, user, visible, artwork
and speculative. Six operations can be active, with at most four
background and five noncritical operations. At most 64 operations wait
including delayed retries, with eight waiting positions reserved from
background work. Request bodies across waiting and active operations
total at most 4 MiB, and each deduplicated operation allows 32
subscribers. Subscriber cancellation preserves work needed by other
subscribers and releases an operation after its final subscriber leaves.

A 15-second monotonic deadline covers admission through completion,
including queue time and retry. A separate six-second inactivity timeout
frees stalled transports. The scheduler retries eligible idempotent
transport failures, 429 and 5xx at most once, honoring a bounded
Retry-After delay. Requests have at most five redirects, with same-origin
provider redirects and safe-scheme artwork redirects. Response bytes
are read incrementally with 64 KiB reply buffers and an assembled limit
of 4 MiB for provider requests and 2 MiB for artwork.

### Threads and efficiency

- **Main thread:** IPC, the playback coordinator and request
  orchestration. Blocking I/O and CPU-intensive work run outside this thread.
- **InnerTube parsing:** response JSON decoding and renderer walking run
  on the provider's `_parsePool` (2 threads). Only visitor bookkeeping
  and the completion are posted back. The provider destructor drains
  the pool before destruction, so a worker can never post to a dead
  object.
- **Decoder, PipeWire, SQLite, artwork:** each on its own thread, as
  described above.
- **Lyrics:** `LyricsManager` (main thread) owns `LyricsWorker` on a
  dedicated `QThread` with its own network manager, so lyric latency
  never occupies InnerTube scheduler slots, plus a small pool for
  sidecar reads and saves. Completions are posted back and fenced by
  the current-track generation.
- **Downloads:** `DownloadManager` (main thread) owns job state and
  the on-disk index. `remuxToFile` (remux.cpp) is a blocking FFmpeg
  stream-copy run on its thread pool (1–4 workers): it writes `.part`
  files and verifies the duration by reading the file back, and only
  posted completions update job state.

### Embedded download metadata

**Before** resolving the media for each download, the manager gathers
the front cover (from the artwork cache, 1,200 px tier) and the lyrics
(from the lyrics manager), in parallel and bounded at 10 s. Then it
resolves the audio link and writes the file once, complete. Retries
reuse what was gathered.

`remuxToFile` (stream copy, no re-encode) embeds:
- title, artist, album, album artist (the primary credit);
- year and track number (Track `year` / `trackNumber`, carried from
  browse items);
- the YouTube link as a comment;
- lyrics: a `lyrics` tag (MP4 ©lyr / Vorbis comment) holding LRC text
  when synced, plain text otherwise;
- the cover: MP4 gets an attached-picture stream (`covr`); Ogg/Opus
  gets `METADATA_BLOCK_PICTURE`.

Lyrics placement:
- `downloadLyrics` (default true) gathers and embeds lyrics;
- `lyricsSidecar` (default **false**) also writes `Song.lrc` / `.txt`
  next to the file.

Reading back: the lyrics manager uses a sidecar first, then the
embedded tag, then lrclib. The local library flags `lyrics` for either.

### Settings store, offline library, artwork, renewal, quit

- **Settings live in `$VIBRANIUM_STATE/shell.jsonc`, section `ytMusic`**
  (the shell's shared state file; the real file is `.jsonc`).
  - `ShellSettings` (`src/shell_settings.*`) owns that section. Writes
    are atomic, re-read the file and preserve every other section.
  - A watcher applies outside edits live (the UI may write the section
    through `ShellState`) and broadcasts `settingsChanged`.
  - Each write is re-checked after 1.5 s; a stale-copy clobber by the
    shell is rewritten.
  - The old SQLite settings are migrated once and no longer written.
  - No secrets in this file: the sign-in stays in the keyring.
  - `VB_YT_MUSIC_SETTINGS_FILE` overrides the path (tests).
- **Offline library** (`LocalLibrary`, `src/local_library.*`):
  - **Indexing:** every audio file under the download folder, app
    downloads joined with their YouTube metadata. Tags are read by
    FFmpeg on a worker and cached in `<stateDir>/local-library.json`.
  - **`localLibrary{view, target?, path?, query?, offset?, limit?}`**
    returns pages in the browse page shape:
    - views: `tracks`, `albums`, `artists`, `album`, `artist`,
      `folder`, `search`;
    - `target` is a `local-album:` or `local-artist:` id. It is not
      `id`, which is the envelope's request id;
    - `info` carries `total` and `nextOffset` for paging, plus
      `path`/`parent` for folders.
  - **Items:** `local:true`, `offline:true`, `path`, `localAlbumId`,
    `localArtistId`, `lyrics`, and actions `openLocalAlbum`,
    `openLocalArtist`, `deleteLocal`.
  - **Management:** `localDelete{trackId}`, `localRescan{}`, and the
    `localLibraryChanged{summary}` event. Rescans run after downloads
    and removals (debounced).
  - **Playback:** local-only files have `local:<hash>` ids and play
    through the resolver.
- **Downloads tab:**
  - `downloadRetry{trackId?}` re-queues failed downloads (all when no
    id is given);
  - `downloadsClear{what: done|all}` clears list rows; files stay;
  - `downloads` and `downloadsChanged` carry
    `batch{total, finished, failed, running, progress}`.
  - Frontend: `qml/YtMusic/YtMusicDownloads.qml` is the single writer
    of download counts, job lists, collection progress, the live
    downloaded/active id sets and completion-toast bookkeeping.
    `YtMusicController` aliases those properties and forwards
    `downloads{}` / `downloadsChanged` plus action verbs; pure
    normalization and patch rules live in `YtMusicDownloads.js`
    (node-vm unit suite `yt-music-downloads`). Incrementing
    `_downloadsSeq` on destruction retires in-flight window replies.
  - Frontend controller slices follow the same single-writer QtObject
    pattern (`required property var controller`, aliases and thin
    wrappers on `YtMusicController`, no shadowed ids, no parallel state):
    `YtMusicArtwork.qml` owns the bounded demand-tracked artwork LRU,
    the retry timer and the enlarged-artwork overlay (including the
    cache-clear reset); `YtMusicLyrics.qml` owns current-track lyrics
    state, the shared-pane player adapter, NowPlaying cache seeding
    and on-demand lyrics reads; `YtMusicSettings.qml` owns settings
    projections, per-key write state, diagnostics and `cacheClear`;
    `YtMusicQueue.qml` owns the queue window state, panel preference
    projections and queue actions; `YtMusicLocalLibrary.qml` owns
    local-library navigation, rescan and deletion. The browse-page
    split adds `YtMusicSearch.qml` (recent searches, search state,
    search/suggest loaders and URI resolution), `YtMusicBrowsePages.qml`
    (home, detail, podcast and episode state, the bounded browse-page
    cache and album disc layouts) and `YtMusicExplorePages.qml`
    (explore landing, track-list metadata and generic page state);
    pure layout, ordering, disc and projection helpers live in
    `YtMusicPageLayout.js` (node-vm unit suite `yt-music-page-layout`).
    A second split adds `YtMusicLibrary.qml` (library/history segments,
    liked-songs page, warm sidebar playlists, locally played episodes,
    the hidden overlay and applied-write marks, and `_onForceFetch` /
    `_onLibraryChanged` broadcast reconciliation),
    `YtMusicAccountWrites.qml` (like/dislike overrides, library and
    subscription saves, playlist create/edit, recommendation feedback
    and credits dialog) and `YtMusicPlaylistWrites.qml` (owned-playlist
    row edits, history removal, playlist deletion and suggestions);
    pure segment, episode, optimistic-playlist and override projections
    live in `YtMusicLibrary.js` (node-vm unit suite `yt-music-library`).
    External inputs arrive only through controller-forwarded
    replies/events; IPC, RequestGate scopes, notifications, IPC
    `_call`/`_fail`, the playback clock and session restore stay with
    the controller.
- **Offline awareness:**
  - `snapshot.network` is `online`, `offline` or `unknown`
    (QNetworkInformation);
  - account actions, `startRadio` and `download` are unavailable while
    offline, with reason `offline`;
  - browse items have `offline:true` when they can play without network
    (downloaded or in the track cache).
- **Artwork never answers "no image" for capacity:**
  - at most 24 sources in flight; the rest wait in a FIFO (2,048);
  - transient failures are retried after 5 s, up to 3 attempts;
    congestion doesn't count as an attempt;
  - only a missing image (404) is answered empty;
  - artwork requests are exempt from the general 128-pending IPC cap.
- **Session renewal** (`SessionRotator`, account.cpp):
  `accounts.google.com/RotateCookies` after sign-in or restore, then
  every 10 min. On failure it backs off 10 → 20 → … → 6 h. Before a
  "signed out" verdict is accepted, one rescue rotation runs, then a
  re-check. A renewal failure by itself never changes the account
  state (the probe decides validity); it is only reported in
  `snapshot.account.renewal` (`lastResult`, `consecutiveFailures`,
  `nextInSec`).
- **Deliberate quit** (tray, MPRIS, `shutdown`): the `quitting` event
  goes to every client first. The UI's backend facade stops
  reconnecting and the window closes, so a window can no longer
  restart a backend the user quit.

### Settings and session upkeep

- **`signedPlayback` (bool, default false):** standing approval for
  signed playback of `age-restricted` tracks. Requires a probe-verified
  session. Foreground playback retries automatically; age-restricted
  track ids are cached in memory so repeat plays skip the anonymous
  attempt. The error banner's "Play signed-in" button remains the
  manual fallback. Failures stay track-scoped and never change
  capabilities. Downloads, cache prefetch and preparation stay
  anonymous.
- **`songsOnly` (bool, default false):** videos are filtered from
  replies (pages and suggestions) on every surface except album pages
  and the user's own playlists, library and history. See
  `actions::hiddenBySongsOnly`. Playback uses the provider's track
  classification. Video and unclassified entries need a verified
  song version before opening a source. The provider's paired song
  takes precedence. The fallback searches Songs for the catalog title
  and artist, preferring the same release. When the title, credits,
  or runtime differ, the album listing can identify the canonical
  title by the original video ID. Prepared sources and cache handoffs
  honor the same setting. An already open stream can finish.
- **Signed session rotation:**
  - Set-Cookie values from signed responses are merged into the stored
    session by `AccountManager::mergeSessionUpdates`. Only cookie names
    already present are taken, and the result is re-saved to the
    keyring.
  - A probe every 3 h keeps rotations flowing and turns an expired
    session into `invalid`.
  - The evidence is in `snapshot.account`.
  - The playback-path files only forward opaque `sessionUpdates`;
    signed retries also refresh from the signed player response.

### Anonymous-session reset

A media 403, whether from playback or a track-cache prefetch, calls
`Service::onMediaRefused`, which does the following:
- `Provider::resetAnonymousSession` clears the visitor pass and the HTTP
  cookie jar. It runs at most once a minute.
- It drops the prepared next-track descriptor and restarts the cache's
  in-flight fetch, since both came from the old session.
- The refused request is not retried. `source-access-denied` is
  retryable, so the user's next play resolves under a fresh session.

Signed requests use `CookieLoad/SaveControl = Manual`: they carry only
the pasted cookie and never touch the anonymous jar.

### Whole-track cache and resume

**Track cache** (`TrackCache`, `src/track_cache.*`):
- **What it holds:** whole compressed tracks, stream-copied by
  `remuxToFile` and verified, in `<cache>/tracks`. It is LRU-bounded by
  `trackCacheMiB` (default 1024; 0 disables) and stays separate from
  downloads.
- **What it fetches:** one job at a time on its own worker. The wanted
  set comes from `Service::updateTrackCache`: the current entry, then
  `Queue::upcoming(2)`, then `peekPrevious()`. Downloaded tracks are
  skipped.
- **Order of sources:** the resolver tries downloads, then the track
  cache, then the provider. A cached track therefore starts with no
  YouTube request at all.
- **When a track finishes caching:**
  - for the current entry, `offerLocalSource` makes the next seek
    reopen from the file (a seek restarts the decoder anyway, so the
    switch is free);
  - recovery and renewal use the file through the resolver;
  - a prepared next-track descriptor is swapped for the file.
- **Failures:** a refusal is final for that track while it stays wanted.

**Resume:**
- **Saving:** `persistQueue` stores `positionSec` with the queue: every
  10 s while playing, when leaving the playing state, and on shutdown.
- **Restoring:** `restoreQueue(..., resumeSec)` restores the queue
  paused. The snapshot shows the resume point, and the first open of
  that entry starts there (one-shot).
- **Thresholds:** a position under 1 s, or within the last 3 s, restarts
  the track instead.

## Connection type

The `ipFamily` setting offers Automatic, IPv4, and IPv6. Automatic uses
Qt's dual-stack connection selection. Explicit choices constrain newly
opened direct sockets for API calls, artwork, media, downloads, and lyrics.
HTTP redirects and TLS stay on the original hostname. A configured
upstream proxy continues to manage its own connections.

## Persistence and artwork

SQLite uses WAL on a dedicated worker. Queue and settings saves
are coalesced independently. Queue entries, selection, shuffle and repeat
restore without autoplay. Unknown schema
versions and unreadable files report degraded status and preserve the
state file. Browse-cache initialization failure leaves accessible queue
and settings data intact. The worker applies a bounded busy timeout and
reports SQL failures.

The browse cache uses a hashed provider, account and request tuple.
Freshness is one hour. An expired page can be returned as fallback when
refresh fails. The cache retains up to 2,000 rows and 16 MiB of UTF-8
key/JSON payload, with oldest-first transactional eviction. The worker
coalesces repeated cache writes and bounds pending cache writes to
32 jobs and 8 MiB. SQLite pages and WAL space are distinct from the
payload budget. Checkpointing and journal-size limits govern reusable
WAL space. The database file can retain its allocation high-water mark.
`cacheClear` preserves queue/settings and fences cache writes from
earlier browse requests. `forceFetch` clears the browse cache the same
way, refreshes sidebar playlists and broadcasts library/home scopes so
open views re-browse. An account transition to signed-out or
invalid clears the whole browse cache and fences earlier writes the
same way (see "Provider capability and authorization status").

Artwork work groups subscribers by source and deduplicates each
quantized thumbnail tier. There can be 64 source groups, 160
subscribers and 16 MiB of compressed worker input. The two thumbnail
workers run libvips with one evaluation thread per job. They accept
JPEG, PNG and WebP with eight-bit samples, at most four bands and an
estimated decoded size of 64 MiB per source. Header validation precedes
the thumbnail operation. The shared libvips library uses scaled loads
where supported, preserves aspect ratio and applies orientation. Local
JPEG quality is 82, with edge tiers 80, 160, 320, 640 and 1200.

Originals and thumbnails share a 256 MiB, 16,384-file publication budget (LRU).
URL hashes identify originals. URL-and-tier hashes identify thumbnails.
The main thread publishes worker temporaries by same-directory rename.
All subscribers on a source share one validated original. Corrupt
thumbnail headers trigger regeneration, and failed cached originals can
be reacquired. An indexed size total and ordered eviction pass enforce
the budget. Access refreshes in-memory recency, with file modification
time used when indexing across restart. Obsolete work cannot publish
after cache clear or cancellation. Missing or invalid sources receive
a five-minute negative result, transient failures a 30-second cooldown.
Existing open readers can finish reading an evicted file on Linux.
URL revalidation, explicit DPR policy and persistent access ordering
remain open.

State directory overrides are `--state-dir` and `VB_YT_MUSIC_STATE_DIR`.
Artwork uses `--cache-dir` and `VB_YT_MUSIC_CACHE_DIR`. Defaults are
`vb::paths::vibraniumState()/yt-music` and
`vb::paths::vibraniumCache()/yt-music`; shared app state and the shell
settings file also resolve through `vb::paths`.

## Desktop integration and diagnostics

Discord Rich Presence is opt-in in Settings. The backend uses its
built-in Application ID to connect to the running Discord desktop
client's local IPC socket and publishes a Listening activity named
`YouTube Music` with the title, artist, album and playback timestamps. YouTube
Music entries can include their public track link and public thumbnail.
Pause, stop, disable and shutdown clear the activity. Playback resume
restores the countdown from the playhead. The backend reconnects if
Discord restarts while a track is playing.

The MPRIS publisher registers `org.mpris.MediaPlayer2.VibraniumYtMusic`
and exports `/org/mpris/MediaPlayer2`. It publishes stable track paths,
typed metadata, direct coordinator position and deduplicated property
updates. `xesam:artist` contains individual artist credits when available,
with the display artist as a fallback. `xesam:album` carries the known album.
`mpris:artUrl` is an encoded file URL from the current artwork cache and
appears when the thumbnail is ready. `xesam:url` is the public YouTube Music
watch URL for a valid InnerTube track ID.
`Seeked` follows a completed matching seek anchor. MPRIS and
tray controls invoke the coordinator actions used by IPC. The tray
exports StatusNotifierItem and dbusmenu with Open, Play/Pause, Next,
Previous and Quit. Raise/Open calls the owner's presentation launcher:
it starts a new presentation with the saved snapshot or focuses the
attached one. Without an attached frontend in the protocol harness,
`CanRaise` reports false and Raise/Activate are unavailable; no process
is spawned. MPRIS `CanRaise` reflects the frontend connection and updates
live.
Playback controls and Quit also work with the facade disconnected. `CanPlay`, `CanGoNext` and `CanGoPrevious` also require the
provider's `capabilities.playback`, so desktop widgets never offer
transport that can only fail. `PropertiesChanged` is emitted on
`org.freedesktop.DBus.Properties`. Signal delivery was verified on a private bus. The `trayEnabled` preference and
`VB_YT_MUSIC_NO_TRAY` control tray registration. While enabled, the
item owns a dedicated `org.kde.StatusNotifierItem-<pid>-<id>` bus
name, so toggling `trayEnabled` in Settings starts or stops the tray
live: disabling releases the name, and StatusNotifier hosts remove the
icon without an app restart. DBus registration failure is independent of audio.

Diagnostics expose lifecycle, output health, database error, provider
capabilities, schedulers and IPC counts. Exact audible-device position,
gapless transitions, live playlists longer than one member page and
lengthy soak tests remain open. The
audio deadline is enforced where the FFmpeg operation honors its
interrupt callback. The static suite, native unit target and private
PipeWire tests cover fixture playback and control-path behavior.

## Historical performance measurements

These historical measurements use the development host, release optimization with debug
symbols, a private PipeWire graph and generated AAC audio, and predate
the in-process refactor. Readiness is spawn through protocol handshake
across nine starts. PSS/RSS come from
Linux procfs; CPU samples cover ten seconds idle and fifteen seconds
playing. Seek count is five and quit count is one. These describe the measured host and workload, not current performance guarantees.

| Metric | Baseline | Post-hardening |
| --- | ---: | ---: |
| Socket readiness median / p95 | 60.91 / 61.27 ms | 45.85 / 48.22 ms |
| Idle PSS / RSS | 15.41 / 48.23 MiB | 14.49 / 45.48 MiB |
| Idle threads / descriptors | 6 / 28 | 6 / 25 |
| Idle CPU, fraction of one core | 0.4% | 0 measured ticks |
| Playback PSS / RSS | 18.77 / 56.27 MiB | 18.80 / 56.16 MiB |
| Playback CPU, fraction of one core | 0.20% | 0.13% |
| Main-thread voluntary switches during playback | 721 | 7 |
| Local command to playing | 40.5 ms | 34.0 ms |
| Seek median / maximum | 30.36 / 84,683.67 ms | 30.32 / 30.37 ms |
| Socket quit to process exit | 113.5 ms | 63.6 ms |

The artwork workload supplied 160 seeded high-entropy 768 px covers
(132.3 MiB compressed), in batches of 12 at 640 px, during playback.
The post-hardening implementation returned 160 valid paths in 1.384 seconds wall time
and 3.15 CPU-seconds. The baseline implementation returned 99 paths and 61 empty
replies in 0.999 seconds and 2.16 CPU-seconds. Completion counts differ.
Across 180 initial and 266 final concurrent ping samples, p95 fell from 2.809 to 0.597 ms and
the maximum from 10.095 to 1.877 ms. The final 12 warm lookups had a
0.077 ms median, 0.091 ms p95 and 0.136 ms maximum. Published bytes
fell from 67,179,350 to 66,349,386 against a 67,108,864-byte budget.
End-of-workload PSS fell from 54.60 to 49.63 MiB. The endpoint sample
cannot distinguish allocator retention from long-run growth.

Private sink-monitor captures measured a nominal 300 ms final tone.
Two baseline recordings retained 120 and 210 ms, with 80 ms
carrying into the next recording in the second run. The hardened
tree preserved the full tail and both tone segments through eight
repeat-one transitions. A standalone targeted ThreadSanitizer ring
stress observed two PCM copy races initially and no warnings across
100,000 writes and 20,000 flushes after the change. The sanitizer
exercise covered the PCM ring rather than the whole daemon.
