# Hyprland Lua configuration

Hyprland's configuration in Vibranium is Lua. The user entry point is
`~/.config/hypr/hyprland.lua`, copied from `data/skel/config/hypr/hyprland.lua`. It only
resolves the Vibranium install root and loads the internal bootstrap:

```lua
local VIBRANIUM = os.getenv("VIBRANIUM") .. "/default/hypr"
require("init")
```

## Load order

`data/hypr/init.lua` defines the base paths (`VIBRANIUM`, `STATE`, `HYPR`)
and a small `source()` helper that sorts files before loading them so order
does not depend on directory listing order. It then loads, in order:

1. `lib/actions.lua` and `lib/hyprland.lua` — namespace tables,
   `Hypr.Guard.*`, `Hypr.Act.*` and `Hypr.Helpers.*` sugar over Hyprland's
   `hl` API;
2. `autostart.lua`, `general.lua`, `look-and-feel.lua`;
3. the active theme's generated `$STATE/theme/colors.lua` and
   `$STATE/theme/hyprland.lua` (see the
   [theme engine](theme-engine.md));
4. `window-rules.lua`, `permissions.lua`, `binds.lua`, `input.lua`,
   `events.lua`;
5. every `*.lua` file under `~/.config/hypr/hyprland.conf.d/`, sorted
   lexicographically.

Because user files are loaded last, they can override any default setting or
binding. The settings daemon writes managed files into
`~/.config/hypr/hyprland.conf.d/` as settings change; user-created files in
the same directory follow the same load order.

## Helpers and conventions

`data/hypr/lib/actions.lua` creates the `Vibranium` and `Hypr` namespace
tables before any other file uses them. `Hypr.Guard.window`, `monitor` and
`workspace` wrap callbacks so an action does nothing when its prerequisite is
absent; `Hypr.Act.*` names the common dispatchers. `lib/hyprland.lua` adds
shell-integrated helpers such as `Hypr.Helpers.BindShell` and window helpers.

Theme templates render into `$STATE/theme/`, never into the user's
`hyprland.lua`; custom changes belong in `hyprland.conf.d/`. See
[Hyprland](../user/hyprland.md) and
[Customizing keybindings](../understanding/customize-keybindings.md) for the
user-facing workflow.
