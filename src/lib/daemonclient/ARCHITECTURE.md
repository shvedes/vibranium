# vb-daemonclient

Client for `org.vibranium.Daemon1` (client protocol, daemonclient). Two faces over one
protocol implementation:

- C++: `vb::daemonclient::DaemonClient`.
- QML: `vb::daemonclient::VbDaemonClient`, registered as
  `VbDaemonClient` in the `Vibranium.Host` plugin. This file is
  the stable contract (major 1.0, additive only) app QML codes
  against.

Include `src/lib/daemonclient/build.mk` (the `src/lib/ipc`
pattern) and `src/lib/paths/build.mk`: builds `libvb-daemonclient.a`
under `OBJ_DIR`; the archive calls the shared `vb::paths` resolver.
Qt6Core/Qt6DBus/Qt6Qml are dynamic system deps.

## Protocol (owned here so every app agrees)

1. Subscribe to `PropertiesChanged` + `Committed` +
   `NameOwnerChanged` BEFORE `Snapshot()`.
2. Apply the snapshot; events buffered during the call replay
   only when newer than the snapshot revision (at-or-below is
   dropped as stale).
3. On `Committed(r)` with `r > last + 1` (a gap), on an epoch
   change, or on an owner change: `Snapshot()` again. A
   consecutive commit fetches properties with `GetAll`.
4. Reads never auto-start the daemon (`NO_AUTO_START` on read
   calls). With no owner the client reads the publication files
   directly: manifest-checked (per-file sha256,
   one revision + epoch across the whole set), last-good values
   kept on any mismatch. `Transact` is the one exception: it
   auto-starts the daemon via D-Bus activation.

Publication directory resolution uses the shared resolver:
`vb::paths::vibraniumRuntime()` with `/pub` appended (`$VIBRANIUM_RUNTIME`,
else `$XDG_RUNTIME_DIR/vibranium`). If runtime resolution fails (missing or
relative `XDG_RUNTIME_DIR` with no override), there is no publication
directory and the files fallback reports `available=false`,
`source="none"`. `setPublicationDir(dir)` overrides (tests, sandboxed
layouts).
The files fallback is read-only: `transact` activates the daemon
and writes through it, never writing files behind its back; with
no activation path available it fails Unavailable.

## C++ client `DaemonClient`

```cpp
vb::daemonclient::DaemonClient client;
client.start();        // subscribe, then snapshot (or load files)
client.transact(client.revision(), "settings", opsJson);
```

- `start()` / `stop()` / `refresh()` (refresh = snapshot when
  owned, files otherwise). `isStarted()`.
- State: `revision()` (quint64), `epoch()`, and the publication
  bodies as JSON strings: `settings()`, `hypr()`, `misc()`,
  `theme()`, `wallpaper()`, `faults()` (`{"settings":"",...}`).
  `available()` (bus name owned), `ready()` (a verified snapshot
  or file set has been applied), `source()` (`"bus"`, `"files"`
  or `"none"`).
- `transact(expectedRevision, domain, opsJson)`: async; domains
  are the Daemon1 names (`settings`, `hypr`, `hypr.observe`,
  `misc`, `theme`, `wallpaper`) and `opsJson` is the same body
  the CLI verbs take on stdin (for `settings`, a JSON array of
  ops). Completion arrives as
  `transactFinished(ok, revision, resultJson, errorCode,
  errorMessage)`.
- Error mapping (`ErrorCode`, also `errorCodeName()`):
  `None 0, Invalid 1, Conflict 2, Fault 3, Unavailable 4,
  Unknown 5`, from `org.vibranium.Daemon1.Error.*` names;
  ServiceUnknown maps to Unavailable.
- Signals: per-body `*Changed`, `revisionChanged`, `epochChanged`,
  `availableChanged`, `readyChanged`, `sourceChanged`,
  `committed(revision, domains)`, `transactFinished(...)`.
- `loadPublicationFiles() -> bool`: the verified files read,
  exposed for hosts that poll instead of subscribing.

## QML type `VbDaemonClient` (module `Vibranium.Host` 1.0)

```qml
VbDaemonClient {
  id: dc
  autoConnect: true              // start() on completion (default)
  onCommitted: (revision, domains) => { ... }
  onTransactFinished: (ok, revision, resultJson, errorCode, errorMessage) => { ... }
}
dc.transact(dc.Revision, "settings", '[{"op":"set","key":"...","value":...}]')
```

Properties (each capitalized form mirrors the lowercase one and
the D-Bus property name - both stay in sync): `Revision`/
`revision` (int), `Epoch`/`epoch`, `Settings`/`settings`,
`Hypr`/`hypr`, `Misc`/`misc`, `Theme`/`theme`,
`Wallpaper`/`wallpaper`, `Faults`/`faults` (all JSON strings;
parse what you need, ignore unknown keys), `available`, `ready`,
`source`, `started` (read-only), `autoConnect` (writable; setting
it true after completion starts the client).

Methods: `start()`, `stop()`, `refresh()`,
`transact(expectedRevision, domain, opsJson)`,
`setPublicationDir(dir)`.

Signals: `committed(revision, domains)` (domains is a string
list), `transactFinished(ok, revision, resultJson, errorCode,
errorMessage)` (error codes as in the C++ client), and one
`*Changed` per property above (`revisionChanged`, `epochChanged`,
`settingsChanged`, `hyprChanged`, `miscChanged`, `themeChanged`,
`wallpaperChanged`, `faultsChanged`, `availableChanged`,
`readyChanged`, `sourceChanged`, `autoConnectChanged`,
`startedChanged`).

## Tests

`native/host-unit`, scenario `daemon.qml` against the real
`vibranium` binary in scratch dirs on a private bus:
subscribe-before-snapshot ready with `source "bus"`, capitalized/
lowercase property parity, a conflict transact (errorCode 2),
a correct transact (ok, `Committed` with domains `["settings"]`,
new value visible in `Settings`), then - daemon stopped - the
files fallback (`source "files"`, revision equals the pub
manifest).
