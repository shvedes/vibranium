# M16 target layout, themes and test retirement

M16 in #38 moves folder homes, extracts the shipped themes and retires the
legacy test path while keeping the permanent source-coupling guard.

## Target layout

| Home | Contents |
| --- | --- |
| `src/commands/` | Relocated `vb-*` commands and sourced `vb-lib-*` helpers (from `bin/`) |
| `src/ui-kit/Vibranium/Common/` | Relocated shared QML library (from `qml/Vibranium/Common`), preserving `Vibranium.Common.* 1.0` URIs |
| `src/ui-kit/Vibranium/Host/` | Generated `Vibranium.Host` staging target (`make -C src/lib/host stage-qml-plugin`, gitignored) |
| `shell/common/`, `shell/assets/`, `shell/scripts/` | Permanent shared shell home per decision 0002; `qs.*` URIs preserved |
| `data/{hypr,templates,skel,system}/` | Typed folders for Hyprland Lua, theme templates, user skel and system/install data (inventory in `m16-data-home-inventory.md`) |
| `docs/{design,decisions,archive}/` | Repository-only design/decision/archive records excluded from MkDocs per decision 0001 |
| `<module>/tests/` | Module-owned unit/component/contract targets; legacy paths retired |
| `tests/shell/`, `tools/test-runner/`, `tools/checks/` | Cross-module runner, generators, policy checks and fixtures |

Path constants, ownership/CODEOWNERS generators, size-ratchet lineage,
`vb-native` staging, package staging and generated units were updated together
with the moves; `tools/path-constants.conf` is the single relative-home
authority.

## Themes

- The 50 shipped themes live in `shvedes/vibranium-themes` (theme format 1);
  `packaging/themes.commit` is the single tracked pin read by CI, package
  builds, `vb-update-packages` and the checkout installer/updater through
  `tools/package/themes_pin.py` / `vb-lib-themes`.
- The meta package `vibranium` depends on `vibranium-themes`, and
  `Update Vibranium` builds/installs the same pinned theme set.
- Tyrian was removed in #56; decision 0008 records the 44-theme provenance
  exception, which is excluded from the initial package-publication plan
  (decision 0012 amendment).
- Manual `themes/` git clones are never replaced; fetches are shallow
  depth-1 pinned commits and swap only after validation.

## Legacy test path retirement

- `tools/checks/policy/legacy-suites/` is removed and module tests were moved
  into their owning module `tests/` trees; probes/fixtures live under
  `tests/shell/fixtures/`.
- `tools/checks/README.md`, `AGENTS.md`, CODEOWNERS and the generated catalog
  describe the current homes; policy checks remain in the policy plane.
- The permanent source-coupling guard remains active with **2,511** explicitly
  ledgered exemptions from migrated contract/static suites. Retiring those
  requires converting the remaining source-text assertions into behavior
  tests; it is the recorded follow-up per #35 §3.6.

## Package-only restored features

Package installs preserve the editor theme integration through package
paths: `packaging/alpm/*.hook` ships under `/usr/share/libalpm/hooks/` and
calls the fixed-subcommand `/usr/libexec/vibranium/vb-libalpm-hook <action>`
(fixed editor allowlist, active session user derived from logind, sanitized
environment), while `extras/vscode` is staged under
`/usr/share/vibranium/extras/vscode` for `vb-libalpm-editor-theme`. The
checkout `su-bridge`/policy path is not staged; checkout installers and
`data/system/systemd/user/` units remain on the checkout fallback path per
decisions 0010/0012. The Spotify and Discord hooks and their patch commands
are removed completely; only the editor theme hooks remain.

## Verification

- Policy and generated checks pass on the M16 head: manifest, catalog,
  AGENTS, CODEOWNERS, ownership, size ratchet, source coupling, qmllint and
  architecture checks.
`shell-composition/contract/package-paths` passes 146 assertions including
  staged hooks/helper and editor-theme copying from package roots;
  `package-privilege` passes 27 assertions including the new fixed helper.
- Relocated contract suites pass: `shell-generation`, `themes-pin`,
  `package-update`, `themes` and the M15 module selection (see
  `m15-large-file-splits.md`).
- Headless boundaries: compositor-dependent targets return `BLOCK`; live
  compositor, session and package-provider VM behavior remain VM-session
  verification per decision 0013.
