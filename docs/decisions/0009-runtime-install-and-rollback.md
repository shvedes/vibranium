# 0009 — Runtime layout, installation and automatic rollback

**Status:** Accepted (Phase 1, 2026-12-30)

## Context

`src/commands/vb-native` stages sealed generations under
`$VIBRANIUM_NATIVE_ROOT` with `current`/`previous`, trial confirmation, a
three-failure rollback and `shell-exit`; start-up promotes the generation on
first paint. The trial design is accepted and must be preserved (the option
that drops trial/rollback was explicitly ruled out). Packaged installation
replaces `/usr` in place, must install the app QML modules and themes, and
must not rely on a checkout or on `VIBRANIUM` pointing at one. Existing app
QML discovery searches `<exe>/../qml` and bundle paths only; the daemon reads
assets through `vb::paths`.

## Decision

1. **Packaged runtime uses static `/usr` roots.** Install commands and helpers
   under `/usr/bin`, native libraries and QML modules under
   `/usr/lib/vibranium` (QML under `/usr/lib/vibranium/qml/<Module>`), shared
   data/themes/templates under `/usr/share/vibranium`, and user state under
   the XDG roots via `vb::paths`. `Vibranium.Host` stays a shell-only import
   root at `/usr/lib/vibranium/qml-host/Vibranium/Host`, with the generated
   `qmldir` (rewritten classname) rather than the source short-classname file.
   App QML discovery in `bundleQmlDir()` is extended to the packaged roots in
   the packaging milestone; static linking of the Host plugin stays per
   executable where already used.
2. **Keep the three-root resolver as the only path API.** `vb::paths` exposes
   `binRoot()`, `libRoot()`, `shareRoot()` and their explicit-root variants
   (implemented in M6); QML uses `shell/common/Paths.qml` (shell, including
   `QS_CONFIG_PATH` generation fallback) and `VbPaths` (apps). No new code
   reads a checkout at runtime; the one deliberate exception is the shell's
   no-`VIBRANIUM` development fallback, which derives
   `$XDG_DATA_HOME/vibranium` (default `$HOME/.local/share/vibranium`) for
   state and the checkout catalog when no generation catalog exists. The
   shell catalog resolves from the generation/share root when that catalog
   exists, then the checkout fallback; apps resolve
   `VbPaths.asset("shell/common/settings")`.
3. **Automatic three-failure rollback is a package requirement.** Use the
   accepted kept-copy design, to be proven in the packaging milestone:
   - an ALPM `PreTransaction` snapshot copies the last confirmed runtime to
     `/var/lib/vibranium/previous`, covering all Vibranium packages, daemon,
     apps, QML modules/Host plugin, themes, units, desktop and D-Bus
     activation files;
   - a stable session launcher outside the new shell selects `/usr` or the
     snapshot and tracks per-user trial state; hangs and missing first paint
     count as failures, intentional logout/restart does not;
   - the first successful paint promotes the snapshot; successive updates
     never overwrite the last confirmed copy with an unconfirmed one;
   - the snapshot is staged crash-safely (aborted/failed transaction or full
     disk leaves the confirmed copy and pacman DB consistent); if the
     `previous` copy also fails after an ABI change, stop switching, keep the
     user data/settings and expose recovery;
   - `vb-native` generations remain the checkout/developer mechanism until
     switch-over; package mode does not use them.
4. **QML cache and compatibility.** The QML cache lives per user under the
   cache root, keyed by the package version/content digest and invalidated on
   upgrade. Packages declare supported Qt, Quickshell and Hyprland ranges;
   `Update Vibranium` refuses an incompatible system without changing it.
   Theme format versioning is declared by the themes package.
5. **Busy checks and pending writes.** Busy checks cover every Vibranium app
   plus the daemon, not only File Manager/Text Editor/File Picker/Media
   Player; `_pending_write` recovery stays authoritative during replacement.
6. **`vb-lib-*` resolution contract.** `source vb-lib-*` is a PATH-resolved
   contract: packages install the libraries in `/usr/bin` (generation mode
   keeps its scripts directory on `PATH`), and `vb-native`'s `BASH_SOURCE`
   fallback remains for direct invocation. The move of `bin/` to
   `src/commands` preserves that PATH contract and keeps `vb-native`'s
   `BASH_SOURCE` fallback resolving from the new home; no partial move is
   allowed.

## Consequences

- Packaging work has fixed install roots, a resolver contract and a concrete
  rollback design to validate; the existing generation flow remains usable
  for development until switch-over.
- Whole-runtime snapshots, trial state and compatibility checks are explicit
  acceptance tests for the packaging milestones rather than re-decided there.
