# Theme notice and licensing inventory (prep record)

**Status:** Repository-only preparation record, not a new decision and not a
release gate sign-off. It collects only facts stated in the repository's
per-theme `CREDITS.md` files and the captured theme fixture. No licence terms
are inferred for themes without notice files, and no package metadata is
changed here.

See [0008 — Licensing, inbound terms and package metadata](../decisions/0008-licensing-and-inbound-terms.md),
[0009 — Runtime layout, installation and rollback](../decisions/0009-runtime-install-and-rollback.md),
[0012 — Package publication, update flow and dependencies](../decisions/0012-package-publication-and-updates.md)
and [0001 — Documentation publication](../decisions/0001-docs-publication.md)
for the accepted contracts (repository-only, excluded from the MkDocs site).

## Source of facts

Seven of the 51 shipped themes carry `themes/<name>/CREDITS.md`: `impasto`,
`kintsugi`, `lapis`, `lollipop`, `mosaic`, `tyrian`, `verdigris`. Each table
below transcribes the licence column and attribution/source facts of those
files verbatim in substance; `CREDITS.md` remains the authoritative notice and
must be shipped alongside the wallpapers it covers (0008 §2–§3).

The fixture `tools/checks/policy/legacy-suites/static/fixtures/themes-golden.json`
captures the 51 directory names, every regular file's relative path, byte size
and MD5, plus the parsed text of `theme.info`, `colors.list` and `neovim.lua`.
It is regenerated with
`python3 tools/checks/policy/legacy-suites/static/gen_themes_fixture.py` and
pinned by MD5 in `tools/checks/policy/legacy-suites/static/themes.py`, so the
static suite asserts the same invariants without reading the live `themes/`
tree.

## Themes with source-provided notices

| Theme | Files | Licence terms stated per file in `CREDITS.md` | Attribution / source facts |
| --- | --- | --- | --- |
| `impasto` | `01-impasto-bg.jpg` … `05-impasto-bg.jpg` (5) | Public domain (stated: "No attribution is legally required; sources listed for honesty") | Graded Wikimedia Commons oil paintings: van Gogh (1889, 1888), Clara Peeters (1615), Frans Snyders (17th c.), Henri Fantin-Latour (1870) |
| `kintsugi` | `01-kintsugi-bg.jpg` … `05-kintsugi-bg.jpg` (5) | CC BY-SA 4.0 (all 5) | D-Kuru (4 files), Haragayato (1 file); Wikimedia Commons; license text <https://creativecommons.org/licenses/by-sa/4.0>; graded and share-alike noted |
| `lapis` | `01-lapis-bg.jpg` … `05-lapis-bg.jpg` (5) | CC BY-SA 4.0 (`01`, `02`, `05`), CC BY-SA 2.5 (`03`), CC BY 2.0 (`04`) | Kplans, HappyDonkey64, Hannes Grobe, James St. John, PapiPijuan; Wikimedia Commons; modifications (resize/darken/desaturate/tint) documented; "CC-BY-SA adapted images are shared under the same license" |
| `lollipop` | `01-lollipop-bg.jpg` … `05-lollipop-bg.jpg` (5) | "None needed / CC0-1.0" (all 5, procedural original art; "No third-party assets, no copyrighted material, no license restrictions, no attribution required") | Generated SVG → JPEG procedural art, no external sources; attribution column: None |
| `mosaic` | `01-mosaic-bg.jpg` … `05-mosaic-bg.jpg` (5) | CC0 (`01`, `02`), CC BY 4.0 (`03`), CC BY-SA 3.0 fr (`04`), CC BY-SA 4.0 (`05`) | Gleb Simonov, Vassil, Tim Denholm, Rama, Ismoon; Wikimedia Commons; grading command and changes documented; derivatives of CC BY-SA keep the same licence |
| `verdigris` | `01-verdigris-bg.jpg` … `05-verdigris-bg.jpg` (5) | CC0 (`01`, `03`, `04`, `05`), CC BY-SA 3.0 de (`02`) | Whythealgarve, Alchemist-hp, Poliphilo, Heisenbergsrevengence, Alex Liivet; Wikimedia Commons; grading documented; share-alike applies to CC BY-SA derivatives |
| `tyrian` | `01-tyrian-bg.jpg` … `05-tyrian-bg.jpg` (5) | **UNRESOLVED:** all 5 rows say CC0 (`01`, `03`, `04`), Public domain (`05`) or "no attribution required" (`02`, procedural original art), while the prose header also mentions "**CC BY-SA 4.0** where noted (attribution in the row; share-alike applies to the image)" | Natural East Lothian, Slashme, AugustLam (Wikimedia Commons), plus one procedural original |

### The `tyrian` ambiguity

0008 §3 explicitly calls out this conflict: "`Resolve the `tyrian` prose
ambiguity from its credits rows before extraction`". The row-level facts list
CC0, Public domain and original art only, with no CC BY-SA row; the prose
mentions CC BY-SA 4.0 with no row identifying which image it would cover. This
inventory does **not** resolve the conflict by picking either reading. Until a
maintainer decision amends `themes/tyrian/CREDITS.md`, `tyrian` must not be
assigned CC BY-SA terms or a different package licence on the strength of this
prep record.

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
`themes/ristretto/backgrounds/nathan-dumlao-tA90pRfL2gM-unsplash.jpg` and
`themes/nightfox-carbonfox/backgrounds/earth_from_the_orion.jpg` name
third-party photographers in their filenames without a notice file, which is
an explicit provenance gap rather than evidence of a licence.

## Packaging and format compatibility status

- `packaging/vibranium-themes/PKGBUILD` still declares
  `license=('GPL-3.0-or-later')` and is **not modified** here. 0008 §4 holds
  release/publication until the root `LICENSE`, notice files and package
  `license=` metadata are in place; 0012 §1 keeps publication on hold. Local
  `makepkg` development builds are unaffected.
- 0009 §4 states "Theme format versioning is declared by the themes package"
  and requires compatibility ranges for Qt/Quickshell/Hyprland in packages.
  Neither 0008 nor 0009 defines a theme format version number or schema, so no
  format-version field or compatibility metadata is invented here. The
  currently asserted format contract is the three required components in
  `docs/understanding/making-your-own-theme.md` (`colors.list`, `theme.info`
  with `FAMILY`/`VARIANT`/`LIGHT`, and at least one image in `backgrounds/`),
  the 14-color palette and the `default/themed/*.tpl` render set checked by
  `tools/checks/policy/legacy-suites/static/themes.py`. Declaring a version
  remains with the themes package when packaging rollout proceeds.
