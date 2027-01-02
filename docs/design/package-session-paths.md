# Package-compatible user-session paths (M10)

This record documents the package-mode layout staged by
`tools/package/stage.py` and installed by package files + `src/commands/vb-setup`,
following decisions `0009` and `0010`. Clean installs and package mode use
static `/usr` roots and do not read a Git checkout or `$HOME/.local/share/vibranium`;
checkout/generation mode remains available to developers.

## Staged layout

| Package path | Owner/content |
| --- | --- |
| `/usr/bin/vb-*` | Commands/helpers from `bin/` (plus built app binaries and services) |
| `/usr/lib/vibranium/qml/<Module>` | App, file-picker portal and `Vibranium.Common` QML modules |
| `/usr/lib/vibranium/qml-host/Vibranium/Host` | `Vibranium.Host` plugin (staged with `vibranium-core`) |
| `/usr/libexec/vibranium/` | Root-side helpers `vb-sys`, `vibranium-refresh-databases` and the snapshot script `vb-pkg-snapshot` |
| `/usr/share/vibranium/` | Defaults, config templates, shell QML, applications/hidden shadows, version and per-package `qml-cache-key*` files; themes and `THEME_FORMAT` (`theme_format=1`) come from the external `vibranium-themes` package |
| `/usr/share/vibranium/default/uwsm/env` | Pristine package uwsm environment template |
| `/usr/lib/systemd/user/` | Package-mode user units |
| `/usr/lib/systemd/user-preset/00-vibranium.preset` | Default user-unit enablement |
| `/usr/share/applications/` | Packaged `org.vibranium.*` desktop entries |
| `/usr/share/dbus-1/services/` | Expanded D-Bus activation services |
| `/usr/share/xdg-desktop-portal/portals/` | Vibranium portal declaration |
| `/usr/share/libalpm/hooks/vibranium-desktop.hook` | Path-triggered database refresh hook |

`src/commands/vb-setup` is the only user-home writer: it installs missing dotfiles,
`~/.config/uwsm/env`, user desktop shadows overrides, MIME XML and first-run
MIME defaults; it records managed files in
`$VIBRANIUM_STATE/setup/installed.tsv` and keeps pristine copies for update
detection. It saves the manifest on exit so a partial install stays tracked,
skips symlinked destinations instead of following them, keeps user-deleted
managed files and `.vbnew` offers deleted (no resurrection on later installs),
and preserves explicit user `[Default Applications]` entries in `mimeapps.list`
rather than `xdg-mime query` fallbacks. Updates never overwrite an existing
user file: changed templates produce `<file>.vbnew` from the stored pristine
copy, and `remove` deletes only unmodified managed files and leaves user
edits/data. Theme-rendered symlinks into `$VIBRANIUM_STATE/theme` are ignored.
It enables the preset user units (and keeps the pilot `at-spi-dbus-bus` mask)
when `systemctl --user` is available, and seeds migration markers on a fresh
install. Existing installs get the current first-run hooks marked done
instead of re-arming new-user actions. First-run hooks use per-hook
markers under `$VIBRANIUM_STATE/first-run.d` and split pre-login from
in-session actions; the legacy `first-run` marker is retired only after every
hook reports success, and a failing hook no longer skips autostart or the
normal startup hooks.

The package `vibranium-shell.service` runs the stable
`/usr/bin/vb-session-launch` with `QS_CONFIG_PATH=/usr/share/vibranium/shell`
and `QML_IMPORT_PATH=/usr/lib/vibranium/qml:/usr/lib/vibranium/qml-host`, with
no generation drop-in or `ExecStopPost`. The dispatcher selects `/usr` or the
kept copy under `/var/lib/vibranium/previous`, sets the per-user QML cache
path keyed by the package content key, and routes systemd units, desktop
entries and D-Bus activation files through `vb-session-launch --exec NAME`.
The daemon, clipboard, coordinator, update, equalizer and app units all use
the dispatcher; third-party units (Alacritty, PipeWire) keep their own
binaries.

## Path resolver alignment

* `vb::paths::libRootForGeneration()` maps a package prefix whose basename is
  `usr` to `<root>/lib/vibranium`; generation roots keep `<root>/lib`.
* `vb::host::bundleQmlDir()` falls back to the executable-relative
  `<bin>/../lib/vibranium/qml` after the existing generation lookup, so an app
  installed under `/usr/bin` (or a staged package prefix) finds its QML module
  without a checkout or `QML_IMPORT_PATH`.
* `shell/common/Paths.qml` exposes `binRoot` from `VIBRANIUM_PATH`
  (`/usr/bin` in package mode; checkout `$VIBRANIUM/bin` otherwise) and treats
  `QS_CONFIG_PATH=<share>/shell` with `VIBRANIUM=<share>` as the package share
  root instead of appending `share/vibranium` a second time. Shell command
  launches use `Paths.binRoot`.
* `data/hypr/init.lua` reads `$VIBRANIUM` when present, falling back to the
  existing home layout; the package template sets `VIBRANIUM=/usr/share/vibranium`.
* `data/system/uwsm/env.package` exports `VIBRANIUM_PATH=/usr/bin`,
  `VIBRANIUM=/usr/share/vibranium`, system-first `XDG_DATA_DIRS`, and does not
  add generation/native paths.

## Verification

`shell/boot/tests/contract/package-paths-test.sh` stages a disposable
`<prefix>/usr` tree with a prepared Text Editor artifact and runs 150 checks:
layout/ownership of units, presets, QML, desktop entries, D-Bus/portal files,
ALPM hook, package env and vb-setup; it launches the staged Text Editor with an
empty HOME and no `VIBRANIUM`, `QML_IMPORT_PATH` or checkout, checks
`DONE=open`/`backend_ready:true`, then exercises `vb-setup install`, idempotent
re-install, modified-file preservation, MIME defaults, unit enablement and
`remove`.

`src/lib/paths/tests/unit_main.cpp` covers the `/usr` root -> `/usr/lib/vibranium`
mapping; `src/lib/host` builds after the `bundleQmlDir()` change.

## Limitations / follow-ups

* Twelve PKGBUILDs exist under `packaging/`: `vibranium-core` (commands,
  shell, settings daemon, clipboard service, screenshot tool, shared QML,
  `Vibranium.Host` plugin and defaults), `vibranium-themes`, the `vibranium`
  meta package, and one `vibranium-<app>` per application.
  `tools/package/build.py` builds them from the same runner artifact cache;
  the package provider runs
  fresh/upgrade/remove/migrate/first-login/rollback scenarios in a disposable
  container. `depends` lists direct runtime libraries from each component's
  `PKG_DEPS`/`PKG_DEPS_OPTIONAL` and the produced ELF `DT_NEEDED`; static
  `src/lib/*` archives have no separate runtime package, while `lib/host`'s
  `Vibranium.Host` QML plugin ships with `vibranium-core` and the
  document-viewer engine plugin ships with `vibranium-document-viewer`.
  Essential desktop integration is packaged with its owner rather than as a
  standalone tool package: the native FileChooser portal and
  `vb-portal-choose` ship in `vibranium-file-manager` alongside the helper
  backend binary they execute, and the screenshot tool ships in
  `vibranium-core` for its screenshots service. `src/lib/layershell` has no
  component consumer or staging rule (standalone proof/unit-test target), so
  it is not packaged.
* The themes tree is large (~519 MB) and is packaged as its own
  `vibranium-themes` package pulled by the meta package and updated by
  `Update Vibranium`.
* Hidden desktop shadows are installed as explicit user overrides by
  `vb-setup`; the ALPM hooks refresh system desktop/MIME/icon databases and
  write the backup/confirmation sentinel, without touching user homes.
* `vb-setup` no longer needs root: package-mode system changes go through the
  fixed-subcommand `/usr/libexec/vibranium/vb-sys` invoked with sudo and a
  caller-derived target user. Checkout installs keep the restored
  `data/system/extras/` helpers for their own install path.
* Package-only installs keep the editor ALPM integration without the unsafe
  checkout `su-bridge`: `packaging/alpm/*.hook` ships under
  `/usr/share/libalpm/hooks/` and invokes the fixed-subcommand
  `/usr/libexec/vibranium/vb-libalpm-hook <action>` (allowlisted editor
  actions only; prefers the sudo/pkexec caller, then an active seat/graphical
  non-greeter session; reads the session's XDG/VIBRANIUM state paths and runs
  in a sanitized user environment), while `extras/vscode` is staged under
  `/usr/share/vibranium/extras/vscode` for `vb-libalpm-editor-theme`.
  Udev/ALPM/polkit files ship from `/usr/share` and `/usr/lib`, never `/etc`.
  The Spotify and Discord hooks and their patch commands are removed; only the
  editor theme hooks remain.
* Checkout-only installers (`data/system/install/`) and their remote setup
  helpers remain on the checkout path; package publication stays on hold per
  decision 0012 and no switch-over tooling exists.
* The migration runner is non-interactive with content-hash identity, lock,
  process-group timeout, quota-bounded atomic backups (per-theme wallpapers
  excluded; failed backups leave no temp archive), terminal retention and
  one sudo authentication only when a pending migration declares
  `# vb-needs-root: true`, file restore on failure (preserving excluded
  wallpapers), declared
  non-file side effects and Retry/Show-log notifications;
  `migrations/1800000001.sh` is the sacrificial real migration and only fills
  missing MIME defaults.
* The ALPM `PreTransaction` hook (`packaging/alpm/vibranium-rollback.hook`)
  invokes `vb-pkg-snapshot` to stage a crash-safe kept copy keyed by build
  identity (`usr/share/vibranium/build-id`, with the source commit in
  `build-commit`); `vb-pkg-confirm` records first-paint confirmation, and
  `vb-session-launch` performs the three-failure rollback and dispatches every
  Vibranium entrypoint without writing state for `--exec`/`--print-root`.
* `vb-update`/`vb-update-packages` implement the local `makepkg` +
  `sudo pacman -U` update flow with busy checks, compatibility preflight, a
  single Vibranium-only transaction, per-user QML cache invalidation and
  bounded update checks; `vb-pkg-install`/`vb-pkg-update` keep their features
  in package mode with full `-Syu --needed` transactions. `release`/`upstream`
  are the only package channels; branch and uncommitted developer state uses
  the `vb-dev` overlay or local build.
