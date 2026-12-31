# Transport and API inventory

Baseline inventory at `master` `0e2f0f6b`. This records the transport and API
surfaces that cross module or process boundaries in Phase 0; it does not move
or version them. File paths are repository-relative.

## Process-to-process transports

| Surface | Direction / peers | Contract and implementation | Notes |
| --- | --- | --- | --- |
| Shell command socket | Shell ↔ `src/commands/vb-shell`, `vb::cli::ShellClient` | JSON Lines over a Unix socket at `$VIBRANIUM_RUNTIME/shell.sock` (fallback `$XDG_RUNTIME_DIR/vibranium/shell.sock`); `hello` handshake, then `v1:` envelopes with request `id` and progress lines. Server: `shell/common/bus/ShellSocket.qml`, `IpcRouter.qml`, `IpcProtocol.js`. Client: `src/commands/vb-shell`, `src/lib/cli/include/vb/cli/shellclient.h`. | Protocol limits are documented in `shell/common/ARCHITECTURE.md`: 4 MiB socket reply cap with `data.items` paging, 64 MiB snapshot cap, 64 outstanding requests, 16 connections. No Vibranium code calls `qs ipc`; `IpcHandler` targets remain for interactive use. |
| Settings daemon D-Bus | Shell/apps/CLI ↔ `vibranium` daemon | Bus name `org.vibranium.Daemon`; object `/org/vibranium/Daemon1`; interface `org.vibranium.Daemon1` (`Transact`, per-domain properties, `Committed`, errors under `org.vibranium.Daemon1.Error`). Implementation: `src/services/vibranium/src/transport/dbus_service.{h,cpp}`; activation: `src/services/vibranium/share/org.vibranium.Daemon.service.in` and `vibranium.service`. C++/QML client: `src/lib/daemonclient/` (`DaemonClient`, `VbDaemonClient` in `Vibranium.Host`). | Reads do not auto-start the daemon; with no owner the client reads the verified publication files under `$VIBRANIUM_RUNTIME/pub` (or `$XDG_RUNTIME_DIR/vibranium/pub`) read-only. `Transact` may activate the daemon. The daemon is the single writer of `settings.json`/`settings.env`. |
| Settings CLI | Shell/settings clients → `vibranium` one-shot client | `vibranium --json <group> <verb> ...` (for example `vibranium --json settings transact`, `theme list`, `wallpaper set`). Implementation: `src/services/vibranium/src/main.cpp` and CLI modules. | Shell callers are in `shell/common/settings/Settings.qml`, `MiscSettings.qml`, `HyprlandSettings.qml`, `shell/features/wallpaper/Wallpaper.qml` and theme pickers. No shell path writes `settings.json` directly. |
| Clipboard service D-Bus | Native clipboard daemon ↔ shell/CLI | Bus name `org.vibranium.Clipboard`; object `/org/vibranium/Clipboard1`; interface `org.vibranium.Clipboard1` (`List`, offer/selection methods, `Changed` signal). Implementation: `src/services/clipboard/src/main.cpp`; activation: `src/services/clipboard/share/vibranium-clipboard.service`, `org.vibranium.Clipboard.service.in`. | Also owns data-control capture from Wayland; protocol XML under `src/services/clipboard/protocols/`. Shell client is `src/commands/vb-shell` clipboard commands. |
| App control D-Bus | Launcher/shell/update guards ↔ standalone apps | Interface `org.vibranium.AppControl1` (`Status`, `Toggle`, `GracefulClose`) defined in `src/lib/session/include/vb/session/appcontrol.h`; app bus names `org.vibranium.{AudioSettings,Canvas,DocumentViewer,FileManager,MediaPlayer,MpdPlayer,Paint,TextEditor,YtMusic}`. | `src/commands/vb-lib-core` busy guards query `Status` with `busctl --user --auto-start=no`; `src/commands/vb-shell` invokes the same interface. `org.freedesktop.Application` is exported through `src/lib/session/include/vb/session/applicationadaptor.h`. |
| Audio coordinator D-Bus | Audio Settings/coordinator ↔ session services | Bus name `org.vibranium.Audio` (unit `data/system/systemd/user/vibranium-audio.service`); interface `org.vibranium.Audio1` in `src/apps/audio-settings/src/coordinatoradaptor.h`. | Persistent loopback/equalizer coordination outlives the Audio Settings window. |
| FileChooser portal | xdg-desktop-portal → portal backend | Bus name `org.freedesktop.impl.portal.desktop.vibranium`; object `/org/freedesktop/portal/desktop`; interfaces `org.freedesktop.impl.portal.FileChooser` and `org.freedesktop.impl.portal.Request`. Implementation: `src/tools/file-picker-portal/`; activation: `src/tools/file-picker-portal/share/*.service`, `vibranium.portal`. | Presents requests in its own window; `Busy` property is checked by `vb::file_picker_busy`. Migration portal config sets `FileChooser=vibranium;gtk` via `src/commands/vb-lib-core`. |
| File Manager D-Bus | Shell/CLI → File Manager | `org.freedesktop.FileManager1` at `/org/freedesktop/FileManager1`, owned by the GUI process (`src/apps/file-manager/app/filemanagerservice.{h,cpp}`, `filemanagerbridge.*`); app bus name `org.vibranium.FileManager`. Activation: `src/apps/file-manager/share/org.freedesktop.FileManager1.service`, `org.vibranium.FileManager.service`. | `ShowItems`/`ShowFolders`/`Show` are handled in the GUI; the `--vb-backend` stdio entry does not own the bus name. |
| MPRIS | Media players → desktop/MPRIS clients | `org.mpris.MediaPlayer2` and `.Player` at `/org/mpris/MediaPlayer2`; implemented in `src/apps/media-player/src/mpris.{h,cpp}` (bus name `org.mpris.MediaPlayer2.VibraniumMediaPlayer`) and `src/apps/yt-music/src/mpris.{h,cpp}` (`org.mpris.MediaPlayer2.VibraniumYtMusic`). | External standard interfaces are kept as-is; do not introduce `.v2` variants. |
| Tray / status notifier | YouTube Music → shell tray | `org.kde.StatusNotifierItem` and `com.canonical.dbusmenu` in `src/apps/yt-music/src/tray.h`. | Consumed by the shell bar tray module. |
| Notifications and desktop services | Apps/VbHost → session D-Bus | `org.freedesktop.Notifications` is called (not implemented) by `src/lib/host/src/vbhost.cpp` and `src/apps/media-player/src/dispatcher.cpp`; shell connectivity helpers close notifications. | Other consumed standards include UDisks2 on the system bus (`src/apps/file-manager/src/deviceservice.cpp`), `/proc/self/mountinfo`, NetworkManager, systemd1 manager (Audio Settings), CUPS and Qt/DBus introspection. |

## Native backend stdio protocol

The shared transport client is `src/ui-kit/Vibranium/Common/Io/NativeBackend.qml`
over `src/lib/ipc` JSON-lines channels (stdin/stdout, `{event:"ready",
protocol:N,...}` handshake, request IDs, unsolicited events, stderr
diagnostics). Backend selection uses the declared environment override or the
native generation's `current/bin/` executable.

| Module | Mode | Protocol | Evidence |
| --- | --- | --- | --- |
| File Manager | GUI backend runs in-process on a worker `QThread` through `vbFileManagerBackend`; same binary keeps a headless `--vb-backend` stdio entry for the portal backend | 1 | `src/apps/file-manager/ARCHITECTURE.md`, `src/ARCHITECTURE.md` |
| Text Editor | GUI backend child (bounded lifecycle; retained precompiled surface) | 2 | `src/apps/text-editor/ARCHITECTURE.md`; protocol-2 request/event shapes |
| Media Player | Child backend; owns metadata/artwork/previews/exports/MPRIS | 1 | `src/apps/media-player/ARCHITECTURE.md` |
| MPD Player | Child backend; owns MPD connections and derived state | 1 | `src/apps/mpd-player/ARCHITECTURE.md` |
| Audio Settings | Facade-owned child backend; owns PipeWire graph/equalizer lifecycle | 1 | `src/apps/audio-settings/ARCHITECTURE.md` |
| YouTube Music | GUI backend runs in-process through `vbYtMusicBackend`; protocol-1 stdio harness and private owner socket remain for tests/probing | 1 | `src/apps/yt-music/ARCHITECTURE.md` |
| FileChooser portal | Separate D-Bus-activated binary; no stdio backend child | — | `src/tools/file-picker-portal/ARCHITECTURE.md` |
| Document Viewer, Canvas, Paint | Standalone Qt binaries with in-process worker/bridge objects; no native backend executable | — | Module `ARCHITECTURE.md` and `module.toml` |
| Clipboard, settings daemon, screenshot | Native services/tools over their own D-Bus, socket, or one-shot interfaces | — | Module `ARCHITECTURE.md` |

## QML modules and shell coupling

- `src/ui-kit/Vibranium/Common/` is source with seven 1.0 module URIs:
  `Vibranium.Common.{Context,Core,Graph,Io,Menu,Music,Ui}` (tracked file
  counts by tier: Context 5, Core 45, Graph 11, Io 10, Menu 17, Music 15,
  Ui 138; Ui has 110 top-level `.qml`/`.js` product files). The module
  boundary/import contract is enforced by
  `tools/checks/policy/check_common_tiers.py`.
- `Vibranium.Host` 1.0 is generated by `src/lib/host/Makefile` from
  `src/lib/host/qmlmodule/`; the generated `src/ui-kit/Vibranium/Host/` tree is
  ignored build output.
- App QML modules are `AudioSettings`, `Canvas`, `DocumentViewer`,
  `FileManager`, `MediaPlayer`, `MpdPlayer`, `Paint`, `TextEditor` and
  `YtMusic`, each with a module `qmldir` and manifest.
- Shell QML modules are path-derived: `qs.common` (`shell/common/qmldir`),
  `qs.boot` (`shell/boot/qmldir`), `qs.services`
  (`shell/services/qmldir`), and `qs.features.<name>` for each feature
  module. The shell's 15 directed `qs.features.*` top-level edges are:
  bar→colorPicker, lyrics, notifications, powerMenu; launcher→clipboard, menu;
  lock→osd, wallpaper; menu→clipboard; pass→menu; pickers→clipboard, menu;
  polkit→lock; powerMenu→clipboard; wallpaperPicker→wallpaper. There is also
  a relative colorPicker→bar edge and known JS/dynamic-load coupling recorded
  in the proposal; populating `uses` and reconciling these edges is later
  work.
- App/service test harness commands and env vars come from `module.toml`
  `[build]` declarations; the generated catalog carries `artifacts` for 14
  modules (audio-settings, canvas, file-manager, media-player, mpd-player,
  paint, text-editor, yt-music, lib/host, lib/layershell, service/clipboard,
  service/vibranium, tool/file-picker-portal, tool/screenshot).

## Systemd and D-Bus activation

- Tracked activation/service files: 31 `*.service`/`*.service.in` files and
  18 entries under `data/system/systemd/user/` (including timers and
  `vibranium-audio.path`). App templates live in
  `src/apps/*/share/*.service`; `data/system/systemd/user/app-org.vibranium.*.service`
  duplicates nine of them with hardcoded `%h/.local/bin/vibranium/...` paths.
  That duplication is known debt for packaging milestones.
- Session daemons: `src/services/vibranium/share/org.vibranium.Daemon.service.in`
  + `vibranium.service`; `src/services/clipboard/share/org.vibranium.Clipboard.service.in`
  + `vibranium-clipboard.service`; portal service under
  `src/tools/file-picker-portal/share/`.
- `vibranium-shell.service` runs `qs` and uses
  `vb-native shell-exit` as `ExecStopPost`; generation `QS_CONFIG_PATH`/
  `QML_IMPORT_PATH` drop-ins are written by `vb-native`.
- `data/system/install/post-install/20-systemd.sh` masks the `at-spi-dbus-bus` user
  service for every user (see
  `docs/decisions/0006-test-seams-accessibility.md`).
- `src/commands/vb-shell` is the Python `v1:` socket client; `src/lib/cli` exposes the
  C++ `ShellClient`; D-Bus XML cannot replace the shell socket without a
  transport migration, so the socket protocol is kept and versioned with its
  tests.

## Versioning tokens currently in use

- Shell socket: `v1:` prefix and `hello` protocol 1.
- Internal D-Bus interfaces: `org.vibranium.Daemon1`,
  `org.vibranium.Clipboard1`, `org.vibranium.AppControl1`,
  `org.vibranium.Audio1`, `org.vibranium.Annotation1` (media-player bridge);
  object paths carry `1` where named.
- Native backend protocols: integer `protocol` in the ready handshake
  (currently 1, except Text Editor protocol 2).
- QML modules: `Vibranium.Common.*` and `Vibranium.Host` 1.0; shell
  `qs.*` modules are path-derived.
- External standards: MPRIS, `org.freedesktop.FileManager1`,
  `org.freedesktop.impl.portal.FileChooser` stay at their standard names.

Formal deprecation windows and version-bump policy are not settled by this
inventory; they belong to the later versioning/packaging decision.
