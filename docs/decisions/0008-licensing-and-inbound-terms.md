# 0008 — Licensing, inbound terms and package metadata

**Status:** Accepted (Phase 1, 2026-12-30)

## Context

The repository has no root `LICENSE`; the only GPL-3 text is
`.github/LICENSE`. Six themes carry `CREDITS.md` (`kintsugi`, `lapis`,
`mosaic`, `verdigris`, `impasto`, `lollipop`), with CC BY-SA rows
in four (`kintsugi`, `lapis`, `mosaic`, `verdigris`). Third-party assets include
the yt-music solver (`src/apps/yt-music/assets/decipher_solver.js`,
Unlicense/MIT/ISC), search-engine logos (`shell/assets/search-engines/`,
Apache-2.0/PD with trademark caveats) and the Canvas font
(`src/apps/canvas/qml/Canvas/assets/PatrickHand-Regular.ttf` with adjacent
`OFL.txt`, SIL OFL 1.1). No package metadata exists yet.

## Decision

1. **Project code is GPL-3.0-or-later.** Copy `.github/LICENSE` to the root
   `LICENSE` when packaging work starts, install it as
   `/usr/share/licenses/vibranium/LICENSE`, and declare
   `license=('GPL-3.0-or-later')` in the core/daemon/shell/apps packages.
2. **Inbound assets keep their own terms.** Do not relicense or strip
   notices: ship the yt-music solver notice, the search-engine README and
   Apache license copy, and the Canvas `OFL.txt` with their packages. The
   Canvas font remains in the apps package, not the themes package.
3. **Themes ship as a separately licensed package.** Keep each theme's
   `CREDITS.md` and add a themes-package license/notice index; CC BY-SA,
   CC BY, CC0 and PD components remain identified per file/theme. The
   `vibranium` meta package always depends on the same themes package, and
   `Update Vibranium` updates both together.
4. **Licensing gates release, not local proof.** Local `makepkg` builds for
   development may proceed, but publishing packages waits until the root
   license, notice files and package `license=` metadata are in place.
   **Accepted M16 exception:** the 50 shipped themes (50, no Tyrian — its
   removal was an earlier maintainer decision, #56) were extracted to
   [`shvedes/vibranium-themes`](https://github.com/shvedes/vibranium-themes)
   with `theme_format=1`, even though only 6 carry `CREDITS.md`. The other
   44 themes have no per-file provenance or licence statement; that gap is
   explicitly documented in the themes repository (`PROVENANCE.md`,
   `README.md`) and in
   [`theme-licensing-inventory.md`](../design/theme-licensing-inventory.md).
   Theme extraction for development/CI does not violate this gate; **public
   publication of the `vibranium-themes` package stays on hold** until a
   license/notice index covers all 50 themes (decision 0012 §1).

## Consequences

- Local packaging and the Text Editor pilot can proceed without a legal
  blocker; public distribution has an explicit, checkable metadata baseline.
- All third-party terms and attribution files remain alongside the assets
  they cover; reviewers can verify a package's license inventory from the
  repository.

## Amendment — theme notice index outside the package publication plan (2027-01-02)

The project owner excluded theme licensing/provenance work from the package
CI/CD plan. The 44-theme notice gap documented in Decision 4 and in
[`theme-licensing-inventory.md`](../design/theme-licensing-inventory.md) stays
on record, but the themes-package license/notice index is not a gate for the
initial GitHub Releases package channel. Per-theme `CREDITS.md` files and
other third-party notices continue to ship unchanged; the themes package
declares the known licences with explicit `LicenseRef-Undocumented` metadata
and installs a package notice file explaining the custom references. Revisit
a full notice index only if publication scope expands beyond this channel.
This supersedes the publication hold sentence in Decision 4 for that channel.
