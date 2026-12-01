# Screenshots

Screenshots are basic by default, but somewhat powerful when needed. Don't sue me, KDE.

| Shortcut | Scope |
|---|---|
| ++super+shift+s++ | Screenshot: pick region, screen or window |

Pressing the shortcut opens a dimmed overlay with three icon-only buttons: region, entire screen and window. Buttons are clickable, or Tab / arrows + Enter. Region selection also supports a keyboard cursor with Space, arrows, Shift+arrows, and Enter.

Window selection lightly dims the screen and dims every other window harder still. The rectangles come from Hyprland's own IPC (`toplevels`, `at`/`size` and `workspace`), so they follow the compositor's layout; the window's border is included when Hyprland's `border_part_of_window` is on. The selected window is left un-dimmed through a window-shaped hole in the veil - the preview is the real compositor output, not a copy. The selected window gets an accent outline, the rest a muted one, both as thick as the compositor's border. The topmost window is selected when the selector opens, and a window stays selected as long as one exists. Tab / Shift+Tab cycle the selection; the arrow keys and J/I/K/L move to the nearest window in that direction (J left, L right, I up, K down, the same cluster Hyprland uses for window focus). Moving the pointer over a window selects it, while a stationary pointer never undoes a keyboard move. Clicking one, or pressing Enter/Space on the selected one, cuts that window out of a clean full-screen frame. Esc, q or a right-click cancels. The selector surface is gone before the frame is grabbed, so its dim layer never ends up in the shot, and the privacy dots stay hidden for the whole window flow so they cannot land in the image.

`vb-shell screenshots capture screen` and `vb-shell screenshots capture region` skip that overlay and capture immediately, with whatever is on screen left standing. Neither takes an exclusive surface claim, so an open menu is in the picture - which is the point when you are documenting a menu or an error. The region selector holds its dimming until the frame lands, so it cannot paint itself into the shot, and its exclusive keyboard focus cannot disturb the menu you are photographing.

To put a direct capture on `super+shift+s` itself, unbind the stock picker bind first (`hl.unbind(mainMod .. " + SHIFT + S")`); otherwise both bindings fire, the picker takes the flow, and the direct capture is refused. `Print` still opens the picker. The commented example in `config/hypr/hyprland.conf.d/binds.lua` shows this.

`vb-shell screenshots capture window` skips the three-mode picker and opens the window selector directly; it exits 1 when there is no selectable window. Add `current` (`vb-shell screenshots capture window current`) to skip the selector as well and capture the focused window, including a fullscreen one. The focused-window query is asynchronous, so a missing window produces a notification rather than an immediate exit code.

`capture` also accepts `plain`, `copy` and `save` before the target, in any order: `plain` skips the annotator, `copy` always copies to the clipboard, and `save` always writes a file, each regardless of the stored setting. They apply to `screen`, `region` and `window current`; the `window` selector uses the stored settings. For example, `vb-shell screenshots capture plain save screen` takes a clean shot and writes it to disk.

The picker overlay (`super+shift+s` by default) still takes an exclusive claim and dismisses open overlays before it appears. Use `capture screen` or `capture region` when you need them in the shot.

Because nothing is dismissed, anything open is recorded. Leave the pass and clipboard panels closed when you use it.

Capture uses Quickshell screencopy for the frozen frame and Qt for PNG/JPEG encoding. ImageMagick performs the exact physical-pixel crop for selected regions, and `wl-copy` offers the finished image as raw `image/png` data, transcoding JPEG captures on the way out so browsers and Electron apps accept the paste. Region selection crops the same pre-overlay frame the user selected, including at fractional display scales.

With **Save to disk** on, a screenshot without auto-annotate is saved to `~/Pictures/Screenshots` (respects `XDG_PICTURES_DIR`) and copied to the clipboard. Its notification carries **Annotate** and **Open** buttons: Annotate opens the editor on that file, and Open hands it to the default viewer. With **Save to disk** off, it is kept only for the clipboard offer and the toast's actions, then removed when the toast expires without a choice. With auto-annotate, no final file is created up front: Save always writes to the screenshots folder while auto-annotate is on, and the clipboard offer still applies. Cancelling drops it silently. **Save to disk** is listed under **Auto-annotate** in the settings and is disabled while auto-annotate is on; the stored choice applies again once auto-annotate is turned off.

## Settings

*Vibranium Menu -> Settings -> Screenshots:*

| Setting | Options / notes |
|---|---|
| File type | `png` (default), `jpeg` |
| Notification | Notify when taking screenshots |
| Auto-annotate | Open the annotation overlay after every capture (see below) |
| Save to disk | On by default. Off = clipboard only. Listed under Auto-annotate and disabled while it is on, where Save always writes to the screenshots folder |
| Capture cursor | Include the cursor in the image |

JPEG quality and PPM are retired: the native encoder writes JPEG at its default quality, and no QML encoder writes PPM.

Clipboard images are normal Vibranium clipboard-history entries: their bytes are snapshotted to the clipboard cache for previewing, and they can be copied again and pinned. If `wl-copy` cannot publish the image data, Vibranium falls back to a local `file://` URI in the shell's own clipboard.

Screenshots and annotation are unavailable while the session is locked. Locking the session also closes any active picker, selector, capture, or annotator.

## Annotation

Toggle **Auto-annotate** in the settings, and after every capture the native annotation overlay opens with the screenshot loaded: a dimmed fullscreen overlay with the shot centered and a floating tool panel at the bottom.

Tools: brush, line, eraser, arrow, elbow arrow, rectangle, ellipse, text, pixelate, crop, select, undo, and redo.

| Key | Tool |
|---|---|
| ++b++ | Brush |
| ++e++ | Eraser |
| ++l++ | Line |
| ++a++ | Arrow |
| ++n++ | Elbow arrow |
| ++g++ | Rectangle |
| ++o++ | Ellipse |
| ++t++ | Text |
| ++d++ | Pixelate |
| ++c++ | Crop |
| ++v++ | Select (move placed strokes, ++del++ removes) |
| ++u++ / ++r++ | Undo / redo |

`Ctrl+Z` / `Ctrl+Shift+Z` (or `Ctrl+Y`) undo/redo. `Ctrl+S` saves, and `Ctrl+C` copies the current image as raw image data through `wl-copy`. Enter applies the staged crop as a resizable frame. Escape walks back through text, crop, selection, the discard guard, and finally close.

Text can be placed with a click or an aspect-locked drag box; the box height sets the text size. The toolbar provides colors, pen width, tools, Clear all, Copy, Save, rotation, and Cancel. Tool buttons and color swatches support Return or Space; the pen-width slider uses arrow keys and Page Up/Down. Wheel zooms, middle-drag pans, and `0` restores the opening view. The annotator opens one wheel step zoomed out.

Edited output is exported at source-document resolution. Monitor scale, preview zoom, and window placement do not reduce the saved image. Crop and 90-degree rotation are applied during export.

`vb-shell screenshots annotate <absolute-path>` opens an existing image without changing it. Save opens Save As, while Copy offers the current image. A directly opened source is never overwritten in place.

Notifications come from the shell's own notification daemon, so the toast follows DND and fullscreen-hold rules like any other card. When auto-annotate is off, the toast also offers **Annotate** and **Open**; both work on the saved file or the clipboard-only temp.
