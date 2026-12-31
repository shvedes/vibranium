# M16 data/home move — inventory and target-layout design

**Status:** Executed inventory/design record (M16 data homes). The target homes
below are now the live repository layout; the "Current baseline" table records
the pre-move inventory for lineage.

This page inventories the tracked top-level data, home-template, installer and
support paths that M16 relocated, and maps them onto the target homes:
`data/{hypr,templates,skel,system}`, `/usr/share/vibranium/default`, the
`vb-setup` pristine store, `/usr/lib` units and repo-root tooling. It fixes the
observed pre-move baseline (counts, bytes, consumers) and the decision-derived
ownership expectations so the move could be executed and checked as one
verifiable change.

Accepted contracts used here:
[0002 — `shell/common` home](../decisions/0002-shell-common-home.md) (out of
scope; permanent home),
[0008 — licensing and inbound terms](../decisions/0008-licensing-and-inbound-terms.md),
[0009 — runtime layout, installation and rollback](../decisions/0009-runtime-install-and-rollback.md),
[0010 — login, session, units and `vb-setup`](../decisions/0010-login-session-and-vb-setup.md),
[0012 — package publication and updates](../decisions/0012-package-publication-and-updates.md),
[package-compatible user-session paths](package-session-paths.md) and
[phase-0 baseline](phase-0-baseline.md).

## How the inventory was checked

All numbers below are from this worktree at base commit `8c59b2b5`
(`refactor/phase-4-m16-docs`), with no working-tree edits to the inventoried
paths:

1. `git ls-files <path>` for exact tracked-file membership (ignored local
   `build/`, `.work/` and scratch copies are excluded).
2. `os.stat(path).st_size` summed over `git ls-files -z` entries for tracked
   byte sizes; `du -sh` was recorded for orientation only and includes
   filesystem allocation, so the tables use exact file bytes.
3. Grouping by path prefix and cross-checking every group's sum against the
   total (331 files, 646,050 bytes = 630.9 KiB) with a Python check over the
   same `git ls-files -z` list.
4. Consumer audit with `grep -rn` over tracked files for the path literals
   (`default/`, `config/`, `applications/`, `extras/`, `install/`, `awk/`,
   `banner.txt`, `logo.svg`, `requirements.txt`, `.luarc.json`,
   `.agents/skills`), plus direct reads of `tools/package/stage.py`,
   `bin/vb-setup`, `bin/vb-native`, `bin/vb-lib-core`, `bin/vb-pkg-remove`,
   `default/hypr/init.lua`, `default/uwsm/env.package`,
   `docs/user/overriding-configs.md` and `.github/CODEOWNERS`.

Re-run the count check from the repository root:

```sh
python3 - <<'PY'
import os, subprocess
files = [f for f in subprocess.check_output(['git','ls-files','-z']).decode().split('\0') if f]
roots = ('default/', 'config/', 'applications/', 'extras/', 'install/',
         'awk/', 'banner.txt', 'logo.svg', 'requirements.txt',
         '.luarc.json', '.agents/skills/')
sel = [f for f in files if f.startswith(roots)]
print(len(sel), sum(os.stat(f).st_size for f in sel))
PY
```

Expected result on the base tree: `331 646050`.

## Pre-move baseline by top-level path

| Path | Tracked files | Tracked bytes | Current role / consumers |
| --- | ---: | ---: | --- |
| `default/` | 53 | 239,174 | `default/hypr` (20 / 128,976), `default/themed` (23 / 88,189), `default/uwsm` (4 / 16,893), `default/hooks` (6 / 5,116). Staged by `tools/package/stage.py:stage_common_data` into `/usr/share/vibranium/default`; `DAEMON_ASSETS` in `bin/vb-native` fingerprints `default/themed` and `default/hypr/animations`; `default/hypr/init.lua` and `default/uwsm/env*` resolve `$VIBRANIUM`. |
| `config/` | 175 | 311,481 | User-home skeleton copied by `vb-setup install` into `$XDG_CONFIG_HOME` (documented in [`overriding-configs.md`](../user/overriding-configs.md)); includes 18 `config/systemd/user/` units (4,620 bytes) with hardcoded `%h/.local/bin/vibranium/...` paths, 59 `config/nvim/` files (215,598 bytes), 22 `config/vibranium/` files (19,350 bytes: equalizer presets, hook examples, themed example, environment). `bin/vb-native` also reads `config/systemd/user` for D-Bus activation units. |
| `applications/` | 31 | 3,796 | 1 `chromium.desktop`, 29 `applications/hidden/*.desktop` shadows, 1 `x-vibranium-canvas.xml` MIME package. Staged to `/usr/share/vibranium/applications`; `vb-setup` installs hidden shadows to `$XDG_DATA_HOME/applications` and the MIME XML to `$XDG_DATA_HOME/mime/packages`. |
| `extras/` | 14 | 9,543 | System-root and checkout-only helpers: 8 `etc/pacman.d/hooks/*`, 1 `usr/lib/udev/rules.d/99-backlight.rules`, 1 `usr/local/bin/su-bridge`, 1 `usr/share/polkit-1/actions/...su-bridge.policy`, 3 `vscode/vibranium.theme/*`. `stage.py` copies only the udev rule to `/usr/lib/udev/rules.d`; `install/config/20-system.sh`, `install/post-install/00-configs.sh` and `bin/vb-libalpm-editor-theme` consume the rest. |
| `install/` | 49 | 47,593 | Checkout installer: `config` (8 / 3,502), `first-run` (11 / 9,316), `helpers` (5 / 12,343), `install` (1 / 6,261), `packaging` (5 / 5,246), `post-install` (17 / 8,819), `vb-*.pkgs` (2 / 2,106). `stage.py` stages `install/helpers` and `install/first-run` under `/usr/share/vibranium/install/`. |
| `awk/` | 1 | 1,046 | `awk/vb-pkg-parse-systemd.awk`, used by `bin/vb-pkg-remove` via `$VIBRANIUM/awk/...`. Bucket `commands-legacy` in `tools/test-runner/ownership.py`. |
| `banner.txt` | 1 | 1,458 | Read by `bin/vb-lib-core` as `$VIBRANIUM/banner.txt`; also copied into disposable test repos by policy legacy suites. |
| `logo.svg` | 1 | 726 | Repository branding asset; no runtime consumer found. |
| `requirements.txt` | 1 | 25 | `mkdocs-material`, `pygments` for docs builds; no runtime consumer. |
| `.luarc.json` | 1 | 124 | Repo-root Lua LS config (`/usr/share/hypr/stubs`, `hl` global); dev tooling only. |
| `.agents/skills/` | 4 | 31,084 | `bash-writing`, `committer`, `cpp-writing`, `qml-writing` `SKILL.md` files; agent authoring docs owned by bucket `docs`. |
| **Total** | **331** | **646,050** | Sum of all rows; grouping check below sums to the same total. |

M16 removing the three Spotify/Discord hooks later reduced the executed target
inventory by 720 bytes to 328 files / 645,330 bytes (see the target-home table).

Pre-move ownership classification (`tools/test-runner/ownership.py`,
`.github/CODEOWNERS`): `default/`, `config/` → bucket `data-defaults`;
`install/`, `extras/`, `applications/` → bucket `packaging`; `bin/`, `awk/` →
`commands-legacy`; `logo.svg`, `banner.txt`, `requirements.txt`,
`.luarc.json` → bucket `root-files`; `.agents/` → bucket `docs`. After the
move: `data/hypr/`, `data/templates/`, `data/skel/config/`, `data/system/{uwsm,hooks,systemd}/`,
`data/system/banner.txt` and `migrations/` → `data-defaults`; `data/system/{extras,install}/`
and `data/skel/applications/` → `packaging`; `data/system/awk/` → `commands-legacy`.
Both the bucket globs and generated `CODEOWNERS` are updated in the same change;
`manifest.py --check-codeowners` enforces that.

## Executed target homes and classification

The move adopted the proposed layout with `git mv`: `default/hypr/**` →
`data/hypr/**`, `default/themed/**` → `data/templates/**`, `config/**` (excluding
`config/systemd/user/**`) → `data/skel/config/**`, `applications/**` →
`data/skel/applications/**`, `default/{uwsm,hooks}/**` →
`data/system/{uwsm,hooks}/**`, `extras/**`, `awk/**`, `install/**` and
`banner.txt` → `data/system/{extras,awk,install,banner.txt}`, and
`config/systemd/user/**` → `data/system/systemd/user/**`. The path-constants
authority moved from `default/path-constants.conf` to
`tools/path-constants.conf`. Installed/staging destinations under
`/usr/share/vibranium` remain unchanged; no compatibility symlinks were added.

The classification separates **runtime share data** (resolved via
`vb::paths` / `$VIBRANIUM`), **user-home skel** (installed by `vb-setup`),
**rendered templates**, **system units and root helpers**, and **repository
tooling** (never installed). Counts and bytes are exact subtotals of the
current files; a file that is currently copied to more than one destination is
counted once at its source home.

| Target home | Source files | Files | Bytes | Rationale / accepted contract |
| --- | --- | ---: | ---: | --- |
| `data/hypr` | `default/hypr/**` | 20 | 128,976 | Hyprland Lua entry (`init.lua`), `autostart.lua`, `lib/*.lua`, `animations/*.lua`, `shaders/grayscale.glsl`. Loaded from the install share root via `$VIBRANIUM` in both checkout and package mode (`default/hypr/init.lua`, `docs/design/package-session-paths.md`); fingerprints in `src/commands/vb-native:DAEMON_ASSETS`. |
| `data/templates` | `default/themed/**` | 23 | 88,189 | Theme-rendered `.tpl` inputs for alacritty, foot, gtk, hyprland, neovim, vscode, colors and others; rebuilt by the theme engine and read via the share root (`DAEMON_ASSETS`, `src/commands/vb-theme-set-templates`). [0008] keeps per-theme `CREDITS.md` and inbound notices alongside the assets they cover; templates are packaged in `vibranium-core`/`vibranium-shell` share data, while theme assets remain in `vibranium-themes`. |
| `data/skel` | `config/**` excluding `config/systemd/user/**`, plus `applications/**` | 188 | 310,657 | Pristine user-home skeleton: 157 `config/` files (306,861 bytes, incl. 59 `config/nvim`, 22 `config/vibranium`, `config/hypr` bootstrap + `hyprland.conf.d` examples, shells, GTK/Qt/foot/alacritty, equalizer presets, 4 `example.*` hook/template files) and 31 `applications/` files (3,796 bytes: hidden desktop shadows + `x-vibranium-canvas.xml`). `vb-setup` installs these into `$XDG_CONFIG_HOME` and `$XDG_DATA_HOME` and never overwrites existing user files ([0010] §4, [overriding-configs.md](../user/overriding-configs.md)). |
| `data/system` | `default/uwsm/**`, `default/hooks/**`, `extras/**`, `awk/**`, `install/**`, `banner.txt` | 72 | 80,929 | Pristine system/session defaults and checkout staging inputs: uwsm env (4 / 16,893), startup hooks (6 / 5,116), `extras/` (11 / 8,823), `awk/` (1 / 1,046), `install/` (49 / 47,593), `banner.txt` (1 / 1,458). Under [0009] §1 and [0010] §3, `/usr/share/vibranium/default/uwsm/env` is the pristine package uwsm env template; `extras/usr/lib/udev/rules.d/99-backlight.rules` and `extras/vscode` are staged for package use, while checkout installers copy the remaining extras to `/etc` and `/usr/local/bin` only on the checkout path. Package-only installs get the editor hooks from `packaging/alpm/` plus `packaging/scripts/vb-libalpm-hook`; the checkout `su-bridge` and policy are not staged. The Spotify and Discord hooks and their patch commands are removed completely; only the editor hooks and `vb-libalpm-editor-theme` remain. `banner.txt` must remain at `$VIBRANIUM/banner.txt` for `src/commands/vb-lib-core`. |
| `/usr/lib` units (from `config/systemd/user/`) | `config/systemd/user/**` | 18 | 4,620 | Checkout-mode user units with hardcoded `%h/.local/bin/vibranium/...` paths, duplicated by `src/apps/*/share/*.service` activation templates and superseded in package mode by `packaging/systemd/user/` staged to `/usr/lib/systemd/user/` plus `/usr/lib/systemd/user-preset/00-vibranium.preset`. [0010] §1–2 puts default user-unit enablement in `/usr/lib/systemd/user-preset/` and admin policy in `/etc`; `config/systemd/user/vibranium.service` keeps `After=dbus.socket`, and `vibranium-shell.service` uses `QS_CONFIG_PATH`/`QML_IMPORT_PATH` from package paths with no `vb-native` drop-in. "Duplicate hardcoded units and activation files are retired in the packaging milestones" ([0010] consequences). |
| Repo-root tooling (not shipped) | `logo.svg`, `requirements.txt`, `.luarc.json`, `.agents/skills/**` | 7 | 31,959 | Development/docs/agent files with no runtime consumer: branding `logo.svg` (726 B), MkDocs `requirements.txt` (25 B), Lua LS `.luarc.json` (124 B), four agent `SKILL.md` files (31,084 B). [0001] §3 forbids committed handoffs/specs and keeps `AGENTS.md` at root; `.agents/` is owned by bucket `docs`. These stay out of `data/` and out of package staging. |
| **Total** | | **328** | **645,330** | Exact partition of the inventoried set. |

### Sub-home mapping detail

- **`data/hypr`**: one home for the Hyprland runtime Lua tree currently under
  `default/hypr/`. Keep `init.lua` at the tree root so the session loader and
  `vb::paths` resolution in `src/commands/vb-native`, `default/uwsm/env*` and
  `docs/design/package-session-paths.md` can address it with a single root
  change. `config/hypr/` is *user skel*, not runtime Hyprland config, so it
  stays under `data/skel/config/hypr` (or equivalent skel subtree) with a
  documented note that `hyprland.lua` is a bootstrap file and
  `hyprland.conf.d/` holds user overrides.
- **`data/templates`**: `default/themed/` moves as one unit; theme rendering
  resolves the templates relative to the share root. The four example
  files inside `config/vibranium` (`themed/example.css.tpl` and
  `hooks/{startup,shutdown,theme}/example.sh`) stay with their skel directory
  unless the move explicitly splits user examples from runtime templates.
- **`data/skel`**: preserve the `config/<app>/...` relative layout below the
  skel root so `vb-setup install_tree` and `$XDG_CONFIG_HOME` destinations
  stay a one-to-one mapping. `applications/` keeps `hidden/*.desktop` and
  `x-vibranium-canvas.xml`; `vb-setup` installs them to
  `$XDG_DATA_HOME/applications` and `$XDG_DATA_HOME/mime/packages`.
- **`data/system`**: preserve internal subtrees `uwsm/`, `hooks/`, `extras/`,
  `awk/`, `install/`, and `banner.txt` at the share-root-relative paths that
  consumers already use (`$VIBRANIUM/banner.txt`,
  `$VIBRANIUM/awk/vb-pkg-parse-systemd.awk`,
  `$VIBRANIUM/install/first-run/*.sh`, `$VIBRANIUM/extras/...`), so M16 can
  change the repository root while keeping runtime lookup paths stable.

### Package, pristine-store and `/usr/lib` expectations

| Destination | Source home | Contract |
| --- | --- | --- |
| `/usr/share/vibranium/default` | `data/system/uwsm`, `data/system/hooks`, `data/hypr`, `data/templates` | `tools/package/stage.py:stage_common_data` currently copies `default/` here and maps `default/uwsm/env.package` → `default/uwsm/env` ([0009] §1: shared data/themes/templates under `/usr/share/vibranium`; [0010] §3: pristine uwsm env template). The move must keep that exact staged path; `VIBRANIUM` points at `/usr/share/vibranium` in package mode. |
| `/usr/share/vibranium/config`, `/usr/share/vibranium/applications`, `/usr/share/vibranium/install/{helpers,first-run}` | `data/skel`, `data/system/install` | Current `stage_common_data` copy destinations consumed by `src/commands/vb-setup`; `vb-setup` resolves `SHARE` from `$SCRIPT_PREFIX/share/vibranium` or `/usr/share/vibranium` and expects `$SHARE/config`, `$SHARE/applications`, `$SHARE/default/uwsm/env` and `$SHARE/install/first-run`. |
| `$VIBRANIUM_STATE/setup/pristine` (`vb-setup` pristine store) | `data/skel` and `/usr/share/vibranium/default/uwsm/env` | Runtime state, never tracked. `src/commands/vb-setup` stores the installed pristine copy keyed by destination under `$VIBRANIUM_STATE/setup/pristine`, tracks hashes in `$VIBRANIUM_STATE/setup/installed.tsv`, and builds `<file>.vbnew` from the stored pristine copy, never from a post-upgrade `/usr` template ([0010] §4, `docs/design/package-session-paths.md`). |
| `/usr/lib/systemd/user/`, `/usr/lib/systemd/user-preset/`, `/usr/lib/udev/rules.d/`, `/usr/libexec/vibranium/` | `packaging/systemd/user/**` (replacing `config/systemd/user/**`), `extras/usr/lib/**`, `packaging/scripts/**` | [0009] §1 native libraries and QML modules under `/usr/lib/vibranium`, commands under `/usr/bin`; [0010] §1–2 default user-unit enablement under `/usr/lib/systemd/user-preset/`, admin policy in `/etc`, `vb-setup` owns only user-home files. Package-only installs use the fixed `packaging/scripts/vb-libalpm-hook` and `packaging/alpm/*.hook` instead of checkout `extras/usr/local/bin/su-bridge` and `extras/etc/pacman.d/hooks/*` (`docs/design/package-session-paths.md`). |
| `/usr/share/licenses/vibranium/LICENSE`, theme notices, third-party notices | `LICENSE` (already at root), `vibranium-themes/*/CREDITS.md` (external), `src/apps/yt-music/assets/decipher_solver.js`, `shell/assets/search-engines/`, `src/apps/canvas/qml/Canvas/assets/OFL.txt` | [0008] §1–4: project code is GPL-3.0-or-later, install root `LICENSE` as `/usr/share/licenses/vibranium/LICENSE`; inbound assets keep their own notices alongside the assets. Themes ship in `vibranium-themes` with a license/notice index; the Canvas font stays in apps, not themes. No inventoried file in this page carries a third-party license obligation, but the move of `applications/` and `extras/` must not separate notices from their assets. |

### Out-of-scope homes (explicitly preserved)

- `shell/common`, `shell/assets`, `shell/scripts`, `shell/services/qmldir`:
  permanent home of `qs.common`, per [0002] §1–3; not relocated in M16.
- `src/commands/` (relocated from `bin/`): PATH-resolved `vb-lib-*`
  contract under [0009] §6; the move preserves `source vb-lib-*` resolution
  through `/usr/bin` or the generation scripts directory and `vb-native`'s
  `BASH_SOURCE` fallback. `awk/` belongs to the `commands-legacy` bucket and
  is inventoried above as a companion to `src/commands/vb-pkg-remove`.
- `migrations/`, `packaging/`, `docs/`: tracked separately; `docs/`
  publication/archive policy is in [0001](../decisions/0001-docs-publication.md)
  and [`docs/archive/README.md`](../archive/README.md). `themes/` has been
  extracted to [`shvedes/vibranium-themes`](https://github.com/shvedes/vibranium-themes)
  and is no longer tracked here; `packaging/themes.commit` pins the exact
  external commit used by CI, package builds, `vb-update-packages` and the
  checkout installer/updater (`VB_THEMES_DIR` overrides the source locally).
- Published tree (`docs/index.md`, `docs/user/**`, `docs/understanding/**`,
  `docs/internals/**`) stays user-facing; `docs/design/**`,
  `docs/decisions/**` and `docs/archive/**` are repository-only records
  excluded from MkDocs via `exclude_docs`.

## Move-time checks

The following checks apply to the executed move:

1. `git ls-files` count/byte partition for the 328 files above matches the
   target homes; no tracked file is silently dropped or duplicated.
2. Ownership and policy generators refreshed and clean:
   `python3 tools/test-runner/manifest.py --root . --check`,
   `--check-agents`, `--check-catalog tests/shell/catalog.toml`,
   `--check-codeowners .github/CODEOWNERS`, and
   `python3 tools/test-runner/ownership.py --root .`.
3. Ratchet and coupling gates unchanged:
   `python3 tools/checks/policy/check_size_ratchet.py --root . --check` and
   `python3 tools/checks/source_coupling.py --root . --ledger tools/checks/source-coupling-ledger.toml --check`.
4. `mkdocs build --strict` and a relative-link/path check over `docs/design/`,
   `docs/decisions/` and `docs/archive/` (excluded from MkDocs strict link
   validation per [0001] §2).
5. Runtime path consumers updated together: `tools/package/stage.py`,
   `tools/path_constants.py` and `tools/path-constants.conf`,
   `src/commands/vb-native`, `src/commands/vb-setup`,
   `src/commands/vb-lib-core`, `src/commands/vb-pkg-remove`,
   `data/hypr/init.lua`, `shell/common/Paths.qml`, `shell/scripts/gen-units.mjs`,
   `src/build/component.mk`, `tools/test-runner/manifest.py` and
   `tools/test-runner/ownership.py`, plus `tools/checks/policy/static`
   fixtures that copy `banner.txt`.

## Remaining follow-ups

- `data/system/systemd/user/` (18 files) retains the checkout-mode units;
  retirement in favor of `packaging/systemd/user/` remains a packaging
  milestone per [0010].
- `data/system/install/` (49 files) is split into staged (`install/helpers`,
  `install/first-run`) and checkout-only installers; package installs already
  carry the safe packaged replacements for the restored ALPM hooks and editor
  theme staging, while the checkout-only remainder stays with the checkout
  fallback (`docs/design/package-session-paths.md`).
- `.agents/skills/` remains agent authoring guidance owned by bucket `docs`.
