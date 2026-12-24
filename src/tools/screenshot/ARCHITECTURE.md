# vb-core-screenshot

One-shot screenshot capture tool. It is not a
resident service: every invocation captures, delivers, and exits.
Desktop ID `org.vibranium.Screenshot` (`NoDisplay=true`, template in
`share/`).

The capture engines use direct wlr-screencopy and portal fallback.

## CLI

The interface is flag-first GNU style, parsed by the shared `vb::cli`
library (`src/lib/cli`): short and long flags, unambiguous long-prefix
abbreviations, `--help` in the house layout, and usage errors on stderr
as `<name>: <detail>` plus `Try 'vb-core-screenshot --help' for more
information.`, exiting 2. There are no verb words; `output`, `region`, `window` and `all` are
operands, and a bare verb word is rejected as an unexpected operand.

```text
vb-core-screenshot [--output NAME] [--region[=WxH+X+Y]]
              [--window[=active|pick]] [--all] [--from-stdin]
              [-c|--clipboard] [-a|--annotate] [--save|--no-save]
              [--delay N] [--portal] [--timeout SEC] [--json] [--probe]
```

| Flag | Meaning |
| --- | --- |
| (none, or delivery flags only) | Interactive region selection: the shell freeze pick over a directly captured full frame, with the portal interactive UI as the shell-absent fallback (see Selection). A bare invocation is the useful default, not a usage error. |
| `--output NAME` | Capture the named output in full (output mode). The name is required; there is no unattended "first output" flag, so `--all` is the unattended whole-screen route (identical on a single-output host). |
| `--region[=WxH+X+Y]` | With a value, capture that fixed rectangle (of `--output NAME` when given, else the first output). Bare `--region` is the interactive selection. The value attaches only with `=`: `--region 200x150+40+30` is a bare `--region` plus an unexpected operand. |
| `--window[=active\|pick]` | Window capture. Bare `--window` and `--window=active` are the portal active-window target (portal version 3+ with the matching target bit required, else exit 2). `--window=pick` asks the shell window selector first and cuts the chosen window's rectangle out of its output, reported `degraded:"window-as-region"`; a shell-absent outcome falls back to the portal pick target and its v3 gate (see Selection). `--portal` forces the portal path for both. |
| `--all` | Capture every advertised output via direct screencopy. The portal cannot enumerate outputs, so `--all` never falls back to it (`--all --portal` is exit 2). |
| `--from-stdin` | Delivery-only input: read one line with a PNG data URL (or base64 PNG) from stdin and deliver that image instead of capturing. Used by the shell picker handoff, which already captured and cropped the final image. It cannot be combined with a capture target, `--portal` or `--delay`. |

Conflicting capture flags are usage errors (exit 2): `--window` with
`--region`, `--output`, or `--all`; `--all` with `--region` or
`--output`; `--from-stdin` with any capture target, `--portal` or
`--delay`.

Delivery flags are orthogonal: `--save` writes the default path,
`--no-save` suppresses the file and requires `--clipboard`, and with
neither save flag the default applies (save, unless `--clipboard` alone
was given, which writes no file). `--delay N` waits before capturing.
`--timeout SEC` (default 120) bounds capture, selection and portal waits;
it does not bound annotation handoff in the Media Player.

The tool is human-first: by default success prints saved PNG paths and
the clipboard notice (`clipboard-offer: ok`) to stdout. With `--json`,
success instead prints a single JSON object to stdout and no human
lines:

```json
{"outcome":"success","verb":"output","paths":["/path.png"],
 "clipboard":true,"clipboard_holder_pid":null,"annotated":false}
```

`paths` lists every saved PNG in delivery order (empty when nothing was
saved), `clipboard` says whether clipboard delivery happened, and
`clipboard_holder_pid` is always `null` (kept for the old output shape;
clipboard handover now always goes through Clipboard1.OfferAndSelect).
`annotated` says whether `--annotate` ran an annotation whose edit was kept.
A degraded capture adds `"degraded":"window-as-region"` (a shell window
pick delivered as its rectangle cut from the output); the field is
absent otherwise, and human mode prints a `degraded: window-as-region`
line after the saved paths.
The `verb` field keeps the pre-flag vocabulary (`output`, `region`,
`window`, `all`); the interactive selection (bare or bare `--region`)
reports `region`, and `--from-stdin` reports `image`. Errors are
unchanged in both modes (one stderr line, same exit codes), except
usage errors below.

Exit codes: 0 success; 1 user cancelled; 2 usage error (GNU shape on
stderr, see above) or unsupported capability; 3 capture failure;
4 encode, save, clipboard, or annotation handoff failure. Runtime
failures print exactly one `error: <class>: <detail>` line to stderr.
Exit 2 is deliberately doubled: the GNU usage convention and the
unsupported-capability code share it, distinguished by the stderr shape
(usage lines name the program and carry the Try trailer).

Shell-pick outcomes map onto the same codes: a cancelled pick is 1, a
shell pick that fails (usage/invalid-argument error, an unparsable
reply, an out-of-frame rectangle, or the `--timeout` bound) is a
capture failure, exit 3 with class `pick`, and a shell-unavailable pick
(missing socket, failed connect, or a shell-side `unavailable` reply)
is never an exit by itself — it falls back to the portal paths below,
whose own 1/2/3 outcomes then stand.

Invalid CLI usage used to exit 3, and a bare invocation printed usage
to stderr and exited 2. Usage
errors now exit 2 in GNU shape, and a bare invocation runs the
interactive selection instead of printing usage.

`--help`/`-h` prints the usage text to stdout and exits 0;
`--version`/`-V` prints `vb-core-screenshot 1` (the component protocol,
passed by the Makefile) and exits 0. The vb-native validation probe is
explicit instead: `--probe` (standalone, the only argument) prints
`{"event": "ready", "protocol": 1}` to stdout and exits 0 without
capturing (COMPONENT_PROTOCOL 1, COMPONENT_PROBE 1,
COMPONENT_PROBE_ARGV `--probe`, so vb-native generation validation runs
the binary with `--probe`; server components keep the bare convention).

## Capture backends

1. Direct `zwlr_screencopy_manager_v1` over wl_shm (ARGB8888/XRGB8888
   only, cursor excluded). Region requests validate logical bounds
   against `wl_output` geometry (mode, scale, and the swapped axes of
   90/270-degree transforms) before the protocol request and fail with
   exit 3 when outside; the returned image has the output transform and
   the Y-invert flag applied. A direct failure other than "protocol not
   advertised" is exit 3; absence falls back to the portal.
2. Portal `org.freedesktop.portal.Screenshot` when forced with
   `--portal`, or as fallback when direct capture is unavailable. The
   portal API cannot select an output (`--output` is ignored there) and
   cannot crop, so a fixed `--region` is cropped locally from the
   portal image.
3. Shell selection over the shell socket (`ShellClient` in
   `src/lib/cli`): interactive region seeds the shell selector with a
   directly captured full frame (`--freeze`), and `--window=pick` uses
   the shell window selector. One `v1:` `call` request for
   `["tools","picker","pick", words...]` returns the pushed settled
   record — region `{x,y,w,h}`, window `{x,y,w,h,address}`, output
   `{name}`; an `unavailable` reply or failed connect is the
   shell-absent fallback signal. `--window=active` and `--portal` never
   use the shell pick.
4. Portal `org.freedesktop.portal.Screenshot` window targets remain
   the `--window=active` route and the shell-absent fallback for
   `--window=pick`: portal v3 with the matching target bit, else
   exit 2.

The wlr-screencopy client code is generated at build time from the
pinned XML in `protocols/` (system wlr XML is not shipped);
xdg-shell code is generated from the system wayland-protocols XML for
`WaylandClient`'s `xdg_wm_base` binding.

## Selection (shell freeze/window pick)

Interactive selection goes through the shell socket via
`src/shell_pick.{h,cpp}` (`ShellClient`). The client resolves
`$VIBRANIUM_RUNTIME/shell.sock`, else
`$XDG_RUNTIME_DIR/vibranium/shell.sock`, sends a `v1:` `call` request
for `["tools","picker","pick", words...]` and waits for the pushed
final `v1:` envelope. A settled record is region `{x,y,w,h}`, window
`{x,y,w,h,address}` or output `{name}`. `ok:false` maps `cancelled` to
cancelled, `unavailable` to unavailable, `usage`/`unknown-target`/
`unknown-command`/`invalid-argument` to error, and other shell-side
failures (busy, timeout, internal) to cancelled; a missing socket or
failed connect is the same unavailable signal. On the `--timeout`
bound the connection is closed, which cancels the pending picker visit
in the shell.

Region (bare `--region` / bare invocation, `--output` allowed): the
target output (named, else first) is captured in full directly, written
as the flow's `full-<output>.png`, and seeded with `--freeze=<abs path>`
(no `logical` word), `--mode=region`, and `--outputs=<json>` built from
live `WaylandClient::outputs()` with the target first — the shell
resolves its screen by the first entry whose `name` matches one of its
screens, so list order is the screen choice. The reply rectangle is
PNG-pixel coordinates in that frozen frame; it is cropped from the same
in-memory frame (never re-captured) to the flow's `crop.png` and
delivered. Shell-absent falls back to the portal interactive mode
exactly as before; direct capture being unavailable (no screencopy /
no shm / no output, or an unsupported direct outcome) does the same.
Cancel is exit 1 with no delivery; the flow directory is removed by
the terminal cleanup on every path.

Window (`--window=pick`): no freeze. `--outputs=<json>` again carries
live outputs, first output first, and the shell resolves its screen the
same way. The reply `{x,y,w,h,address}` is output-local logical
coordinates with no output name, so the owning output is identified by
fit against `WaylandClient::outputs()` logical sizes (mode/scale/
transform, as in direct region validation): the first-listed output
wins when the rect fits it (or its size is unknown), else the first
output containing the rect. The rect is then captured from that output
with the direct region request and reported degraded
(`window-as-region`, see `--json` above); a shell success bypasses the
portal v3 gate. Shell-absent — and any pre-check failure that makes the
degraded capture impossible (no Wayland, no screencopy/shm/output) —
keeps the existing portal window path and gate unchanged. A
layer-shell selection overlay is deliberately not part of this component.

The shell's `screenshots.picker` shortcut visit is different: the shell
captures one frozen frame, cuts the chosen region, window or full frame
from that same frame in-process, and launches `vb-core-screenshot
--from-stdin` with the final PNG data URL on stdin. That path only
saves, annotates, copies and reports; it never recaptures the desktop.

## Temp files

Flow directory `$XDG_RUNTIME_DIR/vibranium/screenshot/<flowid>/` (0700),
where `<flowid>` is `<pid>-<random>`. It holds the private annotation
PNG and a `pid` file recording the owner pid and its process start time
(`/proc/<pid>/stat` field 22). Every startup
sweeps flow directories whose recorded owner is dead or whose start
time no longer matches. The directory is removed at the flow's terminal
state (success, cancel, and error alike). The freeze flow's
`full-<output>.png` seed frame and the picked `crop.png` live here for
the flow's life; the window pick writes only `crop.png`. `--from-stdin`
writes no capture or crop temp file, only the annotation temp PNG when
`--annotate` is used.

## Delivery

Save: `$XDG_PICTURES_DIR/Screenshots/screenshot-<epoch-ms>.png` (the
ShotLib stem), never overwriting an existing file (`PATH.1`, `PATH.2`,
...). For `--all` each output is saved in registry order; the
clipboard receives the first output's image.

Clipboard delivery calls `org.vibranium.Clipboard1.OfferAndSelect`
(`src/clipboard_offer.cpp`): when the service owns its bus name, the
tool creates a pipe, passes the read end in the D-Bus call and writes
the PNG bytes from a writer thread until EOF, then waits for the reply
(exit 4 with class `clipboard` on absence, call error, or a declined /
oversize offer). The service stores the capture, makes it the current
selection, and replies with its row id; the tool exits after the reply.
No holder process is started and no clipboard-handoff temp file is
written.

## Annotation contract

`--annotate` is a D-Bus client of the standalone Media Player's
`org.vibranium.Annotation1`: write the
capture to a private temp PNG, `Begin(requestId, sourcePath,
savePath)` (the edited PNG lands at a staging sibling), wait for
the one `Finished` (a lost bus owner settles as failed; stale ids
are ignored). `saved` delivers the edited bytes; `cancelled` cancels
the flow (exit 1, nothing delivered); an unavailable Begin
(accepted=false, no owner, no bus) reports `unavailable` and delivers
the capture unannotated. The integration point is the annotate branch
of `deliverImages` in `src/main.cpp` (`runAnnotate` in
`src/annotate.cpp`).

## Environment

- `XDG_RUNTIME_DIR` — flow directory base; default shell socket root
  (`$XDG_RUNTIME_DIR/vibranium/shell.sock`).
- `VIBRANIUM_RUNTIME` — shell socket root when set
  (`$VIBRANIUM_RUNTIME/shell.sock`).
- `XDG_PICTURES_DIR` — default save base (fallback: standard Pictures).

## Pending

- Annotation1 D-Bus client (media player standalone).
- Native window capture beyond the degraded rect: the design's
  runtime-checked `hyprland_toplevel_export_v1` /
  `ext-image-copy-capture-v1` route is not implemented; `--window=pick`
  delivers the shell-chosen rectangle cut from its output
  (`degraded:"window-as-region"`), and `--window=active` stays on the
  portal v3 target (exit 2 on older portals).
- Gamescope capture lane: gamescope advertises no
  `zwlr_screencopy_manager_v1`, and the host portal captures the host
  desktop, not the gamescope output. Needs
  `ext-image-copy-capture` support or a gamescope-scoped portal.
- Desktop notifications (`Notify` with
  Annotate/Open actions) are not sent by this skeleton; the shell proxy
  owns presentation later.
- `all` with more than one output: a failed output aborts the flow
  before delivery; per-output partial success is not attempted.
- Direct capture coverage gaps: fractional scale,
  dmabuf buffers, cursor inclusion, and multi-output geometry beyond
  the bounds/transform code paths.
