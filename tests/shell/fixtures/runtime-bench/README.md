# Runtime launch benchmark harness

`bench.sh` measures the launch and warm-forward costs of the standalone apps
with the runtime trace edges. It is registered as `bench/runtime-launch` in
the `all` profile only.

## Invocation

```sh
bash tests/shell/fixtures/runtime-bench/bench.sh <id> \
  --variant A|B --pairs N [--lane off|nest] [--app <app-id>] \
  [--media png|short|long] [--trigger argv|dbus] [--cycles 1,5,20] \
  [--out <file-or-dir>]

bash tests/shell/fixtures/runtime-bench/bench.sh report \
  --a A.jsonl --b B.jsonl [--metric wall_ms]
```

Each sample is printed as one JSON line on stdout and appended to the output
file. `--out` overrides `VB_BENCH_OUT`. The default output is
`${XDG_STATE_HOME:-$HOME/.local/state}/vibranium/bench/`; a path ending in
`.jsonl` is a file, otherwise it is a directory holding
`<id>-<variant>.jsonl`.

### Benchmark IDs

| ID | Workload | Sample metrics |
| --- | --- | --- |
| `B-load` | `--probe` × N | `wall_ms`, `maxrss_kib`, `exit_code` |
| `B-fwd` | Warm `--toggle` forwarder into a hidden owner | `wall_ms`, `maxrss_kib`, owner `status_before`/`status_after` |
| `B-cold` | Cold argv launch (or `--trigger dbus`) | trace edges, `ready(gen)`, PSS/private dirty/threads/children at ready + 650 ms |
| `B-open` | Cold launch with one content argument (`--app` media-player/text-editor/file-manager) | `edge_ms` to `image-ready`/`video-first-frame`/`document-painted`/`listing-first-page`, PSS at edge + 650 ms |
| `B-hover` | Media Player timeline preview (`--media short|long`) through first hover, distant jump, scrub during playback, and replacement during an in-flight request | `first_requested_ms`, `first_visible_ms`, `first_exact_ms`, `requested_to_visible_ms`, `requested_to_exact_ms`, trace edge counts |
| `B-hide` | `--dbus-activate` owner, N show/hide Toggle cycles (`--cycles`, default `1,5,20`), then 2.5 s idle | status, PSS at idle |
| `B-close` | Visible owner then `GracefulClose` | `reply_ms`, `exit_after_reply_ms`, remaining processes |
| `B-play` | YT Music fixture playback 30 s after the window hides (`--app yt-music`) | `pss_kib`, `private_dirty_kib`, `threads`, `decoder_count`, playback status at the sample |

Variants select the app binary: `A` uses the normal artifact; `B` uses
`VB_BENCH_BIN_B` when set (`VB_BENCH_BIN_A` overrides `A`). Without overrides
both variants measure the same prepared binary, so a run still yields paired
samples for the report tool.

### Lanes

- `off` (default): `QT_QPA_PLATFORM=offscreen`; compositor `none`, renderer
  `offscreen`. Suitable for offscreen checks.
- `nest`: starts one private `Hyprland` on a short private `XDG_RUNTIME_DIR`
  inside the private HOME, with `WAYLAND_DEBUG=client` on each launch. It tries
  `AQ_BACKEND=headless` first. If that backend cannot open a seat or fullscreen
  surface, it starts its own nested Hyprland on the ambient Wayland socket or
  `/run/user/<uid>/wayland-*` instead; the compositor process is owned and
  stopped by this invocation only. The sample records `first_buffer_ms`
  (attach + commit observed) and `wl_first_buffer`, the JSON proof from
  `wl-first-buffer.py` (both `wl_surface@n` and `wl_surface#n` debug syntax are
  accepted).

### Metadata and isolation

Every sample carries `schema`, `id`, `variant`, `lane`, `app`, `binary`,
`git_tree`, `git_dirty`, `build_id`, `compositor`, `renderer`, `screen_size`
and `page_cache` (`dropped` only when running as root with cache dropping
allowed; `VB_BENCH_NO_DROP_CACHES=1` disables it). `git_tree` is the tree hash
of `HEAD`; `build_id` is the ELF build ID of the measured binary (or its
SHA-256 when no build ID exists).

The harness creates a private temporary `HOME` and private `XDG_*` roots,
starts its own `dbus-daemon`, and gives every sample its own state, config,
cache, data and runtime directories under that home. All scratch files, logs,
media fixtures and sockets live inside that private home; the only write
outside it is the requested output file/directory. The private home is removed
on exit unless `VB_BENCH_KEEP_HOME=1` is set.

Media fixtures are generated lazily with `ffmpeg` into the private home cache
(`$HOME/.cache/vibranium/runtime-bench/media/`) and are never committed under
`media/`. The `media/` directory in this fixture is only a placeholder for
callers that keep a local fixture directory; the harness itself does not write
to the repository.

### Paired report

`report` pairs samples by `(id, pair)` and prints JSON with the metric medians
for A and B, plus the median, minimum and maximum of paired differences
(`B - A`). P95 of the paired differences is reported only when at least 20
pairs are present; otherwise it is `null`.

## Trace edges

`VB_TRACE=1` makes `vb::host::trace(edge)` write `VBTRACE <edge> <ns>` to
stderr using `CLOCK_MONOTONIC`. It is off by default and costs one branch when
disabled. App `main.cpp` emits `entry`, `engine-created`, `name-owned` (after
successful bus name claim), `root-loaded` and `ready(<gen>)`. QML content edges
are `image-ready` and `video-first-frame` (Media Player), `preview-requested`,
`preview-visible` and `preview-exact` (Media Player timeline previews),
`document-painted` (Text Editor) and `listing-first-page` (File Manager).
