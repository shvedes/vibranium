# Developer workflow (`vb-dev`)

Developers keep released packages installed and layer work on top from a
checkout anywhere. `vb-dev` is a thin wrapper over `tools/ci/run`, so a local
failure reproduces the CI runner path. It is the only supported way to run
named branches or stashed local edits against a package-mode install.

## Channel boundary

`release` and `upstream` are the only package channels. `vb-update`,
`vb-update-packages`, `vb-update-fetch` and `vb-dev-switch-channel` share the
policy in `src/commands/vb-lib-channel`:

* in package mode, `vb-dev-switch-channel release|upstream` writes
  `$VIBRANIUM_STATE/package-channel`; `vb-update` builds and installs it;
* a named branch (`vb-dev-switch-channel <branch>`) is refused in package
  mode, with guidance to `vb-dev overlay on` or `vb-dev install`;
* stashed or uncommitted local edits are developer state, never a channel, and
  are refused by channel switching in either mode;
* `vb-update` / `vb-update-packages` refuse a branch argument or a branch
  saved in `package-channel` before building or calling sudo. A developer
  local build (`vb-dev install`) uses the same PKGBUILDs without saving a
  package channel.

Package-mode `vb-pkg-install` and `vb-pkg-update` are fenced because they use
`pacman -Sy` / targeted installs. Use `vb-update` for Update Vibranium and
`vb-update-system` (full `pacman -Syu`) for Update system.

## Modes

### `vb-dev run <app>`

Runs a build-folder app binary with private `HOME`, `XDG_CONFIG_HOME`,
`XDG_STATE_HOME`, `XDG_CACHE_HOME` and `XDG_RUNTIME_DIR` under
`$VIBRANIUM_STATE/dev-overlay/run/<app>`. Test settings are copied from the
checkout's `data/skel/config` plus the current `settings.json`/`theme.name`
into that private state; the live desktop settings, session bus and
generation/package roots are not used. `--print-env` prints the exact
environment for inspection; `-- COMMAND` executes a command in that
environment instead of the app binary. `VIBRANIUM`, `QS_CONFIG_PATH` and
`QML_IMPORT_PATH` point at the checkout.

### `vb-dev session`

Starts a nested Hyprland/shell with a private D-Bus session bus
(`dbus-run-session`), private home and private runtime directory under
`$VIBRANIUM_STATE/dev-overlay/session`. It never attaches to the resident
shell or bus. `--print-env` prints the private environment; `-- COMMAND`
runs a command inside the nested session. Nested compositor behavior requires
a real graphical session and cannot be verified headlessly; the command and
environment contract is covered by the contract suite.

### `vb-dev overlay on <component>` / `overlay off`

Writes reversible systemd user drop-ins under
`$XDG_CONFIG_HOME/systemd/user/<unit>.d/10-vibranium-dev-overlay.conf` that
reset `ExecStart=` to the developer binary and point `VIBRANIUM`,
`QS_CONFIG_PATH`, `QML_IMPORT_PATH` and `VIBRANIUM_STATE` at the checkout.
`<component>` accepts `shell`, `daemon`, `clipboard`, `audio`, `equalizer`,
`update`, the app short names (for example `text-editor`, `file-manager`), or
`unit:<name>.service`.

* **Settings copy by default:** `settings.json`, `theme.name`,
  `package-channel` and `~/.config/vibranium` are copied to
  `$VIBRANIUM_STATE/dev-overlay/settings`, and the drop-ins point
  `VIBRANIUM_STATE` there so the live settings store is untouched.
* **`--live-data`:** uses the live settings store instead, but refuses when
  the checkout contains any migration basename not yet applied in
  `$VIBRANIUM_STATE/migrations/`. Such unreleased migrations could alter live
  data; migrate them in a disposable copy or omit `--live-data`.
* **Durable 3-strike removal:** `vb-dev overlay strike <component>` records
  failed starts in `$VIBRANIUM_STATE/dev-overlay/strikes.json` (surviving
  reboots). On the third strike for an active component, its managed drop-ins
  are removed, a recovery note is written, and the package runtime is left
  intact. Systemd's `StartLimitBurst=3` mirrors this for start failures.
* **`overlay off`** removes only drop-ins carrying the
  `# Managed by vb-dev overlay` marker and resets overlay state; it is
  idempotent and never deletes user-owned drop-ins. While an overlay is
  active, `vb-update` and `vb-update-packages` refuse to run so a package
  update cannot silently overwrite the overlay.
* `overlay status` reports active state and durable strike counts.

### `vb-dev test [ARGS...]`

Delegates to `tests/shell/run-all.sh` with the same arguments used in CI.
`vb-dev test --affected [BASE..HEAD]` computes affected catalog targets from
manifests and `uses` reverse dependencies via `tools/test-runner/affected.py`
and passes them as `--only`.

### `vb-dev install [--checkout DIR]`

Builds and installs the same six PKGBUILDs as a release update through
`vb-update-packages` with `VB_PACKAGE_SOURCE=<checkout>` and
`VB_DEV_LOCAL_BUILD=1` (compatibility preflight and one Vibranium-only
`sudo pacman -U` transaction). It still needs sudo for `pacman -U` and does
not write `package-channel`.

## Caveats

* **Drop-in coverage:** drop-ins only redirect systemd-activated services.
  `org.vibranium.FileManager1` carries `SystemdService=` and is covered;
  direct-`Exec=` D-Bus services and compositor-exec'd Quickshell are not —
  use `vb-dev session` for those paths.
* **QML cache / ABI:** dev-built QML loaded against system Qt/Quickshell
  plugins shares the QML cache and ABI risk described in
  [Updates & channels](updates.md). `run` and `session` use a dev cache key;
  clear `$XDG_CACHE_HOME/vibranium/qml` after Qt or Quickshell upgrades.
* **Headless boundary:** the contract suite verifies commands, environment
  isolation, settings-copy/migration guards, drop-in contents and durable
  strike removal. Actual nested compositor rendering, systemd activation and
  live sudo package installation require a graphical session and are not
  claimed by headless tests.
