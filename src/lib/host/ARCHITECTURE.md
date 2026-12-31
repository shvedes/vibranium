# vb-host (Vibranium.Host)

The QML host plumbing every standalone app links instead of
Quickshell. Two forms, one code
base:

- a static archive `libvb-host.a` for C++ hosts that register the
  types themselves (`vb::host::registerQmlTypes()`), and
- a `QQmlExtensionPlugin` shared object `libvb-host-qml.so` plus
  `qmldir` in `Vibranium/Host/`, loaded by
  `import Vibranium.Host 1.0` when the module directory is on the
  QML import path.

The plugin .so also links the portalclient and daemonclient
archives; `VbChooser` and `VbDaemonClient` are registered by the
same module. This file is the contract the QML host codes against: type
names, properties, signals and semantics below are stable within
major version 1.0. Additive changes only.

## Types (module `Vibranium.Host`, version 1.0)

### `VbHost` (singleton)

- `env(name) -> variant`: the environment variable, or `undefined`
  (invalid QVariant) when unset. QS `Quickshell.env()` shape.
- `screens`: list of `VbScreenInfo`, tracking
  `QGuiApplication::screenAdded/screenRemoved` (hotplug). Notify:
  `screensChanged`.
- `processId`: int, `getpid()`.
- `execDetached(argv) -> bool`: `QProcess::startDetached`; a started
  child pid moves into its own transient user scope
  (`vibranium-<pid>.scope`) through `vb::session::moveToOwnScope` on
  the session bus, so it survives the launching unit. A failed move
  is logged once and the child keeps running. Empty argv is `false`.
- `fontFamily`: the interface font family from
  `org.gnome.desktop.interface` `font-name` through GIO `GSettings`.
  The `<family> <size>` suffix is stripped, the value is cached, and
  a missing schema or key logs once and falls back to Qt's font.
- `iconPath(name)`: freedesktop lookup over the configured
  `icon-theme` from GIO `GSettings`, its `Inherits` chain and
  `hicolor`, across the XDG icon roots. Returns a `file://` URL, or
  `""` on a miss. No `gsettings` subprocess and no `settings.ini`
  parse.

`VbScreenInfo` (uncreatable, owned by `VbHost`): `name`, `model`
(manufacturer), `serialNumber`, `x`, `y`, `width`, `height`,
`devicePixelRatio`, `physicalPixelDensity` and
`logicalPixelDensity` (px/mm), `orientation`,
`primaryOrientation`, `primary`, with QS-named change signals.

### `VbPaths` (singleton)

The QML wrapper over `vb::paths` (`src/lib/paths`): the single path
resolver shared by apps, the picker, the daemon, the clipboard and the
host. Properties: `home`, `configHome`, `stateHome`, `cacheHome`,
`dataHome`, `runtimeBase`, `vibraniumState`, `vibraniumRuntime`,
`vibraniumCache`, `generationRoot`, `binRoot`, `libRoot`, `shareRoot`.
Methods: `appState(appId) -> string`, `asset(relative) -> string`.

`VIBRANIUM_STATE`, `VIBRANIUM_RUNTIME` and `VIBRANIUM_CACHE` name the
Vibranium directories themselves. `runtimeBase` is empty when
`XDG_RUNTIME_DIR` is missing or relative; there is no `/tmp` fallback.
`generationRoot` is derived from `/proc/self/exe`, and `asset(relative)`
returns `<generation>/share/vibranium/<relative>` (empty when no
generation root could be derived). `binRoot`, `libRoot` and `shareRoot`
are the generation's three roots. The singleton reads
the same values as `vb::paths` for identical environments (checked by
`host-driver paths-parity`, including the generation roots).

### `VbElapsedTimer`

Starts at construction. `elapsed()` / `restart()` in seconds,
`elapsedMs()` / `restartMs()`, `elapsedNs()` / `restartNs()`.
Restart variants return the span since the last restart and reset.

### `VbProcess`, `VbStdioCollector`, `VbSplitParser`

QS `Quickshell.Io` Process/StdioCollector/SplitParser over
QProcess, semantics matched to QS 0.3.2 by probe (see Fidelity).

Properties: `running` (write false = terminate, escalating to kill
after `killTimeoutMs`, default 2000), `processId` (variant;
invalid when not running), `command` (string list),
`workingDirectory`, `environment` (map; an invalid value removes
the key), `clearEnvironment`, `stdinEnabled` (default true;
disabling closes the child's stdin, re-enabling applies from the
next start), `stdout` / `stderr` (parser objects),
`killTimeoutMs`.

Methods: `exec(argv)` (replace command and restart; a running
child is killed first), `startDetached() -> bool`, `write(data) ->
bool` (false unless stdin enabled and child running),
`signal(int sig)` (QS `Process.signal()`).

Signals: `started`, `exited(exitCode, exitStatus)` (exitStatus is
`QProcess::ExitStatus` as int, 0 = normal, 1 = crash),
`crashed(exitCode)` (crash-only extension; QS has no such signal),
`spawnFailed(errorString)` (extension: QProcess FailedToStart,
where QS emits nothing), plus the property-notify signals.
`environmentClearChanged` is emitted together with
`clearEnvironmentChanged` (the QS notify name).

Parsers are attached as `stdout: VbStdioCollector { ... }` /
`stderr: VbSplitParser { ... }`. Both receive every chunk; at
stream end `finishStream` runs before `exited` fires.

- `VbStdioCollector`: `text`, `data` (bytes), `waitForEnd`
  (default true), `dataChanged`, `streamFinished`. With
  `waitForEnd: true`, `text` publishes once at stream end (one
  `dataChanged`). With `waitForEnd: false`, `text` is the
  cumulative buffer and `dataChanged` fires per chunk.
- `VbSplitParser`: `splitMarker` (default `"\n"`), `read(line)`
  per complete marker-delimited segment (marker excluded); the
  trailing partial segment flushes at stream end.

### `VbSocket`

QS `Socket` over QLocalSocket, line-split.

Properties: `connected` (notify `connectionStateChanged`, the QS
name), `path`, `parser` (optional `VbDataStreamParser`, fed raw
chunks exactly like a process parser).

Unlike QS, setting `path` does not connect by itself: set
`connected: true` or call `connectSocket()`; `disconnectSocket()`
disconnects or aborts a pending connect. Changing `path` while
connected reconnects to the new path.

Methods: `write(data) -> int` (-1 when not connected), `flush()`.

Signals: `connectionStateChanged`, `disconnected`, `error(code)`
(`QLocalSocket::LocalSocketError` as int), `pathChanged`,
`parserChanged`, `lineRead(line)` per complete `\n`-terminated
line (newline excluded); the trailing partial line flushes on
disconnect.

### `VbFileView`, `VbJsonAdapter`, `VbJsonObject`

QS `FileView`/`JsonAdapter`/`JsonObject`.
`VbFileView` default property is `adapter`:

```qml
VbFileView {
  path: "/some/file.json"
  atomicWrites: true
  watchChanges: true
  onLoaded: { ... }
  onLoadFailed: (error) => { if (error === 2) ... }  // 2 = FileNotFound
  VbJsonAdapter {
    property var data: ({})
    property string title: "unset"
    property VbJsonObject nested: VbJsonObject {
      property string inner: "default"
    }
  }
}
```

Properties: `path`, `preload` (default true), `blockLoading`,
`blockWrites`, `atomicWrites`, `watchChanges`, `printErrors`
(default true), `loaded`, `adapter`.

Methods: `text()` and `data()` (functions, not properties,
exactly like QS; they trigger/block the first load per
`blockLoading`), `reload()`, `waitForJob() -> bool` (blocks on a
nested event loop until the pending load finishes; returns the
last load's success), `setText(text)`, `setData(bytes)`,
`writeAdapter()`.

Signals: `loaded`, `loadFailed(error)` with `VbFileView.FileViewError`
codes (`Success 0, Unknown 1, FileNotFound 2, PermissionDenied 3,
NotAFile 4`; the uncreatable `VbFileViewAdapter` is the abstract
adapter base), `saved`, `saveFailed(error)`, `fileChanged`,
`adapterUpdated`, `textChanged`, plus property-notify signals.
`loadedOrAsyncChanged` is emitted together with `loadedChanged`
(the QS notify name).

Fidelity (the 3.3 table, as built):

- Load is async by default (QtConcurrent job). `blockLoading:
  true` makes the first `text()` and `reload()` run the job
  inline. `waitForJob()` blocks until the pending job completes
  and its result is applied (not merely until the future stops
  running).
- `watchChanges` watches the parent directory (survives atomic
  rename) and the file itself when present. Own-write echoes are
  suppressed by content hash: the hash of the bytes written is
  recorded before the rename, and a watcher event whose content
  hashes equal emits nothing. External changes emit `fileChanged`
  once per distinct content.
- `setText()` / `setData()` / `writeAdapter()` are atomic (temp
  file in the same directory + `fsync` + rename over the target)
  when `atomicWrites`; otherwise a truncating write.
  `blockWrites: true` defers the write (latest bytes win) until
  unblocked, then flushes. Writes emit `saved` / `saveFailed`.
- Adapter properties map to top-level JSON keys by name; a
  `VbJsonObject`-typed property maps to a nested object. A `var`
  property holding an object (from JS assignment this arrives as
  a `QJSValue`, converted recursively) serializes the object,
  NOT `null` - the 3.3 regression case. Unknown top-level keys
  (and unknown nested keys) present in the file are preserved on
  write; declared keys win. `adapterUpdated` fires on local
  property writes after the first successful load apply (load
  applies and creation-time defaults stay silent), including
  writes to nested-object properties.
- `writeAdapter()` emits indented JSON with a single trailing
  newline, the QS byte shape (twin-verified, see Tests).

Deviations from QS 0.3.2, deliberately: unknown-key preservation
(QS drops unknown keys; 3.3 requires preservation), the
`crashed` / `spawnFailed` signals (`VbProcess`), no
`blockAllReads` property (no moved code uses it), and
`adapterUpdated` startup gating above.

### `VbAppWindow`

The per-app window base (design row 19, documented minimal
equivalent): a `QQuickWindow` subclass.

- `appId` (string): sets `QGuiApplication::setDesktopFileName`.
- `autoSaveGeometry` (bool, default true): the window rect is
  persisted in `QSettings("vibranium", appId)` under
  `geometry_x/y/width/height` (QWindow has no `saveGeometry()`),
  saved on every close request, restored on QML completion.
  `saveGeometryNow()` persists on demand (hide-instead-of-close
  handlers call it).
- Close routing: `closeEvent` saves geometry, then emits
  `closeRequested`. A handler that must keep the window
  (GracefulClose dirty/busy logic) calls `vetoClose()` during the
  emission and the close is ignored; otherwise it proceeds.
- `title` and geometry are the inherited `QWindow` properties.

The design row's loading fade is not built in; apps fade their
root item themselves.

### `VbChooser` (from portalclient, registered here)

The QML face of the FileChooser portal client.
Full contract in `src/lib/portalclient/ARCHITECTURE.md`; summary:

```qml
VbChooser {
  id: chooser
  parentWindowHandle: "wayland:<xdg-foreign handle>"  // or parentWindow: <QWindow>
  onFinished: (requestId, result) => { /* result.response 0|1|2, uris, paths, filter, choices, writable, error */ }
}
const rid = chooser.open({ mode: "save", title: "..." })  // 0 while busy
chooser.cancel(rid)
```

Properties: `busy`, `available`, `parentWindowHandle` (string),
`parentWindow` (object; derives the handle from its
`vbForeignHandle` dynamic property). Signals: `finished(requestId,
resultMap)`, `busyChanged`, `availableChanged`,
`parentWindowHandleChanged`, `parentWindowChanged`.

### `VbDaemonClient` (from daemonclient, registered here)

The QML face of the Daemon1 client. Full contract in
`src/lib/daemonclient/ARCHITECTURE.md`; summary: JSON-string
properties `Settings/Hypr/Misc/Theme/Wallpaper/Faults` (lowercase
aliases too), `Revision`/`revision`, `Epoch`/`epoch`,
`available`, `ready`, `source` (`"bus"|"files"|"none"`),
`autoConnect` (default true: `start()` on completion), methods
`start()`, `stop()`, `refresh()`,
`transact(expectedRevision, domain, opsJson)`,
`setPublicationDir(dir)`; signals `committed(revision, domains)`
and `transactFinished(ok, revision, resultJson, errorCode,
errorMessage)` with error codes 0 none, 1 invalid, 2 conflict,
3 fault, 4 unavailable, 5 unknown.

## C++ entry: `vb::host::run(argc, argv, AppSpec, body)`

```cpp
struct AppSpec {
  QString desktopFileName;          // setDesktopFileName when set
  bool quitOnLastWindowClosed = true;
  QStringList importPaths;          // when empty: derived bundle dir
  bool pinImportPaths = true;
};
int run(int argc, char **argv, const AppSpec &spec,
        const std::function<int(QQmlApplicationEngine &)> &body);
```

Creates the `QGuiApplication`, applies the desktop name and quit
policy, sets `QT_QUICK_CONTROLS_STYLE=Basic` when unset, registers
the module types, installs a journald message handler
(`sd_journal_sendv` from linked `libsystemd`, then the previous
handler; disable with `VB_HOST_NO_JOURNAL=1`), then pins the
engine import path list to ONLY the configured paths - by default the
derived bundle QML directory `<exe-dir>/../qml` (bundle pinning; resolved through `/proc/self/exe` realpath, so a
running process keeps its generation). `bundleQmlDir()` exposes
the derivation. The body loads the root QML and returns the exit
code. `registerModuleTypes(uri)` / `registerQmlTypes()` register
the types without the plugin, for statically linked hosts.

Before the application object exists, `run()` also selects the
generation's compiled-QML cache: when `<exe-dir>/../qmlcache` is a
directory and neither `QML_DISK_CACHE_PATH` nor
`QML_DISABLE_DISK_CACHE` is set, it exports
`QML_DISK_CACHE_PATH` to it. `vb-native` fills that directory at
install with `<exe> --vb-precompile <file-or-dir>...`, a mode of
`run()` that compiles (never instantiates) every `.qml` under the
given roots with the program's registered types and import paths,
prints `KV precompiled=<n> failed=<m> cache=<dir>` and exits 0.
Development builds have no `qmlcache/` beside `bin/` and keep Qt's
per-user cache.

## Build integration

Mirrors `src/lib/ipc`: a component Makefile includes
`src/lib/host/build.mk` (which also includes the paths, session,
portalclient and daemonclient fragments) after setting `BUILD_DIR`,
links `$(VB_HOST_LIBRARY)`, and for module loading adds
`$(VB_HOST_PLUGIN)` (staged under `obj/Vibranium/Host/` beside its
`qmldir`). Archives live under `OBJ_DIR`, never the staged
`LIB_DIR`. Standalone: `make -C src/lib/host` builds both forms
into `./build/obj`. Qt6Core/Gui/Qml/Quick/DBus/Network/Concurrent,
`gio-2.0` and `libsystemd` are link dependencies; `build.mk` adds
their pkg-config flags and links the session archive into the host
plugin.

For the shell tree itself, `make -C src/lib/host stage-qml-plugin`
builds and stages `libvb-host-qml.so` plus its `qmldir` into
`src/ui-kit/Vibranium/Host/`, where the shell's import path
(`QML_IMPORT_PATH=<repo>/qml`) resolves `Vibranium.Host 1.0`. Both
staged files are generated artifacts and gitignored, so a fresh
checkout must run that target before the shell boots (its
ContextBinding chooser imports Vibranium.Host through the Common.Io
Chooser). The staged `qmldir` carries the plugin class's qualified
name (`vb::host::VbHostPlugin`); the target rewrites that line
because `qmlmodule/qmldir`'s short classname predates the namespace.

## Tests

`src/lib/host/tests/unit/host-unit-test.sh` drives `host-driver`
(`src/lib/host/tests/`) through the scenarios in
`src/lib/host/tests/scenarios/`: `misc` (VbHost/VbElapsedTimer/
execDetached), `process` (collectors, split parser, stdin, crash),
`socket` (line-split over a local server), `fileview`
(loadFailed codes 2/4, watch + echo suppression, unknown keys,
blockWrites, adapterUpdated), `twin-plain`/`twin-qs` (the same
JsonAdapter var-object QML under our types in a plain host and
under real Quickshell offscreen; output files byte-identical),
`appwindow` (close veto/allow + geometry persistence),
`chooser` (against `fake-portal.py`), `daemon` (against a real
vibranium), plus the plugin load check through `qml6` and the
session forwarding checks against `host-driver session-*` modes.
