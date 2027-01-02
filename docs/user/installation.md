# Installation

Vibranium is designed for a **clean Arch Linux installation**.  
The supported installation target is either:

- a manual Arch Linux installation
- an Arch Linux installation created with `archinstall`

Minimal Arch-based distributions may also work, provided they are close to upstream Arch and do not include a preconfigured desktop environment. These configurations are not tested or officially supported.

## Requirements

- Vanilla Arch Linux
- `systemd-networkd` (recommended)
- `systemd-boot` and/or Unified Kernel Images (optional)
- Virtual machines are supported with some limitations

## Installation

The installer is the entry point for new installs:

```bash
curl -sSfL https://raw.githubusercontent.com/shvedes/vibranium/master/install.sh | bash
```

The installer will:

- ask which release branch to install
- install all required packages
- detect your hardware
- install the appropriate drivers and hardware-specific components
- build the local Vibranium packages from the cloned checkout with `makepkg`
- install those packages with one `pacman -U` transaction
- configure the session automatically from the installed package files

Release and upstream installs save their package channel and prepare the
update source cache so **Update Vibranium** follows the selected channel.
Named-branch installs are developer builds; updates for those use the
developer workflow (`vb-dev install`) and keep the release/upstream package
channels.

The source checkout remains at `~/.local/share/vibranium` for local package
builds and updates; the installed runtime and user-facing commands live under
`/usr` and are owned by pacman (`pacman -Q | grep vibranium`).

## After installation

Reboot the system and select the **Hyprland (uwsm-managed)** session from your display manager.  
Selecting a different Hyprland session is unsupported and will prevent parts of Vibranium from working correctly.

## Virtual machines

The installer automatically detects virtualized environments.  
When running inside a virtual machine, hardware-specific configuration is skipped and VM-specific defaults are applied automatically.  
Some features are unavailable because they require physical hardware, including:

- [Screen recording](screen-recording.md)
- [Brightness control](brightness.md)
- [Setup wizard](setup.md)

Applications that depend on advanced GPU features may also have reduced functionality, depending on the virtual graphics adapter. For example, hardware video decoding may not be available.

The rest of Vibranium functions normally, including themes, menus, screenshots, and general desktop functionality.

## Reinstalling from a pre-relocation checkout

Checkouts created before the folder-home relocation (`bin/`,
`qml/Vibranium/Common`, top-level `default/`/`config/`) are not updated in
place; `vb-update` refuses that layout with a reinstall message. To move to the
current layout, reinstall with the installer:

1. Move the existing checkout out of the way. `install.sh` refuses to run while
   `~/.local/share/vibranium` exists:

   ```bash
   mv ~/.local/share/vibranium ~/.local/share/vibranium.old
   ```

2. Carry over any local commits, branches, or hand-edited files from
   `~/.local/share/vibranium.old` by hand if you need them (for example,
   `git -C ~/.local/share/vibranium.old diff` or cherry-pick into the new
   checkout after reinstalling). The installer clones a fresh checkout, so
   changes inside that directory are not reused automatically.

3. If the old checkout installed system-wide Spotify/Discord hooks, remove
   them (the current installer removes matching old copies itself):

   ```bash
   sudo rm -f /etc/pacman.d/hooks/{70-spotify,80-spotify,80-discord}.hook
   ```

4. Run the installer from [Installation](#installation) above and reboot.

What happens to your settings and themes:

- User settings, hooks, and installed community themes live in
  `~/.config/vibranium/` (and active theme state in
  `~/.local/state/vibranium/`), outside the checkout. Files that do not ship
  with Vibranium stay in place.
- Shipped config files in `~/.config` that already existed before an install
  run are copied into that run's backup folder under
  `~/.local/state/vibranium/backup/<run>/` before the shipped version replaces
  them. Old checkout user units, activation links and the checkout `uwsm` env
  link are backed up and replaced by the package-owned versions. Run
  `vb-backup-restore --list` to list backups and
  `vb-backup-restore --restore ~/.config/path/to/file` to restore the most
  recent copy.
- Shipped themes live in the separate `vibranium-themes` source
  (`$VIBRANIUM/themes`, see [Themes](../understanding/themes.md)). The checkout
  installer and updater fetch the pinned commit there automatically, so a
  reinstall brings the shipped themes with it. Community themes you installed
  under `~/.config/vibranium/themes/` and the active theme selection are left
  in place.
