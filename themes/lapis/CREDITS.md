# Lapis - wallpaper credits

Five wallpapers sourced from Wikimedia Commons; no non-free or
copyright-restricted material; every source is under a free license.
All are real photographs of lapis lazuli (deep blue, with gold pyrite), gold,
or a deep blue night sky. Originals are graded for this dark lapis palette:
resized to 3840x2160 (fill) + center-cropped, darkened, slightly desaturated,
tinted toward `#0A1020`, no vignette / no edge-darkening (flat edges),
re-encoded JPEG q92. CC-BY / CC-BY-SA sources are listed with author +
license for attribution and share-alike. Sources listed for honesty.

| File | Source | Author | License | Source URL | License URL |
| --- | --- | --- | --- | --- | --- |
| `01-lapis-bg.jpg` | Lapis lazuli, Smithsonian Objects of Wonder.jpg | Kplans | CC BY-SA 4.0 | <https://commons.wikimedia.org/wiki/File:Lapis_lazuli,_Smithsonian_Objects_of_Wonder.jpg> | <https://creativecommons.org/licenses/by-sa/4.0/> |
| `02-lapis-bg.jpg` | Lapis Lazuli at Natural History Museum Washington D.C.jpg | HappyDonkey64 | CC BY-SA 4.0 | <https://commons.wikimedia.org/wiki/File:Lapis_Lazuli_at_Natural_History_Museum_Washington_D.C.jpg> | <https://creativecommons.org/licenses/by-sa/4.0/> |
| `03-lapis-bg.jpg` | Lapis-lazuli hg.jpg (lapis lazuli with pyrite, Afghanistan) | Hannes Grobe | CC BY-SA 2.5 | <https://commons.wikimedia.org/wiki/File:Lapis-lazuli_hg.jpg> | <https://creativecommons.org/licenses/by-sa/2.5/> |
| `04-lapis-bg.jpg` | Gold nugget (Australia) 4 (16848647509).jpg | James St. John | CC BY 2.0 | <https://commons.wikimedia.org/wiki/File:Gold_nugget_(Australia)_4_(16848647509).jpg> | <https://creativecommons.org/licenses/by/2.0/> |
| `05-lapis-bg.jpg` | A Very Dark Blue Night Sky.jpg | PapiPijuan | CC BY-SA 4.0 | <https://commons.wikimedia.org/wiki/File:A_Very_Dark_Blue_Night_Sky.jpg> | <https://creativecommons.org/licenses/by-sa/4.0/> |

## Modifications

Each output is derived from the listed original with ImageMagick:
`-resize 3840x2160^ -gravity center -extent 3840x2160`, darken
(`-evaluate multiply 0.82`), slight desaturate (`-modulate 100,85`), tint
toward `#0A1020` (`-colorize 12`), no vignette / no edge-darkening layer
(flat edges), output JPEG quality 92. CC-BY-SA adapted images are shared
under the same license.
