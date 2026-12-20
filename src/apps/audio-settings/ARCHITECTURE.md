# Audio Settings backend architecture

`vb-app-audio-settings` provides native audio graph management, microphone loopback and session equalization. It uses PipeWire directly for graph operations and communicates with frontend clients through protocol 1 (JSON Lines), using the shared `src/lib/ipc` infrastructure.

Path resolution uses `vb::paths` and the host `VbPaths` singleton; `Paths.qml` only forwards those values. Icons load from `VbPaths.asset("icons")` under `<generation>/share/vibranium/icons`, never from a checkout.

The original shell integration uses `AudioSettingsBackend.qml`, owned by the resident facade. The standalone application is a plain foreground app around the same window QML (see [Standalone app](#standalone-app)) - no resident coordinator/socket service in either host.

## Library selection

The library selection was evaluated against PipeWire 1.6.12 and WirePlumber 0.5.21, with libpulse installed but not linked.

| Library | Usage | Rationale |
| --- | --- | --- |
| libpipewire-0.3 (+ libspa-0.2) | Linked | Native registry access, node/device/port/link/client/metadata proxies, parameter subscription, enumeration and mutation, and link creation. |
| libwireplumber-0.5 | Not linked | Defaults, routing policy and smart filters are accessible through the `default` and `filters` metadata objects and device Profile/Route parameters. Embedding the session-manager client API would introduce another connection model without additional required functionality. |
| libpulse | Not linked | Stream routing, card profiles and sink enumeration have native PipeWire/WirePlumber equivalents. A Pulse connection would introduce a second graph representation. |
| SPA APIs | Used through libspa | Pod construction and parsing for Props, Profile and Route parameters. |
| QtDBus | Linked | Asynchronous `StartUnit` and `RestartUnit` calls to the systemd user manager for `vibranium-equalizer.service`, without subprocesses. |

## Ownership boundaries

Both the shell and the backend observe the same PipeWire graph, with separate responsibilities.

- **Shell observation:** Quickshell's `PipeWireState` and `AudioNodes` provide shared, reference-counted observation for the bar island, OSD, privacy indicators and default-device volume policy. Shell-hosted Audio Settings rows obtain their levels through this mechanism. Retaining it avoids duplicate subscriptions and preserves the island's integration.
- **Native backend:** Owns port and device enumeration, Profile/Route operations, port-pair link creation, stream routing targets, monitor links, and equalizer lifecycle management. The headless coordinator owns the loopback link set (`owner=loopback`). Window-originated mixer mutations, including per-node and per-channel volume, mute, default selection, routing and profiles, pass through the backend.

Both observers receive updates from the same daemon. Pulse-index maps, command-output parsers and command-generated link lists are no longer part of the architecture.

## Threading

The PipeWire thread loop (`pw_thread_loop`) runs on a dedicated thread. Registry, parameter and metadata callbacks execute there, as do operation jobs. An internal FIFO queue, drained through a SPA event source, preserves job ordering. Shutdown drains the queue before destroying the context.

The Qt thread manages IPC and equalizer files. Results and events return through a mutex-protected queue and wake pipe. GUI, IPC and PipeWire work do not synchronously wait on one another, except the bounded teardown sync in the mixer destructor. Destructive teardown is serialized through the operation queue.

## Graph state and identity

Initial enumeration completes at a `pw_core_sync` boundary. The backend publishes a coherent `graphSnapshot`, followed by incremental `nodeAdded/Changed/Removed`, `port*`, `device*`, `link*`, `nodeParams` and `metadataChanged` events. Until enumeration completes, the frontend remains in the initializing state.

Graph references use `epoch:id:serial`. The epoch changes on each connection, and the serial increments whenever a global is added or re-added. Reuse of a numeric PipeWire ID therefore cannot validate an outdated reference. The frontend joins objects by global ID and obtains their current references. Operations with unresolved references are rejected.

Port pairing uses `audio.channel` metadata, normalizing equivalent channel names such as `FL` and `FrontLeft`. The trailing `_TOKEN` in a port name is used only when metadata is absent. Pairing accepts matching channel keys or an unambiguous one-to-one pair without keys. Other combinations return a specific refusal. The authoritative implementation is `pairing.cpp`, covered by unit tests.

## Graph operations

| Operation | Native mechanism and behaviour |
| --- | --- |
| Volume and mute | Node `Props` parameters: `volume`, `channelVolumes`, `mute`. SPA asynchronous sequence results indicate success; parameter events publish observed state. Positive volume drags unmute, zero preserves mute, and per-channel writes include the complete array. |
| Defaults and routing | `default` metadata: `default.configured.audio.*` as JSON strings for defaults, and per-stream `target.object` (`Spa:Int`) for routing. |
| Profiles and routes | Device `EnumProfile`/`EnumRoute` enumeration and saved `Profile`/`Route` writes. Cards are assembled from device objects using the `device.id` join expected by `nodeCardKey`. |
| Links | Objects created through `link-factory` with linger enabled and destroyed by registry ID. Links are tracked by owner (`graph`, `monitor`, `loopback`). Grouped operations report individual pair results and roll back only their own links on partial failure. A stereo edge represents multiple native links. |

### Microphone monitoring

The per-window “hear my voice” operation connects the selected input device's capture ports to the chosen sink's playback ports. The backend owns these links and removes them when monitoring is disabled, the tab changes, the window closes, the controller is destroyed, or the backend shuts down. Controller destruction includes a cleanup request through the facade-owned backend. Partial creation is rolled back.

### Persistent loopback

The coordinator owns the “Hear my voice” route; the mixer and the shell own no loopback links. Desired state is the last coherent, revision-matched daemon publication of `shell.audio.loopback`. The coordinator reads it through the shared daemon client and applies it whenever a valid publication changes, whether or not the mixer is open. At a fresh start it waits for the first valid publication. A torn or missing publication keeps the last coherent intent and never removes links while the publication is invalid.

A valid publication change schedules a graph reconcile with the latest intent. The coordinator also reconciles on graph events (`graphSnapshot`, node, device and port changes, default source/sink metadata changes, and loopback link addition, change or removal), so a device that arrives late is picked up without polling. Endpoint references use `epoch:id:serial`; an expired or mismatched reference is refused with `not-found`, the stored endpoints are cleared and the current defaults are resolved again by name.

Reconciliation is idempotent: it adopts identical existing links, removes only owned `loopback` links that are no longer targets, and creates missing pairs. A disable that arrives while an enable's link globals are still pending waits for their link events, adopts them and removes them as owned links, so no unowned links linger. Partial failures roll back only links created by that operation. Owned-link records are pruned when a link global disappears, so observed state is live. Disabling loopback removes the owned links and clears the stored endpoints. Loopback links linger when the coordinator stops and are adopted on restart without duplicates.

The manifest is watched with `QFileSystemWatcher` on the file and its directory; a one-shot deferred reload coalesces duplicate events. To wake a stopped coordinator at login or when the mixer is closed, the installed `vibranium-audio.path` user unit watches `%t/vibranium/pub/manifest.json` (`PathChanged`) and starts `vibranium-audio.service`; the unit's `ExecCondition` still starts the coordinator only for a real reason. `bin/vb-native` stages the path unit beside the service unit and links both into the user unit directory through `current`.

The coordinator reports `loopback` (desired), `loopbackLive` (observed links exist), `loopbackLinks` (observed owned link count) and `loopbackError`. It exits 5 s after the last EQ or loopback reason disappears, and waits for any in-flight loopback operation to settle before starting that timer. The coordinator stays read-only for equalizer state, files, metadata and units.

## Equalizer

The equalizer is independent of window lifetime. The backend manages the desired curve, the persisted state in `~/.config/vibranium/equalizer/.state.json`, and version-1 JSON presets. It atomically writes `$XDG_RUNTIME_DIR/vibranium/eq-chain.conf` with permissions `0600` for `vibranium-equalizer.service`, which is started or restarted through D-Bus.

The DSP runs in a PipeWire filter-chain with 32 peaking biquads per channel, a hard-clamp limiter and linear preamp. WirePlumber manages it as the `vibranium_eq` smart filter, while the hardware device remains the default.

### Configuration and parameter updates

`equalizer.cpp` implements ladder normalization and sorting, preset validation, gain-to-linear conversion and chain configuration generation. It preserves the previous JavaScript model's semantics. The JavaScript model is responsible only for presentation, including labels and plot geometry.

Live updates use a single `Props` write containing a `SPA_PROP_params` struct of name-to-float pairs, equivalent to the former `pw-cli set-param` representation.

Delivery is bounded and latest-wins: only one write may be in flight. A pending flag schedules another write with the newest curve after completion. Rapid edits therefore cannot accumulate an unbounded queue, and the final desired curve is delivered. `eqState` events report desired, applied and failed states.

### Readiness and adoption

The readiness signal is the appearance of the `vibranium_eq` node with limiter and preamp markers. Older chains without these markers are restarted once with the current configuration. A bounded fallback allows 40 probes followed by at most two restarts to recover from a missed graph event. Normal readiness remains event-driven.

Adoption must wait until node information properties have merged: the limiter and preamp markers are information properties, not registry-global properties. Checking them prematurely can cause a healthy chain to be restarted.

Metadata writes must also be deduplicated against observed property values. Rewriting an unchanged `filter.smart.target` or `filter.smart.disabled` causes WirePlumber to recreate the filter device session item. Its `mpris-pause` hook then pauses players linked through that filter. Premature adoption and redundant metadata writes previously caused playback to pause when the backend started.

### Output routing and lifetime

Output changes update `filter.smart.target` in `filters` metadata, then move application streams using `target.object`. This does not restart the chain. Power toggles do not move application streams.

The backend is started on demand by the facade when the window opens or the equalizer is activated, and stops when the window closes. The separate systemd equalizer unit survives backend and shell restarts; the coordinator owns loopback independently of the mixer.

## Peak meters and privacy

Peak monitoring remains in Quickshell through the reference-counted `PwNodePeakMonitor` mechanism in `PipeWireState`. It is native, per-node, demand-driven and shared with the bar island. The backend does not perform metering.

Shell peak taps are excluded from mixer lists to prevent recursive self-monitoring. The backend creates no audio streams: monitoring and loopback connect existing device ports directly. These links are classified as device-to-device connections, with the monitor leg rendered dashed according to the existing graph policy. Internal links are not treated as recording streams for privacy indicators. The privacy indicator reflects observed links only: the setting is intent and never lights the microphone dot or needs the synthetic loopback ledger row by itself; observed source-to-sink loopback links do.

## IPC protocol

Requests contain `id` and `cmd`. Replies use `{id, ok, result|error}`. Unsolicited events use `{event: ...}`.

| Area | Commands |
| --- | --- |
| Service | `ping`, `snapshot`, `shutdown` |
| Mixer and routing | `setVolume`, `setDefault`, `routeStream`, `setProfile`, `setRoute` |
| Graph | `connectPorts`, `disconnectLinks`, `disconnectOwned` |
| Monitoring | `monitorStart`, `monitorStop` (loopback is internal to the coordinator) |
| Equalizer | `eqGet`, `eqUpdate`, `eqSetEnabled`, `eqSetOutput`, `eqRestart` |
| Presets | `eqPresetList`, `eqPresetSave`, `eqPresetLoad`, `eqPresetDelete`, `eqPresetImport`, `eqPresetExport` |

High-frequency `nodeParams` events use Latest-style coalescing under channel pressure. Topology events and operation results retain reliable delivery.

The ready handshake is emitted by the in-process bridge (`app/audiobackendbridge.cpp`) and by the headless `--vb-backend` tool entry (`src/main.cpp`); command dispatch is implemented in `src/service.cpp`.

Graph and service events are delivered as typed `GraphEvent` and `AudioEvent` values (`src/backendtypes.h`). `Graph` and `Service` emit them; `app/audiobackendbridge.cpp` builds each `QJSValue` once on the GUI thread, with the equalizer state kept as a `QJsonObject` inside the typed event. Only the external `--vb-backend` transport and the JSON adapters serialize event objects.

## Failure handling

When the PipeWire daemon becomes unavailable or restarts, the backend publishes `graphState: disconnected` and returns `unavailable` for affected operations. Shell-hosted mixer rows retain shared observation state and display the routing or configuration error.

If the backend stops, the in-process bridge generation fencing fails outstanding work. References from the previous epoch cannot validate new operations.

Missing optional capabilities, such as metadata objects or device parameters, disable only the affected operations. They do not prevent shell startup.

## Lifecycle and deployment

In the standalone GUI the backend runs in-process on a dedicated worker `QThread` hosted by `app/audiobackendbridge.{h,cpp}`: it starts on the first window open and stops when the window closes. Nothing keeps it resident between windows - sessions that never open Audio Settings never start it. The GUI starts no backend child. The headless `--vb-backend` mode remains a documented one-shot stdio tool for the shell's audio route visits; the coordinator mode below is the other headless process path.

The equalizer DSP runs separately in the `vibranium-equalizer` systemd user unit. Following a shell reload, the previous curve remains active until the audio coordinator (or the mixer's read-only graph observation before the coordinator starts) adopts the running chain. The coordinator is the only equalizer writer.

Equalizer state and preset formats and paths are unchanged from the command-based implementation, so no file migration is required. `libpipewire` is explicitly listed in `install/vb-base.pkgs`; migration `1797500000` provisions it on existing installations.

If the backend is unavailable, the bridge exposes its build hint. Shell-hosted mixer rows retain shared levels, while routing, profile and graph mutations are rejected with reasons.

### Known limitations

- The backend does not implement in-process PipeWire reconnection with backoff. Following a daemon restart, the frontend requests a fresh snapshot when reopened.
- JavaScript graph preview pairing uses conservative port-name suffix matching. The metadata-aware implementation in `pairing.cpp` remains authoritative when executing operations.
- The `audio-settings-native` suite enforces the absence of external audio commands in the audio QML trees.

## Standalone app

The standalone application (`vb-app-audio-settings`, launched from
its desktop entry) is a plain foreground process: the window QML
under the Qt host, no D-Bus service name held while closed, no
single-instance residency. `AudioSettingsBackend.qml` talks to the
in-process `AudioBackendBridge` (`vbAudioBackend`); closing the window
settles and stops the worker thread, and quits the process. Re-launching
always starts fresh. The worker `Service` is EQ client-only: it keeps graph,
routing, profile, link and monitor commands in-process, never takes
`.writer.lock`, and never writes equalizer files, metadata, parameters or
units. Those guards stay in place even when no coordinator is running.

The bridge sends the eleven equalizer commands (`eqGet`, `eqUpdate`,
`eqSetEnabled`, `eqSetOutput`, `eqRestart` and `eqPresetList/Save/Load/Delete/Import/Export`)
to the coordinator over `org.vibranium.Audio1` and delivers
`StateChanged` as the same `eqState` event QML already adopts. It calls
`Attach()` when the backend session starts and `Detach()` when it stops or
is destroyed. Without a coordinator the equalizer error line shows
`Equalizer service unavailable`; the graph, routing and monitor controls
still connect and work. Loopback links are owned by the coordinator, which
adopts them across its own restarts.

Session and transport state, including the selected tab, desired
equalizer edits and scene, is stored in
`apps/org.vibranium.AudioSettings/state.json`. Initial import from
the `audioSettings` section of shell `shell.jsonc` is guarded by a
migration marker.

Shell stream routing (`audio stream route`) uses the headless
`--vb-backend --route-only` tool once per visit (snapshot refs, one
`routeStream`, exit) with no writer lock and no shared resident worker. The
normal `--vb-backend` stdio tool keeps its protocol for tests and tools: it
takes `.writer.lock` when free and serves equalizer commands as before; when
another process holds the lock it reports read-only on EQ mutations and
keeps graph commands working. `--prepare-equalizer` stays as the transition
condition for `vibranium-equalizer.service` until the mixer writer path is
removed. The shell audio service keeps only the `shell.audio.loopback`
intent; the coordinator owns application and reconciliation. The shell
never runs a CLI or D-Bus call to apply loopback or wake the equalizer.

## Headless audio coordinator

`vb-app-audio-settings --coordinator` runs on `QCoreApplication` and never
constructs a QtGui or QtQuick object. It is started by the
`vibranium-audio.service` user unit (`Type=dbus`,
`BusName=org.vibranium.Audio`), by the
`org.vibranium.Audio.service` D-Bus activation file, or by the
`vibranium-audio.path` unit when the publication manifest changes. The unit
has no `ExecCondition`: D-Bus activation wakes the coordinator even on a
fresh profile or with the equalizer off, and its own idle timer gates
lifetime. `--coordinator-needed` remains a diagnostic mode that exits 0 when
saved EQ is enabled with an output or the manifest-verified publication has
`shell.audio.loopback=true`, without taking the writer lock or writing.
`install/post-install/20-systemd.sh` enables `vibranium-audio` and
`vibranium-audio.path` for new installs. Migration `1798900000` verifies the
generation links, reloads the manager and bus, enables both units, closes a
running Audio Settings mixer with `GracefulClose` (waiting up to 10 s for
the bus name to go and failing on refusal), starts the coordinator and
requires `GetState().writer == "self"`. It is idempotent and does not restart
`vibranium-equalizer.service` or rewrite equalizer data.

### Writer lock

The lock is `$XDG_CONFIG_HOME/vibranium/equalizer/.writer.lock` (or the
`--state-dir` seam), opened `O_RDWR|O_CREAT|O_CLOEXEC` with mode 0600 and
held with `flock(LOCK_EX|LOCK_NB)` for the process lifetime. Only
`--coordinator` and the normal `--vb-backend` stdio tool try it after path
setup. `--coordinator-needed`, `--route-only` and the GUI worker never take
or create it. `GetState` and `StateChanged` include top-level `writer`:
`"self"` when the process holds the lock and `"other"` otherwise.

A lockless coordinator keeps loopback reconciliation and read-only graph
observation, reports `writer=other`, and refuses EQ mutations with the
`read-only` envelope error. A writer coordinator owns equalizer writes:
it persists `.state.json` and `eq-chain.conf`, starts or restarts
`vibranium-equalizer.service` through systemd, adopts the chain node, and
writes smart-filter target, disabled and parameter controls. The coordinator
keeps the bytes of its last `.state.json` write/read and skips its own
watcher event when the file matches them, so a queued watch cannot revert a
newer in-memory edit while the 400 ms persist timer is pending. External
state edits still reload through `loadState(true)`.

The coordinator exports `org.vibranium.Audio1` at
`/org/vibranium/Audio1`:

| Member | Behavior |
| --- | --- |
| `GetState() -> s` | Compact JSON with `desired` (saved EQ parameters), `writer` (`self` or `other`), `live`, `starting`, `nodeRef`, `error`, `paramsBusy`, `presets`, `loopback` (desired), `loopbackLive` (observed links exist), `loopbackLinks` (observed owned link count) and `loopbackError`. |
| `StateChanged(s)` | Emitted with the same state JSON when desired or observed state changes. |
| `Reconcile()` | Re-reads the manifest-verified publication, applies a valid intent and schedules a loopback reconcile; returns immediately without waiting for the async graph operation. An invalid publication changes nothing. |
| `SetEq(s requestJson) -> s` | Applies the `eqUpdate` argument object (bands, frequencies, qualities, limiter, preamp, enabled, output, outputLabel, activePreset, favorites; absent keys keep their value). |
| `SetEqEnabled(b) -> s`, `SetEqOutput(s name, s label) -> s`, `RestartEq() -> s` | Set the power state, retarget the output, or restart the DSP unit. |
| `PresetList() -> s`, `PresetSave(s) -> s`, `PresetLoad(s) -> s`, `PresetDelete(s) -> s`, `PresetImport(s name, s text) -> s`, `PresetExport(s) -> s` | Preset list and file operations. |
| `Attach()`, `Detach()` | No arguments and no reply. `Attach` increments the hold count, `Detach` decrements it with a floor of 0, and both re-evaluate the exit timer. |

Every command slot except `GetState` returns the compact IPC reply envelope
without `id`: `{"ok":true,"result":{...}}` or
`{"ok":false,"error":{"code":"...","message":"..."}}`. Invalid JSON in
`SetEq` returns `invalid-argument`. The mixer maps D-Bus transport errors to
`unavailable` / `Equalizer service unavailable` and keeps method-level error
codes from the envelope. Every Audio1 call allows D-Bus auto-start.

Loopback reconciliation creates and removes only links owned by `loopback`;
the mixer keeps its `monitor` link ownership and cleanup, and its destructor
and shutdown leave loopback links alone.

The coordinator watches the state file and the publication manifest with
`QFileSystemWatcher` and does not poll. A torn or missing publication keeps
the last coherent loopback intent. It exits 5 s after the last reason
disappears; the reasons are an attached client hold, saved EQ enabled with an
output, desired or in-flight loopback work, and pending writer work (persist
timer, parameter write, chain start/adoption or probe). Pending state is flushed before exit. A writer coordinator stops its graph without disconnecting monitor or loopback links; RouteVisit stops its graph the same way. A mixer still disconnects only its own monitor links: the destructor queues the monitor destroys, waits up to 500 ms for the core `done` event of a `pw_core_sync` posted behind that job, then stops the loop. The `shutdown` command keeps its own monitor disconnect and 150 ms timer.
