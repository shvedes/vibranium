# vb-portalclient

Async `org.freedesktop.portal.FileChooser` client: one live request per client,
Request tracking, Close cancel, Response parsing. Two faces over
one transport:

- C++: `vb::portalclient::FileChooserClient`.
- QML: `vb::portalclient::VbChooser`, registered as `VbChooser`
  in the `Vibranium.Host` plugin. This ARCHITECTURE plus
  `src/lib/host/ARCHITECTURE.md` is the contract the Io tier
  `Chooser.qml` and app code use; type/property/signal names are
  stable within major 1.0, additive only.

Include `src/lib/portalclient/build.mk` (the `src/lib/ipc`
pattern): builds `libvb-portalclient.a` under `OBJ_DIR`. The
host plugin's build fragment already includes it. Wire structs
(filters `a(sa(us))`, choices `a(ssa(ss)s)`) carry real registered
metatypes with D-Bus signatures - the same pattern the portal
implementation uses; a process links one side or the other, never
both.

## C++ client

```cpp
vb::portalclient::FileChooserClient client;
client.refreshAvailability();          // async; availableChanged
const quint64 id = client.open(vb::portalclient::Method::SaveFile, options);
connect(&client, &FileChooserClient::requestFinished, ...);
client.cancel(id);
```

- `Method`: `OpenFile`, `OpenMultiple`, `Folder`, `SaveFile`,
  `SaveFiles`. `OpenMultiple`/`Folder` call `OpenFile` with
  `multiple`/`directory` options (portal spec).
- `Options`: `title`, `acceptLabel`, `filters` (list of
  `Filter{name, patterns[{type, pattern}]}`; type 0 = glob,
  1 = MIME), `currentFolder` (bytes, marshalled NUL-terminated),
  `currentName`, `currentFile` (bytes, NUL-terminated), `multiple`,
  `directory`, `modal`, `choices` (list of
  `Choice{id, label, options[(id,label)], selected}`),
  `parentWindowHandle`. The title is sent as the second D-Bus
  argument of `OpenFile`/`SaveFile`/`SaveFiles`, not in the options
  map.
- `open()` while busy fails without side effects and returns 0 -
  one live request per client, mirroring `FilePicker.ask()`.
- Availability requires both the frontend name owner and a
  successful no-auto-start `Properties.Get(version)` on the
  FileChooser interface at `/org/freedesktop/portal/desktop`.
- When the portal has no owner (checked up front) or the call
  errors `ServiceUnknown`, the request finishes (async, next loop
  turn) with `response 2` and `error "portal-unavailable"`, so
  QML wrappers can fall back (local FileDialog)
  instead of hanging. Other call errors finish with response 2
  and `error "<name>: <message>"`.
- `cancel(id)` calls `Request.Close` (no auto-start) and finishes
  locally with response 1. A late `Response` for the cancelled id
  is dropped; `finished` fires exactly once per request.
- Signals: `availableChanged`, `busyChanged`,
  `requestFinished(requestId, Result)`.
- `Result`: `response` (0 success, 1 cancelled, 2 error - the
  portal's own numbering, kept verbatim), `uris`, `paths`
  (decoded from raw bytes: `QUrl::fromEncoded` then
  `toLocalFile`; non-file/document-portal URIs pass through as
  paths because the doc portal mounts them as files), `writable`,
  `hasFilter` + `filter`, `choices` (map), `error`.
- Free helpers: `pathFromUri(uri)`, `uriForPath(path)`,
  `registerPortalTypes()` (called by the constructor).

Calls never auto-start the frontend (`setAutoStartService(false)`
on every call): availability and any request therefore only
succeed when a portal frontend already owns the name, which is
what lets the QML wrapper fall back cleanly on portal-less
sessions.

## QML type `VbChooser` (module `Vibranium.Host` 1.0)

```qml
VbChooser {
  id: chooser
  parentWindowHandle: "wayland:<xdg-foreign handle>" // string property
  // or: parentWindow: myWindow   (derives the handle from the
  //      window's "vbForeignHandle" dynamic property; a non-empty
  //      string property always wins)
  onFinished: (requestId, result) => {
    // result: { response: 0|1|2, uris: [...], paths: [...],
    //           filter: {name, patterns: [{type, pattern}]} | {},
    //           choices: {...}, writable: bool, error: string }
  }
}
const rid = chooser.open(optionsMap)   // 0 while busy, else the id
chooser.cancel(rid)
chooser.refreshAvailability()
```

Properties: `busy` (read-only; true while a request is live on
this instance), `available` (read-only), `parentWindowHandle`
(string, writable), `parentWindow` (object, writable).

`open(optionsMap)` keys (all optional except `mode`): `mode`
(`"open" | "openMultiple" | "folder" | "save" | "saveFiles"`, also
accepts the portal method spellings `"OpenFile" | "SaveFile" |
"SaveFiles"`), `title`, `acceptLabel`, `filters` (list of
`{name, patterns: [{type:0|1, pattern}] | globs: [...], mimes:
[...]}`, or bare strings), `currentFolder`, `currentFile` (path
strings), `currentName`, `multiple`, `directory`, `modal` (bools;
mode implies the first two), `choices` (list of `{id, label,
options: [{id,label}] | [[id,label]] | {id: label}, selected}`),
`parentWindowHandle` (per-call override).

Signals: `finished(requestId, resultMap)` - `resultMap` keys:
`response`, `uris`, `paths`, `filter`, `choices`, `writable`,
`error` (`""` on success; `"portal-unavailable"` is the local
fallback trigger) - plus `busyChanged`, `availableChanged`,
`parentWindowHandleChanged`, `parentWindowChanged`.

Semantics: one live request per
instance (per window), `open()` while busy returns 0 and changes
nothing, `cancel` calls `Request.Close` and a late Response for a
cancelled id is dropped, paths are raw-byte decoded.

## Tests

`native/host-unit`, scenario `chooser.qml` against the fake
portal test double `src/lib/host/tests/scenarios/fake-portal.py`
(a D-Bus service in test code on a private bus): SaveFile wire
shape (parent handle, title, current_name, filters, choices),
busy/second-open-returns-0, Response parse (percent-decoded
paths, current_filter, choices, writable), and cancel of a
hanging request (Close recorded by the fake, response 1, late
Response dropped, finished fires once).
