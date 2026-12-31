# Theme engine

Vibranium themes are data plus templates, not hand-maintained copies of every
application's configuration.

## Theme sources

A theme is a directory containing at least:

- `colors.list` — the color palette (`background`, `foreground`, the eleven
  color families, and `accent`);
- `theme.info` — metadata such as `FAMILY`, `VARIANT` and `LIGHT`;
- `backgrounds/` — the theme's wallpapers.

Shipped themes are maintained in the separate
[`shvedes/vibranium-themes`](https://github.com/shvedes/vibranium-themes)
repository (format version 1) and installed at `$VIBRANIUM/themes/<folder>/`
(`/usr/share/vibranium/themes/<folder>/` in packages); user themes live under
`~/.config/vibranium/themes/<folder>/`. A user theme folder may also carry
hand-authored application overrides beside the palette and template output
(for example, its own `hyprland.lua`).

See [Themes](../understanding/themes.md) for the user-facing model and
[Making your own theme](../understanding/making-your-own-theme.md) for the
authoring procedure.

## Rendering and generation

The settings daemon owns theme changes. `ThemeDomain`
(`src/services/vibranium/src/domains/theme/theme_domain.cpp`) commits a theme
by:

1. copying the official theme folder and an optional user overlay;
2. rendering every template in `data/templates/*.tpl` through the C++ template
   engine (`src/services/vibranium/src/domains/theme/template.cpp`);
3. sealing the result read-only under `theme-generations/<revision>-<folder>`;
4. atomically swapping the `theme` symlink and writing `theme.name`;
5. selecting a theme wallpaper and pruning generations that no live process
   references.

Templates use `{{ key }}` placeholders and shade operations such as `pop=`,
`dim=` and `alpha=`. Every rendered application theme is derived from the
palette; applications are asked to reload their generated configuration or
theme link after the active theme changes.

The shell reads the active palette and metadata through `qs.common.Theme`;
other consumers (Hyprland, terminals, GTK/Qt, editors, and generated app
themes) read the files in the sealed generation. The daemon exposes
`theme commit|list|current|render` over its private socket and publishes the
`Theme` property over `org.vibranium.Daemon` D-Bus.

## Failure behavior

A failed commit leaves the previous `theme` link in place. Integrations that
require a one-time manual selection (Obsidian, VS Code-compatible editors,
ZapFast and Spotifast) are documented on the theme pages; their generated
files or links always point at the current generation.
