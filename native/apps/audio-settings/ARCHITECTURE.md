# Audio Settings backend architecture

`vb-audio-settings` is the native backend for the Audio Settings window, the
shell's persistent loopback route, and the session equalizer. It speaks
protocol 1 (JSON Lines over stdin/stdout, shared `native/lib/ipc`) to
`AudioSettingsBackend.qml`, which the resident facade owns.

## Library selection

Evaluated against the installed system (PipeWire 1.6.12, WirePlumber 0.5.21,
libpulse present but unlinked):

| Library | Verdict | Why |
| --- | --- | --- |
| libpipewire-0.3 (+ libspa-0.2) | **Selected** | Registry, node/device/port/link/client/metadata proxies, parameter subscribe/enum/set, link factory. Everything the graph needs, natively. |
| libwireplumber-0.5 | Not linked | WP's client API is a session-manager embedding surface; its *effects* (defaults, routing policy, smart filters) are what we need, and those are reachable through the `default`/`filters` metadata objects and device Profile/Route parameters. Linking it would add a second connection model for no extra capability. |
| libpulse | Not linked | Every Pulse-facing operation (stream move, card profiles, sink listing) has a native PipeWire/WirePlumber equivalent used here. Retained would mean a second authoritative graph. |
| SPA APIs | Selected (via libspa) | Pod building/parsing for Props, Profile and Route parameters. |
| QtDBus → systemd user manager | Selected | `StartUnit`/`RestartUnit` on `vibranium-equalizer.service`; local, async, no subprocess. |

## Ownership boundaries

One daemon graph, observed two ways, with disjoint responsibilities — this is
deliberate, not duplication:

- **Shell-shared observation (Quickshell `PipeWireState`/`AudioNodes`)** stays
  the owner for the bar island, OSD, privacy indicators and default-device
  volume policy. It is already a native, refcounted mechanism shared by every
  consumer; replacing it would duplicate subscriptions and break the island.
  Audio Settings rows keep reading levels from it.
- **This backend** is authoritative for everything Quickshell cannot express:
  ports, device objects with Profile/Route enumeration, link creation by port
  pair, stream routing targets, the monitor and loopback links it creates,
  and the entire equalizer lifecycle. Mixer mutations from the window
  (per-node/per-channel volume, mute, default selection, routing, profiles)
  go through it; writes land on the same daemon, so both observations
  converge on the one true graph.

No third representation exists: the old Pulse-index maps, stdout parsers and
command-generated link lists are gone.

## Threading

- The PipeWire thread loop runs on its own thread (`pw_thread_loop`).
  Registry/parameter/metadata callbacks and all operation jobs execute there.
  Jobs arrive through an internal FIFO queue drained by a spa event source on
  that thread — deterministic ordering, drained to empty before the context
  is destroyed at shutdown.
- The Qt thread owns stdin/stdout and the equalizer files. Results and events
  cross back through a mutex queue + wake pipe. Nothing blocks the GUI thread,
  the IPC thread, or the PipeWire thread on each other; destructive teardown
  is serialized through the job queue.

## Graph state and identity

- Initial enumeration ends at a `pw_core_sync` boundary: one coherent
  `graphSnapshot` event, then incremental `nodeAdded/Changed/Removed`,
  `port*`, `device*`, `link*`, `nodeParams`, `metadataChanged` deltas.
  Before the boundary the frontend sees initializing, never a partial graph.
- References are `epoch:id:serial`. Serial increments on every global
  (re)addition, epoch on every connection, so a reused numeric id can never
  validate a stale operation. Frontend joins by PipeWire global id and
  receives the current ref; operations are refused when refs don't resolve.
- Ports carry PipeWire `audio.channel` metadata; channel keys normalize
  explicit spellings ("FL" ≡ "FrontLeft") and fall back to the trailing
  `_TOKEN` only when no metadata exists. Pairing is conservative: equal keys
  only, plus the unambiguous 1:1 no-key case; everything else is a named
  refusal (`pairing.cpp`, unit-tested).

## Operations

- **Volume/mute**: node `Props` parameter (`volume`, `channelVolumes`,
  `mute`). SPA async-sequence results are success; observed state returns via
  parameter events. The frontend keeps its deliberate semantics (positive
  drag un-mutes, zero keeps mute, per-channel writes send the full array).
- **Defaults/routing**: `default` metadata — `default.configured.audio.*`
  as JSON strings for defaults, `target.object` (Spa:Int) per stream for
  routing. No Pulse indices anywhere.
- **Profiles/routes**: device `EnumProfile`/`EnumRoute` enumeration +
  `Profile`/`Route` parameter writes with save. Cards are assembled from
  device objects (`device.id` join exactly as `nodeCardKey` expects).
- **Links**: `link-factory` create-object with linger (the same shape the
  old command-line link tool used), destroyed by registry id. Created links
  are recorded by owner (`graph`, `monitor`, `loopback`); grouped operations
  report per-pair results and roll back only their own links on partial
  failure. A stereo visual edge is multiple native links, as before.
- **Monitor** (per-window "hear my voice"): backend pairs the input device's
  capture ports into the chosen sink's playback ports, owns the links, and
  removes exactly those on toggle-off, tab change, window close, controller
  destruction (backstop request through the facade-owned backend), or
  shutdown. Partial creation rolls the half-route back.
- **Loopback** (shared "Hear my voice" setting in `Audio.qml`): the setting
  stays in the shell; the route is backend-owned (`loopbackSet`), resolved
  from current defaults each reconcile, adopting identical existing links
  instead of duplicating, removed on disable. Backend shutdown removes its
  loopback links; a later enable recreates them.

## Equalizer

Persistent by design; not window-owned. The backend holds the desired curve,
the persisted state document (`~/.config/vibranium/equalizer/.state.json`),
preset files (version-1 JSON, unchanged format), and writes
`$XDG_RUNTIME_DIR/vibranium/eq-chain.conf` atomically (0600) for the
resident `vibranium-equalizer.service` (systemd user unit, started/restarted
via D-Bus). The DSP itself is unchanged: PipeWire filter-chain, 32 peaking
biquads per channel, hard clamp limiter, linear preamp, WirePlumber smart
filter (`vibranium_eq`) with hardware remaining the default.

- Ladder normalization/sorting, preset validation, gain→linear conversions
  and chain-config generation live in `equalizer.cpp`, ported with the JS
  model's semantics preserved. The JS model remains presentation vocabulary
  (labels, plot geometry); it no longer writes files or nodes.
- Live parameters go to the running node as one `Props` write
  (`SPA_PROP_params` struct of name→float pairs — the shape the old
  `pw-cli set-param` text produced). Delivery is bounded and latest-wins:
  at most one write in flight, a pending flag re-runs with the newest curve,
  so rapid drags cannot queue unboundedly and the final curve always lands.
  Desired/applied/failed state is published via `eqState` events.
- Readiness is the registry event for the `vibranium_eq` node with the
  limiter/preamp markers (old chains without them are restarted once onto
  the new config). A bounded probe fallback (40 tries, then ≤2 restarts)
  covers a missed graph edge; it is a documented recovery path, not polling
  for state the graph provides.
- Output changes retarget via `filters` metadata (`filter.smart.target`),
  then move application streams onto the new device (`target.object`);
  no chain restart, no stream moves on power toggle.
- Metadata writes are deduplicated against the values observed from
  property events: rewriting an identical `filter.smart.target` /
  `filter.smart.disabled` value makes WirePlumber recreate the filter
  device session item, and its `mpris-pause` hook then pauses every
  MPRIS player linked through the filter — so merely launching this
  backend (which adopts the live chain on start) paused playback.
  Adoption now writes only values that actually differ. Adoption is
  also deferred until the filter node's *info* props have merged
  (the limiter/preamp markers ride info props, not registry-global
  props): treating their early absence as a pre-stage chain
  restarted a healthy filter chain on every launch, with the same
  mpris-pause consequence.
- Backend lifetime: started lazily by the facade (first window open, EQ
  activation, or loopback enable); stopped only when the window is closed
  and both persistent owners are off. The systemd unit is deliberately
  outside this process and survives backend/shell restarts.

## Peak meters

Retained in Quickshell (`PipeWireState` refcounted `PwNodePeakMonitor`):
already native, per-node, demand-driven, and shared with the island. The
backend does not meter. The self-observation loop stays broken where it was
broken before: shell peak taps are excluded from every mixer list, so they
never acquire meters of their own. Backend-created streams (none — the
backend creates no streams) cannot enter the lists either; its monitor and
loopback routes are links between existing device ports, classified as
device-to-device, and the monitor leg is drawn dashed by the existing
policy, not mistaken for a recording stream (privacy semantics untouched:
internal links are not captures).

## Protocol (summary)

Requests are JSON objects with `id` + `cmd`; replies are `{id, ok, result|error}`;
events are unsolicited `{event: ...}` objects. Commands: `ping`, `snapshot`,
`setVolume`, `setDefault`, `routeStream`, `setProfile`, `setRoute`,
`connectPorts`, `disconnectLinks`, `disconnectOwned`, `monitorStart`,
`monitorStop`, `loopbackSet`, `eqGet`, `eqUpdate`, `eqSetEnabled`,
`eqSetOutput`, `eqRestart`, `eqPresetList/Save/Load/Delete/Import/Export`,
`shutdown`. High-frequency `nodeParams` events are coalesced Latest-style
under channel pressure; topology and operation results are reliable.
See `src/main.cpp` for the ready handshake and `src/service.cpp` for dispatch.

## Failure behaviour

Daemon unavailable/restarting → `graphState: disconnected` event, honest
`unavailable` replies, frontend rows keep shared-shell state and show the
routing/configuration error line. Backend crash → NativeBackend generation
fencing fails in-flight work; refs from the old epoch validate nothing.
Missing optional capabilities (no metadata object, no device params) degrade
per-operation, never block shell startup.

## Lifecycle and deployment

The backend is facade-owned and demand-started, deliberately unlike the
window-scoped backends: the equalizer and the persistent microphone
loopback outlive the window, so they (and the backend serving them)
start on first window open, equalizer activation or loopback enable,
and stop only when the window is closed and neither persistent owner
needs them. A shell that never opens Audio Settings pays nothing. The
equalizer's DSP itself lives in the separate `vibranium-equalizer`
systemd user unit, which survives shell restarts; after a shell reload
the previous curve stays audible until the backend next starts and
re-adopts it. Equalizer state/preset file formats and paths are
unchanged from the command-based implementation, so no migration is
needed; `libpipewire` is listed explicitly in `install/vb-base.pkgs`
(migration `1797500000` provisions it on existing installs). A missing
backend binary degrades honestly: NativeBackend surfaces its build
hint, mixer rows keep shared-shell levels, and routing/profile/graph
writes refuse with stated reasons.

Known limitations: daemon-disconnect recovery inside one backend
process relies on the PipeWire connection dying with the daemon — after
a daemon restart the frontend re-requests a snapshot on reopen rather
than the backend reconnecting with backoff. The JS graph preview
pairing is name-suffix-only and conservative; `pairing.cpp` (channel
metadata) is authoritative at execution. Zero external audio commands
in the audio QML trees is enforced by the `audio-settings-native`
suite.
