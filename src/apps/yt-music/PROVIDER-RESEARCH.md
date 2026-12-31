# YouTube Music provider research

This document explains the research behind `vb-yt-music`, the available integration approaches, and the limitations of the YouTube Music provider. For the backend implementation and its runtime contracts, see [ARCHITECTURE.md](ARCHITECTURE.md).

The research was conducted on 13–14 December 2026. Findings about upstream projects and remote services describe their behaviour at that time, not guarantees of future compatibility.

## Current status

Anonymous browsing, search and native audio playback have been demonstrated using YouTube Music's undocumented interfaces. Playback uses the existing FFmpeg and PipeWire backend without a browser runtime, external resolver process or Google account.

YouTube does not provide an official API for this type of native playback. The integration therefore carries compatibility, service-policy and authorization risks. Successful playback is evidence of technical feasibility, not evidence of permission from YouTube.

The implementation has evolved since the initial metadata-only prototype. Earlier research and proposals should not be mistaken for descriptions of the current backend.

### Amendment: signed age-restricted playback PoC (25 December 2026)

The maintainer approved a narrow exception for the prototype: playback has two profiles. The anonymous profile (`VISIONOS`) remains the default. Exactly one signed profile (`TVHTML5`, client id 7) may be used for exactly one purpose: signed playback of a track the anonymous profile refused as age-restricted, only with a probe-verified session and only while the `signedPlayback` setting (default off) is on. That setting is the user's standing approval: foreground playback retries through the signed profile automatically, and the provider remembers age-restricted track ids in memory so a repeat play skips the anonymous attempt. The explicit `confirmSignedPlayback` IPC and banner button remain as a manual fallback (for example, after enabling the setting on an existing error). There is no anonymous client hopping, no sequence of signed clients, and no use of any client to evade an `AGE_VERIFICATION_REQUIRED` verdict for an unverified account: if the signed attempt is refused as age-gated, that refusal is final. The deciphering machinery built for signed playback must not be used to change anonymous metadata requests, downloads, prefetch, preparation or the track cache (all stay anonymous; preparation and cache fetches never send the session). PO tokens and SABR remain out of scope.

Evidence recorded 2026-12-25: a TV config/player-JS probe found the `tv-player-ias-tcl` variant with an 8-digit signature timestamp, and one deciphered audio format (itag 251) returned HTTP 206 `audio/webm` with the signed profile User-Agent. The external JS solver (bundled yt-dlp/ejs wrapper, `deno`/`node` argv-only, clean environment, timeout) is used only for that selected format. An isolated backend harness with the maintainer's own stored session reached `age-restricted` anonymously, accepted `confirmSignedPlayback`, and entered `playing` with the position advancing. No credentials, tokens or media URLs were logged. Follow-up 2026-12-25: `signedPlayback` became standing approval for foreground playback (automatic signed retry when eligible, in-memory age-restricted track cache); the manual confirm remains the fallback. This follow-up was not re-run against the live service.

## Official interfaces

Google's published developer interfaces were reviewed on 14 December 2026.

| Interface | Relevance to this application |
|---|---|
| YouTube Data API v3 | Metadata, search and account-related operations; no direct audio delivery. Requires a developer project and applicable credentials and quotas. |
| IFrame Player API | Playback within a browser-based embedded player. Audio is not delivered to an application's native decoder. |
| OAuth | Account authorization for supported API operations; does not grant direct media access. |
| YouTube Premium | Subscription benefits in supported official applications; not a third-party native streaming API. |

The embedded player has minimum viewport and visibility requirements, and some content cannot be embedded. Using it would require a different playback architecture and would bypass the native FFmpeg/PipeWire engine.

The Data API quota research recorded 100 `search.list` calls per day under the June 2026 revision. The installed-application OAuth research identified loopback redirects with PKCE and device authorization, a 100-new-user limit for unverified applications, and seven-day refresh-token expiry for projects in testing status. These details should be checked against current Google documentation before implementing account support.

There is no dedicated public YouTube Music API in Google's published API catalogue. PO tokens, BotGuard and SABR are not documented public developer interfaces.

## Upstream research

Several existing clients were examined to understand how native and browser-based integrations differ. Their source was inspected rather than executed.

| Project | Revision inspected | General approach |
|---|---|---|
| Kopuz | v1.2.1, `9cb29f8` | Native daemon with an undocumented metadata and playback provider. |
| ytmusicapi | 1.12.4, `28e00dd` | Python metadata and account library; not a playback engine. |
| pear-desktop | v3.12.1, `5ef196f` | Official web application hosted in Electron. |
| YouTube Music Desktop | v2.1.0, `76c2f49` | Web application hosted in a browser view. |
| yt-dlp | 2026.12.12, `43f6de4` | Media extraction with multiple compatibility mechanisms. |
| Metrolist / innertubex | v14.1.0 / `96a4731` | Native client using undocumented provider interfaces. |
| Musify | 10.8.1, `79c1f48` | Native client using an external provider library. |
| Kaset | v0.15.0, `23ed2db` | Native macOS interface with web-based playback. |

Kopuz was particularly relevant because it separates its desktop interface from a persistent native daemon. Its provider implementation separates transport, browsing, search, playlists, account handling and playback resolution. That separation informed the research for Vibranium's provider, rather than dictating its implementation.

Kopuz is licensed under EUPL-1.2. No upstream implementation code, fixtures or test data were copied into this repository, according to the original research record. References to upstream files identify the evidence behind the research. Vibranium's fixtures are independently authored synthetic documents.

### Kopuz source map

The inspected provider lives under `daemon/server/src/ytmusic/` in the [Kopuz repository](https://github.com/Kopuz-org/kopuz).

| Files | Responsibility |
|---|---|
| `mod.rs`, `innertube.rs`, `clients.rs` | Provider facade, HTTP transport and client configuration. |
| `search.rs`, `browse/search.rs` | Search and pagination. |
| `browse.rs`, `browse/items`, `browse/shelves`, `discover.rs` | Browse pages, shelves and discovery. |
| `playlists.rs`, `mix.rs`, `lyrics.rs` | Collections, radio and lyrics. |
| `cookies.rs`, `browser_sessions.rs`, `accounts.rs` | Account and browser-session integration. |
| `player.rs`, `decipher/`, `botguard/` | Playback resolution and upstream-specific compatibility mechanisms. |

The latter account and playback mechanisms are research observations only.

## Metadata and browsing

The provider uses typed models to represent tracks, artists, albums, playlists and browse pages. Metadata acquisition is separate from media decoding. Anonymous requests do not require a Google account.

Public home pages, search, artist pages, albums and public playlists were verified during the metadata investigation. Generic discovery content is available without personalization. Personal libraries, likes, history, subscriptions and account mutations require account access and are not implemented by the anonymous provider.

### Browse structure and parser design

YouTube Music responses contain renderer-keyed objects rather than a single stable page schema. Parsers should identify objects by renderer type and navigation identity, not by their position in an array. Unknown objects should be ignored without discarding otherwise usable content.

| Surface | Parsing considerations |
|---|---|
| Home | Preserve shelf titles and section boundaries. Play counts must not be interpreted as album names. |
| Search | Preserve typed results and the continuation belonging to the search shelf. |
| Artist | Read the page title from its header and retain artist identity on associated releases. |
| Album | Tracks may omit artist, album and artwork fields; inherit these from the album header. Duration can appear in fixed columns. |
| Playlist | Continue the member shelf, not the related-playlists section. |
| Tiles | Preserve navigation identity and collaborators; distinguish release types, years and play counts from artist names. |
| Track rows | Preserve explicit-content indicators and unavailable states. Missing playback identity must not crash the parser. |

Relevant renderer families include `musicResponsiveListItemRenderer`, `musicTwoRowItemRenderer`, `musicCarouselShelfRenderer`, `musicShelfRenderer`, `musicPlaylistShelfRenderer`, `musicImmersiveHeaderRenderer` and `musicResponsiveHeaderRenderer`.

Single-column, two-column and tabbed search layouts all occur. Continuations may appear within item lists, shelf continuation fields, continuation response objects or append actions. Pagination should preserve its originating context, stop on repeated tokens or empty pages, and avoid accidental duplication at page boundaries.

### Metadata verification

On 14 December, an isolated daemon made 15 anonymous browse and search requests over three sessions through a restricted relay. All returned HTTP 200. No account credentials or API key were sent. Raw responses were kept outside the repository for structural analysis.

The investigation verified home, songs-filtered search and one search continuation, artist, album and public playlist pages. Warm search results were returned from the browse cache in approximately 0.4–0.5 ms.

The resulting parser corrections addressed missing page titles, collapsed shelves, incorrect album names, missing album-track metadata, lost collaborators and incorrect playlist continuation selection. A multi-page public playlist was not verified live; the potential truncation of such playlists in the old implementation was inferred from continuation selection and covered with synthetic fixtures.

## Provider architecture

The implementation keeps YouTube-specific behaviour within the provider. The playback coordinator owns playback intent and queue state; the decoder consumes a source descriptor without needing to understand YouTube response formats.

| Component | Responsibility |
|---|---|
| `innertube.{h,cpp}` | Pure metadata parsing. |
| `innertube_player.{h,cpp}` | Pure playback-response interpretation. |
| `innertube_client.h` | Centralized provider client configuration. |
| `InnerTubeProvider` | Network orchestration, session state, cancellation and source resolution. |
| `domain.h` | Typed models, errors and capabilities. |
| `PlaybackCoordinator` | Playback intent, queue identity, generations and recovery decisions. |
| `Decoder` | Media acquisition and FFmpeg decoding. |

The provider uses the existing Qt Network scheduler. Metadata and playback requests remain separate from audio processing. Request cancellation and generation checks prevent outdated responses from replacing newer user decisions.

Source descriptors are temporary. Sensitive media URLs and session identifiers must not enter frontend IPC, ordinary logs, diagnostics, persistent settings or test fixtures. Explicit provider denials must be represented accurately rather than hidden behind generic decoder errors.

The current architecture document is the authoritative reference for exact runtime contracts, resource limits and recovery behaviour.

## Native playback verification

The initial implementation deliberately disabled production playback while official interfaces were being evaluated. A later implementation demonstrated native playback using an undocumented provider interface. This changed the technical feasibility verdict, but not the absence of an officially supported native streaming API.

The live investigation on 14 December used an isolated PipeWire, WirePlumber and DBus environment with a virtual sink and no hardware devices. The output was recorded and compared with an independent reference decode.

| Observation | Result |
|---|---|
| Play request to playing state | 301 ms |
| Selected audio | Opus, 148 kbps, 48 kHz |
| Pause | A 30-second pause produced 29.9 seconds of recorded silence. |
| Background playback | Continued after frontend detachment. |
| End of track | A 96-second track completed and advanced to the next entry. |
| Seeking | A deep seek landed at 88 seconds. |
| Desktop controls | MPRIS reported playback available. |
| Shutdown | Clean stop and shutdown. |
| Reference comparison | Envelope correlation of 0.855 at the predicted position, versus −0.044 for an unrelated region. |

The sampled media responses contained AAC and Opus representations and declared source lifetimes of approximately six hours. These observations describe the sampled responses only; format availability and expiration are provider-controlled. No advertisement placements were observed in that sample, so the test does not establish advertisement-handling correctness or authorization.

These measurements establish actual decoded audio output in the isolated environment. They do not establish physical-device latency, long-term provider availability or authorization for the acquisition method.

## Known limitations and risks

The provider depends on undocumented interfaces that may change without notice. Upstream projects have reported client retirement, intermittent HTTP 403 responses, range-request failures and IPv6-specific failures. Some content is unavailable because of regional, age or other content restrictions.

The original research also recorded intermittent failures at media open and session-dependent refusals. Several requests succeeded before and after the failures, but that does not establish their cause. The existing implementation history includes changes to retry behaviour, anonymous session handling and downloads. Those changes require separate review against provider restrictions; this research document does not establish that they are authorized or recommend using them to overcome a refusal.

A successful request, an expiring media URL or an absence of DRM does not by itself establish permission to access or download content. Provider refusals and content restrictions must be respected. The project does not treat challenge solving, protected-format unlocking, credential extraction or restriction bypass as supported integration features.

## Service terms and account security

The original research reviewed the YouTube Terms of Service, API Services Terms and Developer Policies. Relevant restrictions concern automated access, undocumented APIs, credential use, audio/video separation, background playback, downloading and caching audiovisual content, and circumvention of technical restrictions.

The use of undocumented interfaces remains a service-policy risk even for metadata. This document is a technical research record, not legal advice or a claim of permission from YouTube.

Google session cookies are sensitive account credentials. Browser-profile extraction and plaintext credential storage are not appropriate foundations for account integration. Any future account support should use a supported authorization mechanism, minimize permissions and isolate account-specific data. Account authorization for metadata must not be confused with authorization for native audio delivery.

## Test fixtures

Fixtures under `src/apps/yt-music/fixtures/` are synthetic. They reproduce relevant response structures with invented identifiers, names, continuation tokens and `example.invalid` artwork references rather than captured account or media data.

The initial fixtures (`home.json`, `search.json`, `artist.json`) cover basic renderer dispatch and metadata parsing. Later `live-*.json` fixtures model the structures observed during the live metadata investigation, including album inheritance and playlist continuations. Player fixtures exercise playback-response interpretation.

Permanent regression coverage belongs in `tests/unit_main.cpp` and the provider-contract section of `tests/shell/fixtures/static/fixtures/yt-music-native.py`. Offline tests should remain independent of live service availability. Live acceptance is a separate, explicitly enabled activity using isolated resources and authorized sources.

## Research history

- **13 December 2026:** upstream research, initial provider design and synthetic fixtures. The initial proposal was metadata-first, with native playback disabled pending feasibility review.
- **14 December 2026:** official-interface research confirmed the lack of a public native audio-delivery API. Anonymous metadata was verified and parser defects corrected.
- **14 December 2026, later:** undocumented native playback was demonstrated in an isolated audio graph. The provider architecture and its source-resolution contracts were subsequently extended.
- **25 December 2026:** signed age-restricted playback PoC added under the narrow amendment above (TVHTML5 profile, setting-gated signed retry, player-JS decipher via external runtime, fail closed). Live harness verified playback of an age-restricted track with the maintainer's stored session. Follow-up: `signedPlayback` became standing approval for foreground playback (automatic retry, in-memory age-restricted track cache); the manual confirm stays as fallback.

Earlier proposals for transport classes, stream-resolver interfaces and fixture-only defaults were design sketches, not necessarily the final implementation. Refer to the current architecture and source for those details.

## References

### Upstream projects

- [Kopuz](https://github.com/Kopuz-org/kopuz) — EUPL-1.2; provider source under `daemon/server/src/ytmusic/`.
- [ytmusicapi documentation](https://ytmusicapi.readthedocs.io/en/stable/) and [source](https://github.com/sigma67/ytmusicapi).
- [yt-dlp](https://github.com/yt-dlp/yt-dlp) and its [PO-token guidance](https://github.com/yt-dlp/yt-dlp/wiki/PO-Token-Guide).
- [pear-desktop](https://github.com/pear-devs/pear-desktop).
- [YouTube Music Desktop](https://github.com/ytmdesktop/ytmdesktop).
- [Metrolist](https://github.com/MetrolistGroup/Metrolist) and [innertubex](https://github.com/MetrolistGroup/innertubex).
- [Musify](https://github.com/gokadzev/Musify).
- [Kaset](https://github.com/sozercan/kaset).

### Google documentation

- [YouTube API catalogue](https://developers.google.com/youtube/apis).
- [Data API video resource](https://developers.google.com/youtube/v3/docs/videos), [revision history](https://developers.google.com/youtube/v3/revision_history) and [quota guidance](https://developers.google.com/youtube/v3/guides/quota_and_compliance_audits).
- [IFrame Player API](https://developers.google.com/youtube/iframe_api_reference) and [required minimum functionality](https://developers.google.com/youtube/terms/required-minimum-functionality).
- [OAuth for native applications](https://developers.google.com/identity/protocols/oauth2/native-app) and [limited-input devices](https://developers.google.com/identity/protocols/oauth2/limited-input-device).
- [YouTube Premium support](https://support.google.com/youtube/answer/7437614) and [YouTube Music Premium support](https://support.google.com/youtubemusic/answer/9266556).
- [YouTube Terms of Service](https://www.youtube.com/t/terms), [API Services Terms](https://developers.google.com/youtube/terms/api-services-terms-of-service) and [Developer Policies](https://developers.google.com/youtube/terms/developer-policies).
