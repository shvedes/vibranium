# Night Light

Night Light shifts the display towards warmer colours. Vibranium applies the filter through [wshift](https://github.com/shvedes/wshift), a small daemon that uses the compositor's colour transform matrix (CTM).

The shell talks to the daemon over its control socket in `$XDG_RUNTIME_DIR`; no `wshift` command is spawned, and the daemon owns the fade, the schedule clock and its own config file. The settings store is the source of truth: every write to a `shell.nightLight.*` key converges the daemon on the whole filter state.

## Controls

- the **Night Light** indicator in the bar: click to toggle, wheel to change the temperature
- the keybind you configured against `vb-cmd-nightshift`
- the **Night Light** page in the settings menu

The daemon runs as the `wshift` user unit. `wshift` is optional until a
pinned package or commit is configured: Vibranium no longer clones an
unpinned remote HEAD during installation. Install a pinned `wshift` build
yourself and enable its user unit `wshift.service`. Once present, Vibranium
keeps it enabled and running while Night Light is on; turning the feature off
restores the unit to stopped, and the first write after enabling it starts
the unit again. The indicator reflects the stored
`shell.nightLight.enabled` value, so it flips instantly from any surface.

## Settings

| Option | What it does |
|---|---|
| Night light | Turns the filter on or off |
| Temperature | Colour temperature in Kelvin while the schedule is off (1000–20000) |
| Gamma | Channel scale applied with the filter, 100% is neutral |
| Adjustment step | Kelvin change per wheel notch (dimmed while Night Light is off) |
| Schedule | Switches between the day and night profiles automatically |

## Schedule

With the schedule on, two profiles cover the whole day:

- the **day profile** runs from *Day starts* until *Night starts*
- the **night profile** covers the rest of the clock

Each profile carries its own start time, temperature and gamma. Start times use `HH:MM` in 24-hour form and must differ, so the windows never overlap. When the schedule is off, the manual temperature and gamma apply instead.

## Troubleshooting

`vb-cmd-nightshift --status` prints the daemon state, including the active profile.

If the indicator does not change the screen:

```sh
systemctl --user status wshift
```

The daemon refuses the filter when another client already owns the CTM; the status reply reports this as `blocked`. Vibranium surfaces the refusal as a warning instead of silently leaving the toggle out of step.

On a VM the feature is unavailable and the settings page is hidden.
