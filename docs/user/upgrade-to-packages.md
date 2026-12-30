# Upgrade an existing install to packages

Existing checkout installations can move to the pacman package layout in one
guarded step. The old checkout and generation runtime stay on disk as the
return path until you remove them yourself.

## Before you start

* Save work and close running applications that are busy (the File Manager,
  Text Editor, File Picker and Media Player are checked through their
  `AppControl` status, including the daemon and the other apps).
* Make sure the architecture and system dependencies are current enough for
  `packaging/compatibility.toml` (Qt, Quickshell, Hyprland). Run **Update
  system** first if they are older.
* Have the source tree available at the checkout path
  (`~/.local/share/vibranium` by default), or pass `--source DIR`. Packages
  are built as your user; no remote repository is required while package
  publication is on hold.

## Run the switch

```sh
vb-switch-to-packages --dry-run
vb-switch-to-packages
```

The command:

1. waits until no Vibranium app or the daemon reports busy;
2. builds the Vibranium packages from the source tree (or uses
   `--packages DIR`);
3. saves a full-state backup under
   `$VIBRANIUM_STATE/switch-backup/<timestamp>/`:
   * the installed package list (`pacman -Qq`),
   * `vb-setup`'s store, migration markers, and the installer backup store,
   * removed user links, unit files, desktop/D-Bus shadows and configs;
4. removes the old generation links, user units, generation drop-in, copied
   desktop entries and checkout references;
5. installs only the Vibranium packages with a single sudo prompt and
   `pacman -U`;
6. runs `vb-setup install` from the package share; and
7. restarts the shell through `/usr` and waits for the named readiness probe
   (active `vibranium-shell.service` when a user systemd manager exists, and
   an answering `vb-shell` IPC socket).

If package installation, setup or the readiness probe fails, the switch removes
only the packages it added (without `-s`, leaving the pacman database intact
and pre-existing packages untouched), restores every backed-up user path,
removes files created by the failed setup, reloads user units and restarts the
previous shell, then exits non-zero. The old runtime is usable again; inspect
the message and the backup directory if you need details.

Useful options:

```sh
vb-switch-to-packages --source /path/to/vibranium
vb-switch-to-packages --packages /path/to/built/packages
vb-switch-to-packages --no-restart   # skip the restart/readiness check
```

## After the switch

* **Update Vibranium** now uses the local package build path and asks for
  sudo once per update.
* **Update system** remains a full `pacman -Syu`.
* `vb-version` reports the installed package version.
* User files live under your home as before; `vb-setup status` reports
  modified or missing managed files, and `vb-setup remove` removes only the
  files it owns.
* Old checkout leftovers are not deleted automatically. Keep them until you
  are satisfied with the package install, then remove what you no longer
  need (for example the old `~/.local/share/vibranium` checkout and
  `~/.local/lib/vibranium` generations).

The backup directory is kept after a successful switch so you can restore
manual changes if needed.
