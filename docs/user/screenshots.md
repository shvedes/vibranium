# Screenshots

Screenshots are basic by default, but somewhat powerful when needed. Don't sue me, KDE.

| Shortcut | Scope |
|---|---|
| ++super+shift+s++ | Screenshot: pick region, screen or window |

Pressing the shortcut opens a dimmed overlay with three icon-only buttons: region, entire screen and window. Buttons are clickable, or Tab / arrows + Enter. Region selection also supports a keyboard cursor with Space, arrows, Shift+arrows, and Enter.

Window selection lightly dims the screen and dims every other window harder still. The rectangles come from Hyprland's own IPC (`toplevels`, `at`/`size` and `workspace`), so they follow the compositor's layout; the window's border is included when Hyprland's `border_part_of_window` is on. The selected window is left un-dimmed through a window-shaped hole in the veil - the preview is the frozen frame captured before the picker appeared, and the window rectangles are frozen with it. The selected window gets an accent outline, the rest a muted one, both as thick as the compositor's border. The topmost window is selected when the selector opens, and a window stays selected as long as one exists. Tab / Shift+Tab cycle the selection; the arrow keys and J/I/K/L move to the nearest window in that direction (J left, L right, I up, K down, the same cluster Hyprland uses for window focus). Moving the pointer over a window selects it, while a stationary pointer never undoes a keyboard move. Clicking one, or pressing Enter/Space on the selected one, cuts that window out of a clean full-screen frame. Esc, q or a right-click cancels. The selector surface is gone before the frame is grabbed, so its dim layer never ends up in the shot, and the privacy dots stay hidden for the whole window flow so they cannot land in the image.

`vb-shell screenshots capture screen` and `vb-shell screenshots capture region` skip that overlay and capture immediately, with whatever is on screen left standing. Neither takes an exclusive surface claim, so an open menu is in the picture - which is the point when you are documenting a menu or an error. The region selector holds its dimming until the frame lands, so it cannot paint itself into the shot, and its exclusive keyboard focus cannot disturb the menu you are photographing.

To put a direct capture on `super+shift+s` itself, unbind the stock picker bind first (`hl.unbind(mainMod .. " + SHIFT + S")`); otherwise both bindings fire, the picker takes the flow, and the direct capture is refused. `Print` still opens the picker. The commented example in `data/skel/config/hypr/hyprland.conf.d/binds.lua` shows this.

`vb-shell screenshots capture window` skips the three-mode picker and opens the window selector directly; it exits 1 when there is no selectable window. Add `current` (`vb-shell screenshots capture window current`) to skip the selector as well and capture the focused window, including a fullscreen one. The focused-window query is asynchronous, so a missing window produces a notification rather than an immediate exit code.

`capture` also accepts `plain`, `copy` and `save` before the target, in any order: `plain` skips annotation, `copy` always copies to the clipboard, and `save` always writes a file, each regardless of the stored setting. They apply to `screen`, `region` and `window current`; the `window` selector uses the stored settings. For example, `vb-shell screenshots capture plain save screen` takes a clean shot and writes it to disk.

The picker overlay (`super+shift+s` by default) still takes an exclusive claim and dismisses open overlays before it appears. Use `capture screen` or `capture region` when you need them in the shot.

Because nothing is dismissed, anything open is recorded. Leave the pass and clipboard panels closed when you use it.

The picker captures one frozen frame with Quickshell screencopy and cuts the selected region, window or whole frame from that same frame with a Qt canvas, including at fractional display scales. The resulting PNG goes to `vb-core-screenshot --from-stdin` for the same save, annotation and clipboard delivery as a direct capture. That delivery-only path never captures or crops again. Clipboard images use Vibranium's Clipboard1 service and its `wl-copy` fallback.

With **Save to disk** on, a screenshot without auto-annotate is saved to `~/Pictures/Screenshots` (respects `XDG_PICTURES_DIR`) and its `file://` URI is copied to the clipboard, so file-aware targets paste the file and text targets paste the URI. Its notification carries **Annotate** and **Open** buttons: Annotate opens that file in the Media Player's editor, and Open hands it to the default viewer. With **Save to disk** off, the image itself is copied to the clipboard and kept only for the clipboard offer and the toast's actions, then removed when the toast expires without a choice. With auto-annotate, no final file is created up front: Save always writes to the screenshots folder while auto-annotate is on, and the clipboard offer still applies. Cancelling drops it silently. **Save to disk** is listed under **Auto-annotate** in the settings and is disabled while auto-annotate is on; the stored choice applies again once auto-annotate is turned off.

## Settings

*Vibranium Menu -> Settings -> Screenshots:*

| Setting | Options / notes |
|---|---|
| File type | `png` (default), `jpeg` |
| Notification | Notify when taking screenshots |
| Auto-annotate | Open the Media Player editor after every capture (see below) |
| Save to disk | On by default. Off = clipboard only. Listed under Auto-annotate and disabled while it is on, where Save always writes to the screenshots folder |
| Capture cursor | Include the cursor in the image |

JPEG quality and PPM are retired: the native encoder writes JPEG at its default quality, and no QML encoder writes PPM.

Clipboard images are normal Vibranium clipboard-history entries: their bytes are snapshotted to the clipboard cache for previewing, and they can be copied again and pinned. If `wl-copy` cannot publish the image data, Vibranium falls back to a local `file://` URI in the shell's own clipboard.

Screenshots and annotation are unavailable while the session is locked. Locking the session also closes any active picker, selector, capture, or annotation window.

## Annotation

Toggle **Auto-annotate** in the settings, and after every capture the Media Player opens with the screenshot loaded and the Edit dock active. The same player and editor are used for ordinary images; there is no separate fullscreen annotator anymore.

Tools: move, brush, line, eraser, arrow, elbow arrow, rectangle, ellipse, text, and blur.

| Key | Tool |
|---|---|
| ++h++ | Move |
| ++b++ | Brush |
| ++e++ | Eraser |
| ++l++ | Line |
| ++a++ | Arrow |
| ++n++ | Elbow arrow |
| ++g++ | Rectangle |
| ++o++ | Ellipse |
| ++t++ | Text |
| ++d++ | Blur |

`Ctrl+Z` / `Ctrl+Shift+Z` (or `Ctrl+Y`) undo/redo, `Ctrl+S` saves, `Ctrl+Shift+S` opens Save As, and `Ctrl+C` copies the edited image through `wl-copy`. Escape closes the open dialog or cancels an active crop. R restores the opening fit.

Text can be placed with a click or a drag box; the box height sets the text size. The dock provides colors, a custom HSV picker, pen and text size, Clear, undo/redo, rotation, Save, Save as, Copy, Reset all, and Done. The color palette is centered in the pane.

**Crop** is a full-width button below the color selectors. Press it to put a frame over the picture, drag the frame or any of its eight square handles, then press **Apply crop** (or the same full-width button again). The part outside the frame is cut away for the session: the view refits to the cropped area, annotations move with it, and Save/Copy export only that part. The frame itself is not drawn after it is applied. `Ctrl+Z` restores the uncropped view and its annotation state; `Ctrl+Shift+Z` reapplies it. **Reset all** also restores the full image.

Edited output is exported at source-document resolution. Monitor scale, preview zoom, and window placement do not reduce the saved image, and 90-degree rotation is applied while exporting.

`vb-shell screenshots annotate <absolute-path>` opens that image in the viewer's editor without changing the source. Save offers Save As, while Copy offers the current image. A directly opened source is never overwritten in place.

Starting a capture while an annotation is already open is allowed. The open Media Player session stays behind the capture; choosing **Annotate** on the new shot replaces it, including its unsaved edits, while Open or letting the toast expire leaves that session untouched.

Notifications come from the shell's own notification daemon, so the toast follows DND and fullscreen-hold rules like any other card. When auto-annotate is off, the toast also offers **Annotate** and **Open**; both work on the saved file or the clipboard-only temp.
