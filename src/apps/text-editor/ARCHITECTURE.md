# Text Editor architecture

The service is the single authoritative owner of every open document: its
text, saved snapshot, revision sequence, undo history, Vim engine state,
file identity and conflict state. The QML window keeps a rendering
projection of the active document and sends editing intentions; replies
carry the authoritative changes to apply back to that projection.

Path resolution uses `vb::paths` and the host `VbPaths` singleton;
`Paths.qml` only forwards those values. Icons load from
`VbPaths.asset("icons")` under `<generation>/share/vibranium/icons`, never
from a checkout.

## Application structure and lifecycle

The standalone GUI (`org.vibranium.TextEditor`) runs `qml/TextEditor/`
under a Qt host with a pinned `Vibranium.Common` bundle. App-local
adapters provide `AppWindow`, `Paths`, `ShellState` and `Icons`.
`TextEditorBackend.qml` talks to the typed `TextEditorNativeBackend`
singleton (`TextEditorBackendBridge`, registered through `QML_ELEMENT`/
`QML_SINGLETON` by the `TextEditor` QML module), which hosts `Service`
on a dedicated worker `QThread` inside the GUI process. The shipped app
starts no backend child, resolves no backend executable and has no
backend mode flags. The QML facade curries the bridge's typed methods
only; protocol command names and argument maps stay inside the bridge.

The application owns one tabbed window and enforces a single instance
through its D-Bus name. `Open(uris)` adds tabs. `AppControl1` reports
whether any tab is dirty and whether a save or journal write is pending.
`GracefulClose` prompts when unsaved changes exist. D-Bus activation is
provided by the service definition in `share/`.

Application settings reside in `apps/org.vibranium.TextEditor/state.json`.
The in-process service owns `$VIBRANIUM_STATE/text-editor-history.json`.
`session.json` checkpoints tabs, paths, cursor and scroll positions, and
unsaved text within a 2 MiB budget. Tabs exceeding the budget reopen
from disk and report `text:<name>` losses.

## Ownership model

| Fact | Owner |
| --- | --- |
| Document text, line index, byte count | Service `Document` (per tab id) |
| Saved snapshot and dirty state | Service (`savedBlocks`, `savedStateId`) |
| Undo/redo stacks and grouping | Service history recorder |
| Vim mode, counts, operators, registers, command line | Service `VimState` per document |
| Search matches for find/replace | Service (snapshot scans); window caches the payload |
| Change marks (gutter) | Service diff against the saved snapshot |
| File reading, decoding, atomic writes | `tefileio` (`src/fileio.{h,cpp}`), called on Service workers |
| Journal file (undo history + cursor positions) | Service |
| Auto Save scheduling and eligibility | Service timer |
| External-modification detection and conflict state | Service (`QFileSystemWatcher` + pre-save stat) |
| Cursor, selection, scroll, viewport pages | Window (presentation) |
| Editor widget text (native input / virtual pages) | Window projection, reconciled from replies |

The window's per-tab records keep the projection text and presentation
state (cursor, scroll, depths and conflict mirrors). They are never
written back except through the mutation pipeline or the explicit
recovery paths (backend-restart reseed, stale-rejection resync), both of
which re-establish the service from the projection after a failure.

### Frontend projection and startup

Small documents project as one string. A large open fetches the backend
text as parts (`getRange` chunks): the virtual buffer adopts the part
strings directly and the tab record, saved snapshot and dirty check all
work on parts (`TextBuffer.equalsParts`), so no joined copy of a large
document is materialized in QML (a save joins once through the buffer
cache, then the tab returns to the string representation). Buffer
replacements allocate a fresh parts array, so tab snapshots taken from
`documentParts()` stay valid across edits.

Presentation follows the shared `AppWindowLoader` pattern:
`TextEditorApp` presents a `TextEditorController` surface
(`TextEditorSurface`, an `AppWindow`) that maps with its loading label
while the retained, background-precompiled `TextEditorWindow` component
attaches as its content. The surface does not depend on backend
readiness; the holder keeps a standalone surface fallback for direct
instantiation (probes). Hide prepares the holder for unload before
presentation drops, the loader then releases the surface, and the
backend session stops after in-flight writes settle. A quick reopen
while an unload is pending is folded into the pending unload/re-present
(`_unloadPending`) so exactly one surface and at most one backend
session exist per show, and repeated close/reopen cycles stay clean.

Historical characteristics measured before the in-process refactor
(offscreen, daemon era): backend USS ≈63 MB for a 20 MiB document and
≈235 MB for 100 MiB, stable across repeated open/close cycles; frontend
USS settled at ≈350 MB for 20 MiB and ≈690–930 MB for 100 MiB depending
on GC timing. After the window was destroyed, frontend USS remained
elevated (anonymous private heap) but fluctuated and dropped during
subsequent allocations; retained heap was free, reusable
GC/allocator space, not live objects. No forced GC or allocator
trimming is used.

## Process and protocol

The shipped app and backend are one process. `TextEditorBackendBridge`
creates the `Service` on its worker `QThread`; the QML facade calls typed
bridge methods (open, edit, search, save, history, ...) and the bridge
builds the same protocol-2 request/event message shapes as
`QVariantMap`s internally. The test-only stdio harness keeps the JSON
boundary. The bridge reports service busy state to `AppControl1.Status`;
the update guard still refuses a busy editor.

The test-only `tests/backend_harness.cpp` target `backend-harness` reads
one JSON object per line on stdin and writes one per line on stdout
(shared `vb::ipc` JSON-lines transport, 8 MiB line cap) for fixtures.
The first line is a `ready` event with `protocol: 2`. Every command has
an `id`; every reply carries it back. Unsolicited events are `conflict`,
`journal` (pending transitions) and `saveError`. Diagnostics go to
stderr; stdout is protocol only.

Offsets are UTF-16 code units throughout — the unit QML text widgets and
`QString` both use. Splice boundaries from the window never split a
surrogate pair (the window's change detection adjusts, and the service
rejects splices that would split one). Editor operations are written to
never produce lone surrogates: Vim character motions/operators move by
grapheme cluster. Steps segment a bounded ±256-unit window of the
containing line (grown ×4 up to 24 attempts, then a whole-line
fallback); when the window holds a context-sensitive code point (ZWJ
emoji sequences, regional-indicator pairing, Indic conjuncts, tag
characters) the step instead walks the line sequentially from the
last ASCII cluster-start anchor before the caret (full-line finder
positioned there; slicing a substring restart is not equivalent),
because a windowed `setPosition` segments those differently from
full context. On a 200–400k-unit line such a fallback step measures
≈0.9–1.8 ms (full-line finder construction dominates); ordinary
windowed steps measure microseconds. Every finder walk is progress- and range-guarded:
Qt's finder returns `true` with position −1 past either end, so every traversal must validate its position and progress. `make grapheme` runs the isolated boundary suite (random
ZWJ/regional-indicator/combining lines, block-straddling clusters, a
400k-unit line) under `ulimit -v` 2 GiB and a 60 s timeout, printing
each case before it runs. The full unit suite prints each test group
before running it and is likewise run under explicit memory/time caps.
Character search steps by code point, and case conversion is per code
point with whole-string casing (ß→SS). Byte accounting follows the
legacy rule (pair = 4 bytes, lone surrogate = 3) via context-aware
deltas for any externally produced lone halves; saved bytes go through
`QString::toUtf8`, which would drop them.

### Revisions

Each document carries two counters:

- `seq` — a strictly increasing protocol sequence. Every mutation
  command (`edit`, `vimKey`, `vimPaste`, `undo`, `redo`, `replaceAll`,
  `conflictResolve`) increments it exactly once when processed on the
  event thread. Plain edits must present `baseSeq` equal to the current
  `seq`; a mismatch (or removed-text mismatch) is rejected with
  `{stale: true, seq}` and no state change.
- State ids — a per-document timeline for dirty tracking. Every recorded
  transaction moves `stateId` to a fresh id; undo/redo move it back to
  the transaction's stored `beforeState`/`afterState`. `dirty` is
  `stateId != savedStateId`, so undoing back to the exact saved state is
  clean again, while reaching identical text by a new branch stays dirty
  until the next save.

The window runs a serialized pipeline (`TextEditorPipeline.qml`): at
most one mutation is in flight, so `baseSeq` is always the last
acknowledged `seq`. Fencing is two-sided. In the shared transport
(`TextEditorBackend.qml` and its bridge), every session start bumps a
generation; queued requests carry their admission generation and are
failed — never replayed — if the generation has moved on, and requests
issued while stopping settle immediately. In the window, replies captured against an
older generation are dropped, and the reseed that follows a reconnect
re-establishes the documents from the projections before mutations
resume (the pipeline also refuses to send while the backend is down,
so nothing can cross the boundary in the first place).

### Commands

| Command | Purpose |
| --- | --- |
| `ping` | Protocol/version/busy check |
| `setHistoryPath` | Journal location (loaded lazily, once per path) |
| `setUndoLimit` | Global history depth (1..500), trims every document |
| `setAutoSave` | Enable the 15 s auto-save timer (`intervalMs` for tests) |
| `createDoc` | New empty document (idempotent) |
| `open` | Read a file on a worker; install clean, restore journal + position |
| `blobBegin/blobChunk/blobEnd` | Chunked document upload (`kind: text|saved`) for loads and reseeds |
| `edit` | One revision-checked splice with history recording |
| `vimKey` | One logical Vim key (cursor sync + viewport lines ride along) |
| `vimPaste` | System-clipboard paste in the current Vim mode |
| `vimGet` | Vim projection query (also performs cursor sync) |
| `vimSetEnabled` | Enable/disable Vim for a document (resets its Vim state) |
| `undo` / `redo` | History steps; reply carries sequential `changes` |
| `replaceAll` | Streaming snapshot scan on a worker (no match cap; the joined span is built off-thread), one splice + one transaction on the event thread if the text version still matches; spans over 1 MiB units reply `needsFetch` |
| `analyse` | Stats/words/diff-runs against the saved snapshot, revision-tagged |
| `stats` | Stats + MD5 digest (snapshot, worker) |
| `findAll` | Literal matches over a snapshot (worker) |
| `getRange` | Bounded range fetch (projection install/recovery), ≤ 1 MiB units |
| `save` | Atomic write of a snapshot; pre-commit external-change verification |
| `flushHistory` | Checkpoint + durable journal write for a clean document |
| `conflictResolve` | `reload` / `keep` / `overwrite` / `saveAs` for a pending conflict |
| `setPosition` | Record the remembered cursor line (fingerprint computed on the write worker) |
| `drop` | Release a document (flushes its journal checkpoint first when clean) |
| `shutdown` | Answered after in-flight writes finish |

Mutation replies carry `seq`, `dirty`, `canUndo`, `canRedo`, depth
counters and, where text changed, `changes: [[start, removedLen,
inserted], ...]` in application order. Vim replies also carry the full
Vim projection the chrome renders (`mode`, `count`, `operator`,
`command`, `lastSearch`, selections, message, optional `action` for
save/quit/open/option side effects, and `clipboard` when a yank should
reach the system clipboard).

## Document representation

`Document` is a flat list of text blocks (≤ 32,768 UTF-16 units, target
16,384) plus two Fenwick indexes over block lengths and newline counts,
and a per-block newline-offset index.

- A keystroke edits one block in place: it copies at most that block,
  rebuilds that block's newline index, and updates the Fenwick trees in
  O(log blocks). No other block's offsets are touched.
- Structural edits (paste, multi-block delete, block split/merge)
  replace a run of blocks and rebuild the Fenwick trees in O(blocks) —
  three orders of magnitude smaller than the text at editor scale.
- `lineForOffset` is newline prefix-sum + binary search in one block's
  index; `offsetForLine` is the inverse. Both are O(log blocks).
- `slice`/`text` walk the spanned blocks only. `stats` is a single
  streaming pass used by the debounced analysis, never per keystroke.
- Byte count is maintained incrementally with a context-aware delta
  (one neighbouring unit each side), so surrogate pairs straddling a
  splice boundary are counted correctly.
- Tiny blocks are coalesced with neighbours, oversized blocks split, so
  fragmentation stays bounded after long sessions (measured: 30,000
  scattered edits leave insert latency unchanged).

Snapshots for workers and saves are `QVector<QString>` block lists:
copying the vector shares the underlying string data, so a snapshot
costs O(blocks), not O(text). Workers build a temporary `Document` from
the snapshot for search/stats/diff; the save writer streams the blocks
through `QSaveFile` with cross-block surrogate handling.

The block list is contiguous and cache-friendly. At 20–100 MiB, a
structural rebuild requires approximately 1–3k pointer-sized operations,
without tree balancing or pointer traversal. Measured at 20 MiB, median
single-character insertion takes approximately 11 µs and median line
lookup approximately 0.2 µs.

## History and journal

Transactions are `[cursorBefore, cursorAfter, [[offset, removed,
inserted], ...]]` with offsets relative to the document at that step —
using journal format version 1. Transaction grouping follows these rules: typing-adjacency merging within 600 ms, insert-session
merging while Vim insert mode is open, standalone transactions for Vim
presses, replace-all and menu actions. Undo/redo validate each recorded
splice against the live text (`history::replay`); a mismatch clears both
stacks, removes the journal entry and reports `invalid`.

The journal file (`<state>/text-editor-history.json`, mode 0600) holds
`{"version":1,"files":[[path, fingerprint, undo, redo], ...],
"positions":[[path, fingerprint, line], ...]}`. Fingerprint is the MD5
hex of the saved text. Entries are checkpointed when a document becomes
clean, on save (stacks captured at save start), on tab drop, and via
`flushHistory`; writes are atomic (private temp, fsync, rename,
directory fsync) on the single write worker and coalesced. Per-file
512 KiB and global 4 MiB budgets retain a contiguous suffix nearest the
current document, least-recent files evicted first.

Remembered cursor positions live in the same file's `positions`
section, written by `setPosition` at lifecycle boundaries (tab stash,
window hide/unload, tab close) with the fingerprint computed on the
write worker from a snapshot. On open/load, a position whose fingerprint
matches the loaded saved text and whose line is in range restores the
cursor as part of the open reply, so the first frame already shows the
remembered line. Older readers ignore the extra key; newer readers
tolerate its absence.

## Vim engine

`VimEngine` (`vim.h`) implements motions, operators, counts, text objects,
visual modes, registers, command-line operations, smartcase search and
insert-mode `Ctrl-W` using the shared `Document` splice primitive. Its
methods span three translation units: `vim.cpp` owns line/character/word
helpers, motions, operators, text objects and visual-mode handling;
`vimkeys.cpp` owns `press`, `pasteSystemText`, `finish` and normal/pending
key dispatch; `vimcommands.cpp` owns `searchIn` and the command line
(`:substitute`, search accept/repeat, `:w`/`:q`/`:e`/`:set` actions).
`vimutil.h` holds the pure code-unit and newline helpers shared by those
units. Each logical key press records its sequential edits as one
transaction. Plain editing and Vim therefore share one mutation and
history system.

Replace-mode typing is handled by the engine. `df<char>` is unsupported.
Substitution uses ECMAScript `std::regex` with literal replacement.
The engine is independently testable through unit tests and IPC fixtures.

## Concurrency

- Bridge worker event thread: all document mutations, Vim presses,
  history recording, conflict decisions and reply assembly, in arrival
  order. Deterministic and lock-free. The GUI main thread owns QML only.
- Analysis pool (2 threads): `analyse`, `stats`, `findAll`,
  `replaceAll` scans, `open` reads — all against block snapshots tagged
  with `seq`/`textVersion`. Each job holds a per-document token: a newer
  request for the same kind flips the older job's cancel flag (checked
  between blocks in the document scans), so superseded work stops
  instead of merely being discarded. Discarded-by-revision replies at
  the window remain the second line of defence; replace-all additionally
  re-checks the text version on the event thread before applying. After
  a large analysis or a large document drop, the service returns freed
  heap pages with `malloc_trim` (glibc only, bounded paths only — never
  per edit).
- Write worker (1 thread): saves (serialized, so two saves of one path
  land in issue order), journal writes, position fingerprints, and
  conflict reload reads. A save snapshots at command receipt; edits
  during the write land after it and stay dirty. The written snapshot —
  not the live text — becomes the saved snapshot.
- Auto Save is a 15 s `QTimer` on the event thread. A tick saves only
  documents that are dirty, pathed, not already saving and not in
  conflict, through the same `beginSaveInternal` path as manual saves.
  Disabling stops future ticks; an in-flight write completes.

Shutdown (and stdin EOF in the test harness) is deferred until the write
worker drains, so a save or journal checkpoint issued just before exit
still lands.

## Files, conflicts and the update guard

`tefileio` (`src/fileio.{h,cpp}`) owns the byte-level file boundary:
`FileIdentity` and `FileFormat`, BOM/encoding detection, strict UTF-8 and
UTF-16 validation, newline-style tracking (`LoadedNewlines`), streaming
block-list MD5 digests, and `QSaveFile` writes with pre-commit identity
verification. It reads and writes block snapshots only, so Service can run
it on its analysis and write pools without sharing live document state.
`Service` still owns conflict decisions and the watcher baseline.

Opening detects the on-disk format and preserves it. BOMs select
UTF-8/UTF-16LE/UTF-16BE (UTF-32 is detected and treated as unsupported);
UTF-8 validity and UTF-16 surrogate pairing are checked strictly. The
engine still works on LF-normalized text (dirty state is about content,
not spelling), but the service records the dominant newline style and,
for mixed files, every separator; saves re-encode with the document's
encoding, BOM and per-line spellings, insertion points inheriting the
affected line's spelling. A file that cannot be decoded losslessly
opens viewable (lossy) but refuses in-place saves with
`unsupported-encoding` — manual and Auto Save alike; Save As writes a
valid UTF-8 copy with the newline spellings preserved. The 1 GiB cap
remains. Writes go through `QSaveFile` (atomic rename, target mode
inherited).

Each pathed document records a filesystem identity (device, inode,
mtime, size) at open/load and after every successful save. A
`QFileSystemWatcher` watches the file and its directory (so atomic
replacement by another editor is seen); a notification whose stat
differs from the baseline enters the conflict state and emits a
`conflict` event. Every save — manual, overwrite-excepted, and Auto
Save — re-stats the target immediately before the rename commits and
fails with `external-modification` on mismatch. Resolutions are explicit
window decisions sent back as `conflictResolve`: reload (worker re-read,
journal/position restore, `needsFetch` for the projection), keep (adopt
the external identity as the baseline, but mark the document
externally-diverged: Auto Save stays suspended and only a manual save
or the explicit overwrite authorizes replacing the disk contents),
overwrite (forced save), or save-as. While a conflict is pending, Auto
Save skips the document and manual saves are refused. The residual race is the stat-to-rename
window inside one write: an external rename landing exactly there is
either overwritten (last rename wins) or caught by the watcher right
after, when the identity differs from our new baseline.

The in-process bridge reports busy state to `AppControl1.Status` from
the service's own state: any document whose `stateId` differs from its
saved state, or any write in flight (`Service::busy()`). `vb-update`
consults `vb::text_editor_busy` (which reads `Status`) before changing
the checkout/runtime and again before reloading the shell.

## Frontend contract

The window owns the following presentation responsibilities:

- the editor widgets and their synchronous local edits (plain typing is
  applied to the projection immediately and sent as a revision-checked
  splice through the pipeline — no IPC round trip sits in the keystroke
  path);
- for large documents, `VirtualTextEdit`'s paged shaping over the same
  projection buffer (`TextEditorBuffer.mjs`, the old chunked buffer,
  retained purely as rendering storage);
- cursor/selection/scroll presentation, viewport virtualization, caret
  geometry, decorations (gutter, diff bars, minimap painted from
  backend-supplied runs but projected locally for immediacy while an
  analysis is in flight);
- menus, dialogs, pickers, clipboard integration (a yank's text arrives
  in the reply and is copied locally), preferences and settings.

The window's chrome is split into sibling components inside its `content`
item, each bound to the window through `host` with no shadowed ids:

- `TextEditorTopBar.qml` renders the tab strip and toolbar and owns
  `revealActiveTab()` over `tabsScroll`/`tabsRow` (the window forwards
  `_revealActiveTab()` to it);
- `TextEditorStatusBar.qml` renders the Vim command line and cursor/path
  readouts;
- `TextEditorFindBar.qml` renders find/replace/goto;
- `TextEditorSettingsPanel.qml` renders the Settings card at `z: 490`,
  above `TextEditorAppMenu` (`z: 270`, scrim, app `ContextMenu` and toast)
  and below `TextEditorDialogs` (`z: 700`, Vim onboarding, unsaved-changes
  and conflict cards plus the picker shield);
- `TextEditorShortcuts.qml` owns the global `Shortcut` bindings and routes
  every activation back to `host`, the find bar or the settings panel.

Host-bound `QtObject` controllers share the window's logic without owning
state:

- `TextEditorViewSettings.qml` owns the view, settings, Vim-prompt, zoom and
  preference actions; `TextEditorCanvasPaint.qml` owns canvas decoration
  painting, tab-dot projection and wheel/caret viewport scrolling.
- `TextEditorVimKeys.qml` owns Vim/keyboard routing, clipboard integration,
  Vim actions/options, conflict popup enqueueing and key-driven local edits
  (splice, indent, replace range); pure key translation lives in
  `TextEditorKeys.js` (`node-vm` suite `app/text-editor/unit/text-editor-keys`).
- `TextEditorMutation.qml` owns the serialized mutation/reply pipeline:
  metadata application, change splicing, chunked backend fetch/install,
  stale-rejection resync, position/history reporting and conflict event
  routing.

All four write `host` state and reach the visual tree through read-only
geometry handles on the `content` surface; native clipboard/singleton access
and every `Connections` object stay on the holder. The window forwards every
public function so the single surface contract and keyboard routing are
unchanged.

All state (menu, prompt, conflict, toast, settings, tab and document state)
and every decision stay owned by `TextEditorWindow.qml`; the split
components are presentation, keyboard routing and stateless action/rendering
helpers only.

`TextEditorBackend.qml` is a thin adapter: chunked uploads, one helper
per command, unsolicited-event forwarding (`conflict`, `journal`,
`saveError`). `TextEditorModel.mjs` retains only projection geometry,
the font ladder and scroll arithmetic; analysis, search and diff run
in C++ (the immediate large-document diff projection remains, as a
presentation projection of backend runs).

Recovery: a stopped backend worker fails the in-flight mutation through
the bridge; the next start reseeds every tab from its projection (the
journal restores histories and positions), generation fencing drops
replies from the old generation, and a stale-rejected edit resyncs by
fetching the backend text and re-sending the local difference once.

## Limits

- Mixed-newline files preserve each line's spelling; lines created by
  edits inherit the affected line's spelling. Uniform files use the
  dominant style. Saving re-encodes from the internal LF text.
- A document is capped at 1 GiB; the window projection holds a second
  copy of the active document for rendering (deliberate: Qt shapes from
  it synchronously).
- Open reads and decodes the whole file before the first reply; at
  100 MiB that is a few hundred milliseconds on the worker while the
  window shows the load veil. Viewport-only fetching was rejected for
  now: it made search, save and tab-switch correctness depend on fetch
  completeness for no measured gain at editor scale. A future
  viewport-oriented projection remains possible if frontend memory
  (a ~800 MB heap watermark after a 100 MiB open in a long-lived shell,
  proven reusable but not small) ever justifies it; that is recorded as
  a possible improvement, not an outstanding requirement.
- `analyse` diff streams lines directly from the snapshot blocks
  (head/tail cursor trims, Myers only over the bounded ≤1,200-line
  middle; larger middles mark wholesale, ).
- Lone-surrogate byte accounting follows the legacy counter (3 bytes);
  on-disk bytes drop lone surrogates, .
- Position restore requires an exact fingerprint match with the saved
  text; unsaved edits at close therefore do not restore a position.

## Typed in-process boundary

The document family is typed end to end in `src/backendtypes.h` and
`src/backendtypes.cpp`: `DocumentRequest`, `DocumentReply` and
`DocumentEvent` cover every command, result and service event. `Service`
parses, mutates and fills those values without JSON; the in-process bridge
parses QML arguments with `documentRequestFromVariant`, posts the struct to
the service thread, and builds `QJSValue` once on the GUI thread. Only the
test/stdio harness serializes through `documentReplyToJsonObject` and
`documentReplyToReply` at its external boundary. `backend_harness
--document-parity` replays 27 fixture requests through both boundary
parsers and compares canonical replies and events.

## Local verification

Run from the application directory:

```sh
make          # build
make test     # document, history and Vim tests
make bench    # document benchmarks (optional MiB argument)
make grapheme # isolated grapheme-boundary tests
```

The `--probe-open` and `--probe-drive` options support application-level
integration testing.
