# vb-media-player backend

The Media Player's native backend: metadata/artwork extraction, video
preview generation, full-resolution image composition/export, video trim
encoding, and MPRIS publication. Playback, presentation, interactive
editing and navigation stay in QML/Qt Multimedia (see
`specs/02-media-player-architecture-audit.md` and the migration report in
`specs/03-media-player-migration-report.md`).

## Process and protocol

One executable, `vb-media-player`, JSON Lines over stdin/stdout via the
shared `native/lib/ipc` channel, protocol 1. The QML client is
`MediaPlayerBackend.qml` (`NativeBackend` subclass, env override
`VIBRANIUM_MEDIA_PLAYER_BACKEND`, else
`current/bin/vb-media-player --control`). Ready event:
`{event:"ready", protocol:1, version, pid, commands}`. Requests are
id-correlated with `interactive:true`; admission is bounded (128 active,
16 MiB queued client-side, 8 MiB per line — binary image data never
crosses this channel; previews and exports are files). `cancel` is a
control command answered outside lane admission
(`cancelOperationCommand`).

The backend starts lazily with the media-player window (controller
lifecycle in `MediaPlayerController.qml`) and stops on teardown.
Shutdown semantics: `shutdown` (or stdin EOF) cancels previews/probes/
exports, but **encode jobs are retained** — the process stays alive
until they land, then drains and exits. Jobs carry `jobKey`s; encode
completion also emits `{event:"jobFinished", jobKey, ok, code, message}`
and `{event:"jobProgress", jobKey, percent}` events.

With `--control` the service also listens on
`$VIBRANIUM_RUNTIME/media-player.sock` (0600); `--ping` prints
`busy: <detail>` or `idle`. Busy means: encode or export in flight, or
unsaved edits the frontend reported via `setState {dirty}`.
`vb::media_player_busy` in `bin/vb-lib-core` feeds `vb-update`.

## Lanes and workers

The event thread owns the channel, admission, supersession
(`replaceKey`), encode processes, export-document assembly and the
MPRIS publisher. Lane threads execute one job at a time and report back:

| Lane | Work | Isolation |
|---|---|---|
| Metadata | `probe` (one avformat open: duration, fps, tags incl. lyrics, attached-pic presence), `probeFull` (shared libmediainfo full JSON), `statPath` (exists/isDir/isFile/size for folder-aware open/drop) | thread; fingerprint cache, 128 entries |
| Preview interactive | `previewStill`, `previewStrip`, `artwork` | supervised `--preview-worker` child |
| Preview background | `previewOverview` | its own supervised child |
| Export | `composeExport` / `exportCommit` | supervised `--image-worker` child (libvips compose + QtGui annotation rasterization, offscreen) |
| Imagery interactive | `imageInfo`, `imagePreview` | its own supervised `--image-worker` child (libvips via `native/lib/image`) |
| Imagery background | `imageThumb` | its own supervised `--image-worker` child |
| Imagery tile A / B | `imageTile` | two supervised children, round-robin |

The split matters: strip thumbnails ride the background lane so a folder
of huge neighbours cannot starve the open picture's probe/preview, and
tiles get two lanes parallel to the preview so refinement does not queue
behind it. Supervised children are created lazily on their lane thread —
constructing one on the event thread and moving it makes every timer
start warn and the idle-stop never fire.

Worker supervision is the shared `native/lib/worker` mechanism
(`SupervisedChild`): internal worker modes of this executable (spawned
via its resolved real path, not literal `/proc/self/exe`, so the comm
name reads `vb-media-player`), `PR_SET_PDEATHSIG`, `RLIMIT_AS`, low
priority, one deadline covering start+write+read, kill-and-reap on
expiry/cancel, unavailable-codec backoff, idle stop. Worker and
export-assembly temp files are QTemporaryFile-created (O_EXCL, random
name, 0600) in the runtime dir (`$VIBRANIUM_RUNTIME`, else
`$XDG_RUNTIME_DIR/vibranium`), so concurrent workers never collide on a
shared staging path. The File Manager
thumbnail workers use the same library. Application protocols stay
local: length-prefixed (big-endian u32) request lines /
JPEG-or-status replies. Worker replies may reach 64 MiB (a 4096 px
preview of incompressible content legitimately exceeds 16 MiB).

### Preview worker

Keeps **one** decoder context, reused across consecutive jobs for the
same file (validated by a stat fingerprint the lane computes):
rate-limited open/probe cost is paid once, targets ahead of the last
decoded frame decode forward without reseeking, earlier targets do a
keyframe-aware backward seek. Overview scans use `skip_frame=NONKEY`
with clone-fill to the exact 64-tile sheet. Still = aspect-fit ≤192 px
(poster's 10% point when no timestamp given), strip = 4 letterboxed
112×64 tiles at 1 fps, artwork = attached picture (or first video
frame) ≤768 px. All output is MJPEG-encoded in-process and returned as
bytes to the lane, which publishes it into the disk cache.

The decoder tries VAAPI hardware decode first (probed in a forked
child at worker startup so a failing create can never poison later
software opens, then created in-process; requires the 2 GiB
address-space cap for GPU VA reservations), falling back to software
decode per-file when the device or codec profile is unavailable
(`VB_PREVIEW_NO_HW=1` forces software). Only frames actually sampled
are transferred back to CPU; discarded seek frames stay on the GPU.
Measured on the reference AMD stack: reseek-heavy jobs are ~2× slower
wall-clock on VAAPI but ~10× less CPU (exact seek 313ms/0.03s CPU vs
165ms/0.32s software); forward-hover continuation (no reseek) is
3–4ms on both. Outputs are byte-identical between paths (verified
RMSE 0 across still/strip/overview/exact incl. VP9). The settled
exact layer (`previewExact`) decodes the frame covering the precise
hover instant via the same context.

### Preview cache

`PreviewCache` (shared by both preview lanes): root
`${VIBRANIUM_CACHE:-~/.cache/vibranium}/media-player/previews-v1`,
fingerprint = SHA256(path + kind/params + dev/ino/size/mtime/ctime),
`<hh>/<hash>.jpg`, atomic `QSaveFile` publish, byte/file accounting
(256 MiB / 20,000 files), oldest-first trim to ¾. Eviction races are
benign by construction (unlink-while-open is safe; unopened files are
re-requested on next hover).

## Export composition

The frontend sends the **committed edit document** (source path, crop,
rotation, grade, strokes with points, blur-plate path, font family,
export size). Small documents ride one `composeExport` request; large
ones upload via `exportBegin`/`exportChunk` (ordered, surrogate-safe
text slices)/`exportCommit`, staged to a bounded temp file
(32 MiB cap — a resource bound, never silent truncation).
`exportAbort` discards. The export lane copies the blur plate into the
job staging directory beside the destination, rasterizes each ink
segment into a doc-space bounding-box layer via the image worker's
QtGui annotate kind (sparse annotations never materialize a
full-resolution plate), then the libvips compose pipeline runs the op
sequence (photo crop/rotate → plate regions / ordered blur / annotation
layers composited in export space → grade → direct encode), and the
lane publishes with `link()` (no-clobber) or `rename()` when the
frontend confirmed an overwrite. The staging directory is removed on
every path.

Composition mirrors the old QML export canvas semantics: full-size
photo under crop offset, quarter-turn rotation, blur plate clipped per
region (or ordered blur applied to the composite-so-far, resampled to
≤96 px like `AnnotationBlur.js`), strokes ported from
`AnnotationPaint.js` semantics (rasterized by QtGui, composited by
libvips), PhotoAdjust matrix+offset grade (alpha untouched), EXIF
auto-transform **off** for export (matching QtQuick `Image`, measured)
but **on** for thumbnails/previews (orientation-correct display).
Output formats are what this libvips build actually saves (probed at
runtime via `vb::image::supportedSaveFormats()`; PNG/JPEG/WebP/TIFF/
GIF/EXR/FITS/JXL where the build has them — probed, never assumed);
other suffixes fail
`unsupported-format` instead of the old ImageMagick pass. Multi-op
pipelines load the source with RANDOM access (sequential JPEG loaders
cannot be rewound by insert/composite demand); single-op pipelines
stay sequential behind a tilecache.

## Large-image presentation (libvips imagery lane)

Qt decodes a photograph into one full-resolution raster (rejected
outright past its ~256 MiB allocation limit — reproduced at 80 MP+)
and uploads it as one GPU texture. Past ~32 MP or 8192 px a side
(header probe via `imageInfo`, no decode), the window switches the
image stage to `MediaPlayerTileGrid`: a preview fitted to the viewport
plus 512 px tiles at the ladder level matching live view scale,
requested from live viewport geometry with per-cell supersession, all
as cache files from the imagery lane's libvips worker (shrink-on-load
de lege; tiles are exact source regions, PNG-encoded, seams-free).
Imagery runs as role lanes mirroring the preview lanes — interactive
(probe/preview), background (thumbnails), and two tile lanes
round-robin — each with its own supervised worker child, so
speculative strip rasters never queue ahead of the open picture and
a viewport of tiles decodes in parallel instead of serially behind
the preview. TileGrid issues requests only while visible and
releases (cancels) its owned requests on path change: the window
keeps it instantiated for every file, and ungated requests spent
the lane on previews for videos and ordinary photos that could
never present through it, while uncancelled stale tiles busy-starved
fresh ones after navigation.
Backend presentation also engages below those bounds when the source
is wider-than-8-bit scene data (`needsStretch`) or when the frontend
decoder itself errors on a file the probe could read — 8-bit
display-referred images keep the single frontend decode. The blur
plate for tiled images likewise comes from a backend 2048 px
thumbnail. High-bit-depth sources (16-bit, float, FITS) are
histogram-stretched (1–99th percentile of a middle-band float sample,
computed in source units) at the display boundary only; the
authoritative pixels stay full precision through export. Tile jobs
carry per-tile replace keys end to end (`tile:path:scale:x:y`):
sibling tiles of one batch must never supersede each other. There is
no file-byte-size limit anywhere in this path — the practical
ceilings are per-request deadlines (15 s probe/thumb, 20 s
preview/tile) against streaming loaders, the image worker's 4 GiB
address-space cap, and each format's own dimension caps.

Strip View photograph thumbnails (`imageThumb`, edge-bucketed like the
File Manager's) ride the background imagery lane; video posters stay on
the FFmpeg preview lane. Thumbnail/tile/preview caches are separate
byte-accounted namespaces (`image-thumbs-v1`, `image-tiles-v1`,
`previews-v1`) with the previews' fingerprint/atomic-publish policy.

Cross-application cache sharing is read-only: before decoding, the strip
checks the File Manager's `thumbs-v1` cache (identical fingerprint
formula: raw path bytes + stat fields + edge bucket + kind), and the
File Manager's render checks this app's `thumb:e<edge>` / `still:-1`
entries the same way. Each application keeps its own namespace,
accounting and eviction and never deletes the other's entries; a hit is
the same source version at the same bucket. Both grab video frames at
~10% of the stream. Timestamped stills (tMs >= 0) never cross-read, and
neither app depends on the other being present — a miss simply decodes
locally.

Tile/frontend invariants worth preserving: per-tile replace keys must
format numbers numerically (`QJsonValue::toString()` on a JSON number is
empty, which once collapsed every tile of a file onto one key so each
superseded its siblings); the lane's single probe result rides along in
thumb/preview/tile requests instead of every job re-probing;
`TileGrid.ready` means pixels landed (preview or any tile) and is the
reveal edge for backend-presented stills; a queued refresh must not
outlive the grid (lifetime-token guard in `MediaPlayerTileGrid.qml`).
Autoplay is confirmed only when the playhead actually moves, so a
transient `InvalidMedia` cannot cancel a pending start.

## Encode jobs

`encodeTrim {jobKey, srcPath, destPath, startMs, endMs}` runs the same
ffmpeg command line the shell script used (libx264 superfast/crf18,
AAC, faststart, even-dimension pad) as a backend-owned QProcess:
temp file beside the destination, `link()` no-clobber publish,
progress events from ffmpeg `time=` reports, cancellable via `cancel`.
Retained across window close (see lifecycle above).

## MPRIS

QtDBus adaptors in `mpris.{cpp,h}`. Registration is lazy (first
snapshot), mirroring the retired Python publisher: sha256 track ids,
Position extrapolation from 1 Hz samples, Seeked thresholds (paused =
any jump, playing = >500 ms), property deduplication (Position is
computed on Get, never in PropertiesChanged), capability-gated methods,
Seek overflow → Next, SetPosition track-id check. The frontend's
`MM.MediaPlayer` is the only playback authority; snapshots flow
QML → backend (`mprisPublish`), commands return as
`{event:"mprisCommand", action, value}`. Known deviation: `Raise`/
`Quit`/`OpenUri` are no-ops with empty replies instead of the Python
publisher's NotSupported errors — Qt6 `QDBusAbstractAdaptor` cannot
send custom error replies for void methods, and `QDBusError`-returning
slots are not exported at all (verified by introspection).

## Dependencies

Required: Qt6Core/Qt6Gui/Qt6DBus, libvips (pkg-config, fingerprinted;
image work uses the shared `native/lib/image` archive). The FFmpeg
libraries (libavformat/libavcodec/libswscale/libavutil) are a build-time
probe with a degraded fallback: without them the component still builds
and preview jobs report unavailable. Optional: libmediainfo via the
shared `native/lib/mediainfo` archive (`HAVE_MEDIAINFO` pattern, same
as the File Manager; without it `probeFull` reports unavailable and the
Info panel shows its existing error). ffmpeg CLI remains a runtime
dependency for trim encodes only. `install/vb-base.pkgs` lists `ffmpeg`
and `libmediainfo` explicitly so fresh installs build the full backend;
migration `1797500000` provisions them (plus `libpipewire`) on existing
installs. Playback VAAPI is a property of the host's QtMultimedia
FFmpeg plugin in the shell process, not of this backend; the backend's
own VAAPI use is the preview worker's fork-probed hardware decode.

## Failure semantics

Worker crash/hang → deadline kill + respawn on next job; lane slots
never pin. Corrupt/pathological media → empty decode →
`unavailable`/`failed` replies the frontend treats as blank previews
(wanted keys cleared so a later hover retries). Backend death → the
QML client's pending requests fail and the next request relaunches it;
disk caches survive, in-memory probe cache rebuilds in ~1–13 ms/file.
Generation switches never restart a running backend; reopening the
player starts the new generation.

## Limitations and manual verification

- Live-session behaviour (first frame on huge photos, tile refinement
  without blank flashes, scrub smoothness, audible/visible export
  fidelity, `playerctl` control, no orphan workers after repeated
  open/switch/close) needs a human-run check on a real compositor and
  hardware; offscreen suites cannot establish it.
- VAAPI preview decode is fork-probed with software fallback, so
  unsupported devices degrade instead of failing; exact-seek latency on
  VAAPI hardware can be ~2× software wall-clock (kept for the ~10× CPU
  saving). `VB_PREVIEW_NO_HW=1` forces software.
- Large-image editing is tile-based presentation plus streaming
  export; interactive annotation over a tiled still works on the
  preview-sized document, not at full source resolution.
- File names that are not valid UTF-8 hash lossily on the media-player
  side of the cross-cache, so foreign entries simply miss (own decode
  proceeds); no wrong hit is possible because stat fields are hashed.
