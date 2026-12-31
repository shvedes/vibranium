# 0010 — Login, session environment, units and `vb-setup` ownership

**Status:** Accepted (Phase 1, 2026-12-30)

## Context

`data/system/systemd/user/` holds units that hardcode `%h/.local/bin/vibranium/...`
(including app D-Bus activation duplicates of `src/apps/*/share/*.service`
templates); `vibranium-shell.service` runs `qs` with generation drop-ins and
`ExecStopPost=vb-native shell-exit`; `data/system/systemd/user/vibranium.service` is
`WantedBy=default.target` with `After=dbus.socket`. `data/system/install/post-install/20-systemd.sh`
enables `ly@tty1`, user services and a timer, and masks `at-spi-dbus-bus` for
every user. `data/system/uwsm/env` is symlinked into `~/.config/uwsm/env` by
`data/system/install/post-install/13-symlinks.sh` and exports `VIBRANIUM`, XDG roots and PATH. `vb-setup` is
user-run; `vb-setup` owns home file installation.

## Decision

1. **System vs user ownership.** Package files own `/usr/bin`, `/usr/lib/*`,
   `/usr/share/*`, `/etc` defaults and `/usr/lib/systemd/user-preset/` (default
   user-unit enablement). Admin policy remains in `/etc`; `vb-setup` owns only
   user-home files, links and per-user settings, and never requires root.
2. **DM, session and units.** `ly@tty1` and the `uwsm` session entry are
   packaged system configuration; `vibranium-shell.service` gets its
   `QS_CONFIG_PATH`/`QML_IMPORT_PATH` from package paths in package mode (no
   `vb-native` generation drop-in), while checkout/developer mode keeps the
   generation drop-in and `ExecStopPost`. `data/system/systemd/user/vibranium.service` keeps its
   user-session activation with `After=dbus.socket` and explicit ordering where
   consumers require it; no migrate unit is introduced until the migration
   runner's ordering contract lands. `vb-update` runs
   `systemctl --user daemon-reload` after package changes and restarts/reloads
   `dbus-broker` or reloads activation config when a new service directory is
   installed.
3. **Environment and asset paths.** Packages install a pristine uwsm env
   template under `/usr/share/vibranium`; `vb-setup` installs or links the
   user's `~/.config/uwsm/env` from it and sets XDG/Vibranium roots using the
   three-root resolver. `XDG_DATA_DIRS` keeps system `/usr/share` precedence
   with user overrides explicit; desktop/MIME defaults use packaged
   `org.vibranium.*` IDs and hidden overrides are installed through `vb-setup`.
   Hotkey/desktop/config copies are removed from the old checkout path.
4. **`vb-setup` dotfiles.** On first run `vb-setup` installs the documented
   dotfiles by default; updates never overwrite existing user files (matching
   `docs/user/overriding-configs.md`). `.vbnew` uses a stored pristine copy,
   not a post-upgrade `/usr` template, and ignores theme-rendered files.
   First-run hooks get per-hook markers and are split into pre-login setup and
   in-session actions; hook failures do not delete another hook's marker.
5. **`at-spi-dbus-bus` mask.** Keep the user-service mask for Phase 1 and the
   pilot as decided in [0006](0006-test-seams-accessibility.md); removing it
   is an accessibility project with its own test strategy, not an update or
   packaging side effect.
6. **Removal.** `vb-setup remove` removes the user links/units/configs it
   owns while leaving user data (themes, state, saved settings) unless the
   user explicitly asks; package removal does not silently delete home data.

## Consequences

- A fresh `pacman -S vibranium` plus `vb-setup` has one documented home and
  user path, and updates never need to ask home-file questions.
- Duplicate hardcoded units and activation files are retired in the packaging
  milestones as package templates take over; the user-home inventory is
  explicit for the M14 switch-over.
