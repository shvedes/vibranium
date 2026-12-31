# Updates & channels

Vibranium supports two installation modes:

* **package mode** — Vibranium is installed as pacman packages
  (`vibranium-core`, `vibranium-daemon`, `vibranium-shell`,
  `vibranium-apps`, `vibranium-themes`, and the `vibranium` meta package).
  Pacman owns `/usr`; `vb-setup` owns user-home files.
* **checkout mode** — the developer/legacy install in
  `~/.local/share/vibranium`, updated from its Git checkout.

  Checkouts created before the folder-home relocation (`bin/`, `qml/Vibranium/Common`,
  top-level `default/`/`config/`) are not migrated in place: they must be
  reinstalled with the checkout installer (see
  [Reinstalling](../user/installation.md#reinstalling-from-a-pre-relocation-checkout)).
  `vb-update` refuses that layout with a reinstall message.

`Update Vibranium` and `Update system` remain separate actions. `Update
Vibranium` only changes Vibranium; **Update system** is the full `pacman -Syu`
(or AUR combined) upgrade.

## Package mode: Update Vibranium

Package publication is on hold, so `Update Vibranium` builds the packages
locally from the selected source and installs only Vibranium packages:

1. Check the installed Qt, Quickshell and Hyprland versions against
   `packaging/compatibility.toml`. If the system is too old, nothing changes;
   run **Update system** first.
2. Fetch the selected source channel (`release`, `upstream`, or a named
   branch) into the user cache and build the six packages as the user with
   `makepkg` (`tools/package/build.py`).
3. Verify that the transaction contains only `vibranium*` packages. A
   dependency-driven replacement of another package is refused before sudo.
4. Ask for sudo **once**, then run a single `sudo pacman -U` over the
   Vibranium packages. No repository refresh and no partial `-Sy` upgrade is
   performed.
5. Run pending migrations, reload the user systemd manager and D-Bus
   activation configuration, invalidate the old per-user QML cache, and
   remove `$VIBRANIUM_STATE/update.available`.

`vb-update` delegates here automatically when package mode is active. The
existing `vb-pkg-install` and `vb-pkg-update` commands remain available for
the package menu actions; `Update Vibranium` uses only the single Vibranium
transaction above, and `Update system` upgrades the rest of Arch.

### Compatibility

The Qt, Quickshell and Hyprland minimums live in
`packaging/compatibility.toml`. `tools/package/compat.py --check` is the
single compatibility check used by the updater. Packages declare the same
relationships in their PKGBUILD metadata; themes are declared by the themes
package and updated by `Update Vibranium` together with the meta package.

## Automatic rollback

Before a package transaction replaces Vibranium files, the ALPM
`PreTransaction` hook copies the installed runtime into
`/var/lib/vibranium/previous`:

* all files owned by the Vibranium packages (binaries, daemon, apps, QML
  modules and `Vibranium.Host`, themes, units, desktop/D-Bus activation
  files);
* a `snapshot.json` with the package versions, the build identity (a content
  digest derived from the source commit, dirty diff and package staging) and
  the exact file list;
* an atomic staging directory followed by a directory swap, so an aborted or
  disk-full copy never damages the previous snapshot.

A snapshot is only replaced on an upgrade. An unconfirmed upgrade never
overwrites the last confirmed snapshot: after a healthy first paint the shell
calls `vb-pkg-confirm`, which records the confirmed build identity under
`/var/lib/vibranium/confirmed.d/`. The trial state tracks the confirmed,
selected and failed build identities rather than the version string, so a
rebuilt package with the same version starts a fresh trial.

`vibranium-shell.service` starts the stable `vb-session-launch` dispatcher
(never the new shell directly). It selects `/usr` or the kept copy and runs
the shell; only the shell's first-paint `vb-pkg-confirm` confirms a build,
never process readiness alone. Three failed starts, hangs, or missing first
paints select the kept copy for the next start; intentional logout/restart is
not counted. A changed build identity resets the trial to `/usr`. If both
copies fail, switching stops, a recovery note is written to the per-user trial
state, and user data/settings are preserved. `--exec` and `--print-root`
never write trial state.

Systemd user units, desktop entries and D-Bus activation files all go through
the same dispatcher (`vb-session-launch --exec …`) so daemon, app and helper
entrypoints follow the selected copy as well.

QML caches live per user under
`$XDG_CACHE_HOME/vibranium/qml/<package-version-and-content-key>`. The key
changes when the package or QML content changes, and stale keys are pruned by
the updater.

## Migrations

Migrations run from `vb-update`/`vb-update-packages` or first-run setup; no
separate migrate unit runs in parallel with the shell or daemon. Each
migration is identified by its basename: an existing marker means applied
regardless of later script edits, so a migration that must run again needs a
new file name. The content hash is kept only for the `--list` changed report.

The migration runner (`vb-update-migrate`):

* takes a lock and writes markers only after success;
* runs each script in its own process group with a timeout and kills the
  group on timeout;
* backups declared user paths (or the default `~/.config/mimeapps.list`,
  `~/.config/systemd/user`, `~/.config/vibranium`, excluding per-theme
  wallpaper trees) as one atomic, quota-bounded, symlink-safe archive before
  running; failed backups leave no temporary archive;
* restores those files on failure while leaving excluded wallpaper trees
  untouched;
* records declared non-file side effects (`# vb-side-effects:`) in
  `$VIBRANIUM_STATE/migrations/history.jsonl` and rejects unknown names;
* keeps the controlling terminal and puts a root-step migration in its
  foreground process group while it runs, and authenticates sudo once before
  running only when a pending migration declares a root step;
* leaves a non-blocking notification with **Retry** and **Show log**
  actions and a machine-readable failure record; it never prompts;
* pre-seeds markers on a fresh install (`--seed`), so fresh installs do not
  replay old migrations, while explicit post-install data migrations still
  run once.

`--list` reports `applied`, `pending`, or `changed` (content hash differs from
the sidecar). Migration logs and failure records live under
`$VIBRANIUM_STATE/migrations/`.

## Checkout mode

Checkout/developer installs remain available through the same `vb-update`
command. They keep the generation workflow (`vb-native`): generations are
staged under `$VIBRANIUM_NATIVE_ROOT`, confirmation happens on first paint,
and three failed starts roll back to the previous generation. Local changes
are stashed and restored around the update; a failed restore stops the update
with instructions for resolving conflicts.

## Background update checks

`vibranium-update.timer` runs `vb-update-fetch` with bounded timeouts. In
package mode it compares the installed build commit with the selected source
channel (latest release tag, `origin/master` for upstream, or the named
branch) and falls back to the cached source version when no commit is
installed; in checkout mode it performs one bounded
`git fetch` and checks the release or branch state. There is no public-IP
ping loop and no unbounded retry; offline is a clean no-op. Results are stored
in `$VIBRANIUM_STATE/update.available` and read by the bar indicator, the
update service and `vb-version`.

`fetch-arch-updates.timer` similarly runs `vb-cmd-fetch-arch-updates` bounded
to a repo/AUR metadata query and never blocks boot.

## Channels

| Channel | Description |
|---|---|
| `release` | Latest release tag (default for normal installs). |
| `upstream` | Latest `origin/master` state. |
| `<branch>` | A named remote branch. |

In package mode the channel selects the source revision used by the local
build; branch/stashed developer work uses a developer checkout or local
`VB_PACKAGE_SOURCE` build instead. A successful package update saves the
selected channel in `$VIBRANIUM_STATE/package-channel`, and later updates
without an explicit channel reuse it. In checkout mode switching channels
moves the checkout and restarts the runtime.

## Versioning

Package mode reports the installed package version (`vb-version`, also JSON
and quiet forms); checkout mode reports the Git tag/commit state and working
tree status. `vb-version` reads the same `update.available` marker the shell
uses.
