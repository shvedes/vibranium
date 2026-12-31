# Overriding configs

Vibranium ships with sensible defaults for many parts of the desktop. The important thing to understand is that **your configuration is yours**.  
Most files inside `~/.config/` are normal user configuration files. You can edit them, replace them, or remove them without worrying about Vibranium updates overwriting your changes.
The only exceptions are files that are part of Vibranium's internal system, such as the installation itself, UWSM environment integration, and the Hyprland bootstrap configuration.

## The principle

```text
~/.config/<app>/             <- your configuration, editable
/usr/share/vibranium/        <- package mode installation (pacman-owned)
~/.local/share/vibranium/    <- checkout mode installation, managed internally
```

Vibranium copies its default configurations into your home directory during installation. After that, they become your files.  
Vibranium does not continuously manage or overwrite your changes.

In package mode, `vb-setup install` owns those user-home copies. It records
the installed hash and keeps a pristine copy under
`$VIBRANIUM_STATE/setup/pristine`. When a packaged template changes later:

* unmodified files are updated in place;
* modified files are left alone, and the new pristine template is written to
  `<file>.vbnew` for you to merge (it is not taken from the post-upgrade
  `/usr` file);
* theme-rendered symlinks pointing into `$VIBRANIUM_STATE/theme` are ignored.

`vb-setup status` reports clean, modified/update and missing files, and
`vb-setup remove` deletes only unmodified files it owns while leaving your
edits, themes, state and saved settings in place.

## Internal files

Some files are intentionally managed by Vibranium and should not be edited directly.

### `/usr/share/vibranium/` and `/usr/bin`

In package mode these are owned by pacman and contain the installed
templates, scripts and resources. In checkout mode the equivalent tree is
`~/.local/share/vibranium/`, which also holds the checkout and is managed by
the updater. Changes made inside either installation tree may be lost during
updates.

### `~/.config/uwsm/env`

This file is managed by UWSM and Vibranium. It provides the session environment required for the desktop to start correctly.  
Do not edit it directly. Add personal environment variables through **Vibranium Menu** -> **Settings** -> **Misc** -> **Edit Env**.

See [Environment variables](environment-variables.md).

### `~/.config/hypr/hyprland.lua`

This is Hyprland's entry point in Vibranium.

It is a bootstrap file that loads Vibranium's internal configuration, Lua libraries, themes, and other components before user configuration is applied.  
Do not overwrite it or remove its import logic. Custom Hyprland changes should be made through `~/.config/hypr/hyprland.conf.d/`.

See [Hyprland](hyprland.md).

## Learning configuration syntax

If you want to customize an application manually, its documentation is usually the best reference.  
Many applications provide useful manual pages:

```bash
man foot.ini
```

For applications without detailed manual pages, refer to their official documentation online. 
Hyprland configuration is documented through the [Hyprland wiki](https://wiki.hypr.land/). Vibranium also keeps examples inside `~/.config/hypr/hyprland.conf.d/`.

## Resetting configurations

`vb-refresh-config` can restore Vibranium's default configurations.

It is intended as a recovery tool when:

- A configuration was damaged.
- You want to restore the original defaults.
- A configuration change caused unexpected behavior.

Before replacing files, it creates backups so your previous configuration can be recovered.  
A `--nuke` option is available for a complete reset. Use it carefully.  
Use `vb-refresh-config --help` for complete option list.
