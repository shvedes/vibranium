# YouTube Music backend maintenance

The backend depends on YouTube’s private InnerTube API. Client versions,
response structures and access requirements can change without notice.
This guide identifies the relevant components and describes how to
diagnose regressions and verify repairs.

Read with:
- [ARCHITECTURE.md](ARCHITECTURE.md): how the backend works.
- [PROVIDER-RESEARCH.md](PROVIDER-RESEARCH.md): evidence, and the
  access-control boundary in PROVIDER-RESEARCH.md, which every fix must respect.
- [Implementation notes](../../../docs/design/yt-music.md): open work.

## 1. Where the YouTube-specific code is

Everything outside these files is provider-agnostic (queue, decoder,
PipeWire, IPC, cache, MPRIS) and should not need changes when YouTube
does.

| File | Holds | Typical breakage |
|---|---|---|
| `src/innertube_client.h` | **Every identity, host and opaque value**: `metadataProfile()` (WEB_REMIX), `playbackProfile()` (VISIONOS), context builder, visitor rules, `kSongsSearchParams`, `kHomeBrowseId` | client retired, version refused, filter params changed |
| `src/innertube_player.cpp` | `player` request body; playability → typed errors; delivery boundary (cipher / `n` / DRM rejection); pre-roll window; expiry; format policy | new playability statuses, format fields renamed, new gating |
| `src/innertube.cpp` | Pure renderer-tree parsing: shelves, rows, tiles, headers, continuations, item extras, suggestions, transport classification | renderer renamed or nested differently, subtitle layout changed |
| `src/provider.cpp` (`InnerTubeProvider`) | Orchestration: request kinds (browse/search/next/suggestions/player/visitor_id), visitor session, off-thread parsing, resolution lifecycle | new endpoint shapes, visitor handling |
| `src/innertube_write.cpp` | Account writes: command → endpoint + body, validation, reply confirmation (pure, unit-tested) | endpoint or action names changed; cross-check ytmusicapi `mixins/library.py` / `playlists.py` |
| `src/actions.cpp` | Action model: which UI entries an item supports, availability per session | new action: add to the catalog + emit where it applies + ARCHITECTURE.md table |
| `src/artwork_source.cpp` | Artwork cache identity: size suffix / signed query normalization | image host changed its URL scheme; symptom: the same cover downloads repeatedly (watch HTTP artwork requests) |
| `src/remux.cpp` | Download stream copy and verification (FFmpeg only) | rarely YouTube-related |
| `src/lyrics_worker.cpp` | lrclib.net lookups (not YouTube) | lrclib API change |

## 2. Troubleshooting

Look first at **Settings → Diagnostics** (IPC `diagnostics`). Its
`provider` section has `playerClient`, `lastPlayability`, `lastFormat`
and `lastError`. Its `media` section has the last decoder failure:
stage, kind, exact `httpStatus` and FFmpeg's text. None of it contains
URLs or the visitor id.

| Symptom | Likely cause | Fix |
|---|---|---|
| Browse or search fail with `provider-request-rejected` (HTTP 400) on every page | WEB_REMIX version refused | Replace the synthesized version in `metadataProfile()` with the live one from the `INNERTUBE_CLIENT_VERSION` of music.youtube.com's `ytcfg` (Kopuz does this; the research notes) |
| Pages load but shelves are empty or titles are missing | renderer layout changed | Capture one response (see section 4), compare it with `fixtures/live-*.json`, adjust `innertube.cpp`, add a fixture |
| Songs search returns mixed or empty results while `searchType:"all"` works | songs filter blob changed | Update `kSongsSearchParams` from the web client's search request |
| Every play fails with `provider-request-rejected` / `content-unavailable`, `lastPlayability` empty or `ERROR` | playback client retired | see section 3 |
| Every play fails with `provider-verification-required` | YouTube demands bot verification (an IP-reputation or anti-abuse gate) | **Do not work around it** (boundary). Report it; it usually lifts. If permanent, playback is blocked: document it |
| `provider-integration-unsupported` on most tracks | the playback client started getting ciphered or `n`-challenged URLs | Review compatibility under section 3; do not bypass delivery restrictions |
| Signed age-restricted retry fails with `provider-integration-unsupported` | TV player JS shape changed, `signatureTimestamp` missing, solver runtime missing, or solver failed | Check `diagnostics.provider` `decipherOk`/`decipherFailed`/`jsEngine`; install `deno` or `node` (or set `VB_YT_MUSIC_JS_RUNTIME`); if the player JS changed, refresh the bundled `assets/decipher_solver.js` from yt-dlp/ejs |
| `source-access-denied` (HTTP 403 in `diagnostics.media`) on some tracks after ~1 MB, or at random | range-gated plain URLs (Kopuz #782), or IPv6 (yt-dlp #18226) | At byte 0 the backend already retried once with a fresh resolution (`diagnostics.media.openRetries`); a range-gated/mid-stream 403 stays final — no further re-rolling (boundary). Check IPv6; record the evidence in the research notes |
| `source-access-denied` on every track at byte 0 | the media URL is bound to something the backend no longer sends (User-Agent, IP family) | Compare the media request headers with yt-dlp's current client definition |
| Radio returns nothing | `next` shape changed | Capture and compare with `fixtures/live-radio.json` |
| Lyrics `lyrics-unavailable` | lrclib unreachable or changed | Check `https://lrclib.net/api/search?...` manually |

## 3. Playback client compatibility

When a client profile is retired, review the upstream client catalogue and
record the relevant revision in PROVIDER-RESEARCH.md. Any replacement must
respect the documented access-control boundary. A refusal or verification
requirement is not grounds for switching identities to obtain access.

Run the unit tests and the guarded live acceptance procedure before
accepting a compatibility change. If no supported delivery path remains,
report playback as unavailable.

## 4. Capturing a response safely

Never commit captured responses: they contain signed URLs, tracking
tokens and visitor ids. Capture into a temporary directory, read the
*structure*, and hand-author a synthetic fixture with the same renderer
keys and nesting. The `fixtures/live-*.json` and `fixtures/player-*.json`
files show the convention: synthetic ids, `example.invalid` artwork, and
an `_fixture` note.

To see exactly what the daemon sends and receives, point
`VB_YT_MUSIC_INNERTUBE_BASE` at a loopback relay that forwards to
music.youtube.com and records bodies (PROVIDER-RESEARCH.md
describes the method). Keep live requests few and paced.

## 5. Verifying a fix

| Level | Command | Network |
|---|---|---|
| Unit (parsers, player, robustness mutation test, remux) | `make -C src/apps/yt-music test` with `VB_YT_TEST_TONE1=<6 s AAC tone>` | none |
| Native integration (fake InnerTube + media servers) | `bash tests/shell/run-all.sh --only static/yt-music-native` | loopback only |
| Private PipeWire output | the same suite with `VB_YT_TEST_PIPEWIRE=1` | loopback only |
| Live acceptance (search → play → capture → seek → queue → detach) | `VB_YT_LIVE_ACCEPT=1 make -C src/apps/yt-music live-acceptance` | **live**; private audio graph |

Isolation rules for every check: private HOME, XDG and runtime
directories; a private D-Bus started with a **stripped environment**
(`env -i ... dbus-run-session`, otherwise D-Bus-activated portals can
reach the live compositor); never the live socket, the live daemon or
the live audio graph.

## 6. Environment variables

| Variable | Purpose |
|---|---|
| `VB_YT_MUSIC_PROVIDER` | `innertube` (default) or `fixture` |
| `VB_YT_MUSIC_INNERTUBE_BASE` / `VB_YT_MUSIC_PLAYER_BASE` | API base overrides (tests). A loopback player base also admits loopback media URLs |
| `VB_YT_MUSIC_PLAYER_CLIENT_VERSION` | playback client version hotfix |
| `VB_YT_MUSIC_TRACK_CACHE_MIB` | default track cache budget when the setting is unset (the test driver sets 0, except in the track-cache section) |
| `VB_YT_MUSIC_LYRICS_BASE` | lrclib API base override (tests) |
| `VB_YT_MUSIC_FIXTURE_MEDIA_DIR` / `_URL_PREFIX` / `_EXPIRE_SEC` | fixture provider media and expiry seams |
| `VB_YT_MUSIC_AUDIO` | `pipewire` (default), `null`, `null-fast` (diagnostic sinks) |
| `VB_YT_MUSIC_IDLE_MS`, `VB_YT_MUSIC_NO_TRAY`, `VB_YT_MUSIC_STATE_DIR`, `VB_YT_MUSIC_CACHE_DIR` | lifecycle and paths |
