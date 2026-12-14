# Games

Vibranium includes a CLI game wrapper (`vb-core-gamemode`) that launches games inside the **gamescope** micro-compositor when it's available.
Gamescope can eliminate a whole category of Wine and XWayland quirks — input scaling, refresh rate mismatches, resolution issues — and in some cases it improves performance outright.
On top of that, the wrapper layers in game-mode performance profiles and MangoHud.

## Prerequisites

```bash
# Via the Vibranium menu: Vibranium Menu -> Install -> Package
# then search for:
gamescope        # required for the gamescope path
mangohud         # optional, in-game overlay
```

## Launching a game

```bash
vb-core-gamemode -- my-cool-game
```

With Steam:

```bash
vb-core-gamemode [OPTIONS] -- %command%
```

Put that in the game's Launch Options and Steam does the rest.

## What the wrapper does

The logic, in order of preference:

1. If `gamescope` is installed -> launch the game inside gamescope, with resolution/refresh taken from your **focused monitor**
2. If gamescope isn't available but `mangohud` is -> launch with MangoHud
3. If neither -> just run the game with the **performance power profile** enabled

The performance profile is also applied in the gamescope path, only for as long as the game runs. Pass `--no-power-profile` to skip it.

By default gamescope runs fullscreen at your monitor's resolution and refresh rate. Any of these can be overridden with `--gamescope-options`; a default is dropped as soon as you pass the matching flag yourself.

## Passing gamescope options

```bash
vb-core-gamemode --gamescope-options="-r 144 --mangoapp" -- %command%
```

Options are given as one quoted, space-separated string. Each flag may take at most one value, and quoted values containing spaces are not supported.

### Stretched and lower resolutions

To render a game below your monitor's resolution and scale it up, set the game's resolution with `-w`/`-h` and pick a scaler with `-S`. For example, a 4:3 stretched competitive setup on a 2560x1440 monitor:

```bash
vb-core-gamemode --gamescope-options="-w 1920 -h 1440 -S stretch" -- %command%
```

Set the same resolution inside the game. Use `-S fit` instead to keep the aspect ratio with black bars, or `-S integer` for pixel-perfect scaling.

### Adaptive sync (VRR)

Adaptive sync is **not** enabled by default. To opt in:

```bash
vb-core-gamemode --gamescope-options="--adaptive-sync" -- %command%
```

It only takes effect when your monitor supports VRR and Hyprland has it enabled for that monitor (`vrr` in your monitor config).

## Notable details

- **Flag validation**: the wrapper checks extra flags against a hard-coded allowlist of known gamescope flags. An unknown flag, and the value right after it, is dropped rather than passed to gamescope. Run with `-v` to see which flags were dropped.
- **The LD_PRELOAD workaround**: gamescope and some launchers have a known "lag bomb" interaction; the wrapper clears `LD_PRELOAD` for the game and can re-inject it selectively with `--ld-workaround`.
- **Logs**: gamescope output goes to `~/.cache/vibranium/gamescope_latest.log`

```bash
vb-core-gamemode --help   # everything the wrapper can do
```
