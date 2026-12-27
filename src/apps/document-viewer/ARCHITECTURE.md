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
