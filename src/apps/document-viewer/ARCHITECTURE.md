# Document Viewer architecture

## Application structure

`vb-app-document-viewer` is a standalone Qt application with the D-Bus identity
`org.vibranium.DocumentViewer`. Its QML frontend lives in `qml/DocumentViewer/` and uses a
pinned copy of `Vibranium.Common` bundled with the application.

`DocumentViewerBridge` owns the MuPDF engine on a worker thread. Synchronous
document queries and edits cross the thread with queued calls; page
renders and document search run asynchronously and deliver results
through `pageReady` and `searchFinished`. Rendered pages are served to
QML by the shared `documentviewer` image provider, backed by a bounded LRU cache
that is cleared whenever the document changes.

The engine's public contract stays in `src/documentviewerdoc.h`
(`DocumentViewerDoc`); its implementation is split by responsibility across
`src/documentviewerdoc*.cpp` translation units sharing
`documentviewerpdf.h`, `documentviewerselection.h` and
`documentviewersigning.h` for internal helpers:

- `documentviewerdoc.cpp`: document open/close, editable transactions, page
  sizes, metadata, outline, object lifetime and text-cache invalidation.
- `documentviewerdoc_render.cpp`: fitz/page geometry and page rendering with
  link, annotation and widget overlays.
- `documentviewerdoc_ocr.cpp`: OCR language discovery, diagnostics and
  cached per-page OCR.
- `documentviewerdoc_text.cpp` / `documentviewerselection.h`: structured-text
  selection geometry, whole-document search and cancellation.
- `documentviewerdoc_annotations.cpp`, `documentviewerdoc_shapes.cpp`,
  `documentviewerdoc_signatures.cpp`: annotation creation, custom-shape
  appearance and OpenSSL PKCS#7/CMS signatures.
- `documentviewerdoc_redactions.cpp`, `documentviewerdoc_annotedit.cpp`:
  redaction marks and annotation mutation/resize/image-stamp modes.
- `documentviewerdoc_io.cpp`: page operations, form widgets, undo snapshots,
  saving and page-image export.
- `documentviewerpdf.cpp`, `documentviewerimage.cpp`,
  `documentviewersigning.cpp`: pure MuPDF/Qt conversion helpers, image and
  free-text appearance rendering, and optional OpenSSL signer/verifier glue.

All engine units and the bridge link into `libvb-document-viewer-engine.so`;
the main executable stays free of libmupdf.

All page geometry exchanged with QML is in fitz page space: points at
72 dpi, top-left origin, with the document page rotation applied. The
view rotation is an extra clockwise display transform applied by
`DocumentViewerGeometry.js`.

## Window and application lifecycle

The app runs as a single instance through its D-Bus name. D-Bus
activation is defined in `share/`. The window uses the largest screen
reported by `VbHost.screens`.

The application exposes:

- `org.freedesktop.Application`: `Open` opens a document, `new` opens the
  document picker.
- `AppControl1`: `Status`, `Toggle` and `GracefulClose`. A dirty
  document prompts before closing.

`DocumentViewerWindow.qml` remains the single authoritative state owner and
public verb surface. Its visual chrome, keyboard shortcuts, context-menu /
OCR helpers, signature actions, hit-testing/resize geometry, pointer handlers,
text-selection requests, document actions, preferences, document/tab lifecycle,
session checkpoints and file actions are split into
`DocumentViewerWindowChrome.qml`, `DocumentViewerShortcuts.qml`,
`DocumentViewerMenus.qml`, `DocumentViewerSignatures.qml`,
`DocumentViewerHitTesting.qml`, `DocumentViewerPointerActions.qml`,
`DocumentViewerSelection.qml`, `DocumentViewerDocumentActions.qml`,
`DocumentViewerPreferences.qml`, `DocumentViewerDocumentLifecycle.qml`,
`DocumentViewerSession.qml` and `DocumentViewerFileActions.qml` (registered in
`qml/DocumentViewer/qmldir`).
Each receives `win: root` and reads/writes state only through the holder;
chrome item references are published back as readonly properties so holder
functions keep one path to live objects. The holder retains thin delegating
wrappers for extracted verbs so external callers keep one stable API.

## Editing and state

Annotations, ink, text boxes, notes, shapes, typed signatures, image
stamps and redaction marks are stored in the PDF document through
MuPDF. Every edit pushes an undo snapshot. Form widgets can be filled
from the page or the sidebar. Page operations rotate, insert, delete
and move pages; redactions are applied per page with pixel-level image
redaction.

Application preferences live in
`apps/org.vibranium.DocumentViewer/state.json`. Session recovery stores the open
document state and view in `session.json` under the same directory.
Clean saves and clean closes update the checkpoint; a dirty document is
restored with its unsaved edits and view.
