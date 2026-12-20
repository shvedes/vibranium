# vb-session

Single-instance and activation wiring every GUI app shares (design
09 section 1, 04 section 3.1 "session"): the bus-name owner per
desktop ID, the `org.freedesktop.Application` adaptor, the
`org.vibranium.AppControl1` server skeleton, activation-token
passthrough, and the systemd scope helper generalized from the
salvage yt-music `session_scope`.

Include `src/lib/session/build.mk` from a component Makefile (the
`src/lib/ipc` pattern): it builds `libvb-session.a` under
`OBJ_DIR`. Qt6Core/Qt6Gui/Qt6DBus are dynamic system deps.

## One-call wiring: `vb::session::SessionService`

```cpp
vb::session::SessionService service;
connect(service.applicationAdaptor(), &ApplicationAdaptor::openRequested,
        ...);
service.appControl()->setIdentity("org.vibranium.MediaPlayer", "1");
// ... handlers ...
switch (service.startOrForward(busName, objectPath, files)) {
case SingleInstance::Result::Acquired: /* run */ break;
case SingleInstance::Result::Forwarded: return 0;  // losing process
case SingleInstance::Result::Failed: return 4;
}
```

`start(busName, objectPath)` acquires the name and registers the
object with both adaptors exported; `stop()` unregisters and
releases. `startOrForward` additionally forwards `files` when the
name is taken. Signals re-emit the adaptor's
`activateRequested/openRequested/activateActionRequested`.

Adaptor ownership: Qt's `ExportAdaptors` only finds adaptors that
are *direct children* of the registered object. `SessionService`
constructs both `ApplicationAdaptor` and `AppControlAdaptor` as its
own direct children once, so registration exports
`org.freedesktop.Application` and `org.vibranium.AppControl1`
without reparenting. `AppControlServer` holds only the handlers and
status; its adaptor delegates to it. Covered by `native/host-unit`,
which introspects and calls `AppControl1` on a bare
`SessionService` fixture.

## Launch intents: `vb::session::forwardIntent` (preferred entry)

`launchintent.h`: an app's `main()` parses its argv into one
`LaunchIntent` (`Activate`, `Open(uris)`, `Toggle`, `GracefulClose`,
plus `platform_data` from `takePlatformDataFromEnvironment()`, which
consumes `XDG_ACTIVATION_TOKEN`/`DESKTOP_STARTUP_ID`), and calls
`forwardIntent(busName, objectPath, intent)` **before** creating any
Qt application object, engine or file. With an owner it sends exactly
one call with auto-start disabled (Toggle and GracefulClose go to
`AppControl1` alone; there is no Activate prefix) and the process
exits with the outcome; `NoOwner` (including an owner that vanished
before delivery) means start; `BusUnavailable` means run without the
session service. It uses a private QtDBus connection, which works
without a `QCoreApplication` (~0.5 ms per call). `--probe`,
`--vb-precompile` and other tool modes never forward.

`SessionService::start()` registers the object **before** claiming
the name, so no call can reach the name before the adaptors exist. A
`start()` that loses a race reports `Failed` with
`singleInstance()->nameTaken()`; the caller forwards its intent with
`forwardIntent` and exits. D-Bus activation runs the app with
`--dbus-activate` (server mode): own the name, show nothing, let the
first call decide. `startOrForward()` and `SingleInstance::forward()`
remain for apps not yet converted (they forward Activate/Open only).
Covered by `cli/activation-contract`.

## Single instance: `vb::session::SingleInstance`

- `acquire(busName) -> Result`: requests the name with
  `DontQueueService` (DO_NOT_QUEUE). `Acquired` holds the name
  until `release()`/destruction. Contention is `Failed` with
  `nameTaken() == true`; a dead bus is `Failed` with it false.
- `forward(busName, files, platformData = {}, timeoutMs = 5000) ->
  bool`: calls `Open(uris, platform_data)` on the owner (files
  converted through `QUrl::fromLocalFile`), or a bare `Activate`
  when `files` is empty. Blocking bounded call: the loser
  forwards before its event loop starts. No auto-start: the
  caller only forwards after the name proved taken.
- `acquireOrForward(busName, files, platformData = {}) -> Result`:
  acquire, else forward. The losing process must exit 0 right
  after a `Forwarded` result.
- Signal `nameLost()`: the held name was lost.

## `org.freedesktop.Application` adaptor

`ApplicationAdaptor` (parent is the exported object). Slots
`Activate(platform_data)`, `Open(uris, platform_data)`,
`ActivateAction(action_name, parameter, platform_data)` capture
`platform_data["activation-token"]` into the `activationToken`
property and `XDG_ACTIVATION_TOKEN` (the route Qt 6 reads on
Wayland when a window calls `requestActivate()`), then emit
`activateRequested` / `openRequested` /
`activateActionRequested`. It needs no UI: constructible and
registrable before any window exists, which activation requires.

Helper: `requestActivateWindow(QWindow*, platformData) -> bool`
stores the token and calls `requestActivate()` (null window still
captures the token for the window created next).

## `org.vibranium.AppControl1` server skeleton

`AppControlServer` (handlers and status only) with
`AppControlAdaptor` (`org.vibranium.AppControl1`), constructed by
`SessionService` as its direct child: `Status() -> JSON string`,
`Toggle() -> string`, `GracefulClose() -> string` (07-apps/00
section 3 outcomes: Toggle `"shown"|"hidden"|"created"`;
GracefulClose `"closed"|"refused-dirty"|"refused-busy"|"prompted"`).

- `setIdentity(id, version)`, `setStatusProvider(fn)`,
  `setToggleHandler(fn)`, `setGracefulCloseHandler(fn)`. Handlers
  run on the main thread inside the D-Bus call, so Toggle calls
  serialize naturally.
- `status() -> AppControlStatus{id, version, windows, visible,
  busy, dirty, detail, intent}`: the Status body without D-Bus,
  side-effect free and constructible without UI (Status is queried
  with NO_AUTO_START and must never activate). `intent` is the
  requested presentation state; `windows` and `visible` are observed.
- `detail` is free text. The standalone apps end it with
  `engine=<loaded|released> windows=<n> lanes=<n> workers=<n>` so
  status readers can see engine, window, lane and worker counts.
- With no handler registered, Toggle answers `"hidden"` and
  GracefulClose `"refused-busy"`: the skeleton never claims an
  action happened when no application logic ran.
- Signals `toggleRequested` / `gracefulCloseRequested` fire before
  the handler (observability only).
- `statusToJson(status)` serializes with the 07-00 key order and
  appends `intent` as the trailing key.

## Presentation state machine

`Presentation` is a direct child of `SessionService` and is exposed to
app QML as the context object `vbPresentation`. It owns the requested
`intent` (`hidden`, `visible`, `closing`, `exited`), the window
`generation` and `state` (`hidden`, `loading`, `visible`, `closing`,
`exited`), plus the latest pending Open URI.

- `present()`, `hide()`, `toggle()`, `close()` and `requestOpen(uri)`
  are the only intent transitions and run on the GUI thread. Hidden ->
  Loading increments `generation`; `toggle()` returns `created` only
  for generation 1, `shown` for later shows and `hidden` when hiding.
- QML reports observations with `ready(gen)`, `failed(gen)` and
  `hidden(gen)`. Reports with `gen != generation` are ignored and
  logged at debug level. A failed or hidden load returns to Hidden; a
  hidden report while Closing moves to Exited.
- A `realize(intent, generation)` sink lets the app realize the
  intent. Pending Open keeps only the latest URI and is delivered on
  `ready`; retiring a loading generation drops it. Closing clears it
  and lets the app quit after its Loader deactivates.

## systemd scope helper (`vb::session::scope`)

Generalized from the salvage yt-music `session_scope` (pure
helpers separate from the D-Bus call, unit-testable without
systemd):

- `unitFromCgroup(text)`: last `.service`/`.scope` component of
  `/proc/<pid>/cgroup` text (v2 preferred).
- `scopeNameFor(pid, prefix = "vibranium-")`: `prefix + pid +
  ".scope"`.
- `isOwnScope(unit, prefix)`, `isOwnUnit(unit, ownUnit)`: already
  moved/own-unit checks (a second start never stacks scopes).
- `currentUnit()`: reads `/proc/self/cgroup`.
- `moveToOwnScope(pid, scopeName, description, done)`: async
  `StartTransientUnit` over the session bus (PartOf
  graphical-session.target, Slice app.slice, CollectMode
  inactive-or-failed); `done(error)` completes once on the
  caller's thread, empty error on success. The convenience
  overload derives the scope name from the pid.
- `buildReplaced(launchPath, runningExe)`: update handoff check
  (both resolve, differ, and the new one is executable).

## Tests

Covered by `native/host-unit`: `host-driver session-server` +
`session-client` on a private bus (Open forwarding with URIs and
token, bare Activate, loser exits 0, plus bus introspection and
`Status`/`Toggle`/`GracefulClose` calls proving `AppControl1` is
exported by a bare `SessionService`),
and `host-driver scope-print` for the pure scope helpers.
