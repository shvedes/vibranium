# YouTube Music playback: handoff and work packages

The anonymous playback architecture and its vertical slice are in place
and were live-verified end to end on 2026-12-14
(PROVIDER-RESEARCH.md §10.2). This document is for the agents finishing
the work.

## Read first

Start with [EXTENDING.md](EXTENDING.md) before changing `src/`.


- `PROVIDER-RESEARCH.md` §10.1, the access-control boundary. It is a
  hard requirement. Every work package below must stay inside it.
- `ARCHITECTURE.md`: "Provider and HTTP", "Provider capabilities",
  "Provider errors", "Playback-source lifecycle".
- The declaration comment of `InnerTubeProvider` in `src/provider.h`.

## Module ownership

| Concern | Owner | Rule |
|---|---|---|
| Client identity | `src/innertube_client.h` | The only place a client tuple exists. One playback profile. |
| Player request and response interpretation | `src/innertube_player.{h,cpp}` | Pure functions with fixture unit tests. No network, no state. |
| Metadata parsing | `src/innertube.{h,cpp}` | Pure, as above. |
| Orchestration (visitor, requests, waits, cancellation) | `InnerTubeProvider` (`src/provider.cpp`) | The only stateful YouTube code. |
| Typed errors and capabilities | `src/domain.h` | Extend the documented taxonomy; never free text. |
| Playback intent, generations, recovery decisions | `PlaybackCoordinator` | Provider-agnostic. Never sees YouTube shapes. |
| Media I/O | `Decoder` (FFmpeg) | Provider-agnostic. Takes a `SourceDesc` only. |

Keep these invariants:
- Signed URLs and the visitor id never enter IPC, logs, diagnostics,
  SQLite or fixtures.
- Each resolution completes exactly once, or never once cancelled.
- A denial is final, with the single WP-20 exception: one fresh
  resolution after an at-open denial before the first byte (same
  profile, delayed, counted). Nothing hops to another client profile
  or re-rolls URLs past that.

## Status (2026-12-14)

| WP | Status | Evidence |
|---|---|---|
| WP-1 live acceptance | done | `make live-acceptance` (guarded by `VB_YT_LIVE_ACCEPT=1`, `tests/live_acceptance.py`); one live pass on 2026-12-14 |
| WP-2 source recovery | done | driver `source-recovery`: real cut injection; renewal vs reopen distinguished by `?r=N`; denial terminal; pause preserved; replacement fenced; per-segment cap |
| WP-3 preparation | done | driver `preparation`: exactly one player request per next track, consumed at advance; cancelled on queue removal |
| WP-4 quality policy | done | unit tests over `player-ok.json`; `qualityPolicy` setting |
| WP-5 content confirmation | done | unit tests (confirmed body carries both flags, default body and verdict unchanged); `confirmContent` IPC; live check not run |
| WP-6 visitor lifecycle | decided: session-only | audited; no persistence, no logging, no IPC exposure, no rotation on denial |
| WP-7 frontend polish | done (fake-backend verified; visual check pending) | scoped error surface with Retry only when `errorRetryable` and Confirm only on `content-confirmation-required`; resolving/buffering indicators; downloads and lyrics panels; sidebar rail parity with AudioSettings/mpd-player (lock toggle included) |
| WP-8 typed search | done (fixture-verified) | `search-typed.json`; unfiltered search not live-verified; filtered targets `videos`/`artists`/`albums`/`playlists` added with ytmusicapi-evidenced params (`parsers/search.py` composition; songs keeps our live-verified constant where upstream differs), fake-verified per-type in `section_browse_surfaces`, live-verified pending |
| WP-9 radio | done | `browse{kind:"radio"}` via `next`; live-verified with a continuation |
| WP-10 downloads | done, live-verified 2026-12-14 | driver `downloads` (container/tags/duration, cancel, offline, restart). Live: 6 real tracks downloaded (Opus, tagged, durations within 0.6 s, ~1 s each), decoded back cleanly, played offline without a provider call; `downloadRemove{deleteFile}` also removes the lyrics sidecars. One run hit the intermittent 403 (WP-20) |
| WP-11 lyrics | done, live-verified 2026-12-14 | driver `lyrics-automation`. Live: automatic synced lyrics 0.2 s after offline play; download writes its sidecar; `lyricsSave` works. Sidecars now use the player convention `Song.lrc` beside `Song.opus` (`lyricsSidecarBase`); the legacy `Song.opus.lrc` is still read |
| WP-12 account | done (fake-verified; live check is the user's) | unit tests: cookie validation, SAPISIDHASH known-answer, probe classification (both fixtures + bare "Sign in"), `signingHeaders`, AccountManager lifecycle, capability flips; driver `section_account`: signed WEB_REMIX probe/browse headers, unsigned player, gated library/history after sign-out, no credential in snapshot/diagnostics; frontend: Settings account card + Library tab, gated so no library request fires signed-out; like/unlike extension: `setLiked` on the WP-19 planner wire shape (`like/like` / `like/removelike`, `{target:{videoId}}`, single signed attempt), VLLM-walk-seeded snapshot `liked`, `libraryModification` verified-only — fake-verified in `section_account`, live like is the owner's check |
| WP-13 artist bio fallback | done, live-verified 2026-12-14 | synthetic artist page without a description + live Wikipedia/MusicBrainz: Boards of Canada and Khruangbin got Wikipedia extracts with URL and CC BY-SA attribution in 1.1-1.6 s; MusicBrainz added country/type/tags |
| WP-19 account writes | done (fake-verified); live check is the owner's | `innertube_write.cpp` (pure planner + reply checks), `Provider::mutate` (verified-session gate, 5/1 s token bucket, no retry of non-idempotent writes), targeted cache invalidation (`Store::removeBrowseCache`), `libraryChanged` event; read-side `likeStatus`/`setVideoId`/`feedbackToken`/`libraryTarget`/`inLibrary`/`editable`/`privacy`/`channelId`/`subscribed`. Unit `testAccountWrites`; driver `section_account_writes` (12 checks). Frontend consumption is UI work |
| WP-20 intermittent media 403 | done (owner-approved 2026-12-14, "GO"; fake-verified) | one fresh resolution at open only (1.5 s delay, same profile, `diagnostics.media.openRetries`); downloads share the one-retry budget; driver `source-recovery` openretry/middeny + `downloads` openretry scenarios; live check is the owner's |
| WP-21 action model | done | `src/actions.*`: structural `actions` per item and page header, `snapshot.actions` availability, `shareUrl`; unit `testActionsAndArtwork`; driver `account-writes` (unavailable signed out, available verified, withdrawn on sign-out without re-browse). Frontend consumption is UI work |
| WP-22 artwork identity | done | cache keyed by image identity + size class instead of raw URL (`artwork_source.cpp`); googleusercontent/ggpht fetched at one standard size per class (live-checked on lh3/yt3/ggpht); i.ytimg.com keyed by path. Captures: 1433 URLs → 723 images |
| WP-24 sidebar playlists | done | `libraryPlaylists` IPC + event; cache-first on launch, network after verification, shared cache key with the UI's library browse, artwork pre-warmed at 160 px, refreshed after playlist writes, cleared on sign-out; driver `library-playlists` (7 checks). The keyring-restored launch path is not driver-tested (no Secret Service in tests) |
| WP-25 track page + artwork budget | done | `browse{kind:"track"}`: `next` + Related tab (live: 672 ms, 5 shelves); unit `testWatchNext`. Artwork cache raised to 256 MiB / 16,384 files (owner decision) |
| WP-26 whole-track cache + resume | done | `TrackCache` (current + next 2 + previous, LRU `trackCacheMiB` default 1024), seek/recovery/prepared-next switch to the local file; resume position persisted (10 s / pause / shutdown) and restored paused; driver `track-cache` (5 checks) and `resume` (2 checks). Live 2026-12-14: two real tracks cached in 2.0 s (3.8 + 5.4 MB Opus), next track started in ~100 ms with 0 new YouTube resolutions. Follow-up: the current track is resolved twice (playback + cache); hand the playback source to the cache instead |
| Docs for agents | EXTENDING.md | invariants + recipes (command, browse kind, extra, write, action, setting, background job) |
| WP-27 persistent 403 until restart | mitigated | Owner report: 403s that persist until restart or re-login. Session state that only a restart dropped: the visitor pass (`_visitor`, set once) and the HTTP cookie jar. On a media 403 (playback or track-cache prefetch), `resetAnonymousSession` drops both (at most once a minute); the prepared next source and the in-flight cache fetch are discarded. The refused request is not retried; the error is now retryable ("Press play to try again"). Signed requests no longer load or save jar cookies (the jar could overwrite the pasted cookie). Driver `session-reset` (3 checks). Diagnostics: `provider.sessionResets`, `lastSessionResetReason`, `lastSessionResetAgoSec`. Not yet confirmed on the owner's machine |
| WP-28 multi-artist credits | done | `Track.artists [{name,id?}]` from the byline runs (`artistCredits`), persisted with the queue and present in `snapshot.track`; live: "Daft Punk, Pharrell Williams & Nile Rodgers" -> 3 linked artists; unit `testArtistCredits`. UI: render each credit as its own link |
| WP-29 songs only | done | setting `songsOnly` (default off). Videos (`videoType` officialVideo/userVideo, `itemType` video) are filtered at reply time (`actions::hiddenBySongsOnly`), so the cache stays neutral and toggling is instant. Applies to search, suggestions, home, explore/charts, artist pages, radio and Related; never to album pages (labels publish album tracks as OMVs) or the user's playlists, library or history. Empty shelves are dropped. Replay of real pages: artist 75 → 55 (2 video shelves gone), album unchanged |
| WP-30 sign-in session upkeep | done (fake-verified; owner's use will tell) | Expiry cause: the pasted session is shared with the browser, which keeps receiving rotated values (`__Secure-*PSIDTS`) while the app kept the stale copy. Signed responses' Set-Cookie values travel as opaque `HttpResult.sessionUpdates` → `Provider::sessionUpdated` → `AccountManager::mergeSessionUpdates`: only names already in the session, validated values, same generation, keyring re-save, `sessionRefreshed` (no refetch). A signed probe every 3 h collects rotations and detects expiry (state `invalid` hides account actions). `snapshot.account`: `sessionRefreshes`, `lastRefreshAgoSec`, `signedInForSec`. Unit `testSessionRotation`; driver check in `library-playlists`. **If refreshes stay 0 and expiry continues:** the rotation comes only from Google's own rotation call (`accounts.google.com/RotateCookies`, what the browser does); adding that needs the owner's OK. Owner advice: take the cookie from a private window and close it without logging out |
| Audit 2026-12-14 (second pass) | done | another agent added Discord presence (opt-in; reviewed: no secrets, bounded frames) and mood tile colors; fixed its failing `moodColorOk` test (two tiles share an id; the loop overwrote the result) and fixture color; warnings cleaned |
| WP-31 smart session renewal | done (fake-verified; owner's use will tell) | `SessionRotator`: RotateCookies after sign-in/restore, then every 10 min; backoff; rescue before "signed out" is accepted; driver `session-renewal` (rescued + refused paths) |
| Verifying hang (2026-12-15) | fixed, live-verified (owner's re-sign-in reached `signedIn`) | Root cause: a probe verdict of Unknown was dropped by both `Service::startSessionProbe` and `AccountManager::setVerification`, leaving `verifying` forever with nothing in flight — the session_scope DBus change was ruled out (previous build has identical probe/rotator symbols but no scope code, and the previous binary reproduced the identical hang against a fake Unknown probe; keyring restore, scope move and playback all worked live). Fix: bounded verification episodes — Unknown retries (3 launches, 1 s apart) inside a 30 s deadline (`VB_YT_MUSIC_VERIFY_DEADLINE_MS`), then `invalid` with a secret-free `snapshot.account.reason` (`signed-out`/`verification-failed`/`verification-timeout`); the deadline also ends episodes whose completion is lost (provider replaced). RotateCookies 401 alone never changes state (renewal.* only; rescue only after a SignedOut verdict) — live: renewal `http-401` with the session otherwise signed in. The live probe shape behind the owner's `verification-failed` was HTTP 200 with `logged_in: "1"` and an emptyState shelf (no `contents` array): `classifySessionProbe` now also accepts the authoritative `logged_in=1` flag, and secret-free `provider.sessionProbe` diagnostics record verdict/status/shape hints. Unit `testAccount` transitions + driver `account` phases (renewal-401 signed-in, unknown bounded, hang timeout, empty-shelf logged_in=1) |
| Dubbed podcast audio (2026-12-15) | fixed (fake-verified; owner playback check pending) | Multi-language-audio episodes (e.g. Mindscape) ship every itag in ~18 auto-dubbed languages, the dubs at higher bitrates than the English original (251: 108–115k dubbed vs 104k original), so the bitrate-first format policy played a dub. `parsePlayer` now ranks language before codec/bitrate: `audioTrack` displayName "original" > `audioIsDefault` > untagged/other > descriptive (yt-dlp's rule); untagged single-soundtrack responses unchanged. `diagnostics.provider.lastFormat` gains the language code when tagged. Unit tests in `testPlayerParsing` (both quality policies, default, descriptive) |
| Live buffer 6 min (2026-12-15) | done (fake-verified) | Decoded PCM rings (one per crossfade slot) raised from 2 s (96k frames) to 6 min capacity (17.28M frames) with the producer pausing above 5.5 min buffered, so multi-minute network stalls no longer underrun live playback. Ring storage is now uninitialized `malloc`: untouched capacity pages stay out of RSS (a filled 5.5 min buffer is ~126 MiB per slot). Unit sizing checks in `testRing` |
| Compressed read-ahead (2026-12-15) | done (unit + live-verified on a real stream, null sink) | Replaces the 6 min PCM rings above: the stall buffer is now encoded audio (`ReadAhead`, `readahead.{h,cpp}`: reader thread, mmap'd 256 KiB blocks, custom AVIO, in-buffer seeks, background reconnect at byte offset, errors deferred until the buffer drains). Budget 330 s at the declared bitrate (1–12 MiB). PCM rings back to 2 s. Live A/B, same 414 s track: anon RSS 158 → 33–37 MiB (total 220 → 94–98 MiB), buffered ahead 330 s → 360–408 s, 0 underruns. Unit `testReadAhead` |
| Memory follow-ups (2026-12-15) | done (unit + live functional check) | Heap profiled with an LD_PRELOAD tracker. ~8 MiB of the live heap was CA trust: GnuTLS/p11-kit/libtasn1 (FFmpeg https) beside Qt's OpenSSL. Media now streams over the service's QNetworkAccessManager (`mediahttp.{h,cpp}`, `ByteSource` in `bytesource.h`; remux uses it too). libvips cache off for this process, arena cap 2, settled-state `malloc_trim`. Live: anon RSS 29 → 22 MiB while streaming (overall 158 → 22 MiB vs the 6 min PCM rings). Live check passed: play, seek ±, seek to the end, next, pause/resume, track-cache fill, 0 underruns. No unit test drives the Qt HTTP source against a local server yet |
| Album disc numbers (2026-12-15) | done (unit + live + QML probe) | YouTube sends none (live: The Wall, White Album, Mellon Collie are each one shelf 1..N). `albumDiscs` IPC via MusicBrainz with exact-match + edition vote (`album_discs.{h,cpp}`); `Track.discNumber` → download `disc` tag. Live: 13+13, 17+13, 14+14; F*CK LOVE 3+: OVER YOU 13+7+15 (sole MusicBrainz release accepted; "+" kept in titles and sent as %2B; a busy/failed lookup replies `transient:true`, is retried once after 3 s and never recorded as "no discs"; cache key v2). UI: controller `detailView` annotates album tracks; DetailPage "Disc N" headings (album order only), per-disc numbers. Unit `testAlbumDiscs` (fixture `musicbrainz-release-the-wall.json`); QML `qml/yt-music-album-discs` (9 assertions) |
| Pause/resume fades (2026-12-15) | done (fake-verified; listening check is the owner's) | Hardcoded 250 ms smoothstep gain envelope in `PcmMixer` on the consumed-frame timeline, composed after the crossfade mix: pause fades out (state reports `paused` at once, decoder-pause/output-stop deferred to fade end), resume fades in from the current gain so interrupting a fade-out reverses click-free; seeks/track changes/failures cancel to full gain; nothing audible -> immediate pause as before. Manual switches (next/previous/playEntry/playTracks/playSource) reuse the envelope sequentially: fade out, deferred retire+load, fade in at the new anchor (`beginManualSwitch`/`testManualSwitchFade`); auto-advance/EOS/crossfade/recovery unaffected. Unit: mixer envelope/reversal/cancel in `testCrossfadeMixer`, real-decoder pause tail + freeze + interruption in `testPauseFade`; driver pause-freeze check now settles past the fade tail |
| Search activation queue (2026-12-15) | done (offscreen-verified; listening check is the owner's) | Clicking a search result queued every sibling result from the clicked index (`playItemFrom`), flooding the queue with same-title tracks by other artists. Search is not a listening context (YouTube Music plays the selected track, then its radio): `activateItem` on the search page now calls `playSearchTrack` — plays the selected track alone, then appends its deduped radio continuation (menu `radioId` seed when present, else the track id; shared `radio` gate so a newer radio intent supersedes). Album/playlist/library/home contexts keep queue-from-list semantics. Probe: `checkSearchActivation` in `yt-music-browse-shelves` (single-track play, deduped appends, context list unchanged off-search) |
| WP-32 offline library + downloads tab | done | `LocalLibrary` (tags cache, views, search, folders, local playback, delete), `downloadRetry`, `downloadsClear`, batch progress, `snapshot.network`, item `offline`; driver `local-library` (9 checks). Fixed an IPC parameter clash (`id` is the envelope id: `target` / `trackId`) |
| WP-33 artwork never dropped | done | root cause of the "covers never load" report: capacity refusals answered empty (UI never re-asks). Waiting list, 24 in-flight (below HTTP background queue), transient retries, artwork exempt from the general pending cap; driver `artwork-storm` (300 at once, 0 dropped) |
| WP-34 settings in shell.jsonc | done | section `ytMusic` of `$VIBRANIUM_STATE/shell.jsonc`; watcher, clobber guard, SQLite migration; driver `shell-settings` |
| Tray quit bug | fixed | `quitting` event; facade (`YtMusicBackend.qml`) stops reconnecting, `YtMusicApp.qml` closes the window (two small UI additions; the UI agent's work otherwise untouched) |
| Download 403 after a soured session | fixed | download refusals now reset the anonymous session (`DownloadManager::mediaRefused`), so the WP-20 retry resolves under a fresh visitor; driver `session-reset-download` |
| WP-35 embedded download metadata | done, live-verified | cover (Opus picture block / MP4 covr), lyrics tag (LRC), year, track number, album artist embedded; `lyricsSidecar` setting (default off) for separate files; embedded lyrics read back offline. Live: Discovery/Digital Love.opus carried every tag + cover; sidecar appears only when enabled |
| WP-36 live collection download progress + artist count fix | done | `downloads.collections` and `downloadsChanged.collections`: `{<browseId>: {total, finished, failed, preparing, running, progress}}` per album/playlist/artist; finished includes already-downloaded songs. Artist song count: YouTube now links "Top songs" to a `VL…` playlist (was `MPAD…`), so the count walk never started; both are accepted now. UI: the controller owns `downloadCollections` (wholesale replacement from both payloads, updated even off the downloads page, optimistic preparing entry on click) and DetailPage's Download button binds to `collections[browseId]` (Preparing…/Downloading f/t/Downloaded, spinning + disabled while running); fake-backend-verified in `yt-music-offline-library` (`collections.download`) |
| Note (2026-12-14 17:50) | fixed | another agent was mid-edit in `service.cpp` (local play tracking, `_local->notePlay`): `track` is used outside its block (~line 1767) and the tree did not compile at that moment; left for that agent. Fixed: the `Track` parse in `publishChanged` is hoisted out of the lyrics block (play tracking runs on every publish, throttled inside `LocalLibrary`; `_local` null-guarded like the other call sites); `make` and unit tests (512 checks) pass |
| WP-37 recommendations, mixes, chips, podcasts, credits, suggestions | done (parser live-verified on anonymous captures 2026-12-14; writes fake-verified; signed-in live check is the owner's) | Menu facts by icon (`readMenu`): Not interested (+Undo), Hide artist/channel recommendations (+Unhide), Start mix (`radioId`), Shuffle play (`shuffleId`+`shuffleParams`: collections `wAEB8gECKAE%3D`, artists `wAEB8gECGAE%3D`), song credits, go-to-podcast. Home mood chips (`info.chips`; the "Podcasts" chip replaced `FEmusic_non_music_audio`, which now 404s). Podcasts: `podcast`/`episode` kinds, `musicMultiRowListItemRenderer` episodes as playable tracks, `podcasts`/`episodes` search filters, library `podcasts`/`channels`/`episodes`/`newEpisodes`, `episodeSave` (SE). `credits` kind. `playlistSuggestions` (two-step, uncached, reload-token refresh, `addSuggestion`). Writes `recommendationFeedback`, `episodeSave`, `suggestionRemove`; `like` now tracks dislikes (`disliked`), session-written ratings outrank cached pages, disliking the playing track skips it. Browse cache key `browse-v7`. Unit `testMenusPodcastsSuggestions` (48 checks); driver `recommendations-podcasts` (20 checks). Not live-checked (need a signed-in account): feedback/episodeSave/suggestions replies, and whether an empty owned playlist's response carries the section continuation. Not done: podcast sort/filter chips (section reloads), playback-progress reporting (needs signed `player` playbackTracking — an access-boundary decision for the owner). Frontend consumption is UI work |
| WP-38 crossfade | done (unit + fixture playback verified; listening check is the owner's) | `crossfadeSec` 0–12 (default 0 = the unchanged sequential path). Two decoder slots and rings, `PcmMixer` (mixer.h) between them and the output: frame-exact plan on the output timeline, equal-power curves, realtime-safe handover. Next entry opened ~6 s before its fade from the prepared descriptor; promotion at the fade's first frame; every transport action resolves a fade first. Unit `testCrossfadeMixer` (levels before/during/after, midpoint, handover, both cut modes, early-dry outgoing) and `testCrossfadePlayback` (real decoders, paced null sink: advance by fade with no Resolving/Buffering/Ended, re-target on a queue move, seek during a fade cuts the tail). Not verified by ear on PipeWire; UI slider pending |
| WP-14 mpd-player lyrics migration | done | mpd-player builds/tests against `native/lib/lyrics` (172 checks); lyrics tests moved to `native/lib/lyrics/tests` (17 checks) |
| WP-15 frontend consumption | done | frontend consumes downloads/lyrics/artistInfo/account/library contracts against the fake backend (124-check probe); optional extras, verbatim `params`, no constructed browse ids |
| WP-16 playback gaps | instrumented and diagnosed (see below): our pipeline proven continuous; gaps reproduced only from PipeWire graph reconfiguration (pw-play is affected identically); the machine-specific cause needs one diagnostics read | see below |
| WP-17 censored / wrong-version tracks | investigated: album OMV ids match YouTube's own playback, counterpart absent anonymously; needs one concrete censored track to classify | see below |
| WP-18 driver coverage for new surfaces | done: `section_browse_surfaces` (page params, see-all, radio via /next, artist info, suggest supersession, local id rejection) | — |

## Work packages

Each package lists its scope and acceptance criteria. Add permanent
tests to the existing targets: `tests/unit_main.cpp` and the
`provider-contract` section of
`tests/shell/suites/static/fixtures/yt-music-native.py`.

**WP-1: client profile maintenance.** Add a documented procedure and a
check, `make live-acceptance` or a script outside the default suites,
that runs the §10.2 live procedure: a private graph, one search, play,
capture and correlate. When YouTube retires the profile, update
`innertube_client.h` from yt-dlp's catalogue and record its revision.
- Acceptance: the procedure passes against the live service. It is never
  part of the offline suites.

**WP-2: source recovery.** Surface the HTTP status of FFmpeg open, read
and seek failures in `DecoderEvent` (an additive field). Then, in the
coordinator:
- Expired descriptor, or a 403/410 after expiry: re-resolve **once**,
  resume at the current position when seekable, and preserve
  `wantPlay`.
- 403 on an unexpired URL: final `source-access-denied`, track scope.
- Transport drop: rely on FFmpeg reconnect options only if measured
  necessary.
- Acceptance: fixture tests with a local server that expires or denies
  mid-stream. No duplicate audio, no autoplay change, and bounded
  attempts.

**WP-3: next-track preparation.** Resolve the *next* queue entry's
metadata and source close to the current track's end (respecting
shuffle, repeat and queue revision), cancellable. The prepared
descriptor must be dropped if its expiry is near. No PCM prebuffering or
gapless playback.
- Acceptance: one extra player request per transition at most, and none
  when the queue changes.

**WP-4: quality policy.** Add `QualityPolicy::BandwidthConscious`
(Opus 249/250) as a persisted setting exposed through `settingsSet`.
Expose `qualitySelection: true` only once this works.
- Acceptance: unit tests over `player-ok.json`.

**WP-5: content confirmation.** When playback fails with
`content-confirmation-required`, the user may confirm explicitly in the
UI. Only then retry that one track with `contentCheckOk`. Never set it
by default; age gates (`LOGIN_REQUIRED`) are out of scope.

**WP-6: visitor lifecycle.** Decide on and implement persistence of the
visitor id, if wanted. Store it outside the browse cache, as a device
identifier the user can clear. Add rotation when YouTube rejects it.
- Acceptance: no visitor id in logs, diagnostics or IPC.

**WP-7: frontend polish.** Show per-track denial states (`errorScope`
track vs provider), a retry action only when `errorRetryable` is true,
and buffering/resolving indicators, including the pre-roll wait.
Visual design is that assignment's own scope.

**WP-8: search typing.** Search is songs-only (filter `params`). Add
unfiltered "top results" with typed artist, album and playlist shelves,
keeping songs pagination.

**WP-9: radio and mixes (done 2026-12-14; kept for reference).** A radio/mix seed (`RD...` playlist id, or a
`watchEndpoint` that names only a `playlistId`) cannot be opened with
`browse`. The web client starts it through `next`
(`playlistPanelRenderer`, continuations via
`playlistPanelContinuation`; research §1.4). Until this exists,
`innertube.cpp` deliberately drops radio-only targets instead of
offering playlists that cannot open.
- Acceptance: a fixture-tested `next` parser; queue population from a
  radio seed; one live verification.

## Open work: designs (2026-12-14)

These are binding designs, not suggestions. Each one names its owner
files, threads, contracts, the integration points in the existing
backend, and the reasons behind the choices. Deviate only with evidence,
and record the deviation here.

Shared rules for every package:
- **One owner per fact.** The service owns IPC and lifecycle. The
  coordinator owns playback intent. A provider owns YouTube shapes.
  Each new manager owns its own state and is the only writer.
- **Heavy work never runs on the main thread** (IPC, coordinator, MPRIS).
  CPU work goes to a pool, blocking I/O to a worker, and completion is
  posted back with `QMetaObject::invokeMethod(owner, ..., Qt::QueuedConnection)`.
  Before an owner is destroyed it drains the work that can post to it.
- **Every async completion is fenced** by an identity that a newer
  request invalidates: a generation, serial or ticket. A late result
  never overwrites newer state.
- **Secret-free evidence.** Errors are typed (`ProviderError` style).
  Diagnostics never contain URLs, cookies or visitor ids.
- **Tests:** pure logic gets unit tests with fixtures; end-to-end
  behaviour gets a section in `tests/shell/suites/static/fixtures/yt-music-native.py`
  against loopback fakes. A live check is a separate, guarded procedure.

---

### Execution plan for the next lead agent (parallel subagents)

The lead agent owns integration and acceptance, and may spawn subagents
for non-interfering work. Rules that keep parallel work safe:

1. **One owner per file.** Each subagent receives an explicit list of
   files it may edit. Contended files have a single owner, and everyone
   else hands that owner a small, reviewed patch description:
   - `src/service.{h,cpp}`: IPC dispatch, settings, wiring. **Owned by
     the lead.**
   - `src/provider.{h,cpp}` and `src/domain.h`: shared contracts. Owned
     by the lead, or by one designated subagent per phase.
   - `tests/shell/suites/static/fixtures/yt-music-native.py`: one owner
     at a time. New sections are appended as separate functions, so
     merges stay trivial.
2. **Contracts first.** Before parallel work starts, the lead commits
   (to the tree, not git) the IPC and settings contract of each package
   (the tables above) into ARCHITECTURE.md. Frontend subagents build
   against those contracts and a fake backend (the pattern of
   `tests/shell/suites/qml/probes/yt-music-fake-backend.py`) while
   backend subagents implement them. Wiring then meets in the middle.
3. **No shared live resources.** Each subagent works in its own build
   directory and isolated test roots. Live checks are paced and
   serialized by the lead (one at a time; YouTube rate-limits by IP).
   Nobody touches the user's live daemon, socket, compositor or audio
   graph.
4. **Integration cadence.** After each wave the lead runs unit tests,
   the yt-music suites and then the full headless profile, before the
   next wave starts.

Suggested waves (packages within a wave share no files except the
lead-owned ones):

| Wave | Parallel subagents (own files) | Lead (service wiring, integration) |
|---|---|---|
| 1 | **A** WP-16 diagnosis counters (`pipewireout.*`) · **B** WP-17 counterpart parser + fixtures (`innertube.*` parse function, fixtures) · **C** WP-13 `artistinfo.{h,cpp}` + fixtures · **D** WP-14 mpd-player migration (`apps/mpd-player/*`, `lib/lyrics` tests) · **E** WP-18 driver section | wires WP-13/WP-17 into provider/service; WP-16 needs the user's `pw-top` run |
| 2 | **F** WP-10 `downloads.{h,cpp}` (manager, index, paths) · **G** WP-11 `lyrics_manager.{h,cpp}` · **H** WP-12 `account.{h,cpp}` + `secretstore.{h,cpp}` (no service edits) | adds the IPC/settings for F/G/H; `enumerateCollection` extraction (shared by playCollection and downloads); WP-16 step 2 after measurement |
| 3 | **I** frontend wiring for waves 1–2 (`shell/features/apps/ytMusic/*` only) against the contracts, in parallel with **J** driver sections for F/G/H | final acceptance; docs; live checks (downloads, lyrics; account by the user) |

Dependencies:
- WP-11 saving uses the WP-10 path layout: share `downloadPath()` from
  `downloads.h`; G may stub it until F lands.
- WP-17's `Track::videoType` touches `domain.h` (lead-owned): the lead
  adds it at the start of wave 1.
- WP-12 changes `innertubeRequest()` signing in `provider.cpp`
  (lead-owned): H delivers the signing function as a pure function in
  `account.cpp` with tests, and the lead calls it.

### WP-16: playback gaps ("very brief milliseconds of silence")

**Symptom.** Occasional gaps of a few milliseconds of silence during
steady playback.

**Evidence from source:**
- `PipeWireOut` connects with `AUTOCONNECT | MAP_BUFFERS | INACTIVE`,
  without `PW_STREAM_FLAG_RT_PROCESS`, so `process()` runs on the
  `pw_thread_loop` thread at normal priority.
- No `node.latency` is requested, so the stream follows the graph
  quantum. On low-latency setups that is 256 frames (5.3 ms) or 128
  frames (2.7 ms).

A normal-priority thread that is preempted for longer than one quantum
misses the deadline. PipeWire then outputs that quantum as silence (an
xrun on our node), which is exactly a few-millisecond gap. Our own
`underruns` counter only counts an empty ring, which a full 1.5 s ring
never is, so this is invisible today.

Other candidates, ranked:
- Opus decode concealment or packet loss: unlikely; files are complete
  downloads.
- Resampler boundaries (AAC 44.1 kHz → 48 kHz): unlikely; swr is
  continuous.
- A ring flush during the seek-recovery reopen: only after a network
  failure, not in steady play.

**Diagnosis (2026-12-14, second pass).**

*Instrumentation added.* `diagnostics.audio` now includes:
- `nodeXruns`: PipeWire's own `XRUN_RECOVER` flag, meaning our process
  missed a deadline;
- `graphXrunFrames`: the graph clock's accumulated xrun, meaning the
  driver or another node glitched and every stream heard it;
- `quantumChanges`;
- `pcmGaps`: 1–50 ms silent runs inside the PCM we produced
  (`GapDetector`, unit-tested);
- `realtimeThread` / `realtimePriority` of the callback thread;
- a 32-entry `events` journal of `{kind, agoSec, value, outputSec}`.

All of it is realtime-safe (atomics; one syscall per stream).

*Private-graph experiments.* Real Opus decode, every CPU busy, 40 s
each:

| Condition | Result |
|---|---|
| Load only | 0 gaps, 0 xruns |
| Load + 44 natural quantum changes (a low-latency client starting and stopping) | 0 gaps |
| Load + forced quantum switches (`clock.force-quantum` every 2 s) | one silent quantum per switch (256/512/1024/2048 frames; 256 frames = 5.3 ms) |

In the forced-switch case, `nodeXruns`, `graphXrunFrames` and `pcmGaps`
were all 0: our callback was on time and our PCM was continuous.
PipeWire's `pw-play` gets the same gaps under the same switches
(16 gaps), so this is PipeWire graph reconfiguration, not our pipeline.
The realtime callback was confirmed: SCHED_FIFO, priority 83.

*On the owner's machine* (configuration read on disk only): the user
is in the `realtime` group with rtprio 98, and no quantum is forced.
WirePlumber auto-connects Bluetooth A2DP; A2DP dropouts under load are
outside any client's control.

*Next step (owner).* Right after hearing a gap, read Settings →
Diagnostics → `audio.events`. A new entry seconds old identifies the
cause:
- `nodeXrun`: scheduling on our side;
- `graphXrun`: the driver or the system;
- `quantumChange`: another app changed the graph;
- `pcmGap`: decoder or source.

No new entry while a gap was audible means it happened downstream of
the graph: device, Bluetooth or resampler.

**Status (2026-12-14): steps 1 and 2 are implemented.**
- **Code:** `pipewireout.cpp`, `diagnostics.audio`, and the unit-tested
  `PipeWireOut::isLateCallback`.
- **Private-graph A/B:** a 28 s continuous tone with every CPU busy and
  a forced 256-frame quantum.
  - Pre-fix binary: 0 dropouts.
  - New binary: 0 dropouts; 5,643 callbacks, **0 late**, worst interval
    5.48 ms against a 5.33 ms quantum.
- **Conclusion:** the change is safe and on time, but the user's gaps
  did not reproduce here, so their cause is still open.
- **Next:**
  1. After the user installs the new build, read `diagnostics.audio`
     during playback with gaps, and compare `lateCallbacks` with
     `ringUnderruns`.
  2. Have the user run `pw-top` and check the ERR column.
  3. If neither counter moves while gaps are audible, the gap is
     upstream of the ring: decoder or source. Capture
     `diagnostics.media` and investigate Opus packet continuity, and
     whether gaps happen on local files too.

**Step 1: measure before fixing.** This needs a small addition in
`pipewireout.cpp`:

```cpp
// In Impl: deadline accounting. All atomics, no locks (process is RT-ish).
std::atomic<quint64> callbacks{0}, lateCallbacks{0}, ringStarved{0};
std::atomic<qint64> lastCallbackNs{0}, worstGapNs{0};

static void process(void *data) {
    auto *self = static_cast<Impl *>(data);
    const qint64 now = monotonicNs();
    const qint64 prev = self->lastCallbackNs.exchange(now, std::memory_order_relaxed);
    // b->requested (frames) / 48000 is this cycle's quantum. A gap above
    // 1.5x quantum means we were not scheduled in time: the graph had to
    // play silence for us.
    ...
    if (prev && now - prev > (requestedFrames * 1'500'000'000LL) / 48000) self->lateCallbacks++;
    // ring empty while playing (producer starvation) counts separately
}
```

Expose `{callbacks, lateCallbacks, ringStarved, worstGapMs, quantumFrames}`
in `diagnostics.audio`. Combine this with `pw-top` (the ERR column for
`vb-yt-music`) during a 10-minute run on the real desktop; the user runs
it, since agents must not touch the live graph. Two outcomes:
- `lateCallbacks` grows with the gaps: scheduling. Apply step 2.
- `ringStarved` grows: producer starvation. Apply step 3.

**Step 2: scheduling fix (expected).**

```cpp
auto *properties = pw_properties_new(
    ..., PW_KEY_NODE_LATENCY, "2048/48000",   // ~43 ms: a music player, not a DAW
    nullptr);
const auto flags = PW_STREAM_FLAG_AUTOCONNECT | PW_STREAM_FLAG_MAP_BUFFERS
                 | PW_STREAM_FLAG_INACTIVE   | PW_STREAM_FLAG_RT_PROCESS;
```

Why: `RT_PROCESS` runs `process()` on PipeWire's realtime data thread,
the way every professional client does. Our callback is already written
for it: lock-free SPSC ring, a flush gate tried once, no allocation,
logging or Qt. `node.latency` asks the graph for a larger quantum when we
are the only client, which cuts wakeups about 8× and gives slack.
PipeWire still honours smaller quanta when another client demands them,
so this is a request, not a lock.

Rejected alternatives:
- A bigger ring: the ring is not empty, so it doesn't help.
- Raising our own thread priority: needs rtkit plumbing that PipeWire
  already does for its data thread.
- Running `process()` on the Qt thread: worse.

Required audit before flipping the flag: `process()` must not touch the
`QMutex`-guarded media name or any non-atomic state shared with the
loop thread. Move `setMediaName`/drain bookkeeping to
`pw_thread_loop_lock` sections outside `process()`, and use atomics only
inside it. The ring flush gate stays try-once.

**Step 3: only if `ringStarved` is the cause.** The decoder sleeps up
to 25 ms when the ring is at its high watermark. Starvation in steady
state means the network read blocked for more than 1.5 s. Raise
`kPcmHighFrames` to about 3 s of audio, which only costs RAM (~1.1 MiB),
and set FFmpeg `reconnect_on_network_error=1` for remote sources.

**Acceptance:**
- Diagnostics counters exist (unit-test the threshold arithmetic as a
  pure function).
- The private-PipeWire driver section asserts `lateCallbacks == 0`
  across a 20 s tone under a synthetic CPU load (`stress-ng --cpu N`
  when available).
- The user confirms that `pw-top` ERR stays at 0 and the gaps are gone.

---

### WP-17: censored / wrong-version tracks

**Symptom.** Some tracks play a censored (clean, bleeped or radio edit)
version.

**Evidence.** YouTube Music keeps two kinds of "video" per song:
- the **audio track** (`MUSIC_VIDEO_TYPE_ATV`), the album recording;
- the **official music video** (`MUSIC_VIDEO_TYPE_OMV`), often a clean
  or TV edit, sometimes with intro or outro footage audio.

The parser now records `videoType` per item. A live album page
(Discovery) linked its first row to `officialVideo`. Whatever video id
the row names is what we resolve, so a row that points at an OMV plays
the video's audio. Separately, many albums exist in both an
**explicit** and a **clean** release with different album ids, and
search or home can surface the clean one first.

Design, in three parts:

1. **Audio-track preference at resolution (the main fix).** Add
   `Track::videoType` to the domain (a compact string, persisted with
   queue entries) so the resolver knows what it is about to play. When
   it is `officialVideo` or `userVideo`, the provider first asks YouTube
   for the audio counterpart:

   ```cpp
   // InnerTubeProvider::requireAudioTrack(resolution) - a new step
   // between visitor and player. `next` with isAudioOnly returns the
   // watch queue whose current entry is a playlistPanelVideoWrapperRenderer
   // {primaryRenderer: <OMV>, counterpart: [{counterpartRenderer: <ATV>}]}.
   // Use the ATV videoId when present and its title/duration match within
   // tolerance; otherwise keep the original id (some videos have no audio
   // track: live sessions, covers).
   QJsonObject body{{"videoId", id}, {"isAudioOnly", true},
                    {"enablePersistentPlaylistPanel", true}, {"context", ...}};
   ```

   - **Parsing:** a pure `innertube::parseCounterpart(root, videoId)`
     returning `std::optional<Track>`, with fixture tests.
   - **Caching:** results in an in-memory LRU (`QCache<QString,QString>`,
     1,000 ids), so a track costs at most one extra request per session.
   - **Why at resolution, not parse time:** a browse page has hundreds of
     rows, and one `next` per row is not acceptable. At resolution there
     is exactly one, it is cached, and it runs before `player` on the
     Critical priority.
   - **Why not always use ATV ids from search:** albums, home, radio and
     user playlists hand us whatever the uploader linked.
   - **Setting:** `preferAudioTrack` (default `true`). Some users want
     the video edit.
   - **Diagnostics:** `provider.lastCounterpart: "atv"|"none"|"skipped"`.

2. **Explicit-version preference.**
   - Album pages carry an "Other versions" carousel (the
     `musicCarouselShelfRenderer` titled "Other versions", whose tiles
     carry the explicit badge). The parser exposes it as section
     `role:"otherVersions"`, detected by renderer position next to the
     album header, not by the English title.
   - Setting `contentVersion` (`explicit` default | `clean`).
   - The `playCollection` and download enumerators, when given an album
     whose explicit flag differs from the preference, switch to the
     matching other version first.
   - The frontend can show a version picker later.

3. **Restricted mode stays off.** We send `context.user` empty (no
   `lockedSafetyMode`), so YouTube's Restricted Mode is not engaged.
   Never send `lockedSafetyMode:true`. Keep the empty object; Kopuz
   sends `false` explicitly, so either works.

**Investigation result (2026-12-14, 3 paced live requests): part 1's
hypothesis is disproved for the album case.**
- `next` with `{videoId:<OMV>, isAudioOnly:true}` (anonymous WEB_REMIX)
  returned a single plain `playlistPanelVideoRenderer` for the same OMV
  id. There was **no** `playlistPanelVideoWrapperRenderer` and no
  `counterpart`.
- The album's own audio playlist (`OLAK5uy_…`, from the header's Play
  button), played through `next`, returned the **same 14 video ids** as
  the album rows, all `MUSIC_VIDEO_TYPE_OMV`, in the same order.
  YouTube Music itself plays these ids, so an OMV-typed album row is the
  official behaviour, not our bug.
- A different album's audio playlist was all `ATV`. Labels differ in
  what they upload.

Revised plan:
- **Do not build part 1** (counterpart swap) until a concrete censored
  track is identified.
- Treat **part 2** (explicit vs clean editions) as the leading
  hypothesis.
- Next step:
  1. Get the exact track (title, artist and video id from
     `queueWindow` / `diagnostics`) from the user.
  2. Compare it with music.youtube.com in a browser: is it the same id,
     and does it have an explicit badge?
  3. Classify it as clean edition (part 2), region or label edit (not
     fixable, report it), or a different id from the official app's
     choice (then revisit part 1 with that evidence).

**Original investigation plan (kept for reference):**
- `next` with `isAudioOnly:true` for the Discovery OMV id
  (`FGBhQbmPwH8`): record whether `counterpart` exists and its shape.
- One album known to have clean and explicit editions.
- Hand-author fixtures from both.

**Acceptance:**
- Unit: counterpart parse; preference on and off; the
  "no counterpart → original" fallback.
- Driver: a fake `next` maps an OMV id to an ATV id, and the player
  request receives the ATV id. With `preferAudioTrack=false` it receives
  the OMV id.
- Live: the Discovery album's track 1 plays the ATV, checked through
  `diagnostics.provider.lastCounterpart` and a duration match with the
  album row.

---

### WP-10: download manager

**Already built:** `remuxToFile` (src/remux.cpp), a blocking stream-copy
with verification, unit-tested.

**Components:**

```
Service (main)
 ├─ DownloadManager (main thread; QObject; single writer of download state)
 │    ├─ queue: std::deque<JobId>, jobs: QHash<JobId, Job>, byTrack: QHash<QString, JobId>
 │    ├─ index: DownloadIndex (in-memory map trackId -> Entry, persisted JSON)
 │    ├─ resolver: std::function (the service's provider resolve, with quality)
 │    └─ QThreadPool _workers (maxThreadCount = downloadConcurrency, 1..4)
 └─ resolver for playback consults DownloadManager::localSource(trackId) first
```

**Job lifecycle (a state machine, main thread only):**

```
queued -> resolving -> transferring -> finalizing -> done
   \-> cancelled (any state)        \-> failed{code,message,retryable}
```

```cpp
struct DownloadJob {
    quint64 id;                 // unique, never reused (JobId)
    Track track;                // stable identity + tags
    enum class State { Queued, Resolving, Transferring, Finalizing, Done, Failed, Cancelled } state;
    double progress = 0;        // 0..1, written from posted worker updates only
    std::shared_ptr<std::atomic<bool>> cancel = std::make_shared<std::atomic<bool>>(false);
    quint64 resolveToken = 0;   // provider resolution token (cancelResolution)
    int attempts = 0;           // transport retries used (max 1)
    ProviderError error;
    QString finalPath;
};
```

**Flow for one job:**
1. `pump()` starts queued jobs while `active < concurrency`.
2. Resolve with the download quality. Add an optional
   `std::optional<QualityPolicy>` parameter to `Provider::resolveSource`;
   when unset the provider's playback policy applies. Downloads pass
   `Automatic` for `best` and `BandwidthConscious` otherwise.
3. Compute the target path (below), then `targetPath + ".part"`.
4. Run on the pool:
   ```cpp
   _workers.start([this, id, src, part, container, tags, dur, cancel] {
       auto r = remuxToFile(src, part, container, tags, dur, *cancel,
           [this, id](double p) { QMetaObject::invokeMethod(this, [this,id,p]{ onProgress(id,p); }, Qt::QueuedConnection); });
       QMetaObject::invokeMethod(this, [this, id, r] { onTransferDone(id, r); }, Qt::QueuedConnection);
   });
   ```
5. `onTransferDone`, keyed by job id (ignored if the job is gone or
   cancelled):
   - ok: rename `.part` to final with `QFile::rename`, falling back to a
     `QSaveFile` copy on EXDEV; record in the index (saved debounced);
     optional lyrics (WP-11); state Done.
   - `transport-interrupted` or `verify-failed` with `attempts == 0`:
     re-resolve (the URL may have expired), attempt again.
   - `source-access-denied`: Failed, not retryable (boundary).
   - cancelled: delete `.part`.
6. The destructor sets every cancel flag, `_workers.waitForDone()`, and
   removes stray `.part` files.

**Paths:**

```cpp
QString component(QString s, const QString &fallback) {
    s.replace(QRegularExpression("[/\\\\\\x00-\\x1f\\x7f]"), "_");   // separators, controls
    s = s.trimmed(); while (s.startsWith('.')) s.remove(0, 1);       // no hidden/relative
    if (s.isEmpty()) s = fallback;
    return s.left(120);                                              // filesystem limits
}
// <downloadDir>/<Artist>/<Album>/<Title>.<ext>; collision with a different
// trackId -> "<Title> [<videoId>].<ext>". Album missing -> "Singles".
```

The final path must canonicalize inside `downloadDir`
(`QFileInfo::canonicalFilePath().startsWith(root + '/')`) before any
write, which defeats symlinked artist or album folders.

**Index (`<stateDir>/downloads.json`):**

```json
{"version":1,"items":[{"id":"<videoId>","path":"/abs/file.opus","codec":"opus",
  "bytes":3966494,"durationSec":237.8,"completedAt":"2026-12-14T03:00:00Z",
  "track":{...compact Track json...}}]}
```

- Why JSON and not SQLite: a few thousand rows, read once at start,
  written rarely and atomically (`QSaveFile`), and readable by humans
  for recovery. The browse cache already shows the SQLite worker's
  complexity is not needed here.
- At start: load it and drop entries whose file is missing (lazily, on
  first use, to keep startup cheap).

**Offline playback** (the service resolver, before the provider):

```cpp
if (auto local = _downloads.localSource(track.id)) {   // exists + inside downloadDir
    done(local, {});                                     // SourceDesc{file://, trustedLocal, seekable}
    return {};
}
```

**Settings** (`settingsSet`, validated and persisted):
- `downloadDir`: absolute, writable, created on demand; default
  `QStandardPaths::writableLocation(MusicLocation) + "/YouTube Music"`.
- `downloadQuality`: `best` | `bandwidth-conscious`.
- `downloadLyrics`: bool, default true.
- `downloadConcurrency`: 1–4, default 2.

**IPC:**

| Command | Reply |
|---|---|
| `download{tracks:[Track...]}` | `{queued, skipped:[{id,reason}]}` (already downloaded, or queue full at 5,000) |
| `downloadCollection{kind, browseId}` | enumerates like `playCollection`; reuse a generic `enumerateCollection(BrowseRequest, maxTracks, deadline, cb)` extracted from `Service::fetchCollection`, so both share one bounded walker |
| `downloads{offset, limit}` | `{counts:{queued,active,done,failed}, active:[...], queued:[...], failed:[...], done:{total, items:[...] window}}` |
| `downloadCancel{trackId?}` | all when `trackId` is absent |
| `downloadRemove{trackId, deleteFile}` | |
| event `downloadsChanged{counts, changed:[{trackId,state,progress}]}` | coalesced 250 ms |

Browse annotation: the service adds `downloaded:true` to items whose id
is in the index, inside the browse settle path (one hash lookup per
item; pages are at most 1,000 items).

**Why this shape:**
- The manager is single-threaded (main), so no locks.
- Workers only run the pure blocking remux, so cancellation is one
  atomic.
- The progress rate is bounded by remux (1% steps).
- Resolve-then-transfer per job keeps URLs fresh (they expire) and lets
  the provider's denial rules apply unchanged.

**Acceptance:** a driver section with a fake player and media server:
- two downloads complete in parallel;
- ffprobe tags and duration match;
- cancel mid-transfer leaves no `.part`;
- 403 fails once with no retry;
- a transport cut retries once and then succeeds;
- offline playback works with the media server shut down;
- a restart keeps the index.

Live: download two real tracks and decode them back fully.

---

### WP-11: lyrics, automatic and saved

**Already built:** `LyricsWorker` (its own thread and network manager),
the `lyrics{...}` IPC, and `vb::lyrics::toLrc`.

**Components:**

```
Service (main)
 └─ LyricsManager (main thread; owns the worker QThread moved out of Service)
      ├─ cache: QCache<QString trackKey, QJsonObject> (128 entries, cost = bytes, 8 MiB)
      ├─ negative cache: QHash<trackKey, deadline> (6 h for "none")
      ├─ inflight: QHash<trackKey, QList<Callback>>      (coalesced)
      └─ current: {trackKey, generation, status, lyrics}  (the current-track state)
```

The track key is the YouTube id when present, else
`lower(artist)|lower(title)|round(duration)`.

**Current-track automation:**
- The service already publishes snapshots on track change. Add a hook:
  `if (snap.track.id != _lyrics.currentKey()) _lyrics.trackChanged(track)`.
- `trackChanged` bumps the generation, sets status `loading`, emits
  `lyricsChanged`, then tries in order:
  1. the local sidecar (`<downloaded path>.lrc` / `.txt`), read through
     `classify`, on the pool (file I/O);
  2. the caches;
  3. the worker.
- A completion applies only if `generation` still matches.

**IPC and events:**
- `lyrics{}` (no args): the current-track state.
- `lyrics{title, artist, album, durationSec}`: on demand (exists).
- `lyricsSave{}` → `{path}`.
- `lyricsChanged{trackId, status, lyrics?}`. Lines are included only
  when `ready`, so the event stays under 64 KiB.

**Saving:**
- Synced lyrics produce `toLrc(...)` with `[ti]/[ar]/[al]/[length]`
  tags; plain lyrics produce a `.txt`.
- The path is beside the downloaded file, else the WP-10 layout with
  `.lrc`.
- Written with `QSaveFile`. Never overwrite an existing user-edited
  sidecar unless the content differs and `force:true` is given.

**Setting:** `lyricsAuto` (default true). When false, only on-demand
requests are served.

**Why:**
- Lyrics are a per-current-track fact with exactly one owner
  (LyricsManager); the frontend projects it.
- The sidecar comes first so offline and edited lyrics win.
- Coalescing prevents duplicate lookups when the UI and automation ask
  at once.

**Acceptance:**
- Driver: a fake lrclib (`VB_YT_MUSIC_LYRICS_BASE`); a track change
  emits loading then ready; a fast A→B→A switch never shows A's lyrics
  on B.
- `lyricsSave` writes a valid LRC that round-trips through `parseLrc`.
- An existing sidecar is used without any request.

---

### WP-12: Google account (library, liked, playlists, history)

**Status: done (fake-verified; the user's live check below is
pending).** Deviations/simplifications recorded against the design
text that follows: the verified flag reaches the provider via
`setSessionVerified(bool)` (snapshot `authenticated` means
probe-verified, while `capabilities.account` reports an installed
session); sign-out/invalid clear the whole browse cache with an
epoch fence instead of a namespace-prefix delete (cache keys are
SHA-256 hashes with no namespace column); an invalid verdict keeps
the session in `AccountManager` but the provider drops it; only
the base signing label is sent, with the 3P value as signing input
when no 1P value exists; `signIn` replies immediately as
`verifying` and the verdict republishes asynchronously; the
signed-header literals live only in `account.cpp::signingHeaders`
(`provider.cpp` applies pairs generically on WEB_REMIX metadata
only, so the playback-path files never name credential headers);
`signInAvailable` is true for innertube (frontend account UI);
library liked is browse-only
(`playCollection` unchanged).

**Seams already present:** `accountNamespace()` in the cache key,
`ProviderCapabilities` account fields, and the single request builder
`innertubeRequest()`.

**Components:**

```
AccountManager (main thread; single owner of the signed-in identity)
 ├─ SecretStore (QtDBus Secret Service client; plain session; no new dependency)
 ├─ Session { QByteArray cookie; QByteArray sapisid; QString accountHash; quint64 generation; }
 └─ state: signedOut | verifying | signedIn{displayName?} | invalid
InnerTubeProvider
 └─ setSession(std::shared_ptr<const Session>)   // immutable snapshot; swap on change
```

**Credential intake:** IPC `signIn{cookie}`. The user pastes the
`Cookie` header from their own browser's request to music.youtube.com
(developer tools). We never read browser profiles. Validation:
- the string contains `SAPISID` or `__Secure-3PAPISID`;
- at most 16 KiB;
- no CR or LF.

The cookie is never echoed back, logged, or written to settings, SQLite
or diagnostics.

**Storage:** Secret Service over QtDBus.
- `OpenSession("plain")`, then `CreateItem` with the attributes
  `{application: vibranium-yt-music, kind: innertube-cookie}`.
- Load at startup with `SearchItems` and `GetSecrets`. Unlock prompts
  are handled by following the `Prompt` path.
- No keyring available: session-only mode, reported as
  `account.persistence:"session"`.
- Why not libsecret: a QtDBus client is about 200 lines and adds no
  dependency. The protocol is stable and documented (freedesktop Secret
  Service API).

**Request signing:** the only change to the request path is in
`innertubeRequest()`.

```cpp
if (session && profile.clientName == "WEB_REMIX") {
    const qint64 ts = QDateTime::currentSecsSinceEpoch();
    const QByteArray origin = "https://music.youtube.com";
    const QByteArray hash = QCryptographicHash::hash(
        QByteArray::number(ts) + ' ' + session->sapisid + ' ' + origin, QCryptographicHash::Sha1).toHex();
    req.setRawHeader("Cookie", session->cookie);
    req.setRawHeader("Authorization", "SAPISIDHASH " + QByteArray::number(ts) + '_' + hash);
    req.setRawHeader("X-Goog-AuthUser", "0");
    req.setRawHeader("X-Origin", origin);
}
// VISIONOS player requests stay anonymous: the client ignores cookies and
// authenticated WEB_REMIX formats need deciphering (excluded, §10.1).
```

- Add the 1P/3P hash variants exactly as research §1.3 describes, when
  the corresponding cookies exist.
- The HTTP scheduler dedupes by body hash. Add `accountHash` to the
  dedupe key so anonymous and authenticated requests never share
  replies.

**Session verification:** `browse VLLM`.
- A `musicPlaylistShelfRenderer` with rows means `signedIn`.
- A sign-in prompt or `responseContext...logged_in == "0"` means
  `invalid`.
- Anything else means `unknown`: keep the session and retry later.
- Run at sign-in and once per daemon start. Never retry in a loop.

**Library surfaces** (existing walker, new browse kinds):

| kind | browseId | notes |
|---|---|---|
| `library` sub=`liked` | `VLLM` | liked songs (`playCollection`-able) |
| `library` sub=`playlists` | `FEmusic_liked_playlists` | the user's and saved playlists |
| `library` sub=`albums` | `FEmusic_liked_albums` | |
| `library` sub=`artists` | `FEmusic_library_corpus_track_artists` | |
| `history` | `FEmusic_history` | sections by day ("Today", "Yesterday") |

Capabilities become `privateLibrary:true`, `historySync:true` and
`authenticatedBrowse:true` only after verification.

**Account transitions:** sign-out, or `invalid`, increments
`Session.generation`. Then:
- the provider drops its session pointer;
- the service fails pending account reads with `superseded`;
- the browse cache namespace for that account is cleared through a
  `Store` method keyed by the namespace prefix;
- the secret is deleted on explicit sign-out;
- capabilities republish.

Late completions carry the generation they started with and are dropped
on mismatch.

**Why:**
- Cookies are the only working sign-in for YouTube Music today: OAuth
  is broken (ytmusicapi #813), and yt-dlp removed it.
- Pasting is the user's explicit, minimal-trust act. Reading browser
  profiles is excluded.
- Playback stays anonymous by design, so sign-in can never break
  playback.

**Acceptance:**
- Unit: SAPISIDHASH known-answer test; cookie validation; session-probe
  classification with fixtures (signed in, signed out, unknown).
- Driver: a fake server asserts that signed headers appear only on
  WEB_REMIX requests and never on `player`; sign-out clears namespaced
  cache entries; a stale completion after sign-out is ignored.
- **The user's live check:** sign in; then Liked, Playlists and History
  are non-empty; sign out; then they are rejected with
  `authentication-required`. Agents must not run this.

---

### WP-13: artist bio fallback

**Component:** `ArtistInfoService` (main thread), using the existing
`HttpScheduler` at `Visible` priority. It is a separate provider-agnostic
module, `src/artistinfo.{h,cpp}`, with pure parsers.

**Flow:** IPC `artistInfo{browseId, name}`.
1. The YouTube info from the cached artist page, or a browse.
2. If the description is empty, Wikipedia:
   - `GET https://en.wikipedia.org/w/rest.php/v1/search/page?q=<name>&limit=5`;
   - choose the first result whose `description` matches
     `/(band|musician|singer|rapper|DJ|producer|duo|group|composer)/i`
     (pure `pickWikipediaArtist`);
   - `GET /api/rest_v1/page/summary/<key>` → `extract`;
   - attribution: `descriptionSource:"wikipedia"`,
     `descriptionUrl:<content_urls.desktop.page>`, and
     `descriptionLicense:"CC BY-SA 4.0"`.
3. Optional MusicBrainz (`/ws/2/artist?query=...&fmt=json`, User-Agent
   required) for `country`, `lifeSpan`, `type`, `genres` (tags). It needs
   no key, but is limited to 1 request per second; serialize through a
   one-slot queue.

**Cache:** the SQLite browse cache under the key
`["artist-info-v1", browseId]`, with a 7-day TTL. It is public data, so
no account namespace.

**Why:** Wikipedia's REST API is keyless, stable and attributed;
MusicBrainz adds structured facts. Both are free text, so the
`description` field stays plain text, never HTML.

**Acceptance:** unit tests for the pickers with fixture JSON; a driver
check with a fake Wikipedia base (`VB_YT_MUSIC_WIKI_BASE`); a live check
for one artist without a YouTube description.

---

### WP-14: MPD player onto `native/lib/lyrics`

**Mechanical.** In `apps/mpd-player`:
- include `../../lib/lyrics/build.mk`;
- add `../../lib/lyrics` to `COMPONENT_SOURCE_PATHS`;
- replace `#include "lyrics.h"` with `<vb/lyrics/lyrics.h>` and the
  namespace `vb::mpd::lyrics` with `vb::lyrics`;
- delete `src/lyrics.*`;
- move its lyrics unit tests into a library test target.

Acceptance: the MPD player's suites pass unchanged.

---

### WP-18: driver coverage for the 2026-12-14 surfaces

Add `section_browse_surfaces` to `yt-music-native.py`, with a loopback
fake serving `live-explore.json`, `live-radio.json`, `live-suggestions.json`
and `live-artist.json`. Assert:
- page items carry `params`; `more` targets exist;
- a radio continuation goes to `/next` with the queue flags;
- `suggest` supersession: two quick suggests settle the first as
  `superseded`;
- artist `info.monthlyListeners`;
- invalid page ids are rejected locally (no request reaches the fake).

---

### WP-15: frontend (for the UI assignment)

Contracts to consume are listed in ARCHITECTURE.md "Frontend-facing
contract". The UI must:
- treat `info`, item extras and `more` as optional;
- send `params` back verbatim;
- never construct browse ids.

### WP-19: account writes (like, playlists, library, subscriptions)

**Status (2026-12-14): implemented as designed below.** The IPC
contract is in ARCHITECTURE.md ("Account writes").
- **Additions to the design:** `historyRemove` (the `feedback`
  endpoint with history-row tokens), `addPlaylist` and `move` in
  `playlistEdit`, and `sourcePlaylistId` in `playlistCreate`.
- **Open:** the owner's live acceptance procedure at the end of this
  section. Wire shapes follow ytmusicapi and have not been exercised
  against the live service, because agents must not write to the
  owner's account.
- **Stale-page fence:** a confirmed write deletes the changed cache
  keys and bumps `_cacheEpoch`. A browse that was in flight still
  replies, but cannot store its possibly pre-write page.

**Feasibility.** The same signed WEB_REMIX requests that read the
library also write to it: the official web client does exactly this,
and ytmusicapi has implemented it for years. Everything is a `POST` to
`youtubei/v1/...`, signed exactly as in WP-12 (`signingHeaders`). It is
the user's own account acting on the user's explicit command, so there
is no boundary issue. It needs a **verified** session; anonymous writes
are impossible.

**Endpoints** (body = `context` + fields; cross-check with ytmusicapi
`mixins/library.py`, `mixins/playlists.py` before implementing):

| Action | Endpoint | Body |
|---|---|---|
| like / dislike / clear a song | `like/like`, `like/dislike`, `like/removelike` | `{target:{videoId}}` |
| save / unsave album or playlist to library | `like/like`, `like/removelike` | `{target:{playlistId}}` (album: its `OLAK5uy_…` audio playlist id, from the album header Play button) |
| create playlist | `playlist/create` | `{title, description, privacyStatus: PRIVATE\|UNLISTED\|PUBLIC, videoIds?:[...]}` → `{playlistId}` |
| edit playlist | `browse/edit_playlist` | `{playlistId (no "VL"), actions:[...]}`, see below |
| delete playlist | `playlist/delete` | `{playlistId}` |
| subscribe / unsubscribe artist | `subscription/subscribe`, `subscription/unsubscribe` | `{channelIds:[UC…]}` |

Playlist edit actions:
- `{action:"ACTION_ADD_VIDEO", addedVideoId, dedupeOption:"DEDUPE_OPTION_SKIP"}`;
- `{action:"ACTION_REMOVE_VIDEO", setVideoId, removedVideoId}`;
- `ACTION_SET_PLAYLIST_NAME`, `..._DESCRIPTION` and `..._PRIVACY`;
- `ACTION_MOVE_VIDEO_BEFORE`.

**Parser additions (pure, fixture-tested; reads only):**
- Track rows expose `setVideoId`, from
  `playlistItemData.playlistSetVideoId`. Removal and reordering need it.
- Items expose `likeStatus` (`LIKE` | `DISLIKE` | `INDIFFERENT`), from
  the row menu's `likeButtonRenderer` / toggle service items.
- Playlist `info` exposes `editable`: the header's edit button is
  present only for owned playlists.
- Album and playlist `info` expose `inLibrary` and the library target
  id.

These are visible only in signed-in responses. Capture them by asking
the owner, never with agent credentials.

**Architecture:**
- `Provider::mutate(const Mutation &, callback)`. `Mutation` =
  `{kind, target ids, fields}`, built and validated by a pure
  `innertube::mutationBody(...)` that is unit-tested against
  known-shape bodies. The provider sends at Critical priority and only
  when `_session && _sessionVerified`; otherwise it fails with
  `authentication-required`.
- **Never auto-retry non-idempotent writes** (create, add to playlist).
  Idempotent ones (set like status, subscribe) may retry once on a pure
  transport error.
- **Rate limit:** writes go through a token bucket (5 burst,
  1 per second refill), so a UI bug cannot hammer the account.
- **IPC:**
  - `like{videoId, status:"like"|"dislike"|"none"}`;
  - `librarySave{target, saved}`;
  - `playlistCreate{title, description?, privacy?, videoIds?}` →
    `{playlistId}`;
  - `playlistEdit{playlistId, add?:[videoId], remove?:[{videoId, setVideoId}], title?, description?, privacy?}`;
  - `playlistDelete{playlistId}`;
  - `subscribe{channelId, subscribed}`.

  Each replies after the server confirms. Then the service:
  - invalidates the affected cache entries: liked songs (`VLLM`), the
    playlist, `FEmusic_liked_playlists`, `FEmusic_liked_albums` or the
    artist page;
  - publishes `libraryChanged{scopes:[...]}`, so open views re-browse.
- **Optimistic UI** is the frontend's choice. The backend reports only
  confirmed state.
- **Diagnostics:** `account.writes{ok, failed, lastError}`. Never
  bodies, never ids.

**Tests:**
- Unit: bodies for every mutation, and validation that rejects
  malformed ids.
- Driver (fake server):
  - signed headers on writes;
  - no write while unverified;
  - the rate limiter;
  - cache invalidation, so a re-browse after `like` hits the server;
  - no retry of `playlist/create` after a cut.

**Owner acceptance (agents must not write to the account):**
- Create a private playlist named `vb-test`; add 2 songs; rename it;
  remove 1; delete the playlist.
- Like and unlike one song, and check that liked songs reflect it.

### WP-20: intermittent media 403 (owner decision)

**Status: implemented (owner-approved 2026-12-14).** Option 2 below
is the shipped rule (§10.1 exception, ARCHITECTURE "Source
recovery"); the options text is kept for the decision record.

**Evidence:** PROVIDER-RESEARCH §10.3. A googlevideo URL that was just
issued is sometimes refused at byte 0, while a fresh resolution of the
same track minutes later works. Today this is final for that attempt
(the §10.1 rule: "no URL re-rolling after a denial"). The user sees
"The media source refused access".

**Options:**
1. **Keep it final** (current). This is the strictest reading of the
   boundary; the user presses Play again.
2. **One fresh resolution, at open only.** On a 403 before the first
   decoded byte, re-resolve once, with the same client and a 1–2 s
   delay, for that one track attempt. It is never repeated, never
   applied mid-stream (range gates stay final), and never uses another
   client or identity.

   Count it in `diagnostics.media.openRetries`. If the second attempt
   is also refused, the failure is final.

   This is what a user pressing Play again does, automated once. It
   does not change identity or circumvent anything. It does relax the
   rule we set, so **it needs the owner's explicit yes**.

**Implementation, if approved:**
- In `Playback`, the open-failure path for `FailKind::AccessDenied`
  when `positionSec == 0` and `segmentRecoveries == 0` calls the
  existing `renewSource()` once, behind a flag.
- In `DownloadManager`, the same rule on `source-access-denied` with
  `attempts == 0`.
- Update §10.1, MAINTENANCE.md and the static guard text.

### WP-23: browser cookie import (assessment only; not implemented, owner asked)

**Question:** should Vibranium extract the YouTube cookie from detected
browsers (Chromium, Firefox, Brave, …) automatically?

**Feasibility:** yes. yt-dlp's `--cookies-from-browser` does exactly
this:
- Firefox: an unencrypted `cookies.sqlite`.
- Chromium-family on Linux: AES-128-CBC values whose key is in the
  Secret Service (`Chrome Safe Storage`) or the fixed `peanuts` key;
  newer versions use app-bound v20 encryption on Windows only.
- Locked databases: copy them first.

**Assessment:** suitable only as an **explicit, user-initiated
import**, never automatic:
- **Scope of access.** Reading a browser profile means reading every
  cookie of every site, and decrypting Chromium's store reads the
  browser's keyring secret. A narrow query for `.youtube.com` still
  requires holding the whole database and the key.
- **Session coupling.** Google rotates and binds cookies (`__Secure-*PSIDTS`
  rotation, device-bound session credentials rolling out in Chrome).
  An extracted copy used from a second client tends to log the browser
  out, or to be invalidated within days. ytmusicapi and yt-dlp document
  this breakage.
- **Fragility.** Each browser's profile layout and encryption changes
  independently: Flatpak and Snap paths, multiple profiles, v10/v11/v20
  formats. That is a maintenance surface larger than the rest of the
  account feature.
- **Policy.** The original assignment forbade reading browser profiles.
  Changing that is the owner's decision.

**If the owner wants it:** a `signInFromBrowser{browser, profile}`
command that runs once on an explicit click.
- **Steps:** list detected profiles; read only the `.youtube.com` row
  set from a temporary copy; pass the result through the existing
  `signIn` validation; discard the copy; never retain any other
  cookie.
- **Rules:** Firefox first (no decryption). Chromium only through the
  Secret Service with the user's consent prompt.
- **Tests:** synthetic profile fixtures. Never test against real
  profiles.

## Out of scope permanently (boundary)

These are excluded by the §10.1 boundary, not because they are unsolved:
- PO tokens or BotGuard;
- `signatureCipher` or `n` solving, and any embedded JS engine;
- SABR;
- cookies or browser-profile access;
- proxies or IP rotation;
- age, region or made-for-kids bypass clients;
- downloading through any path other than the authorized plain URL the
  player already returns (downloads themselves are WP-10).
