# Package-compatible user-session paths (M10)

This record documents the package-mode layout staged by
`tools/package/stage.py` and installed by package files + `bin/vb-setup`,
following decisions `0009` and `0010`. Checkout/generation mode remains the
default developer path; package mode uses static `/usr` roots and does not read
a Git checkout or `$HOME/.local/share/vibranium`.

## Staged layout

| Package path | Owner/content |
| --- | --- |
| `/usr/bin/vb-*` | Commands/helpers from `bin/` (plus built app binaries and services) |
| `/usr/lib/vibranium/qml/<Module>` | App and `Vibranium.Common` QML modules |
| `/usr/lib/vibranium/qml-host/Vibranium/Host` | `Vibranium.Host` plugin (staged with the shell package) |
| `/usr/libexec/vibranium/` | Root-side ALPM helper `vibranium-refresh-databases` |
| `/usr/share/vibranium/` | Defaults, config templates, shell QML, applications/hidden shadows, themes (themes optional in smoke staging) |
| `/usr/share/vibranium/default/uwsm/env` | Pristine package uwsm environment template |
| `/usr/lib/systemd/user/` | Package-mode user units |
| `/usr/lib/systemd/user-preset/00-vibranium.preset` | Default user-unit enablement |
| `/usr/share/applications/` | Packaged `org.vibranium.*` desktop entries |
| `/usr/share/dbus-1/services/` | Expanded D-Bus activation services |
| `/usr/share/xdg-desktop-portal/portals/` | Vibranium portal declaration |
| `/usr/share/libalpm/hooks/vibranium-desktop.hook` | Path-triggered database refresh hook |

`bin/vb-setup` is the only user-home writer: it installs missing dotfiles,
`~/.config/uwsm/env`, user desktop shadows overrides, MIME XML and first-run
MIME defaults; it records managed files in
`$VIBRANIUM_STATE/setup/installed.tsv` and keeps pristine copies for update
detection. It saves the manifest on exit so a partial install stays tracked,
skips symlinked destinations instead of following them, keeps user-deleted
managed files and `.vbnew` offers deleted (no resurrection on later installs),
and preserves explicit user `[Default Applications]` entries in `mimeapps.list` rather than `xdg-mime query` fallbacks. Updates never overwrite an existing user
file: changed templates produce `<file>.vbnew`, and `remove` deletes only
unmodified managed files and leaves user edits/data. It enables the preset
user units (and keeps the pilot `at-spi-dbus-bus` mask) when `systemctl --user`
is available.

The package `vibranium-shell.service` carries
`QS_CONFIG_PATH=/usr/share/vibranium/shell` and
`QML_IMPORT_PATH=/usr/lib/vibranium/qml:/usr/lib/vibranium/qml-host`, with no
generation drop-in or `ExecStopPost`. App units execute
`/usr/bin/vb-app-* --dbus-activate`; the daemon/clipboard/coordinator/update
units execute the `/usr/bin` commands directly.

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
* `default/hypr/init.lua` reads `$VIBRANIUM` when present, falling back to the
  existing home layout; the package template sets `VIBRANIUM=/usr/share/vibranium`.
* `default/uwsm/env.package` exports `VIBRANIUM_PATH=/usr/bin`,
  `VIBRANIUM=/usr/share/vibranium`, system-first `XDG_DATA_DIRS`, and does not
  add generation/native paths.

## Verification

`shell/boot/tests/contract/package-paths-test.sh` stages a disposable
`<prefix>/usr` tree with a prepared Text Editor artifact and runs 76 checks:
layout/ownership of units, presets, QML, desktop entries, D-Bus/portal files,
ALPM hook, package env and vb-setup; it launches the staged Text Editor with an
empty HOME and no `VIBRANIUM`, `QML_IMPORT_PATH` or checkout, checks
`DONE=open`/`backend_ready:true`, then exercises `vb-setup install`, idempotent
re-install, modified-file preservation, MIME defaults, unit enablement and
`remove`.

`src/lib/paths/tests/unit_main.cpp` covers the `/usr` root -> `/usr/lib/vibranium`
mapping; `src/lib/host` builds after the `bundleQmlDir()` change.

## Limitations / follow-ups

* Actual PKGBUILDs, file manifests, package install/remove and provider proof
  remain M11; this milestone supplies the staged layout and package-path
  contracts.
* The themes tree is large (~519 MB); staging defaults to excluding it and
  package split/compression ownership stays with the packaging milestones.
* Hidden desktop shadows are installed as explicit user overrides by
  `vb-setup`; the ALPM hook refreshes system desktop/MIME/icon databases and
  leaves a `/run/vibranium/system-updated` sentinel for a future user service,
  without touching user homes.
* First-run hook marker hardening, migration runner, privilege helper and
  rollback implementation remain M12.
* Package-mode checkout updates are deferred: `vb-update`/`vb-update-fetch`
  still assume the checkout layout, so the package preset does not enable
  `vibranium-update.timer` until the package update path lands.
