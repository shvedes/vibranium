# C++ QML component test host (`vb-qml-host`)

Minimal headless host for `qml-component` behavior targets
(`specs/test-architecture/proposal-v5.md` §4.1, §4.2). Built on
`vb::host::run` + `QQmlApplicationEngine` + `Qt6Test`/`Qt6QuickTest`,
statically registering `Vibranium.Host` (no plugin).

## Build and smoke test

```sh
make -C tools/test-runner/qml-host            # -> build/bin/vb-qml-host
make -C tools/test-runner/qml-host smoke      # build + host/adapter smoke suite
```

Build dependencies (already in `ci/Dockerfile`):
`qt6-base`, `qt6-declarative` (`pkg-config Qt6Core Qt6Gui Qt6Qml Qt6Quick
Qt6DBus Qt6Network Qt6Concurrent Qt6Test Qt6QuickTest`), plus the host
library's `glib2`, `systemd-libs`, `libpulse`.

`vb::host::run` installs a journald message handler that swallows
`console.log`/`qDebug`; the host sets `VB_HOST_NO_JOURNAL=1` before `run`
and installs its own message handler that forwards debug/info to stdout
and warning/critical/fatal to stderr with the qmlprobe-compatible
` [A-Z]+ qml: ` prefix. It also sets `QT_QPA_PLATFORM=offscreen`,
`QT_QPA_PLATFORMTHEME=generic` (no portal probe) and
`QML_XHR_ALLOW_FILE_READ=1` (so file: XHR reaches the mediation factory).

## Adapter contract

`tools/test-runner/qml-adapter.sh --host <bin> --target <tst_*.qml>` is the
runner-facing entrypoint for `qml-component` targets. It preserves the
qmlprobe structural transport:

| Record | Meaning |
| --- | --- |
| `##KV## <key>=<value>` | observation; key nonempty, no whitespace or `=` |
| `##PASS## <case>` | one passed case |
| `##FAIL## <case>` | one failed case (`##KV## fail.<case>=<reason>`) |
| `##ERROR## <message>` | host/contract error (case-set mismatch, load failure) |
| `##DONE##` | exactly one, last |

`qp_run` in `tests/shell/lib/qmlprobe.sh` validates this stream unchanged
(done=1, error=0, malformed=0, kv-after-done=0). On `--meta <path>`, the
adapter writes a completion record (`state`, `outcome`, counts, `valid`).

Modes and options:

```sh
qml-adapter.sh --list --target <tst_*.qml>        # static case discovery
qml-adapter.sh --target <tst_*.qml> [--expect <csv>] [--timeout <s>]
               [--case-timeout <ms>] [--allow-root <dir>]...
               [--warn-allow <text>]... [--context-json <json>]
               [--meta <path>] [--out <path>]
```

Host CLI (also directly runnable):

```sh
vb-qml-host --list <file.qml>
vb-qml-host [--expect <csv>] [--timeout-ms <n>] [--allow-root <dir>]... <file.qml>
```

### Case driving

- `TestCase { when: false }` is mandatory; `when: true` is rejected
  (QtTest auto-run verdicts are invisible to an external driver).
- `--list` statically scans `function test_<name>(` lines: no QML is loaded
  and no product test executes. At runtime the host verifies the exact
  expected case set, calls `initTestCase`, then `init`, `<case>`,
  `cleanup` per case, and `cleanupTestCase`.
- Synchronous assertion failures (`compare`/`verify`/`fail` throwing
  `QtQuickTest::fail`), JS exceptions (`TypeError`/`ReferenceError`),
  delayed QtTest failures during the post-case quiescence pump, and QML
  warnings/TypeErrors are differentiated and reported per case.
- A JS proxy around QtTest's `TestResult` recovers assertion messages
  (expected/actual, file:line) without requiring `quick_test_main`'s logger.
- `##ERROR##` is reserved for host/contract errors (missing target, load
  failure, expected-case mismatch, `when:true`) and makes `qp_run` fail.

### Warning gate

Component-originated `QQmlApplicationEngine::warnings` and
`qWarning`/TypeError records fail the current case (or load). Exact, owned,
expiring allowlist substrings are supplied via `VB_QML_WARN_ALLOW` or
`--warn-allow`. `VB_QML_NO_WARN_GATE` disables the gate for debugging only.
Non-component portal-registration noise is forwarded but excluded from the
gate. Current in-tree allowlist entry for construction probes:
`overrides a member of the base object` (from
`Vibranium.Common.Ui/SlideSwap.qml`; owned by `qml-common/ui`, to be fixed
or explicitly exempted with an expiry under §4.1).

### Runtime bundle and mediation

`VB_QML_IMPORT_PATH` must name a **staged runtime bundle** with the same
layout as `make stage-qml` (app QML dirs + `Vibranium/Common`), never the
raw checkout: `Vibranium.Host` is registered statically, so a staged
`Vibranium/Host/qmldir` plugin must not be on the path (double
registration error). When `VB_QML_IMPORT_PATH` is unset, the host builds a
private symlink mirror under `VB_QML_STATE_DIR/import-root` for local
smoke/dev runs.

File access mediation (convenience/reproducibility boundary, not a
security sandbox):

- `QQmlNetworkAccessManagerFactory`: `file:` XHR allowed only from
  `VB_QML_ALLOW_ROOTS`; all other external schemes denied; denials emit
  `##KV## mediation.xhr.denied=<url>`.
- `VbFileView` guard: watches root objects and their children, clamps
  disallowed paths, blocks loading/writes/watches, and emits
  `##KV## mediation.fileview.denied=<path>`.

Residual channels not mediated by this host: `Qt.createQmlObject`/dynamic
URLs, Qt object introspection, process/socket types, `/proc/self/root|fd`.
They are covered by the permanent source-coupling policy check and the
container isolation boundary (§2.2).

### Injected context

The host loads `tools/test-runner/qml-host/qml/VbTestHostBootstrap.qml` before product QML and exposes
these inert context properties (all replaceable via `VB_QML_CONTEXT_JSON`
as a JSON object of name → value):

- `vbTextEditor`, `vbTextEditorBackend`, `vbMediaPlayer`,
  `vbMediaPlayerBackend`, `vbPresentation`, `vbPaint`, `vbFileManager`,
  `vbFileManagerBackend` — inert bridge/presentation facades;
- `<app>StatePath`, `<app>SessionPath` — paths inside the private
  `VB_QML_STATE_DIR`;
- `vbTestHost`, `vbSurfaceContext` — injected test surfaces bound by
  `VbContext.testHost` / `VbContext.surfaceContext`;
- `vbQmlStageRoot` — root of the staged import mirror.

## Production test seams

`src/ui-kit/Vibranium/Common/Context/`:

- `VbContext.qml` declares `property QtObject testHost` and
  `property QtObject surfaceContext`, both `null` when `vbTestHost` /
  `vbSurfaceContext` are undefined (all production hosts). No behavior
  changes while unset.
- `TestHost.qml` (`pragma Singleton`) is the inert QML-side surface:
  `statePath`, `sessionPath`, `screen`, `presentation`, `bridge`,
  `backend`, `facades`, `facade(name)`, `reset()`. Tests can assign it to
  `VbContext.testHost` / `VbContext.surfaceContext`.
- Narrow product QML consumers (only fall through when unset):
  - `src/apps/<app>/qml/<App>/ShellState.qml` —
    `VbContext.testHost.statePath` overrides `<app>StatePath`;
  - `src/apps/media-player/qml/MediaPlayer/MediaPlayerWindow.qml` —
    `VbContext.surfaceContext.screen` overrides `Ui.primaryScreen` for
    screen-attachment assertions (`_screenFor` still returns null offscreen).

Verified offscreen construction with zero unexpected QML warnings:
`TextEditorWindow`, `MediaPlayerWindow`, `PaintWindow`, and
`FileManagerApp` (which compiles and constructs `FileManagerWindow` through
its controller; constructing `FileManagerWindow` bare requires a full
`controller.app` prefs/places/devices facade and is not a supported seam).

## Known blockers / boundaries

- `quickshell-coreplugin` is static to `qs`; `qs.*` shell features need the
  qs-hosted adapter, not this host.
- `PanelWindow` / layer-shell / multi-output / hotplug / compositor focus
  and grabs / rendered pixels and latency are session-VM-only (§4.3).
- No generic Qt virtual clock: animations are disabled via
  `VbContext.motion.debugDisabled` in QML-side harnesses; this host keeps
  `vb::host::run`'s `vbStandaloneMotionSettings` initial `false` and does
  not neutralize the DaemonClient async `animationsEnabled` flip (a
  product-side harness hook is needed for full motion determinism).
- `Pass` (`MenuSink`/projection facade) and shell panel `windowFactory`
  extractions are out of scope of this host; importing
  `qs.features.pass` transitively loads `Menu` → `PanelWindow`, so those
  seams require standalone modules outside that import chain (§4.2).
