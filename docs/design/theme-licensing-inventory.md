# Theme notice and licensing inventory (extraction record)

**Status:** Repository-only record of the M16 theme extraction, not a new
decision and not a release gate sign-off. All 50 shipped themes now live in
[`shvedes/vibranium-themes`](https://github.com/shvedes/vibranium-themes),
which declares `theme_format=1` (`THEME_FORMAT`, decision 0009 §4). This page
collects only facts stated in the per-theme `CREDITS.md` files and the captured
theme fixture at extraction time. No licence terms are inferred for themes
without notice files. The 44-theme provenance/licence gap below remains
documented, but theme licensing/provenance is excluded from the initial
package-publication plan (decision 0008 amendment, decision 0012 amendment).

See [0008 — Licensing, inbound terms and package metadata](../decisions/0008-licensing-and-inbound-terms.md),
[0009 — Runtime layout, installation and rollback](../decisions/0009-runtime-install-and-rollback.md),
[0012 — Package publication, update flow and dependencies](../decisions/0012-package-publication-and-updates.md)
and [0001 — Documentation publication](../decisions/0001-docs-publication.md)
for the accepted contracts (repository-only, excluded from the MkDocs site).

## Source of facts

Six of the 50 extracted themes carry `<name>/CREDITS.md` in `vibranium-themes`: `impasto`,
`kintsugi`, `lapis`, `lollipop`, `mosaic`, `verdigris`. Each table
below transcribes the licence column and attribution/source facts of those
files verbatim in substance; `CREDITS.md` remains the authoritative notice and
must be shipped alongside the wallpapers it covers (0008 §2–§3).

The fixture `shell/common/tests/contract/fixtures/themes-golden.json`
captures the 50 directory names, every regular file's relative path, byte size
and MD5, plus the parsed text of `theme.info`, `colors.list` and `neovim.lua`.
It is regenerated from a `vibranium-themes` checkout with
`python3 shell/common/tests/contract/gen_themes_fixture.py --themes-dir <checkout>`
(or `VB_THEMES_DIR`) and pinned by MD5 in
`shell/common/tests/contract/themes-test.py`, so the static suite
asserts the same invariants without reading a live themes tree.

## Themes with source-provided notices

| Theme | Files | Licence terms stated per file in `CREDITS.md` | Attribution / source facts |
| --- | --- | --- | --- |
| `impasto` | `01-impasto-bg.jpg` … `05-impasto-bg.jpg` (5) | Public domain (stated: "No attribution is legally required; sources listed for honesty") | Graded Wikimedia Commons oil paintings: van Gogh (1889, 1888), Clara Peeters (1615), Frans Snyders (17th c.), Henri Fantin-Latour (1870) |
| `kintsugi` | `01-kintsugi-bg.jpg` … `05-kintsugi-bg.jpg` (5) | CC BY-SA 4.0 (all 5) | D-Kuru (4 files), Haragayato (1 file); Wikimedia Commons; license text <https://creativecommons.org/licenses/by-sa/4.0>; graded and share-alike noted |
| `lapis` | `01-lapis-bg.jpg` … `05-lapis-bg.jpg` (5) | CC BY-SA 4.0 (`01`, `02`, `05`), CC BY-SA 2.5 (`03`), CC BY 2.0 (`04`) | Kplans, HappyDonkey64, Hannes Grobe, James St. John, PapiPijuan; Wikimedia Commons; modifications (resize/darken/desaturate/tint) documented; "CC-BY-SA adapted images are shared under the same license" |
| `lollipop` | `01-lollipop-bg.jpg` … `05-lollipop-bg.jpg` (5) | "None needed / CC0-1.0" (all 5, procedural original art; "No third-party assets, no copyrighted material, no license restrictions, no attribution required") | Generated SVG → JPEG procedural art, no external sources; attribution column: None |
| `mosaic` | `01-mosaic-bg.jpg` … `05-mosaic-bg.jpg` (5) | CC0 (`01`, `02`), CC BY 4.0 (`03`), CC BY-SA 3.0 fr (`04`), CC BY-SA 4.0 (`05`) | Gleb Simonov, Vassil, Tim Denholm, Rama, Ismoon; Wikimedia Commons; grading command and changes documented; derivatives of CC BY-SA keep the same licence |
| `verdigris` | `01-verdigris-bg.jpg` … `05-verdigris-bg.jpg` (5) | CC0 (`01`, `03`, `04`, `05`), CC BY-SA 3.0 de (`02`) | Whythealgarve, Alchemist-hp, Poliphilo, Heisenbergsrevengence, Alex Liivet; Wikimedia Commons; grading documented; share-alike applies to CC BY-SA derivatives |
## Themes without source-provided notices

The remaining 44 shipped themes have **no `CREDITS.md`** and no per-file
provenance or licence statement in the repository:

`antix`, `biscuit`, `catppuccin-frappe`, `catppuccin-latte`,
`catppuccin-macchiato`, `catppuccin-mocha`, `deep-forest`, `demon`, `dracula`,
`everforest-hard`, `everforest-medium`, `everforest-soft`, `evergarden`,
`gray`, `gruvbox-hard`, `gruvbox-light`, `gruvbox-medium`, `gruvbox-soft`,
`kanagawa-dragon`, `kanagawa-wave`, `kanso`, `kihciahken`, `last-call`, `lumon`,
`lush`, `nightfox`, `nightfox-carbonfox`, `nightfox-nordfox`,
`nightfox-terafox`, `onedark-dark`, `onedark-ember`, `onedark-frost`,
`osaka-jade`, `osaka-light`, `osaka-osaka`, `osaka-solarized`, `paper`,
`ristretto`, `rosepine`, `rosepine-dawn`, `rosepine-moon`, `tokyonight-moon`,
`tokyonight-night`, `vibranium`.

Their wallpaper licences are **undocumented**, not "GPL" and not "CC0". Any
licence inventory attached to a published themes package must derive those
facts from source provenance first; 0008 §3 requires every theme's
`CREDITS.md` and a themes-package license/notice index. Note that
`ristretto/backgrounds/nathan-dumlao-tA90pRfL2gM-unsplash.jpg` and
`nightfox-carbonfox/backgrounds/earth_from_the_orion.jpg` name
third-party photographers in their filenames without a notice file, which is
an explicit provenance gap rather than evidence of a licence.

## Packaging and format compatibility status

- All 50 themes were extracted to `shvedes/vibranium-themes` (commit
  `48f6ba9` on top of the repository's `f37036d` history), replacing its 14
  older theme copies with the current 50; no force push was used.
- The themes repository declares `theme_format=1` in `THEME_FORMAT` and
  documents the 44-theme provenance/licence gap in `PROVENANCE.md` and
  `README.md`, per decision 0009 §4 ("Theme format versioning is declared by
  the themes package").
- `packaging/vibranium-themes/PKGBUILD` stages the external themes source
  (`VB_THEMES_DIR` / `--themes-dir`, default `themes/`) and sets
  `theme_format=1` in the staged `usr/share/vibranium/themes/THEME_FORMAT`.
  Its `license=` metadata names the known licenses from the six `CREDITS.md`
  themes plus `LicenseRef-Public-Domain` (impasto), `LicenseRef-CC-BY-SA-3.0-FR`
  (mosaic French port), and `LicenseRef-Undocumented` for the remaining 44.
  The package installs `packaging/vibranium-themes/NOTICE` as
  `/usr/share/licenses/vibranium-themes/NOTICE`, explaining those custom
  references and pointing to the per-theme `CREDITS.md` files. The
  44-theme notice gap remains documented, but it is not a publication gate
  for the initial GitHub Releases channel (decisions 0008 and 0012
  amendments).
- The format-1 contract asserted by
  `shell/common/tests/contract/themes-test.py` is the three required
  components in `docs/understanding/making-your-own-theme.md`
  (`colors.list`, `theme.info` with `FAMILY`/`VARIANT`/`LIGHT`, and at least
  one image in `backgrounds/`), the 14-color palette and the
  `data/templates/*.tpl` render set.
