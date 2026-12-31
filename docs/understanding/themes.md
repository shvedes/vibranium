# Themes

Vibranium includes a theme system that controls the appearance of the entire desktop.
Themes can be switched from the theme picker with ++ctrl+alt+t++. The currently active theme is highlighted.

The 50 shipped themes live in the separate
[`shvedes/vibranium-themes`](https://github.com/shvedes/vibranium-themes)
repository (theme format version 1) and are installed with the
`vibranium-themes` package at `$VIBRANIUM/themes` (normally
`/usr/share/vibranium/themes`). The main Vibranium repository no longer tracks
`themes/`; the exact external commit is pinned in `packaging/themes.commit`.
Checkout installs (`install.sh`), checkout updates (`vb-update`), package
updates (`vb-update-packages`), CI and package builds all fetch that pin
automatically. Local developers can override it with `VB_THEMES_DIR` /
`--themes-dir` (or `VB_THEMES_REPO` for an alternate remote). A `themes/`
directory that is a git clone (for example for theme development) is never
replaced by these fetches; point `VB_THEMES_DIR` at it or move it aside.

Additional themes can be installed through **Vibranium Menu** -> **Install** -> **Theme**.  
Community themes are distributed through repositories following the `vibranium-theme-*` naming scheme.

## Theme structure

Vibranium supports two types of themes:

- **Families** — collections of related variants.
- **Standalone themes** — complete themes without variants.

A family contains multiple flavors, such as different light and dark variants.

Example:

| Type | Examples |
| --- | --- |
| Catppuccin family | Mocha, Macchiato, Frappé, Latte |
| Gruvbox family | Hard, Medium, Soft, Light |
| Standalone themes | Dracula, Deep Forest, Ristretto |

## Installing community themes

Open **Vibranium Menu** -> **Install** -> **Theme**.

The installer accepts theme URLs or repository shortcuts.
Before installation, Vibranium checks that the theme has the required structure: a `colors.list` palette file. Unsupported themes are rejected before installation.
After installation, the theme applies instantly and becomes available in the picker.


You also can just copy-paste the installation command from a theme's README.md page like so:

```bash
vb-theme-install <URL>
```

## Removing themes

Open **Vibranium Menu** -> **Remove** -> **Theme**.

Select the theme you want to remove.
If the active theme is removed, Vibranium switches to the default one (Nightfox).

## Theme hooks

See [Hooks](../user/hooks.md).

## Applications requiring manual activation

Some applications require a one-time setup step.

### [Obsidian](https://obsidian.md)

In Obsidian, open **Settings** -> **Appearance**.
Select the **Vibranium** theme.

If it is not available, switch themes once and reopen the settings window so the generated theme becomes visible.

### VS Code and compatible editors

Supported editors include:

- VS Code
- VS Code Insiders
- VSCodium
- VSCodium Insiders
- Cursor

Enable the **Vibranium** extension from the Extensions view.

After activation, editor themes follow Vibranium theme changes automatically.

> See [VS Code theme](../user/vscode-theme.md).

!!! warning "Your entire workspace will reload"
    Due to limitations of VS Code-compatible editors, Vibranium cannot reload only the color theme.
    Applying a new theme reloads the entire workspace, which also restarts LSPs, linters, and other editor integrations.

    If this behavior is not acceptable, disable the Vibranium extension.

### [ZapFast](https://zapfast.rocks/)

Vibranium creates one `Vibranium.json` link in ZapFast's themes folder the first time ZapFast's configuration exists, and leaves it in place, so the palette always reflects the active theme.

In ZapFast, select the **Vibranium** theme once under **Settings** -> **Appearance**.

After that, every Vibranium theme change updates the same palette, and ZapFast reloads it on Linux without a restart. If ZapFast is installed after the last theme change, the palette appears on the next one.

### [Spotifast](https://spotifast.rocks/)

Vibranium creates one `Vibranium.json` link in Spotifast's themes folder the first time Spotifast's configuration exists, and leaves it in place, so the palette always reflects the active theme.

In Spotifast, select the **Vibranium** theme once under **Settings** -> **Appearance** -> **Theme**.

After that, every Vibranium theme change updates the same palette, and a running Spotifast is asked to reload it. If Spotifast is installed after the last theme change, the palette appears on the next one.

## Creating your own theme

Creating a Vibranium theme does not require manually editing every application configuration. 
A theme palette can generate the required application themes automatically.

See:

- [Making your own theme](making-your-own-theme.md)
- [The theme engine](../internals/theme-engine.md)
