# vibranium

The single-writer settings daemon, its CLI client and its one-shot
writer in one non-Qt C++23 binary (`bin/vibranium`, component
`services/vibranium`, protocol 1, `PKG_DEPS := dbus-1 gio-2.0 fontconfig`). It owns every
durable settings surface of a Vibranium session: `settings.json` (and
the generated `settings.env`), the managed Hyprland lua files, the
cursor pair and UI font, sealed theme generations and the wallpaper
selection. Shell clients read verified publications or the
`org.vibranium.Daemon` D-Bus object; writers go through the daemon.

Shape (modeled on `src/services/clipboard`): one `poll()` loop over the
signal pipe, the private socket, D-Bus and inotify; raw `libdbus`; no
threads (Hyprland requests use the IPC socket, GSettings uses GIO and the
systemd user environment uses libdbus, all in-process); `-Os`,
static libstdc++/libgcc, `--gc-sections`; lazy domain loading.

## Roles

| Invocation | Role |
| --- | --- |
| `vibranium --daemon [--shadow]` | Resident: holds the lifetime lock, serves the socket and D-Bus, adopts external edits; stays resident until signalled (no idle exit by default) |
| `vibranium <group> <verb> ...` | CLI client: reads from verified publications, writes socket-first |
| (same, no resident answering) | One-shot writer: takes the lifetime lock and dispatches in-process |

`--daemon`, `--shadow` and `-j/--json` are recognized anywhere in
argv. `-h/--help/help`, `<group> --help` and `--version` follow
coreutils style. Output is human-first (like `vb-shell`): working
commands print readable text and errors go to stderr; `-j/--json`
restores the one-line JSON reply. Help is hierarchical: the top
level lists group names only and `<group> --help` lists that
group's commands (`cursor` and `font` are top-level groups; the
store-level `misc` domain name is internal only). Bare invocation
prints the top-level help.

## Source map

```text
src/
  main.cpp                 mode dispatch, signal pipe, resident startup
  core/                    domain-agnostic primitives
    json.*                 ordered JSON: JS stringify + Qt-layout wire dump
    text.*                 UTF-8 aware trims/splits, FNV over UTF-16, glob
    fs.*                   atomic writes (tmp -> fsync -> rename), listing
    hyprland_ipc.*         Hyprland request socket client (one request per connection)
    process.*              generic posix_spawn runner with deadlines
    regex.*                JS RegExp subset for catalog patterns
    lock.*                 the lifetime flock
    hooks.*                VB_TEST_HOOKS race instrumentation
    memory.*               idle heap/page trimming
    env.*, sha256.*        environment, clocks, uuid, logging; SHA-256
  store/                   the transactional core
    paths.*                Paths + resolvePaths (shared roots from vb::paths; shadow virtualization)
    reply.*                Reply and its CLI/socket renderings
    publication.*          lock-free verified publication reads
    domain.h               THE EXTENSION POINT (Domain, VerbTable, WatchSpec)
    store.*                revision/epoch, commit protocol, registry
  domains/<name>/          one directory per domain (see below)
  transport/               resident server pieces
    loop.*                 poll reactor: fd watches + deadline timers
    socket_server.*        private JSONL socket (+ CLI client calls)
    dbus_service.*         org.vibranium.Daemon1 over raw libdbus
    watcher.*              inotify adoption driver
    server.*               wires the above to one Store
  cli/
    cli.*                  invocation helpers, routing, generated help
    commands.cpp           the command table (one row per CLI verb)
tests/
  unit_main.cpp            native unit suite incl. the parity corpus
  golden.h                 SettingsLib composition/env goldens
  smoke.sh                 end-to-end scratch-tree smoke (make test)
share/                     vibranium.service, org.vibranium.Daemon.service.in
```

Dependencies point one way: `core` <- `store` <- `domains` <-
`transport`/`cli` <- `main`. Domains reach each other only through the
typed accessors on `Store` (`store.settings()`, `store.misc()`, ...).

## Request lifecycle

```text
CLI words -> cli::Command row
   read verb?  -> verified pub/<domain>.pub.json (no lock, no daemon)
   otherwise   -> socket frame {"id","group","verb","body"}
                  -> no resident? take the lifetime lock, dispatch here
                  -> lock busy (daemon starting)? poll socket+lock 5 s
Resident: socket line / D-Bus Transact / inotify event
   -> Store::dispatchLocked(group, verb, body) | Store::transactLocked
   -> VerbTable handler in the owning domain
   -> Reply {committed, committedDomains, propertiesChanged}
   -> reply sent first, then Committed + PropertiesChanged
```

## Contracts

These are pinned by the suites and by shell clients; change them only
together with their consumers.

- **Replies**: ok `{"epoch","ok":true,"result","revision"}` exit 0;
  `invalid` exit 2 (with `key` when known); `conflict` exit 3 (with
  `revision`, `expectedRevision` and Hyprland/observation detail
  `file,path,disk,desired,instance,observedRevision` at the top level);
  `unavailable|fault|io` exit 4. Wire JSON uses sorted keys and the
  QJsonDocument layout so bytes match what the Qt daemon wrote.
- **Socket**: `<runtime>/vibranium.sock`, mode 0600, JSON lines.
- **D-Bus**: name `org.vibranium.Daemon` (DO_NOT_QUEUE), object
  `/org/vibranium/Daemon1`, interface `org.vibranium.Daemon1`.
  Properties `Revision, Epoch, Settings, Hypr, Theme, Wallpaper,
  Faults` (no Misc: misc rides Snapshot and the Settings projection);
  `Transact(t,s,s)->(t,s)` with domains `settings, hypr, hypr.observe,
  misc, theme, wallpaper`; `Snapshot()->(t,s,a{ss})` with keys
  `settings, hypr, misc, theme, wallpaper, faults`; `Committed(t,as)`;
  Properties Get/GetAll/Set, Introspect, Peer.Ping. No session bus
  degrades to socket-only; shadow residents never claim the name.
- **Commit order**: durable data (atomic rename; Hyprland multi-file
  writes in a fixed order with `.bak` rollback) -> `revision.json` (when
  dirty) -> `settings.env` (env transactions) -> every
  `pub/<domain>.pub.json` stamped with the current revision and epoch
  -> `manifest.json` last with per-file SHA-256.
- **Revision/epoch**: `revision.json` is authoritative; a manifest
  ahead of it wins; a missing one starts a new v4-uuid epoch at
  manifest+1 (0 without a manifest). `expectedRevision` 0 is
  unconditional and single-op only; a mismatch is a conflict.
- **Shadow**: `--shadow` virtualizes every durable input under
  `<runtime>/pub-shadow/`, seeded once from the durable files, with the
  revision sequence continuing from the durable revision; durable files
  and `pub/` never move. Hyprland option paths inside the session lua
  dir are rebased onto the shadow lua dir.
- **Test hooks**: `tests/vibranium-hooks` is the release sources built
  with `-DVB_TEST_HOOKS` (crash points `after-data, after-revision,
  after-pub1, before-manifest, after-manifest, before-signal`; holder and
  rename logs). The release binary carries none of those strings.
- **Environment**: shared roots come from `vb::paths` (`VIBRANIUM_STATE`,
  `VIBRANIUM_RUNTIME`, `VIBRANIUM_CACHE`, XDG variables). Daemon overrides
  use canonical `VB_VIBRANIUM_*` names only: `HOME, SETTINGS_FILE,
  ENV_FILE, CATALOG, HYPR_DIR, WAIT_MS, SOCKET_WAIT_MS, LOCK_WAIT_MS,
  IDLE_EXIT_MS, DEBUG`. The historical `VB_DAEMON_*` aliases are removed.
  Catalog paths resolve from the running generation via
  `vb::paths::asset`; with no `VB_VIBRANIUM_HOME`, theme and template
  data resolve there too, never the checkout.

## Domains

| Domain | Files | Verbs | D-Bus property | Watches |
| --- | --- | --- | --- | --- |
| `settings` | `domains/settings/` | `settings get/dump/set/toggle/reset/transact`, `env ensure/render` | `Settings` (values + effective cursor) | `settings.json` |
| `hypr` | `domains/hypr/` | `hypr get/set/observe/preset/smartgaps` | `Hypr` | the five managed lua files |
| `misc` | `domains/misc/` | `misc cursor.get/cursor.set/cursor.apply/font.get/font.observe/transact` | (Snapshot only) | icon roots, 2 s debounce |
| `theme` | `domains/theme/` | `theme commit/list/current` | `Theme` | - |
| `wallpaper` | `domains/wallpaper/` | `wallpaper get/step/set/import/hide/restore/restore-all/remove/purge-theme/transact` | `Wallpaper` | `wallpaper.json`, `hidden-wallpapers.json`, `theme`, `theme.name` |

`settingslib.*` and `hypreditor.*` are line-by-line ports of
`SettingsLib.js` and `HyprlandEditor.js`; their output bytes are pinned
by `tests/shell/fixtures/native/fixtures/vibranium-parity/corpus.json`
and by `js/daemon-parity`.

## Extending

### A verb on an existing domain

1. Add the handler in the domain's `registerVerbs()`:
   `table.add("theme", "rename", [this](const json::Value &body) {...});`
   Handlers run under the lock; reads call `store_.reconcileLocked()`
   first, writes end with `store_.finishCommitLocked("<domain>", result)`
   (or `store_.fail(code, error, key)`).
2. Add the CLI row in `src/cli/commands.cpp` (usage, summary, how
   words/stdin become the body). Help text is generated from the row.
3. Optionally map a D-Bus `Transact` domain string in
   `registerTransacts()`.
4. Cover it in `tests/unit_main.cpp` and, for wire shapes, the
   `static/vibranium-contract` suite.

### A new domain

1. `src/domains/<name>/<name>_domain.{h,cpp}` implementing `Domain`:

   ```cpp
   class NotesDomain final : public Domain {
   public:
       explicit NotesDomain(Store &store) : Domain(store) {}
       const char *name() const override { return "notes"; }      // notes.pub.json
       const char *dbusProperty() const override { return "Notes"; } // or nullptr
       void seed() override { /* last valid pub -> cache, no scans */ }
       json::Value body() override {
           json::Value out = store_.stampedBody();
           out.set("items", items_);
           out.set("fault", fault_);
           return out;
       }
       const std::string &fault() const override { return fault_; }
       void registerVerbs(VerbTable &table) override {
           table.add("notes", "add", [this](const json::Value &body) {
               store_.reconcileLocked();
               // write durable data with fs::writeAtomic, then:
               return store_.finishCommitLocked("notes", body);
           });
       }
       std::vector<WatchSpec> watches() const override {
           return {WatchSpec{store_.paths().stateDir, {"notes.json"}, 0}};
       }
       void adopt(AdoptOutcome &outcome) override { /* reload; bump on change */ }
   private:
       json::Value items_ = json::Value::array();
       std::string fault_;
   };
   ```

2. Construct it in `Store::Store` and append it to `domains_`
   (registration order is publication, property and Faults order) and,
   if other domains need it, add a typed accessor.
3. Add its sources to `CORE_SOURCES` in the Makefile, its CLI group to
   `src/cli/commands.cpp`, and its pub file to any client that reads
   publications directly (`src/lib/daemonclient`, the QS readers).

Nothing in the commit protocol, transports or adoption driver changes:
publishing, manifest hashing, D-Bus properties, Snapshot bodies, Faults
and inotify interests all iterate the registry.

## Decisions

- `settings get misc.cursorTheme|misc.cursorSize` answers the
  catalog-resolved value (the `Adwaita`/24 defaults), as the JS
  resolver does; the effective pair lives in `cursor get` and in
  the D-Bus `Settings` projection. Help text points there.
- An icon-dir rescan that changes the cursor pairs always commits a new
  revision, including the first scan in a process: same-revision
  publishes are dropped by the shell's publication gate, which used to
  hide freshly installed cursor themes.
- inotify watches directories and filters by entry name, so in-place
  edits and atomic renames both adopt, this process's `.tmp.<pid>` files
  never trigger work, and only the domain owning the changed file
  re-reads.
- Catalog `pattern` validation uses `core/regex` (the JS RegExp subset
  catalogs use) instead of `std::regex`, whose locale machinery doubled
  the binary; unsupported syntax never rejects a value.
- Wire numbers use ECMAScript formatting, identical to the Qt writer
  for every integer and plain decimal (exponent forms differ only in
  spelling, e.g. `1e-7` vs `1e-07`; both parse the same).
- `wallpaper set/import PATH` sends an absolute path, so a resident
  daemon with another working directory resolves the same file.
- A stale `hypr.observe` from a new compositor instance still refreshes
  properties (the instance reset is real state).
- Startup republishes only when a valid settings publication exists;
  otherwise the first operation publishes.

## Resource budget

Measured on the development machine (2582 installed font faces):
idle resident after `ready` with a session bus PSS ~1.0 MiB / RSS ~2.2
MiB; socket-only PSS ~0.5 MiB / RSS ~1.7 MiB; after a heavy misc/theme
query burst PSS ~1.6 MiB. The Qt daemon measured 12.2 MiB PSS / 26.7
MiB RSS under the same script. Activation-to-ready is ~8 ms; a cold
one-shot transaction ~14 ms p50. The resident trims free heap and clean
file-backed pages one second after each burst (`core/memory`).

## Build and test

```sh
make                       # build/bin/vibranium
make test                  # build/tests/vibranium-unit + tests/smoke.sh
make hooks                 # build/tests/vibranium-hooks (VB_TEST_HOOKS)
tests/shell/run-all.sh --only static/vibranium-contract,native/vibranium-unit,cli/vibranium-race,js/daemon-parity,native/host-unit,static/data-rollback,qml/daemon-adoption
```
