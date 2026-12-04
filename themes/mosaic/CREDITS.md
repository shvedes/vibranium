# Mosaic - wallpaper credits

Five wallpapers sourced from Wikimedia Commons (real photographs of gold
mosaic / Byzantine tiles / Islamic gold tiles / gold leaf / dark tesserae on
dark). All freely licensed; no non-free or copyright-restricted material;
attribution below. Warm gold + dark, no bright clashing colors.
These are five new sources, different from any previously used here.

Graded for this dark palette (background `#120C0E`): resized to 3840x2160
(fill, `^`) + center-crop, darkened, slightly desaturated, tinted toward
`#120C0E`, exported JPEG q92. **No vignette; flat edges.**

Grading command (ImageMagick 7), applied to each source, no vignette:

```
magick SRC -colorspace sRGB \
  -resize 3840x2160^ -gravity center -extent 3840x2160 +repage \
  -modulate 82,85,100 -fill '#120C0E' -colorize 12 -strip -quality 92 DST
```

- `-modulate 82,85,100`: brightness -18% (darken), saturation -15% (slight
  desaturate), hue unchanged.
- `-fill '#120C0E' -colorize 12`: 12% uniform blend toward `#120C0E` (tint;
  applied evenly to the whole frame, NOT a vignette).
- `-quality 92`: JPEG q92. No `-vignette`. No other processing.

Prefer Public domain / CC0; CC-BY-SA / CC-BY sources are attributed below and
share-alike applies to derivatives. Attribution retained even where not
strictly required. Derivatives of CC-BY-SA works keep the same license;
derivatives of CC-BY works keep attribution; CC0 sources need none.

| File | Source (Wikimedia Commons) | Subject | Author / Artist | License | License URL | Changes |
| --- | --- | --- | --- | --- | --- | --- |
| `01-mosaic-bg.jpg` | [Basilica of Sant'Apollinare in Classe - Mosaic.jpg](https://commons.wikimedia.org/wiki/File:Basilica_of_Sant%27Apollinare_in_Classe_-_Mosaic.jpg) | Byzantine gold mosaic apse, Basilica of Sant'Apollinare in Classe, Ravenna, Italy (gold mosaic / Byzantine tiles) | Gleb Simonov | CC0 | <http://creativecommons.org/publicdomain/zero/1.0/deed.en> | resized 3840x2160^ + center-crop, darkened, slightly desaturated, tinted `#120C0E`, JPEG q92, no vignette |
| `02-mosaic-bg.jpg` | [British Museum The Islamic world Gold on glass Syria 1 21022019 7567.jpg](https://commons.wikimedia.org/wiki/File:British_Museum_The_Islamic_world_Gold_on_glass_Syria_1_21022019_7567.jpg) | gold-on-glass tile, Ma'arrat al-Numan, Syria, 900-1000 CE (gold leaf inside glass; British Museum "The Islamic world"; gold tile, warm + dark) | Vassil | CC0 | <http://creativecommons.org/publicdomain/zero/1.0/deed.en> | resized 3840x2160^ + center-crop, darkened, slightly desaturated, tinted `#120C0E`, JPEG q92, no vignette |
| `03-mosaic-bg.jpg` | [Gold Leaf Close Up.jpg](https://commons.wikimedia.org/wiki/File:Gold_Leaf_Close_Up.jpg) | Pure gold leaf, focus-stacked close-up (gold leaf) | Tim Denholm | CC BY 4.0 | <https://creativecommons.org/licenses/by/4.0> | resized 3840x2160^ + center-crop, darkened, slightly desaturated, tinted `#120C0E`, JPEG q92, no vignette |
| `04-mosaic-bg.jpg` | [Mural mosaic fragment-H266-P9020789-black.jpg](https://commons.wikimedia.org/wiki/File:Mural_mosaic_fragment-H266-P9020789-black.jpg) | Mural mosaic fragment, black + dark tesserae on dark/black ground (dark tesserae on dark) | Rama | CC BY-SA 3.0 fr | <https://creativecommons.org/licenses/by-sa/3.0/fr/deed.en> | resized 3840x2160^ + center-crop, darkened, slightly desaturated, tinted `#120C0E`, JPEG q92, no vignette |
| `05-mosaic-bg.jpg` | [Mosaic with a gold background. La Daurade, Toulouse, 5th century. Calvet Museum.jpeg](https://commons.wikimedia.org/wiki/File:Mosaic_with_a_gold_background._La_Daurade,_Toulouse,_5th_century._Calvet_Museum.jpeg) | 5th-century mosaic fragment, gold background with black + red tesserae, La Daurade, Toulouse, Calvet Museum (gold mosaic); grading removes clashing, output warm gold + dark | Ismoon | CC BY-SA 4.0 | <https://creativecommons.org/licenses/by-sa/4.0> | resized 3840x2160^ + center-crop, darkened, slightly desaturated, tinted `#120C0E`, JPEG q92, no vignette |

License texts: CC0 <http://creativecommons.org/publicdomain/zero/1.0/deed.en>;
CC BY 4.0 <https://creativecommons.org/licenses/by/4.0>;
CC BY-SA 3.0 fr <https://creativecommons.org/licenses/by-sa/3.0/fr/deed.en>;
CC BY-SA 4.0 <https://creativecommons.org/licenses/by-sa/4.0>.
