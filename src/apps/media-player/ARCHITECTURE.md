# Media Player architecture

The native backend provides metadata and artwork extraction, video previews,
full-resolution image composition and export, video trim encoding, and MPRIS
publication. Playback, presentation, interactive editing and navigation remain
in QML and Qt Multimedia.

Path resolution uses `vb::paths` and the host `VbPaths` singleton;
`Paths.qml` only forwards those values. Icons load from
`VbPaths.asset("icons")` under `<generation>/share/vibranium/icons`, never
from a checkout.

## Process and IPC protocol

`vb-app-media-player` is one process: the GUI and the native backend.
`app/mediaplayerbackendbridge.{h,cpp}` owns the `Dispatcher` and the
worker infrastructure on a dedicated `QThread` worker;
`MediaPlayerBackend.qml` talks to that bridge through
`vbMediaPlayerBackend`. The shipped app starts no backend child and has
no backend mode flags or executable path resolution.

The protocol-1 message shapes stay the same across the bridge: ready
handshake `{event:"ready", protocol:1, version, pid, commands}`,
id-correlated requests with `interactive:true`, bounded admission (128
active, 16 MiB queued client-side, 8 MiB per line — binary image data
never crosses this channel; previews and exports are files), and
`cancel` answered outside lane admission (`cancelOperationCommand`).
The metadata family (`probe`, `probeFull`, `statPath`) is typed end to end
in the app: the bridge builds `MetaRequest` directly from QML's
`QVariantMap` with `fromVariant` (`src/backendtypes.h`), the dispatcher
submits it with `handleMeta`, the metadata lane stores a typed `MetaResult`,
and the bridge converts it to `QJSValue` explicitly without JSON. The
external JSON boundary still parses with `fromJson`; the default
`DispatcherTransport::typedReply` serializes the typed result back to the
protocol JSON, while the app transport posts the struct to the GUI thread.
`MetaResult` uses `BackendError{code,message}` for failures and optional
probe fields to keep absent keys absent. For tests,
`tests/backend_harness.cpp` (Makefile target `backend-harness`) speaks
protocol 1 over stdin/stdout and has a `--meta-parity` mode that compares
canonical JSON from the JSON and typed paths over the fixture corpus.

The imagery family (`imageInfo`, `imageThumb`, `imagePreview`,
`imageTile`) follows the same pattern: `imageFromVariant` builds an
`ImageRequest` (`src/backendtypes.h`), `Dispatcher::handleImage` submits
it on the imagery lanes, `ImageryLane` stores an `ImageResult`
(`ImageInfoResult` or `ImageFileResult`, with `BackendError` for failures),
and the bridge converts it to `QJSValue` without JSON. The lane's worker
calls are typed too (`imageWorkerProbe`, `imageWorkerRender`); annotate
and compose keep the export request line. `backend-harness
--image-parity` runs a cold miss round (clearing the imagery cache
namespaces) and a warm hit round per fixture request, compares canonical
JSON, and checks superseded back-to-back requests.

The playback-state family (`mprisPublish`) is typed too: `mprisFromVariant`
and `mprisFromJson` build `MprisRequest` with `MprisSnapshot`
(`src/backendtypes.h`), `Dispatcher::handleMpris` hands it to
`MprisPublisher::publish`, and `MprisPublishResult` travels through the
typed reply overload. `mprisCommand` events use `MprisCommandEvent` through
`DispatcherTransport::typedEvent`; the default serializes the protocol JSON
for the harness, while the bridge builds the `QJSValue` once on the GUI
thread. `backend-harness --mpris-parity` compares 8 snapshot cases across
the JSON and QVariant boundaries and checks 4 command-event payloads.

The backend starts on the first presenting intent (`vbPresentation.intent`
becomes `visible` in `MediaPlayerController.qml`) and stops on teardown. Shutdown
semantics: `shutdown` (or stdin EOF in the test harness) cancels
previews/probes/exports, but **encode jobs are retained** — the GUI
stays alive until they complete, then the bridge drains. Jobs carry
`jobKey`s; encode completion also emits
`{event:"jobFinished", jobKey, ok, code, message}` and
`{event:"jobProgress", jobKey, percent}` events.

The in-process bridge reports busy state through `AppControl1.Status`
from `Dispatcher::busyDetail()`: encode or export in flight, or unsaved
edits the frontend reported via `setState {dirty}`.
`MediaPlayerController.mpStatus()` merges that detail with the window
holder's export/copy flags, so a retained encode keeps `Status.busy`
true even with no window. `vb::media_player_busy` reads `Status` for the
update guard.

## Application host and lifecycle

`vb-app-media-player` (`org.vibranium.MediaPlayer`) is the GUI: the
application QML resides in `qml/MediaPlayer/` (with app-local copies
of the pure JS libs it alone consumes plus `Paths`/`ShellState`/
`Exec`/`Icons`/`AudioNodes` stand-ins) under the plain Qt host
(`src/lib/host`) with a pinned `Vibranium.Common` bundle copy. The
backend bridge runs in a worker `QThread` inside the same process;
`MediaPlayerBackend.qml` uses `vbMediaPlayerBackend` and spawns no
process. The application exposes the following D-Bus interfaces:

- `org.freedesktop.Application`: single-instance activation.
- `AppControl1`: side-effect-free Status, serialized Toggle, and GracefulClose,
  which prompts for unsaved edits and refuses while exports are busy.
  Status reports observed `windows`/`visible` plus the requested `intent`
  from C++ `vb::session::Presentation`. Media Player QML realizes that
  intent through `vbPresentation`: the window `Loader` activates for a
  visible intent or a retained hidden window, reports `ready(gen)` after
  Loader completion (deferred one event-loop turn so queued intents win),
  and `hidden(gen)` when closing deactivates the Loader before C++ quits.
  Pending Open queues the latest URI in C++ and delivers it on realize,
  keeping `mpOpenUri`'s annotation and dirty-replacement guards. The
  clean session checkpoint is still written on `aboutToQuit`.
- `org.vibranium.Annotation1`: Begin validates and reserves synchronously;
  exactly one Finished is emitted, and temporary-file ownership transfers
  on acceptance.

Application state resides in `apps/org.vibranium.MediaPlayer/state.json`.
`session.json` checkpoints record the path, playhead bucket and playback state.
Unsaved edits are reported as an explicit loss (`unsavedEdits`). Clean exits
write `clean:true` and are not replayed. D-Bus activation uses the service
file in `share/`.

Volume is limited to unity (100%) by `QAudioOutput`; per-stream amplification
is unavailable in the standalone host.

`--probe-open` and `--probe-drive` expose integration test entry points.

The edit dock keeps `qml/MediaPlayer/MediaPlayerEditPanel.qml` behind an
on-demand URL `Loader`. The `editPanel` wrapper preserves the `pickerOpen`
and `codeFocused` shortcut contract. The loader latches on the first edit
session with an open file (`_editPanelUsed`) and stays loaded across later
toggles; its properties are bound and its signals connected in `onLoaded`.
The empty viewer therefore compiles and constructs no edit-panel subtree.

`MediaPlayerWindow.qml` is the holder: it owns every probe-visible property,
function, alias and state write, and exposes the native `Window`. Its visual
and input responsibilities are split into sibling types registered in
`qml/MediaPlayer/qmldir`, each taking the holder through a required `holder`
property and routing actions back without duplicating state:

| Component | Responsibility |
| --- | --- |
| `MediaPlayerChrome` | Overlay top toolbar, its sibling shadow, bottom status bar, and the shared button/divider/reading components; publishes the live bar geometry through aliases |
| `MediaPlayerShortcuts` | All window `Shortcut` objects and the focus-bearing key handler (`keyHandler`), with live loader/surface inputs supplied by the holder |
| `MediaPlayerWelcome` | The scrollable welcome page, drop/open/paste actions and the recent media and folder shelves |
| `MediaPlayerOverlays` | Slideshow settings popover, in-window context menu and modal prompts/Save As card; the two Save As fields are aliased back for seeding and focus |
| `MediaPlayerDialogButton` | Shared welcome/prompt button with one hover, icon-cycle and motion-policy rule |
| `MediaPlayerStrip` | Folder filmstrip list, single scroll clock, wheel browsing and extent clamping, publishing `mounted` and `inset` |
| `MediaPlayerViewport` | Fitted viewport shell: video playback loader, photo stage, welcome page, drop highlight and pan/zoom/drop input surfaces; publishes its live children through aliases |
| `MediaPlayerImageStage` | Blurred backdrop, vector probe, graded photo layer, its transform host, still/animated/tile decoders, slide crossfade, ink and crop surfaces, and the picture's sibling shadow |
| `MediaPlayerEditPanel` / `MediaPlayerInfoPanel` | Demand-loaded edit dock and MediaInfo sidebar |

Pure fit, vector-raster, cursor-anchor, zoom-step and upright-angle arithmetic lives in `qml/MediaPlayer/lib/ViewMath.js`, shared by the holder's view verbs and `MediaPlayerImageStage`, with node-vm unit coverage in `tests/unit/media-player-view-math.test.mjs`.

The slideshow popover follows the toolbar's live `y + height` rather than
anchoring across the component boundary; every other overlay binds to the
holder's state or to its own content geometry.

## Lanes and workers

The bridge worker `QThread` owns admission, supersession
(`replaceKey`), encode processes, export-document assembly and the MPRIS
publisher. Work that can block runs as in-process
tasks on the shared bounded `QThreadPool` (7 threads, intentionally
leaked so process exit does not wait for an abandoned decode):

| Lane | Work | Isolation |
|---|---|---|
| Metadata | `probe` (one avformat open: duration, fps, tags incl. lyrics, attached-pic presence), `probeFull` (shared libmediainfo full JSON), `statPath` (exists/isDir/isFile/size for folder-aware open/drop); all three use typed `MetaRequest`/`MetaResult` values with unchanged error codes | pool task; fingerprint cache, 128 entries |
| Preview interactive | `previewStill`, `previewStrip`, `artwork` | lane `PreviewWorker` context on the pool |
| Preview background | `previewOverview` | its own lane `PreviewWorker` context on the pool |
| Export | `composeExport` / `exportCommit` | pool task (libvips compose + QtGui annotation rasterization) |
| Imagery interactive | `imageInfo`, `imagePreview`; typed `ImageRequest`/`ImageResult` with unchanged reply keys and error codes | pool task (libvips via `src/lib/image`) |
| Imagery background | `imageThumb`; typed `ImageRequest`/`ImageResult` | pool task |
| Imagery tile A / B | `imageTile`; typed `ImageRequest`/`ImageResult` | pool tasks, two round-robin lanes |

Background strip thumbnails are isolated from interactive image probes
and previews, and two dedicated tile lanes allow refinement in parallel
with previews. Each lane keeps at most one job in flight and reports to
the bridge worker. `LocalWorkerRunner::call` waits with a deadline and
honors cancellation; expiry or cancellation abandons the task, and that
thread may linger until the blocking call returns. There is no process
kill or crash isolation for a codec failure: a crash in an in-process
worker crashes the app. Export-assembly and worker temp files are
QTemporaryFile-created (O_EXCL, random name, 0600) in the runtime dir
(`vb::paths::vibraniumRuntime()`, i.e. `$VIBRANIUM_RUNTIME` or
`$XDG_RUNTIME_DIR/vibranium`; no `/tmp` fallback), so concurrent
jobs never collide on a shared staging path. Worker replies may reach
64 MiB (a 4096 px preview of incompressible content legitimately
exceeds 16 MiB).

### Preview worker

Keeps **one** decoder context, reused across consecutive jobs for the
same file (validated by a stat fingerprint the lane computes):
the rate-limited open and probe run once, targets ahead of the last
decoded frame decode forward without reseeking, earlier targets do a
keyframe-aware backward seek. Overview scans use `skip_frame=NONKEY`
with clone-fill to the exact 64-tile sheet. Still = aspect-fit ≤192 px
(poster's 10% point when no timestamp given), strip = 4 letterboxed
112×64 tiles at 1 fps, artwork = attached picture (or first video
frame) ≤768 px. All output is MJPEG-encoded in-process and returned as
bytes to the lane, which publishes it into the disk cache.

The decoder tries VAAPI hardware decode first, creating the device
once per process on first use; a failed create falls back to software
decode per-file when the device or codec profile is unavailable
(`VB_PREVIEW_NO_HW=1` forces software). Only frames actually sampled
are transferred back to CPU; discarded seek frames stay on the GPU.
Historical measurements on the reference AMD system: reseek-heavy jobs are ~2× slower
wall-clock on VAAPI but ~10× less CPU (exact seek 313ms/0.03s CPU vs
165ms/0.32s software); forward-hover continuation (no reseek) is
3–4ms on both. Outputs are byte-identical between paths (verified
RMSE 0 across still/strip/overview/exact incl. VP9). The exact preview layer (`previewExact`) decodes the frame covering the precise
hover instant via the same context.

Timeline previews start on interaction. Opening a video, or a duration or
seekability change, requests no strip and no overview. The seek bar's first
pointer entry warms the strip around the pointer once per file identity, and
the first requested timeline preview starts the queue. Cached sheets are
served synchronously; the queue orders the exact frame at the pointer, then
the strip window around it, then the coarse overview after the first seek
hover. Requests carry the media identity `(path, mtimeMs, size)`, and a
replacement at the same path or a source change retires pending and
in-flight requests for the old identity before their results can publish.
Explicit trim previews use the same queue and remain unaffected.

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
export size). Small documents use one `composeExport` request; large
ones upload via `exportBegin`/`exportChunk` (ordered, surrogate-safe
text slices)/`exportCommit`, staged to a bounded temp file
(32 MiB limit; oversized documents are rejected rather than truncated).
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

Composition follows the edit document semantics: full-size
photo under crop offset, quarter-turn rotation, blur plate clipped per
region (or ordered blur applied to the composite-so-far, resampled to
≤96 px like `AnnotationBlur.js`), strokes following
`AnnotationPaint.js` semantics (rasterized by QtGui, composited by
libvips), PhotoAdjust matrix+offset grade (alpha untouched), EXIF
auto-transform **off** for export (matching QtQuick `Image`, measured)
but **on** for thumbnails/previews (orientation-correct display).
Output formats are what this libvips build actually saves (probed at
runtime via `vb::image::supportedSaveFormats()`; PNG/JPEG/WebP/TIFF/
GIF/EXR/FITS/JXL where the build has them — probed, never assumed);
unsupported suffixes return `unsupported-format`. Multi-op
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
as cache files from the imagery lane's libvips worker (shrink-on-load; tiles represent exact source regions and are encoded as
PNG without seams).
Imagery runs as role lanes mirroring the preview lanes — interactive
(probe/preview), background (thumbnails), and two tile lanes
round-robin — each scheduled independently on the bounded pool, so
background strip requests cannot delay the open image, and viewport tiles
can decode concurrently with the preview. TileGrid remains instantiated across file changes but issues requests only
while visible. It cancels its outstanding requests when the path changes,
preventing hidden previews and stale tiles from consuming lane capacity.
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
preview/tile) against streaming loaders and each format's own dimension
caps.

Strip View photograph thumbnails (`imageThumb`) use the background imagery
lane and the same edge buckets as the File Manager. Video posters use the
FFmpeg preview lane. Thumbnail/tile/preview caches are separate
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

Tile and frontend invariants: per-tile replace keys must
format numbers numerically (`QJsonValue::toString()` on a JSON number is
empty; using it would collapse all tiles of a file onto one key, causing
sibling requests to supersede each other); the lane's single probe result is included in
thumb/preview/tile requests instead of every job re-probing;
`TileGrid.ready` indicates that a preview or tile has arrived and controls
when backend-presented stills become visible; a queued refresh must not
outlive the grid (lifetime-token guard in `MediaPlayerTileGrid.qml`).
Autoplay is confirmed only when the playhead actually moves, so a
transient `InvalidMedia` cannot cancel a pending start.

## Video trim encoding

`encodeTrim {jobKey, srcPath, destPath, startMs, endMs}` runs in-process
through `encode.{h,cpp}` on the on-demand `LaneId::Encode` thread using
libavformat/libavcodec/libswscale/libswresample: libx264 superfast/crf18,
yuv420p with even-dimension pad, AAC, MP4 `faststart`; at most 8 decode
threads. A temp file is written beside the destination and published with
`link()` without clobbering an existing file. Progress events come from
output timestamps, and `cancel` interrupts I/O through `AVIOInterruptCB`.
The job is retained across window close until it lands (see lifecycle
above). No subprocess is spawned.

## MPRIS

QtDBus adaptors in `mpris.{cpp,h}`. Registration is lazy (first
snapshot). Protocol semantics: sha256 track ids,
Position extrapolation from 1 Hz samples, Seeked thresholds (paused =
any jump, playing = >500 ms), property deduplication (Position is
computed on Get, never in PropertiesChanged), capability-gated methods,
Seek overflow → Next, SetPosition track-id check. The frontend's
`MM.MediaPlayer` is the only playback authority; snapshots flow
QML → backend (`mprisPublish`), commands return as
`{event:"mprisCommand", action, value}`. Compatibility limitation: `Raise`/
`Quit`/`OpenUri` are no-ops with empty replies — Qt6 `QDBusAbstractAdaptor` cannot
send custom error replies for void methods, and `QDBusError`-returning
slots are not exported at all (verified by introspection).

## Dependencies

Required: Qt6Core/Qt6Gui/Qt6DBus, libvips (pkg-config, fingerprinted;
image work uses the shared `src/lib/image` archive). The FFmpeg
libraries (libavformat/libavcodec/libswscale/libswresample/libavutil)
back preview jobs and trim encoding; the executable spawns no external
ffmpeg/ffprobe process. Optional: libmediainfo via the
shared `src/lib/mediainfo` archive (`HAVE_MEDIAINFO` pattern, same
as the File Manager; without it `probeFull` reports unavailable and the
Info panel shows its existing error). Playback VAAPI is managed by the host's Qt Multimedia FFmpeg plugin,
independently of the backend's preview hardware decoding.

## Failure semantics

An unresponsive job is abandoned at the deadline, releasing its lane;
the worker thread may linger until the blocking call returns. The next
job can use another pool thread. A codec crash is not isolated and ends
the app process. Corrupt or pathological media that produces no decoded
output returns `unavailable` or `failed`. The frontend displays a blank
preview and clears the requested keys so a subsequent hover can retry.
If the worker thread stops unexpectedly, pending QML requests fail and
the next request restarts the in-process backend. Disk caches survive;
rebuilding the in-memory probe cache was measured at approximately
1–13 ms per file. Generation switches never restart a running backend;
reopening the player starts the new generation.

## Limitations and manual verification

- Live-session behaviour (first frame on huge photos, tile refinement
  without blank flashes, scrub smoothness, audible/visible export
  fidelity, `playerctl` control, no orphan workers after repeated
  open/switch/close) requires manual verification on a real compositor and hardware; offscreen
  tests cannot establish these properties.
- VAAPI preview decode probes the render node and falls back to
  software, so unsupported devices degrade instead of failing; exact-seek latency on
  VAAPI hardware can be ~2× software wall-clock (kept for the ~10× CPU
  saving). `VB_PREVIEW_NO_HW=1` forces software.
- Large-image editing is tile-based presentation plus streaming
  export; interactive annotation over a tiled still works on the
  preview-sized document, not at full source resolution.
- File names that are not valid UTF-8 hash lossily on the media-player
  side of the cross-cache, so foreign entries simply miss (own decode
  proceeds); no wrong hit is possible because stat fields are hashed.
