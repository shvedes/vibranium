# M15 large-file splits and parity record

M15 in #38 splits the large modules by responsibility while keeping behavior
and on-screen flows unchanged. The split stack is cumulative on
`refactor/phase-4`; every new source file starts under the 800-line cap and
every existing file shrinks only through the size ratchet.

## Split results

| Module | Before | After / extracted responsibilities |
| --- | --- | --- |
| File Manager window | `FileManagerWindow.qml` 24,342 lines | `FileManagerWindow.qml` 18,990 lines; operations, pane tabs, bookmarks/network dialogs, diagnostics, status bar, root warning, preview pane, menu entries, settings dialog, prompt/disk properties, toolbar/header, notice pile/drag overlay, sidebar/layout, drag routing/feedback and dialog overlays/loaders in focused components/JS helpers (62 files touched) |
| File Manager deviceservice | `deviceservice.cpp` 7,802 lines | `deviceservice.cpp` 1,888 lines; UDisks core, mountinfo, drive health/attributes, network places, admin session/polkit, mount-point inspection/mutation and shared internal headers |
| Media Player | `MediaPlayerWindow.qml` 7,172 lines, `VideoPlayback.qml` 2,895 lines | `MediaPlayerWindow.qml` 3,961 lines, `VideoPlayback.qml` 1,938 lines; thumbnails/recents/welcome shelves, folder filmstrip, video transport/seek/trim/volume, viewport/image stage/view math, chrome, overlays/shortcuts/dialogs (38 files touched) |
| Document Viewer | `DocumentViewerWindow.qml` 7,148 lines, `documentviewerdoc.cpp` 5,803 lines | `DocumentViewerWindow.qml` 2,506 lines, `documentviewerdoc.cpp` 404 lines; MuPDF render/OCR/text/selection/annotations/shapes/signatures/redactions/annot-edit/IO units, dialogs, sidebar tabs/model, navigation, hit-testing, pointer actions, selection, document actions, preferences, lifecycle/session/file actions, chrome/shortcuts/menus (56 files touched) |
| Menu | `MenuPanel.qml` 6,544 lines | `MenuPanel.qml` 3,431 lines, `Menu.qml` 3,461 lines, `Entry.qml` 3,610 lines; row delivery/install/frame trace, keyboard routing, height flow/view tree, debug IPC surface, result handoff/activation/probe/refs, row actions and pure action rules (25 files touched) |
| Text Editor | `TextEditorWindow.qml` 6,132 lines, Vim engine 2,289 lines | `TextEditorWindow.qml` 3,018 lines, `vim.cpp` 1,274 lines; find/settings/status/top bars, file I/O boundary, overlays/dialogs/shortcuts, view settings/canvas paint, Vim key/mutation pipeline, Vim key dispatch and commands (31 files touched) |
| Yt Music | `YtMusicController.qml` 6,334 lines | `YtMusicController.qml` 1,900 lines; artwork/lyrics/settings/queue/library, downloads state machine, service command handling, browse/search/page state, library/account/playlist writes, pure projection helpers (43 files touched) |
| File Picker | `FilePickerWindow.qml` 6,380 lines | `FilePickerWindow.qml` 1,727 lines; places/path field, listing and selection controllers, menus/dialogs, window chrome views (27 portal files and 8 picker feature files touched) |

Lineage for moved/renamed files is recorded in `tests/retirement.toml`
`[[moved]]`; shrink-only caps live in `tools/checks/size-baseline.toml`.
Split descendants are new files under the 800-line cap, while the original
files stay shrink-only in the baseline.

## Verification

Run on the M16 head after staging the generated Host plugin with
`make -C src/lib/host stage-qml-plugin`:

- Selected module suite:
  `bash tests/shell/run-all.sh --only app/file-manager/,app/media-player/,app/document-viewer/,app/text-editor/,app/yt-music/,shell-feature/menu/,shell-feature/pickers/,tool/file-picker-portal/,qml-common/menu/`
  → 60 OK, 8 QML component probes initially failed only because
  `Vibranium.Host` was not staged in this checkout; after staging the plugin
  the same 8 probes passed (490 assertions).
- Remaining targets: 6 compositor-dependent menu targets return `BLOCK` under
  the headless policy (no isolated compositor automated yet), and
  `shell-feature/menu/component/settled-waiters-seam` reports `EMPTY` (no
  assertion executed). Those are the documented headless boundary, not M15
  regressions.
- Module regression evidence from the split slices: File Manager (contract/backend/
  mount-point/standalone/unit), Media Player (motion/annotation/native/
  standalone/unit), Document Viewer (window/sidebar/dialogs/navigation/model),
  Text Editor (contract/native/standalone/unit/CMake 24,752 checks), Yt Music
  (contract/native/standalone/transport/residency/unit), Menu and File Picker
  (unit/component/contract) all pass in the suite above.
- Policy suite: size ratchet, source coupling, manifest/catalog/AGENTS/
  CODEOWNERS, ownership, qmllint and architecture checks pass.
- The Text Editor pilot record (`docs/design/text-editor-pilot.md`) carries
  the measured startup/memory parity for that module. The split slices preserve
  lazy loading and state ownership; live compositor pixels, input timing and
  per-module startup/memory benches were not re-measured headlessly and remain
  subject to the VM-session boundary in #35 §3.6.
