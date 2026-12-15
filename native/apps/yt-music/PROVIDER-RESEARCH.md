# YouTube Music provider research — feasibility, upstream findings, adapter design

This document records the provider research behind `vb-yt-music`. The
[backend architecture](ARCHITECTURE.md) describes the implementation and
its verified limits.

- **§0** is the current feasibility verdict (2026-12-14), with its
  evidence.
- **§9** records the live observations of the anonymous metadata path
  and the parser rules derived from them.
- **§1–§8** are the original 2026-12-13 research snapshot, kept as a
  historical record. Corrections to it are marked inline.

**Clean-room note:** Kopuz (`Kopuz-org/kopuz`) is EUPL-1.2. No Kopuz code, comments
beyond short factual identifiers, fixtures, or test data were copied into this
repository. This document records only facts and concepts (endpoint paths, renderer
names, header names, payload shapes) that are also observable in the public web
client and in ytmusicapi. The JSON files in `fixtures/` were hand-authored and are
synthetic (see §7 and §9.3). File references below point at the upstream paths so
a reviewer can re-check a claim; they are citations, not imports.

## 0. Feasibility verdict (2026-12-14, official-interfaces constraint)

> Superseded the same day for implementation purposes by §10: the owner
> accepted undocumented-interface use, provided actual access controls
> are respected. §0 remains accurate about *official* interfaces.

**Verdict: anonymous metadata is usable; authorized native playback is
blocked.** No officially supported or authorized interface delivers
YouTube or YouTube Music audio to a native, non-browser decoder.
`vb-yt-music` therefore reports playback as an unsupported provider
capability (`playback-unsupported`, reason `no-authorized-source`) and
makes no media request of any kind.

### 0.1 Official interfaces (documented)

The facts below come from public Google documentation, read on
2026-12-14 without contacting any Google service endpoint.

- **No YouTube Music API exists.** The list of YouTube APIs at
  <https://developers.google.com/youtube/apis> contains the IFrame
  Player API, Data API, Analytics/Reporting, Content ID, Playables and
  Cobalt. None of them delivers music.
- **YouTube Data API v3 is metadata only.** `videos` has no stream or
  media field; `player.embedHtml` is an `<iframe>` for the embedded
  player. Requests need a Google Cloud project with an API key or OAuth
  client. The quota includes 100 `search.list` calls per day (June 2026
  revision history). The API Services Terms §16.3 grant "no rights or
  licenses … to reproduce or distribute audiovisual content".
- **YouTube API Services Developer Policies**
  (<https://developers.google.com/youtube/terms/developer-policies>):
  - III.D.7: "You must not use undocumented APIs without express
    permission."
  - III.I.7: you must not "separate, isolate, or modify the audio or
    video components" of YouTube content.
  - III.I.9: no "background player".
  - III.E.1: no downloading, caching or offline copies.
  - III.I.14: no "technology other than YouTube API Services to access
    … any portion of any YouTube audiovisual content".
  - III.E.6: no scraping.
- **The embedded/IFrame player is the authorized playback surface for
  third parties.** It requires a browser (`postMessage`), a visible
  viewport of at least 200×200 px with no overlays (Required Minimum
  Functionality), and no background or audio-only use. Some videos
  refuse embedding (errors 101/150). Its audio never reaches an
  application's own decoder.
- **YouTube Premium background play and downloads exist only in the
  official apps.** Support pages 7437614 and 9266556 say Premium
  benefits "are not currently supported … in other apps or services".
- **OAuth for installed apps** is the loopback redirect with PKCE (OOB
  and custom URI schemes are retired); the device flow is also
  available.
  - Both allow `youtube` and `youtube.readonly`.
  - Unverified apps are limited to 100 new users.
  - Projects in "Testing" status get refresh tokens that expire in
    7 days.
  - No scope grants media access.
- **PO tokens, BotGuard and SABR have no official documentation.**
  Only third-party sources (yt-dlp, BgUtils) describe them, as
  anti-abuse attestation.

### 0.2 Maintained clients (source-inspected, 2026-12-14)

Read from source without running any of it:

| Project (version, commit) | Metadata | Playback | Technique |
|---|---|---|---|
| Kopuz v1.2.1, `9cb29f8` | InnerTube `WEB_REMIX` | `VISIONOS` plain URLs → `VISIONOS` + BotGuard PO token; signed in: `WEB_REMIX` + base.js sig/n solved in embedded V8 | client spoofing, deciphering, attestation; cookies read from browser profiles |
| ytmusicapi 1.12.4, `28e00dd` | InnerTube `WEB_REMIX` | none (`get_song` returns ciphered `streamingData`; FAQ points to youtube-dl) | undocumented, metadata only; OAuth needs a user-supplied TV client and is reported broken (issue #813) |
| pear-desktop v3.12.1, `5ef196f` (formerly th-ch/youtube-music) | official web app | official web app in Electron | browser (its optional downloader plugin uses attestation and spoofing) |
| ytmdesktop v2.1.0, `76c2f49` | official web app | official web app in `WebContentsView` | browser |
| yt-dlp 2026.12.12, `43f6de4` | InnerTube | default clients `tv_samsung` and `visionos`; EJS/Deno for sig/n; PO tokens via plugins | spoofing, deciphering |
| Metrolist v14.1.0 / innertubex `96a4731` | InnerTube `WEB_REMIX` | about 30 spoofed client profiles, SABR/UMP, native sig/n | spoofing, deciphering, attestation |
| Musify 10.8.1, `79c1f48` | youtube_explode | `visionOs` then `android`; free public proxies when blocked | spoofing, proxy rotation |
| Kaset v0.15.0, `23ed2db` (macOS) | InnerTube `WEB_REMIX` | hidden `WKWebView` on music.youtube.com | browser |

Every maintained client that plays natively uses client-identity
spoofing, player-code deciphering or attestation-token minting. All
three are prohibited for this project. The only playback paths without
circumvention run the official web app inside a browser engine.

### 0.3 Root cause of the former blocker

The previous resolver sent anonymous `player` requests as the `VISIONOS`
client: an Apple Vision Pro app identity with a fabricated version
(`19.05.1`). The tuple used upstream is `1.02`, with a RealityDevice
model and visionOS 26.5. The recorded HTTP 404 responses are consistent
with that malformed tuple, but correcting it would not help: presenting
another product's client identity to obtain media URLs is client
spoofing (an unsupported access model), not an authorized interface.
The `WEB_REMIX` `UNPLAYABLE` answers are the web client's own gate. Its
media requires executing player JavaScript and BotGuard attestation.
The resolver was **removed** (§0.5), not repaired.

### 0.4 Candidate approaches

| Approach | Classification | Basis |
|---|---|---|
| Data API v3 | viable with limitations, for metadata only; no audio | documented; needs a developer project and quota; no albums or YouTube Music structure |
| Anonymous InnerTube metadata (current) | viable with limitations | live-verified (§9). Undocumented interface: Developer Policies III.D.7 and the Terms of Service automation clause apply. This is a product risk decision that predates this work and remains with the owner. |
| InnerTube `player` + any client tuple | unsupported / blocked | client spoofing, deciphering or attestation; policies III.I.7, III.I.14, III.E.1 |
| Third-party proxies (Piped/Invidious, public proxies) | blocked | proxying and identity masking; they rely on the same circumvention |
| IFrame player in a webview | requires a different playback architecture | browser runtime, visible 200×200 player, no background or audio-only, embed refusals; audio bypasses FFmpeg/PipeWire |
| Official music.youtube.com in an embedded browser | requires a different playback architecture | persistent web runtime; the user signs in to Google inside it; ads and subscription rules apply; audio bypasses the native engine |
| OAuth with Data API scopes | requires authentication, metadata only | at most private playlists and likes; never streams; needs a registered client and verification |
| YouTube Music Premium | requires subscription and the official apps | no third-party access |

### 0.5 What the backend does now

- **InnerTube provider:** anonymous browse and search only.
  `resolveSource` fails synchronously with `playback-unsupported`
  (provider scope, not retryable) and sends no request. It never falls
  back to anything.
- **Capabilities** are published in every snapshot, so the frontend
  disables playback intents instead of issuing doomed requests.
- **Native engine:** unchanged and still verified with the fixture
  provider's local and HTTP sources.
- **Authentication:** not implemented. It would unlock no playback, and
  its only benefit (private library metadata) needs a registered Google
  Cloud OAuth client plus a separate Data API provider. That is a
  product and account-architecture decision (see ARCHITECTURE.md
  "Provider capability and authorization status").

### 0.6 Product alternatives (each needs an explicit decision)

1. **Metadata-only YouTube Music, as shipped now.** Browse, search and
   build queues; play nothing.
2. **Official playback surface.** Host music.youtube.com or the IFrame
   player in a QtWebEngine/WebKit view, with playback inside that
   runtime: a persistent browser dependency, a visible player, the
   provider's ads and subscription rules, no FFmpeg/PipeWire engine,
   and MPRIS bridged from page state. Kaset is the closest analogue.
3. **Different licensed source.** Keep the native engine and resolve
   tracks against a source that grants native delivery (local library,
   or a service with a licensed streaming API). Use YouTube Music
   metadata only for discovery.
4. **Written approval from YouTube** for native delivery (Developer
   Policies "express permission"). Not expected to be obtainable.

---
---

## 1. Kopuz architecture findings (2026-12-13 snapshot)

Repo: <https://github.com/Kopuz-org/kopuz> (default branch `master`, licence
EUPL-1.2 per the GitHub API record). The YouTube Music backend lives in
`daemon/server/src/ytmusic/`. Files inspected (blob URLs abbreviated to path under
`https://github.com/Kopuz-org/kopuz/blob/master/daemon/server/src/ytmusic/`):

| File | Role (concept level) |
|---|---|
| `mod.rs` | `YouTubeMusicClient` facade: anonymous vs cookie session, auth-only guards, `get_stream` delegation, liked-music streaming, session probe |
| `innertube.rs` | Raw HTTP transport: context builder, SAPISIDHASH signing, `post`/`browse`/`browse_continuation`/`player`/`visitor_id`, signed-out and abuse-block detection |
| `clients.rs` | InnerTube client identities (name/version/id/UA/login/signature flags); live `WEB_REMIX` version refresh |
| `cookies.rs`, `browser_sessions.rs`, `accounts.rs` | Reading a signed-in browser profile's cookies on the same machine; brand-account listing |
| `search.rs`, `browse/search.rs` | Track search (3 parallel filtered calls) and paged search with filter `params` |
| `browse.rs` (+ `browse/items`, `browse/shelves`) | Generic browse pages (`FEmusic_*`), continuations tagged with endpoint+visitor |
| `discover.rs` | Home feed, artist pages, album pages — hand-rolled parsers per surface |
| `playlists.rs` | Liked-songs / liked-playlists / public playlist walks |
| `mix.rs` | Radio/mix via `next`, counterpart (song⇄video) |
| `lyrics.rs` | Timed lyrics via the Android-music client, plain fallback via web |
| `player.rs` | Stream resolution fallback chain, quality/tier logic, retry classification |
| `decipher/mod.rs` | Running YouTube's own player JS challenges (sig/`n`) in a JS engine |
| `botguard/mod.rs` (+ `runtime`, `hosted`) | Minting content-bound PO tokens headlessly (desktop) or via a host WebView (Android) |

### 1.1 Transport (`innertube.rs`)

- Base: `POST https://music.youtube.com/youtubei/v1/{endpoint}?prettyPrint=false`
  for browse/search/next/suggestions/account endpoints. For `/player`, the
  `WEB_REMIX` client also uses the music host; other clients use
  `https://www.youtube.com/youtubei/v1/player?prettyPrint=false` (observed in
  `innertube::player`).
- **No API-key query parameter is sent by Kopuz at all** — no `?key=`, no
  `alt=json`. Contrast ytmusicapi (§2): anonymous requests there use `?alt=json`
  only, and *browser-authenticated* requests append a public web-client key
  (`YTM_PARAMS_KEY` in `ytmusicapi/constants.py`). That key is a Google web-client
  credential embedded in public clients; it is factual, not personal, but reusing
  it in a distributed third-party client carries credential-misuse and rotation
  risk (§5). **Our adapter should follow the Kopuz observation (no key) and treat
  "key required" as an unverified live-test question, not an assumption.**
- Every request body carries a context object built from the active client tuple:
  `context.client = {clientName, clientVersion, hl:"en", gl:"US", …}` plus
  per-client `osName/osVersion/deviceMake/deviceModel/androidSdkVersion` when the
  tuple defines them, and `context.user = {"lockedSafetyMode": false}`.
- Headers on metadata calls: `User-Agent` (per client tuple), `Content-Type:
  application/json`, `X-Goog-Api-Format-Version: 1`,
  `X-YouTube-Client-Name: <numeric id>`, `X-YouTube-Client-Version: <version>`,
  and for web clients `X-Origin: https://music.youtube.com` and
  `Referer: https://music.youtube.com/`.
- Visitor identity: `responseContext.visitorData` is returned on responses and can
  be fetched from `POST /youtubei/v1/visitor_id`. Kopuz persists one visitor id
  per identity (anonymous separate from signed-in) and replays it both as
  `X-Goog-Visitor-Id` header and `context.client.visitorData` on player calls.
  Anonymous continuation tokens are bound to the visitor they were issued to —
  Kopuz tags continuations with `{endpoint, visitor, token}` and replays the
  visitor, otherwise the next page comes back empty.

### 1.2 Client identities (`clients.rs`)

Kopuz keeps a small table of YouTube "clients", modelled on yt-dlp's public
`INNERTUBE_CLIENTS` record (the file says so explicitly; versions matched against
yt-dlp 2026.08.19 at time of writing). The three that matter:

| Client | Numeric id (`X-YouTube-Client-Name`) | Login | Stream URLs | Used for |
|---|---|---|---|---|
| `WEB_REMIX` | 67 | yes (cookies) | `signatureCipher` — needs player-JS deciphering | all metadata; signed-in (Premium) playback |
| `VISIONOS` | 101 | no | plain `url` present in `adaptiveFormats` | anonymous playback attempt |
| `ANDROID_MUSIC` | 21 | no (in Kopuz's table) | — | timed lyrics only |

Facts worth internalising:

- The **WEB_REMIX version is refreshed live**: Kopuz fetches
  `https://music.youtube.com/` (with `Cookie: SOCS=CAI` to skip the EU consent
  interstitial), reads `INNERTUBE_CLIENT_VERSION` from the page's `ytcfg`, falls
  back to `/sw.js_data`, and only then to a baked constant. Stale web versions
  degrade silently first (library pages with no shelves) before being refused.
  ytmusicapi instead synthesises `"1." + <today's date> + ".01.00"`
  (`ytmusicapi/helpers.py`). Both confirm: **clientVersion is perishable,
  roughly weekly-to-biweekly for the web client.**
- Kopuz's comments record that `ANDROID_VR` was shut down by YouTube
  (2026-08-17: every format → 403/`LOGIN_REQUIRED`) and replaced by `VISIONOS`,
  mirroring yt-dlp dropping it from defaults. Client retirement is a when, not
  an if — the adapter must treat any single client tuple as disposable.
- `VISIONOS` does not serve made-for-kids videos (Kopuz comment, consistent with
  yt-dlp's client notes).

### 1.3 Anonymous vs authenticated sessions

**Anonymous = no cookies at all.** Kopuz normalises an empty cookie string to
"no session" and then:

- metadata calls go out unsigned (discover/browse/search paths check
  `cookies.is_none()` / empty and simply skip `Cookie` + `Authorization`);
- public surfaces work: home (generic, unpersonalised shelves), search, artist,
  album, public playlists, radio/mix, suggestions;
- auth-only surfaces return empty results rather than errors in some APIs
  (liked songs, playlist list) — Kopuz chooses empty-vs-error per surface;
- mutations (like, subscribe, playlist edits) fail fast with a "not signed in"
  error before any request is sent.

**Authenticated Kopuz = the user's own browser cookies**, read from a browser
profile on the same machine (`cookies.rs` requires `SAPISID` or
`__Secure-3PAPISID`; `browser_sessions.rs` lists profiles that hold a YouTube
session and validates them). Signing is the standard browser scheme, recomputed
per request:

```
Authorization: SAPISIDHASH <unix_ts>_<sha1(ts + " " + SAPISID + " " + origin)>
```

plus the `SAPISID1PHASH`/`SAPISID3PHASH` variants when the corresponding
`__Secure-1PAPISID`/`__Secure-3PAPISID` cookies exist. Origin is always
`https://music.youtube.com` for Music requests. **A cookie jar is a full Google
session credential**: never log it, never put it in fixtures, never store it in
plaintext config. (Kopuz derives only a truncated SHA-1 fingerprint of the
SAPISID for cache-busting identity, explicitly never logged — concept only.)

Brand accounts need three extra pieces, all observed in Kopuz: the bound hash
variant (`<ts>_<sha1(user + " " + ts + " " + sid + " " + origin)>_u`, where `user`
is the managing Google account's session id), header `X-Goog-PageId: <pageId>`
with `X-Goog-AuthUser: 0`, and `context.user.onBehalfOfUser`. Either one alone
is ignored. Out of scope for v1 (§6).

**Session validity is not the HTTP status.** Kopuz probes `browse` with
`browseId=VLLM` (Liked Music): a real `musicPlaylistShelfRenderer` means signed
in; a `signInEndpoint` prompt means signed out; anything else (empty tabs,
transient answers) is "unknown — keep the session". A second signal: dead
sessions still return HTTP 200, but `responseContext.serviceTrackingParams`
contains `logged_in = "0"`. Both checks are cheap and should be in our error
taxonomy (§6.5) even though v1 is anonymous-first.

### 1.4 Endpoints and browse ids actually used

| Purpose | Endpoint + payload essentials | Browse ids / notes |
|---|---|---|
| Home | `browse` `{browseId:"FEmusic_home"}` | three shelves/page; section-list continuation |
| Explore / charts / releases / moods | `browse` | `FEmusic_explore`, `FEmusic_charts`, `FEmusic_new_releases`, `FEmusic_moods_and_genres`, `FEmusic_moods_and_genres_category` (+`params`) |
| Library (auth) | `browse` | `FEmusic_liked_videos`, `FEmusic_liked_albums`, `FEmusic_library_corpus_track_artists`, `FEmusic_library_corpus_artists`, `FEmusic_library_non_music_audio_list`, `FEmusic_library_privately_owned_tracks`, `FEmusic_history` |
| Liked Music | `browse` `{browseId:"VLLM"}` | also the session probe; ~100 tracks/page |
| Liked playlists list | `browse` `{browseId:"FEmusic_liked_playlists"}` | entries link out with `VL<playlistId>` |
| Playlist contents | `browse` `{browseId:"VL<id>"}` | public playlists anonymous OK; continuation via `musicPlaylistShelfContinuation` / `musicShelfContinuation` |
| Artist | `browse` `{browseId:"UC…"}` | header at `/header` (`musicImmersiveHeaderRenderer`); Top songs `musicShelfRenderer`; Albums/Singles/Videos/Related as carousels |
| Artist full albums list | `browse` `{browseId:"UC…", params}` | `params` taken from the artist page's Albums/Singles shelf navigation endpoint |
| Album | `browse` `{browseId:"MPREb_…"}` | header `musicResponsiveHeaderRenderer` (title, `straplineTextOne` artist, subtitle kind•year, play button → `OLAK5uy_…` audio playlist); tracks in a `musicShelfRenderer` |
| Search | `search` `{query, params?}` | filter `params` are opaque base64-ish strings (songs, videos, albums, artists, community/featured playlists, episodes, profiles, podcasts, plus a library scope token); unfiltered = "top" mixed shelves |
| Suggestions | `music/get_search_suggestions` `{input}` | |
| Radio / mix / watch queue | `next` `{videoId?, playlistId:"RD…"/"RDAMPL…", params:"wAEB", isAudioOnly:true, enablePersistentPlaylistPanel:true, tunerSettingValue:"AUTOMIX_SETTING_NORMAL"}` | continuation body `{continuation, playlistId, isAudioOnly}`; queue in `playlistPanelRenderer`/`playlistPanelContinuation` |
| Related tab | `next` names a browse id, then plain `browse` | Kopuz and ytmusicapi both do this two-step |
| Lyrics | `next` names an `MPLYt…` tab → `browse` | timed lines via `ANDROID_MUSIC`, plain text via `WEB_REMIX` |
| Track metadata | `watch_track` = `next` filtered to the seeded video | no separate endpoint |
| Account | `account/account_menu`, `account/accounts_list` | avatar / brand accounts; auth only |
| Player | `player` `{videoId, contentCheckOk:true, racyCheckOk:true, context…}` (+extras §1.6) | returns `playabilityStatus`, `streamingData.adaptiveFormats[]`, `videoDetails` |
| Visitor id | `visitor_id` `{context}` | bootstrap when no response yet |

Not observed in Kopuz's YTMusic playback path: `music/get_queue` (exists in the
general InnerTube surface and in ytmusicapi's docs; Kopuz gets queues from
`next` instead). Treat `get_queue` as unverified for our purposes.

Browse-page `params` (mood categories, artist album lists, home chips) are
carried as `browseId?params` page ids in Kopuz (`browse::page_id`); params
arrive percent-encoded inside JSON and are sent back decoded. The adapter model
in §6 adopts the same `{browseId, params?}` pair.

### 1.5 Parsing lessons (from `discover.rs`, `browse.rs`, `search.rs`)

- **Dispatch on renderer key, never on array position.** Every polymorphic array
  (`contents`, `items`, shelf bodies) is keyed by which `*Renderer` it holds;
  YouTube A/B-tests tab/shelf order, and positional reads silently return empty
  pages. (Kopuz states this as a design rule at the top of its home parser.)
- Two-column vs single-column browse results both occur
  (`twoColumnBrowseResultsRenderer` for album/artist, `singleColumn…` for home/
  library). Search answers use `tabbedSearchResultsRenderer`.
- Song rows are `musicResponsiveListItemRenderer` with `flexColumns` runs:
  `[0]` title, `[1]` artist • album (runs carry `navigationEndpoint.browseEndpoint`
  with `UC…`/`MPREb_…` ids), `[2]` varies by surface — duration text in search,
  play count on album pages (where duration is in `fixedColumns[0]` as `mm:ss`
  and track number in an `index` renderer). **One fixed column layout for all
  songs will misread album pages.** Duration text `h:mm:ss`/`mm:ss` must be
  parsed defensively.
- Carousel tiles are `musicTwoRowItemRenderer` (title runs, subtitle runs,
  `thumbnailRenderer`, navigation endpoint either `watchEndpoint{videoId,
  playlistId}` for songs or `browseEndpoint{browseId}` for album/artist/playlist
  — classify by id prefix: `UC` artist, `MPREb` album, `VL` playlist,
  `FEmusic_` page, everything else page-with-params).
- Continuations appear in four shapes: trailing `continuationItemRenderer`
  inside item lists; `continuations[0].nextContinuationData.continuation` on
  shelf/section bodies; top-level `continuationContents.*Continuation` on
  continuation responses; and `appendContinuationItemsAction.continuationItems`
  in actions. Kopuz walks all four, de-duplicates by video id (YouTube repeats
  tracks at page boundaries), and stops on an empty page or a repeated token.
- Explicit badges: check both `badges` and `subtitleBadges` for
  `musicInlineBadgeRenderer.icon.iconType == "MUSIC_EXPLICIT_BADGE"`.
- Thumbnails: pick the largest `thumbnails[]` entry by declared width; sizes
  are advisory.

### 1.6 Playback resolution — the reality check (`player.rs`, `decipher/`, `botguard/`)

Kopuz's current resolver (master) uses **no yt-dlp and no external binary** for
YouTube Music playback; yt-dlp survives only as the maintained public record of
client tuples it mirrors. (A separate, older yt-dlp-based *Downloads* feature
exists in the repo's history; it is not the playback path.) The chain, in
concept order:

1. **Signed-in Premium:** `WEB_REMIX` `/player` with cookies. Response formats
   carry `signatureCipher` (no plain `url`); Kopuz fetches YouTube's player
   `base.js` from the watch page, extracts `signatureTimestamp`, sends it in
   `playbackContext.contentPlaybackContext.signatureTimestamp`, and **executes
   the obfuscated sig/`n` transforms from `base.js` in a JS engine** (in-process
   V8 via deno_core on desktop, a WebView isolate on Android, subprocess fallback)
   to turn each ciphered format into a playable URL. Premium itags offered here
   are PO-token-exempt.
2. **Anonymous:** `VISIONOS` `/player` with the persisted visitor id. Formats
   carry plain `url`s — no deciphering, no token — capped at the free tier
   (itag 251 Opus ≈128 kbps nominal, or 140 AAC ≈128 kbps).
3. **Anonymous + content PO token:** if step 2 is refused, Kopuz mints a
   content-bound PO token (BotGuard, bound to visitor+video) and retries the
   same client with `serviceIntegrityDimensions.poToken` in the player body.
4. **Signed-in free account:** falls back to the deciphered `WEB_REMIX` stream,
   optionally with a content PO token appended to the URL; without a token the
   stream plays sequentially but deep range requests get 403, so Kopuz marks it
   *not range-safe* and disables seeking.

Quality facts (Kopuz `player.rs` + yt-dlp PO-Token Guide corroboration):
Premium signals are itags **774** (Opus ≈256–270 kbps), **141** (AAC 256k),
**256/258** (AAC 192/384k); free/anonymous caps at **251/140** (≈128 kbps).
"Signed in" alone buys nothing — entitlement is per-account *subscription* and
per-track availability, inferred at runtime from which itags are offered, never
from an account flag. yt-dlp's wiki likewise lists Premium subscribers as exempt
from the GVS PO-token requirement for affected clients, and describes PO tokens
as attestation (BotGuard/DroidGuard/iOSGuard) bound to session or video id with
limited, variable lifespans.

**Why v1 must not adopt this chain:** steps 1 and 3–4 require executing
YouTube's obfuscated player code and minting BotGuard attestation tokens —
i.e. automated circumvention of technical measures, squarely in the prohibited
zone of §5, and a permanent maintenance treadmill (base.js rotates every few
hours; Kopuz caches it for 1 h and re-solves per format). Step 2 (plain-URL
client) is the least invasive, but still automated access to media URLs outside
any documented API. §6 therefore designs a `StreamResolver` seam whose v1
implementation returns *blocked* for every YouTube Music track.

### 1.7 Caching (observed, scoped to the ytmusic module files inspected)

- One shared HTTP client (connection pooling/TLS reuse); **no HTTP response
  cache for browse/search** in the inspected files — metadata is always network.
- Longer-lived items are playback-specific: visitor id per identity (persisted
  in Kopuz's metadata store), account premium/free tier memo (free verdict
  pinned only briefly — 30 min in the inspected code — because it can be a
  false signal; premium verdicts stickier), player `base.js` + signature
  timestamp (1 h TTL), installed decipher program per `base.js` revision,
  playback-tracking URLs (in-memory, capped at 64 entries, keyed by
  account/page/video), brand-account manager map (in-memory), live `WEB_REMIX`
  version (process-global once read).
- Stream URLs themselves are resolved per play, not persisted. This matches the
  protocol: `streamingData.expiresInSeconds` bounds URL lifetime (ytmusicapi's
  `get_song` docstring shows ≈21540 s ≈ 6 h in its example; values vary), and
  URLs carry an `expire=` epoch. **Never cache a stream URL past its expiry;
  re-resolve on 403.**

### 1.8 Error handling (observed taxonomy)

| Signal | Kopuz reading | Adapter consequence (§6.5) |
|---|---|---|
| HTTP 4xx/5xx + JSON error body | string error with status (player path keeps a body snippet) | `HttpError{status}` |
| HTTP 403 + HTML `<title>Sorry...</title>` page | distinct "google abuse block" — sampled, short-lived; callers may retry; do **not** mint a PO token behind it | `AbuseBlock` (retryable, back off) |
| `playabilityStatus.status != OK` | `LOGIN_REQUIRED` (age/bot/private), `UNPLAYABLE`, `ERROR` with human reason text | `Refused{reason}` — never retry-loop age gates |
| 200 but `logged_in=0` tracking param / `signInEndpoint` shelf | answered as signed-out (dead session) | `SignedOut` |
| 200 with neither playlist nor sign-in prompt | "unknown" — keep session, don't force re-login | `UnknownResponse` |
| Empty shelves from anonymous library ids | indistinguishable from signed-out per surface; Kopuz returns empty lists for some APIs, explicit error for mutations | `EmptyPage` vs `AuthRequired` per operation |
| Transport failure / transient refusal in `resolve` | retry once after 3 s for Network/ServiceRefused only | bounded single retry, no queue-stopping storms |
| Continuation repeats token or yields no new ids | stop the walk (both home and liked-music pagers) | `EndOfPages` |

Anonymous-specific limits to expect regardless of client: region-locked or
consent-walled home feeds (EU: the `SOCS=CAI` cookie trick on the version-scrape
page), age-gated tracks answering `LOGIN_REQUIRED: Sign in to confirm your age`
on *every* client including the Android app, made-for-kids exclusions on some
clients, IP-reputation 403s (`Sorry…` page) that come in bursts, and
visitor-bound continuations that return empty pages to any other visitor.

---

## 2. InnerTube generally (ytmusicapi cross-check)

ytmusicapi (<https://ytmusicapi.readthedocs.io/en/stable/>, source
<https://github.com/sigma67/ytmusicapi>) emulates the same web client in Python
and corroborates the Kopuz picture from independent maintenance:

- Base `https://music.youtube.com/youtubei/v1/`; anonymous params `?alt=json`
  (no key); **browser-authenticated requests append `&key=<public WEB_REMIX web
  key>`** (`YTM_PARAMS`/`YTM_PARAMS_KEY` in `ytmusicapi/constants.py` — the key
  string is intentionally not reproduced here; see §1.1/§5).
- Context: `clientName:"WEB_REMIX"`, synthesised `clientVersion` (date-based,
  §1.2); visitor id obtained by GETting the home page and parsing `ytcfg`
  `VISITOR_DATA` into an `X-Goog-Visitor-Id` header.
- Auth modes: `UNAUTHORIZED` (default header, no account), `BROWSER` (copied
  request headers: `Cookie` with `__Secure-3PAPISID` + per-request SAPISIDHASH,
  `X-Goog-AuthUser`; docs say sessions last ~2 years unless logged out), OAuth
  via the TV/device flow with refresh tokens (docs: OAuth does **not** work for
  uploads; browser auth does), and custom-OAuth variants. Library/account
  methods (`_check_auth`) refuse to run unauthenticated.
- Method→endpoint mapping matches §1.4: `get_home`→`browse FEmusic_home`,
  `search`→`search` (+filter/scope `params`; `library`/`uploads` scopes are
  auth-only), `get_search_suggestions`→`music/get_search_suggestions`,
  `get_artist`/`get_artist_albums`/`get_album`/`get_playlist`→`browse`,
  `get_watch_playlist`→`next`, `get_song`→`player` (with a heuristic
  `signatureTimestamp` default and an explicit warning that a wrong one yields
  invalid streaming URLs), library helpers→`browse FEmusic_liked_*` /
  `FEmusic_library_*` / `FEmusic_history`, mutations→authenticated endpoints.
- Anonymous capability ceiling (both libraries agree): public search, artist,
  album, public playlist, generic home, suggestions, watch/radio. Anything
  personal (library, history, likes, subscriptions, uploads, taste profile) or
  mutating requires auth. ytmusicapi also pins a `SOCS=CAI` cookie on its
  session (EU consent), consistent with Kopuz's version-scrape header.

**Premium vs free, one more time:** the *offered itags* are the entitlement
signal (§1.6). A free signed-in account is offered the same ≈128 kbps formats
as anonymous; only Premium subscriptions see 774/141/256/258, and even then only
for tracks that have those encodes and only through clients YouTube currently
serves them to (availability has shifted historically between clients — verify
at runtime, never hardcode "Premium ⇒ 774").

---

## 3. Feasibility matrix

Legend: **Yes** = source-evidenced to work; **Partly** = conditional/degraded;
**No** = auth required or refused; **Blocked (v1)** = we choose not to implement
regardless of feasibility. "Authenticated" assumes the user's own cookies/OAuth
at Premium or free tier as noted. All rows assume current client tuples; any row
can rot when YouTube retires a client (§1.2).

| Operation | Anonymous | Authenticated | Notes / blockers |
|---|---|---|---|
| Home shelves (`FEmusic_home` + continuation) | Partly — generic, unpersonalised | Yes — personalised | Visitor-bound continuations; EU consent region effects; stale `WEB_REMIX` version ⇒ empty shelves |
| Search (top/songs/videos/…) | Yes | Yes | Filter `params` opaque + perishable; library/upload scopes auth-only |
| Search suggestions | Yes | Yes | Low risk surface |
| Artist page (`UC…`, header + shelves) | Yes | Yes | Ghost channels return empty shells — treat as error, not blank page |
| Artist albums/singles full list (`UC…`+params) | Yes | Yes | `params` must come from the artist response |
| Album (`MPREb_…`, header + tracks) | Yes | Yes | Row layout differs from search (§1.5); audio playlist `OLAK5uy_…` on the play button |
| Public playlist (`VL…`) | Yes | Yes | ~100/page continuations; dedupe by video id |
| Liked Music (`VLLM`), liked playlists/albums, library, history | No (empty/sign-in shelf) | Yes | Auth-only; also Kopuz's session probe |
| Radio/mix + queue (`next`, `RD…`) | Yes | Yes | `params:"wAEB"` for radio; continuation via body token |
| Related tab, lyrics tab ids | Yes | Yes | Two-step via `next`; timed lyrics need `ANDROID_MUSIC` |
| Track metadata probe (`player` playability/videoDetails) | Partly — LOGIN_REQUIRED on age/bot/private | Partly — same for gated content | Returns metadata **and** stream URLs together; v1 uses playability only, discards formats |
| Stream resolution — plain-URL client (`VISIONOS`) | Partly — ≈128 kbps ceiling; made-for-kids excluded; 403 bursts | n/a (ignores cookies) | **Blocked (v1)** by decision, see §5/§8 |
| Stream resolution — `WEB_REMIX` ciphered formats | No (ciphered without login decipher path) | Yes for Premium itags; free tier range-gated without PO token | Requires executing player JS + possibly BotGuard minting — **Blocked (v1)** |
| Seeking/ranges on resolved URLs | Unsafe without PO token (403 on deep ranges) | Premium exempt; free not | `range_safe` flag needed in any future resolver |
| Like/subscribe/playlist mutations, feedback tokens | No | Yes (browser auth; OAuth limits apply) | Out of v1 scope entirely |
| Downloads / offline caching of audio | — | — | **Must not** (§5) |
| Account avatar / brand accounts | No | Yes | Out of v1 scope |

---

## 4. Playback resolution reality check (condensed)
For whoever revisits this: obtaining a playable YouTube Music stream today
means one of (a) a plain-URL client tuple that YouTube has not yet retired
(currently `VISIONOS` per Kopuz/yt-dlp — its predecessor `ANDROID_VR` died in
Aug 2026), (b) `WEB_REMIX` + executing rotating player JS to solve
`signatureCipher`, optionally + BotGuard content PO tokens for range access,
or (c) SABR streaming sessions (seen in other clients; Kopuz does not use it).
All three are undocumented, unstable on a days-to-weeks cadence, IP/reputation
sensitive, and legally exposed (§5). URLs expire (demo'd ≈6 h; honour
`expiresInSeconds`/`expire=`), PO tokens are short-lived and video-bound, and
free-tier streams 403 on deep ranges without a token. **There is no stable,
documented, Qt-friendly "give me the mp3" endpoint.** Feed the player from
authorized sources instead (§6.4).

## 5. Legal / ToS constraints (summary, not legal advice)

YouTube Music via InnerTube is an **undocumented internal API**. The governing
texts, paraphrased with citations:

- **YouTube Terms of Service** (15 Dec 2023,
  <https://www.youtube.com/t/terms>): personal, non-commercial viewing/listening
  only; no access "using any automated means (such as robots, botnets or
  scrapers)" except public search engines per robots.txt or with prior written
  permission; no circumventing/disabling security-related features; no accessing
  Content except as expressly authorised.
- **YouTube API Services Terms + Developer Policies**
  (<https://developers.google.com/youtube/terms/api-services-terms-of-service>,
  <https://developers.google.com/youtube/terms/developer-policies>): "You must
  not use undocumented APIs without express permission"; no reverse-engineering
  undocumented services; use only credentials assigned to you / your project;
  no masking identity; no scraping; no downloading, caching, storing, or
  offline copies of audiovisual content without prior written approval; no
  using other technology to access content; no circumventing geo restrictions;
  no building a substitute that replicates core browse experiences without
  significant independent value; no exceeding/circumventing quota or usage
  restrictions.
- **DRM/ads:** nothing here licenses bypassing DRM (any format carrying content
  protection must be refused, full stop) or removing/avoiding ads. Higher-bitrate
  itags are a server-side subscription entitlement, not a DRM decryption — but
  extracting them via an unofficial client is still automated access outside
  documented means.
- **Cookies/OAuth:** a Google session cookie is a full-power credential. ytmusicapi's
  browser-auth documents long session lifetimes (~2 years). Shipping a client
  that *reads other browsers' profiles* (Kopuz's desktop model) is a security
  and privacy decision, not just a legal one.
- **EUPL-1.2 (Kopuz):** strong copyleft. Facts (endpoint/renderer/header names)
  are not expression, but code structure, comments, and fixtures are. Keep this
  clean-room discipline: cite upstream by path, write our own parsers, hand-author
  synthetic fixtures (§7), and never paste Kopuz snippets into the tree.

**Practical reading for Vibranium:** metadata browsing via the undocumented API
is, strictly, against the API terms today; playback URL extraction/deciphering/
attestation-minting is materially worse (technical-measure circumvention +
content access). Both need a deliberate, documented risk decision before any
live code ships. The phased plan in §8 keeps the default build fixture-only and
playback-blocked so the project is never *accidentally* in the worst category.

## 6. Recommended adapter design (C++ / Qt6 / QNAM)

### 6.1 Components

```
YtMusicProvider (QObject facade, mirrors other Vibranium providers)
├── InnerTubeTransport      QNAM POSTs, context builder, visitor capture,
│                           error taxonomy, abort/generation handling
├── parsers/ (pure QJson → model, fixture-tested, no network)
│   ├── ShelfWalker         renderer-key dispatch, sections/tabs/continuations
│   ├── TrackRowParser      musicResponsiveListItemRenderer (surface-aware)
│   ├── TileParser          musicTwoRowItemRenderer → kind by endpoint/id prefix
│   ├── ArtistParser        musicImmersiveHeaderRenderer + shelves
│   ├── AlbumParser         musicResponsiveHeaderRenderer + shelf tracks
│   └── PlayerProbeParser   playabilityStatus/videoDetails only (formats dropped)
├── models                  Track, Shelf, PageLink{browseId,params,kind},
│                           Continuation{endpoint,visitor,token} (opaque),
│                           StreamRequest/StreamResult (seam, §6.4)
└── LiveVersion             best-effort WEB_REMIX version refresh (§6.3)
```

Threading: transport replies land on the GUI thread via `QNetworkReply`
signals; parsers are pure functions of `QJsonDocument` (unit-testable with the
fixtures). One `QNetworkAccessManager` owned by the transport; **no shared
cookie jar** (auth is out of v1; if it ever lands, cookies are per-provider,
never logged, never persisted in plaintext).

### 6.2 Endpoint payloads (request templates we will send)

Common context (metadata calls):

```json
{"context": {"client": {"clientName": "WEB_REMIX", "clientVersion": "<live-version>", "hl": "en", "gl": "US"},
             "user": {"lockedSafetyMode": false}}}
```

Home:

```
POST https://music.youtube.com/youtubei/v1/browse?prettyPrint=false
{ ...context, "browseId": "FEmusic_home" }
```

Search (filters are opaque `params` strings; songs example shown — verify
against a current client at integration time, treat as versioned data):

```json
POST https://music.youtube.com/youtubei/v1/search?prettyPrint=false
{ ...context, "query": "<text>", "params": "EgWKAQIIAWoMEAMQBBAJEAoQDhAV" }
```

Browse continuation — two observed forms; prefer the body form (Kopuz
`browse::fetch_continuation` uses it with endpoint+visitor tagging), keep the
query form as fallback for playlist/home shelves (Kopuz `innertube::
browse_continuation` / `discover::fetch_continuation` use it):

```json
POST https://music.youtube.com/youtubei/v1/browse?prettyPrint=false
{ ...context, "continuation": "<token>" }
   + header X-Goog-Visitor-Id: <visitor the token was issued to>

POST https://music.youtube.com/youtubei/v1/browse?ctoken=<token>&continuation=<token>&prettyPrint=false
{ ...context }
```

Artist / album / playlist are the same `browse` call with
`{"browseId": "UC…"}` / `{"browseId": "MPREb_…"}` / `{"browseId": "VL…"}`.
Artist "full albums" adds the response-provided `params`. Suggestions:
`POST .../music/get_search_suggestions?prettyPrint=false` with `{...context,
"input": "<text>"}`.

Radio/watch queue (metadata use only in v1):

```json
POST https://music.youtube.com/youtubei/v1/next?prettyPrint=false
{ ...context, "videoId": "<id>", "playlistId": "RDAMVM<id>", "params": "wAEB",
  "isAudioOnly": true, "enablePersistentPlaylistPanel": true,
  "tunerSettingValue": "AUTOMIX_SETTING_NORMAL" }
```

Player probe (v1: playability + `videoDetails` only; `adaptiveFormats` are
parsed for existence/logging of itags in tests but **never turned into URLs** —
and per §8 this probe stays disabled until the metadata smoke test passes):

```json
POST https://music.youtube.com/youtubei/v1/player?prettyPrint=false
{ ...context, "videoId": "<id>", "contentCheckOk": true, "racyCheckOk": true }
```

Note: without a matching `signatureTimestamp`, `WEB_REMIX` player responses
carry ciphered formats whose URLs are useless/short-lived — one more reason the
probe is informational only in v1.

Required headers (metadata): `User-Agent` (web tuple), `Content-Type:
application/json`, `X-Goog-Api-Format-Version: 1`, `X-YouTube-Client-Name: 67`,
`X-YouTube-Client-Version: <version>`, `X-Origin: https://music.youtube.com`,
`Referer: https://music.youtube.com/`, optionally `X-Goog-Visitor-Id` when
replaying a continuation/player visitor. No `?key=` (§1.1) — flag as a live-test
checkpoint: if the endpoint starts demanding a key, **stop and re-decide**
(embedding Google's web key in a shipped client is the §5 credential problem),
don't silently bolt one on.

### 6.3 Version & session handling

- `LiveVersion`: on first use, GET `https://music.youtube.com/` with
  `Cookie: SOCS=CAI`, regex `<...>INNERTUBE_CLIENT_VERSION…` shape-check
  (`1.YYYYMMDD.NN.NN`), fallback `/sw.js_data`, fallback a dated bundled
  constant. Cache for process lifetime; failure is non-fatal (use fallback).
  Unit-test the *string parser* with synthetic page snippets — no network.
- `visitorData`: capture from every response's `responseContext.visitorData`;
  keep in memory; attach to continuation requests with that token. Do not
  persist across launches in v1 (avoids a stored device identifier; continuations
  simply restart from page 1 after relaunch).
- `hl`/`gl`: derive from `QLocale` at settings level, default `en`/`US`;
  mismatch with IP region is tolerated by the service but affects consent walls.

### 6.4 Stream seam (playback-blocked by design)

```cpp
enum class StreamVerdict { BlockedNoAuthorizedSource, BlockedAgeGate,
                           BlockedRegion, Unavailable, Playable };
struct StreamResult { StreamVerdict verdict; QString reason;
                      QUrl url;           // empty unless Playable
                      int itag = 0; qint64 bitrate = 0;
                      bool rangeSafe = false; QDateTime expiresAt; };
class StreamResolver { virtual StreamResult resolve(const Track&) = 0; };
class BlockedStreamResolver final : public StreamResolver { /* v1 */ };
```

V1 returns `BlockedNoAuthorizedSource` for every YouTube Music track; local-file
tracks are resolved by the existing local provider, untouched. A future
`Playable` implementation requires: a documented authorized source, honouring
`expiresInSeconds` (re-resolve, never persist/share URLs), `rangeSafe=false`
sequential-only fallback semantics, and explicit opt-in UX copy that does not
promise downloads, ad bypass, or circumvention. No yt-dlp subprocess, no
embedded WebEngine token minting, no player-JS execution — in any phase, unless
a future legal review explicitly reopens it.

### 6.5 Errors, cancellation, caching policy

Map to a small enum surfaced to UI as human strings, never raw bodies:
`Ok`, `HttpError{status}`, `AbuseBlock` (403 HTML Sorry page → backoff, short
retry budget), `RateLimited` (429 + `Retry-After` if present), `SignedOut`
(logged_in=0 / signInEndpoint — v1: informational only), `AgeGate`
(`playabilityStatus LOGIN_REQUIRED` with age reason), `Refused{reason}`
(UNPLAYABLE/ERROR/private), `EmptyPage`, `ParseDegraded` (unknown renderer
shapes → empty shelf, telemetry-friendly log of *keys only*, no payloads),
`Cancelled`.
Cancellation: generation counter — issuing a new search/home aborts the prior
replies (`QNetworkReply::abort()`); late replies for stale generations are
dropped. Bounded retries: at most one retry, only for transport errors and
`AbuseBlock`, with delay; continuations that repeat a token or yield zero new
video ids end pagination immediately. Caching: none persistent in v1; optional
in-memory metadata TTL (minutes) keyed by `(endpoint, browseId, params,
visitor)` — remember continuations can go stale with the visitor.

### 6.6 Parser contract (what the fixtures pin down)

- Unknown top-level keys (e.g. our `_fixture` marker) are ignored.
- Shelves found by walking `contents → (single|two)ColumnBrowseResultsRenderer
  → tabs[].tabRenderer.content.sectionListRenderer.contents`, and for search
  `tabbedSearchResultsRenderer → …`; each entry dispatched on its single
  renderer key: `musicCarouselShelfRenderer` (tiles), `musicShelfRenderer`
  (list rows), `musicPlaylistShelfRenderer` (playlist rows), header renderers
  on artist/album pages.
- Row: title = `flexColumns[0]` runs joined to first ` • `; artists/albums =
  runs in `flexColumns[1]` split on ` • `, each run's
  `navigationEndpoint.browseEndpoint.browseId` (UC…/MPREb_…) preserved;
  duration = `flexColumns[2]` text **or** `fixedColumns[0]` `mm:ss` (album
  surface); explicit from `badges`/`subtitleBadges`; thumbnail = max-width
  `thumbnails[]`; playable id from the row's `watchEndpoint.videoId` where present (live rows carry it on the title run's navigation endpoint; our fixtures include it on carousel tiles but not on list rows — parsers must tolerate its absence and mark the track listable-but-unplayable, not crash).
- Continuation extraction from all four shapes in §1.5; token stored opaque
  with `{endpoint, visitor}`.
- Missing/renamed fields degrade to empty values, never to a lost page or UB.

---

## 7. Fixtures (`fixtures/`)

Hand-authored, synthetic, < 8 KB each. No live capture, no account data, no
stream URLs; ids like `fixture0001`, artwork under `https://example.invalid/`.
They deliberately include the `logged_in:"0"` tracking param and a `_fixture`
marker so parsers prove they ignore tracking/unknown keys.

| File | pinned shape |
|---|---|
| `home.json` | `singleColumnBrowseResultsRenderer` → carousel shelf (song tile via `watchEndpoint`, album tile via `browseEndpoint`) + list shelf (2 `musicResponsiveListItemRenderer` rows: one explicit-badged, one not; artist•album runs with UC/MPREb endpoints; duration column) + shelf & section continuations |
| `search.json` | `tabbedSearchResultsRenderer` → `musicShelfRenderer` "Songs" (2 rows) + carousel "Artists" (1 tile) + section continuation |
| `artist.json` | `header.musicImmersiveHeaderRenderer` (title/description/thumbnail) + `twoColumnBrowseResultsRenderer` → "Top songs" list (2 rows) + "Albums" carousel (MPREb tile) |

Known simplification vs live responses: list rows omit per-run
`watchEndpoint` on titles, and headers are trimmed (no subscriber /
monthly-audience buttons, no album strapline variants). Parsers must
therefore (a) read video ids from wherever a row actually carries them
(title-run or row-level `navigationEndpoint.watchEndpoint`), (b) treat a
missing id as listable-but-unplayable, and (c) not depend on column
position beyond the §6.6 contract. Live responses will be messier;
fixtures pin the minimum contract, not the maximum reality.

---

## 8. Recommendation / phasing — decision restated (2026-12-13)

> **2026-12-14 update:** Phase 1 ran (§9). It confirmed the no-API-key
> hypothesis, the synthesized `WEB_REMIX` version, visitor-bound
> continuations and the parser contract. The interim `VISIONOS` playback
> attempt has been removed. The `BlockedStreamResolver` intent of §6.4
> is implemented as `InnerTubeProvider::resolveSource` returning
> `playback-unsupported`.

**Decision: fixture-first, with an InnerTube metadata attempt and
playback blocked unless a track comes from an authorized source.**

- **Phase 0 (default, now):** parsers, models, transport types and tests
  built only from `fixtures/`. No network in tests (fake transport).
  The provider entry, if shown at all, is an offline/fixture state.
- **Phase 1 (metadata smoke test, opt-in developer setting, default
  off):** anonymous QNAM calls for home/search/artist plus one
  continuation each. Verify: the no-API-key hypothesis (§1.1), live
  `WEB_REMIX` version scrape (§6.3), visitor-bound continuations, and
  the §6.5 error taxonomy. Log statuses and renderer *key names* only
  — never payloads, cookies, or stream URLs. If a key is demanded, a
  403 wall appears, or the legal posture is judged unacceptable:
  stop, keep Phase 0.
- **Phase 2 (only if Phase 1 passes review):** browse-only live mode
  (home/search/artist/album/playlist, suggestions, radio-as-metadata),
  player *probe* for playability metadata only, and
  `BlockedStreamResolver` (§6.4) still in place. No auth, no
  mutations, no downloads, no persistent stream/metadata caching.
- **Explicit non-goals** (each needs its own legal + security review
  to reopen): browser-cookie reading or OAuth, brand accounts,
  playback URL extraction, player-JS deciphering, BotGuard PO-token
  minting, SABR, yt-dlp subprocesses, downloads/offline. Playback
  additionally needs a definition of *authorized source* (local
  files today; a licensed/embedded source tomorrow) — see §4/§5.

## 9. Live observations of the anonymous metadata path (2026-12-14)

### 9.1 Method and scope

- **Client:** a private `vb-yt-music` with isolated HOME, XDG and
  runtime directories, null audio, no DBus and no tray.
- **Relay:** the daemon's InnerTube base pointed at a loopback relay
  that forwarded **only** `browse` and `search` to music.youtube.com
  and refused every other endpoint.
- **What was stored:** raw responses went to a temporary directory
  outside the repository, for structure analysis only.
- **What was sent:** no cookies, credentials or API key.
- **Volume:** 15 requests over three sessions (baseline tree, one
  long-playlist check, fixed tree), paced about 1.5 s apart. All
  returned HTTP 200.
- **Request:** the same as the shipped adapter: `WEB_REMIX`, synthesized
  version `1.<date>.01.00`, `hl=en`/`gl=US`, no key. Continuations
  replay the response's `visitorData` as `X-Goog-Visitor-Id` and
  `context.client.visitorData`.

Verified live: home, songs-filtered search plus one continuation,
artist, album and public playlist pages. A warm search was served from
the browse cache in 0.4–0.5 ms. Not verified live: playlists longer than
one member page (none of the public playlists sampled had one; the shape
comes from upstream sources and §1.5), anonymous account surfaces (not
supported), and any media request (none was made).

### 9.2 Renderer facts and the parser rules they imply

| Surface | Live structure | Rule (`src/innertube.cpp`) |
|---|---|---|
| Home | `singleColumnBrowseResultsRenderer` → section list of `musicCarouselShelfRenderer`s ("Song mixes", "New releases", …) holding list rows or tiles; section-list `continuations` (more shelves); `frameworkUpdates` reload tokens | sections keep shelf titles; the section-list token continues home; `frameworkUpdates` is ignored |
| Home list row | `flexColumns[1]` = `Artist<UC…> • 2.5B plays`, `flexColumns[2]` = `Album<MPRE…>` | artist = the segment with UC links; album only from an MPRE-linked run; play counts are never fields |
| Tiles | `subtitle` = `Single • Artist<UC…>` or `Album • A<UC> & B<UC>`; artist-page album tiles name only a year | collaborator text joined; type labels, counts and years skipped; artist-page tiles inherit the page artist |
| Search (songs filter) | `tabbedSearchResultsRenderer` → `musicShelfRenderer` with `nextContinuationData`; page 2 under `continuationContents.musicShelfContinuation` | the shelf token continues search |
| Artist | `header.musicImmersiveHeaderRenderer`; "Top songs" rows with `flexColumns` = title, artists, plays, album; 7 carousels | page title from the header; no continuation (the page is complete) |
| Album | `twoColumnBrowseResultsRenderer`; `musicResponsiveHeaderRenderer` (title, `straplineTextOne` = artist UC link, thumbnail) in the tab; rows in `secondaryContents` with **empty** artist column, no thumbnail and a `fixedColumns` duration | album rows inherit artist, album, album id and artwork from the header |
| Playlist | `musicResponsiveHeaderRenderer` ("100 songs"); `musicPlaylistShelfRenderer` rows (artists col 1, album col 2, fixed duration); the **section-list** token loads "Related playlists" (`sectionListContinuation`) | only member-shelf tokens (`musicPlaylistShelfRenderer`, `…ShelfContinuation`, `appendContinuationItemsAction`) continue a playlist or album; the related-playlists token is dropped |
| Any row | optional `badges[].musicInlineBadgeRenderer.icon.iconType == MUSIC_EXPLICIT_BADGE`; greyed-out rows carry `musicItemRendererDisplayPolicy: …GREY_OUT` | `explicit: true`; greyed rows get `playable: false` and never enter the queue |

Defects these rules fixed, each confirmed on live responses:

- Page titles were always "Browse".
- All shelves were collapsed into one "Results" section.
- Home play counts appeared as album names.
- Album tracks had no artist, album or artwork.
- Only the first collaborator was kept.
- Playlist album columns were ignored.
- On playlist pages, "load more" and Play All followed the
  related-playlists token.

That last defect means a playlist longer than one member page would
have been silently truncated at its first page, plus foreign playlists
on screen. The truncation is inferred: the token ordering preferred the
section list over the member shelf.

### 9.3 Fixtures

`fixtures/live-*.json` are hand-authored synthetic documents that copy
the *structure* above (renderer keys, nesting, column layout,
continuation placement) with synthetic ids, names, tokens and
`example.invalid` artwork. They contain no captured values. The unit
target (`tests/unit_main.cpp`, `testInnerTubeParsing`) and the native
suite's `provider-contract` section pin every rule in §9.2.

## 10. Unofficial anonymous playback (revised constraints, 2026-12-14)

The owner's revised constraints: undocumented interfaces are accepted,
with their maintenance and ToS risk. Access-control restrictions must
still be respected. No mandatory sign-in, browser runtime or external
resolver process.

### 10.1 Boundary

| Undocumented API use (implemented) | Access-control circumvention (never implemented) |
|---|---|
| InnerTube `player`, anonymous, visitor id in memory | BotGuard / PO-token minting: the response's `attestation` challenge is ignored |
| **One fixed client profile (`VISIONOS 1.02`, yt-dlp catalogue)**. Under §0 this counted as identity spoofing; the owner accepted it as undocumented use | Running player JS for `signatureCipher` or `n`: such formats are rejected |
| Plain URLs exactly as served, with the declared expiry | Client hopping or URL re-rolling after a denial or a 403 (Kopuz re-requests until a URL passes a range gate; we do not). **Sole exception (WP-20, owner-approved 2026-12-14):** one fresh resolution after a denial *before the first byte at open* — same client profile and identity, 1.5 s delay, never repeated for that attempt, never mid-stream or past a range gate, counted in `diagnostics.media.openRetries`; downloads share the same one-retry budget. A second refusal is final |
| **Downloads for the owner's use** (enabled 2026-12-14 at the owner's direction): the same plain URL playback uses, stream-copied, under the same denial rules. Nothing beyond streaming is unlocked | |
| Waiting out server-enforced pre-roll windows (`adPlacements` START, `adSlots` BEFORE_CONTENT; same semantics as yt-dlp `_get_available_at_timestamp`) | `contentCheckOk`/`racyCheckOk` without a user confirmation, age-gate clients, geo bypass, proxies, cookies or browser profiles, DRM |

### 10.2 Live evidence

The observations below used an isolated client. No URL was stored.

- **Player responses.** 3 + 2 anonymous `VISIONOS` player requests for
  music tracks (two of them reference decodes for the e2e analysis).
  Every one was `OK` when it carried a visitor id. One reference request
  without a visitor returned no `streamingData`, confirming the
  upstream-reported visitor requirement.
- **Formats.** 139 (HE-AAC 22 kHz), 140 (AAC-LC 44.1 kHz) and 249/250/251
  (Opus 48 kHz, up to ~154 kbps). All plain googlevideo HTTPS URLs: no
  cipher, no `n`, no `pot`, no DRM. `expiresInSeconds` was 21540; URL
  `expire` was 21600 s ahead. No ad placements were seen. An
  `attestation` challenge and `serverAbrStreamingUrl` were present and
  are unused.
- **Media.** The ffmpeg CLI decoded full tracks in ~0.65 s. Deep seeks
  to 150 s succeeded, with no range 403 in the sample.
- **Daemon end to end:** private PipeWire/WirePlumber/DBus graph, null
  sink, no hardware devices; `pw-record` monitor capture.
  - Play to `playing` in 301 ms; Opus 148 kbps itag 251.
  - Position advanced in real time.
  - A 30 s pause held silence (a 29.9 s silent run in the capture) and
    resumed on the idle connection.
  - Playback survived frontend detachment.
  - A full 96 s track played to its end and advanced.
  - A deep seek landed at 88 s.
  - MPRIS `CanPlay` was true; stop and shutdown were clean.
  - The captured signal matched an independent reference decode of the
    same track: 50 ms-envelope correlation 0.855 at the predicted
    offset, against −0.044 for an unrelated region.

### 10.3 Known risks

- **Retirement:** `VISIONOS` can be retired at any time (ANDROID_VR was
  on 2026-08-17).
- **Range gates:** upstream reports random 403 gates on ranges past
  about 1 MB for some plain URLs (Kopuz #731/#782). Under §10.1 such a
  403 is a final, track-scoped failure.
- **Intermittent 403 at open (reproduced 2026-12-14).** Two
  concurrent downloads, each with a fresh resolution and a fresh
  visitor, were both refused at open with HTTP 403 (`source-access-denied`,
  within 1 s).
  - Before and after, on the same IP and the same day:
    - 7 fetches succeeded: 5 full downloads (two of them of the same
      track 5 s apart) and 2 playbacks;
    - the refused track itself played fine minutes later.
  - So it is not per track, per repeat or per IP block. It fits the
    upstream reports of sporadic plain-URL 403s and matches the user's
    "media source refused access" symptom.
  - Owner decision (HANDOFF WP-20, approved 2026-12-14, implemented):
    one fresh resolution after an at-open 403, same profile, 1.5 s
    delay, counted in `diagnostics.media.openRetries`; never repeated,
    never mid-stream. This automates the manual press-play-again that
    the evidence above shows succeeding minutes later.
- **Session-sticky 403 (owner report 2026-12-14).** Refusals that
  persist until restart point at per-session state: the visitor pass and
  the cookies YouTube sets.
  - **Mitigation (WP-27):** after a refusal, drop that anonymous state,
    at most once a minute. This is the same thing a restart does: no
    identity change, no client switch, and no retry of the refused
    request.
- **IPv6:** yt-dlp #18226 reports `visionos` player 403s over IPv6.
- **Region and content:** made-for-kids content is not served to this
  client. Region and age gates are reported, not bypassed.
- **ToS:** automated access remains against YouTube's Terms; the owner
  accepted this.

## Appendix A. Endpoint quick reference

All `POST`, JSON body `{context…, …}` merged as in §6.2, base
`https://music.youtube.com/youtubei/v1/`, `?prettyPrint=false`.

| Endpoint | Anonymous | Auth (future) | Our v1 use |
|---|---|---|---|
| `browse` (`FEmusic_home`, `UC…`, `MPREb_…`, `VL…`, `FEmusic_*`) | Yes/public | + personal/library ids | home, artist, album, playlist, continuation |
| `search` | Yes | + library/uploads scopes | search (+filter params) |
| `music/get_search_suggestions` | Yes | Yes | suggestions |
| `next` | Yes/public | Yes | radio queue + related/lyrics tab ids (metadata) |
| `player` | Partly (playability) | Partly (same gates; formats entitlement-gated) | probe only, formats discarded |
| `visitor_id` | Yes | Yes | bootstrap visitor id if needed |
| `music/get_queue` | unverified in Kopuz | unverified | not used |
| `account/account_menu`, `account/accounts_list` | No | Yes | not used in v1 |

## Appendix B. Sources

Kopuz (EUPL-1.2; concepts/facts only, no code copied) — repo:
<https://github.com/Kopuz-org/kopuz>; backend under
`daemon/server/src/ytmusic/` (`innertube.rs`, `clients.rs`, `mod.rs`,
`cookies.rs`, `browser_sessions.rs`, `accounts.rs`, `search.rs`,
`browse.rs`, `browse/search.rs`, `discover.rs`, `playlists.rs`,
`mix.rs`, `lyrics.rs`, `player.rs`, `decipher/mod.rs`,
`botguard/mod.rs`), e.g.
<https://github.com/Kopuz-org/kopuz/blob/master/daemon/server/src/ytmusic/innertube.rs>.

ytmusicapi — docs: <https://ytmusicapi.readthedocs.io/en/stable/>
(browser auth: <https://ytmusicapi.readthedocs.io/en/stable/setup/browser.html>;
setup index: <https://ytmusicapi.readthedocs.io/en/stable/setup/index.html>);
source: <https://github.com/sigma67/ytmusicapi> (`ytmusicapi/constants.py`,
`ytmusicapi/helpers.py`, `ytmusicapi/mixins/browsing.py`,
`ytmusicapi/mixins/watch.py`, `ytmusicapi/mixins/search.py`).

yt-dlp PO-token guidance:
<https://github.com/yt-dlp/yt-dlp/wiki/PO-Token-Guide>.

Additional 2026-12-14 sources (§0):
- Google: <https://developers.google.com/youtube/apis>,
  <https://developers.google.com/youtube/v3/docs/videos>,
  <https://developers.google.com/youtube/v3/revision_history>,
  <https://developers.google.com/youtube/v3/guides/quota_and_compliance_audits>,
  <https://developers.google.com/youtube/terms/required-minimum-functionality>,
  <https://developers.google.com/youtube/iframe_api_reference>,
  <https://developers.google.com/identity/protocols/oauth2/native-app>,
  <https://developers.google.com/identity/protocols/oauth2/limited-input-device>,
  <https://support.google.com/youtube/answer/7437614>,
  <https://support.google.com/youtubemusic/answer/9266556>.
- Upstream repositories, at the versions and commits in §0.2:
  <https://github.com/Kopuz-org/kopuz>, <https://github.com/sigma67/ytmusicapi>,
  <https://github.com/pear-devs/pear-desktop>, <https://github.com/ytmdesktop/ytmdesktop>,
  <https://github.com/yt-dlp/yt-dlp>, <https://github.com/MetrolistGroup/Metrolist>,
  <https://github.com/MetrolistGroup/innertubex>, <https://github.com/gokadzev/Musify>,
  <https://github.com/sozercan/kaset>.

YouTube terms: <https://www.youtube.com/t/terms>;
API Services terms:
<https://developers.google.com/youtube/terms/api-services-terms-of-service>;
Developer Policies:
<https://developers.google.com/youtube/terms/developer-policies>.
