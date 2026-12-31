#!/bin/bash
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../../.. && pwd)"
  export VB_REPO_ROOT
fi
# Suite: paint-contract - the parts of Paint that are wiring rather than
# behavior: the module declaration, the AppHost allowlist and IPC closures, the
# desktop entry and upgrade migration, and the shared components it reuses.
#
# The qml suite drives the real surface and window; the JS suites drive the
# model and tools. This one catches the defects those cannot see: a qmldir
# entry that points at the wrong type, an app row with no dispatch closure, a
# desktop entry that opens the wrong verb, or a pixel path that silently falls
# back to Qt's broken putImageData.

source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"

t_init "paint-contract" "Paint registration, allowlist, desktop integration and shared components"

require_tools awk sed grep sort wc cut

PAINT="$VIBRANIUM_DIR/src/apps/paint/qml/Paint"
QMLDIR="$PAINT/qmldir"
VB_SHELL="$VIBRANIUM_DIR/src/commands/vb-shell"
CATALOG="$VIBRANIUM_DIR/src/commands/vb-shell"
APPEARANCE="$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Core/theme/Appearance.js"
PICKER="$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/ColorPicker.qml"
PALETTE="$SHELL_DIR/common/image/CanvasTheme.js"
SLIDER="$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/SliderRow.qml"
DESKTOP="$VIBRANIUM_DIR/src/apps/paint/share/org.vibranium.Paint.desktop"
MIGRATION="$VIBRANIUM_DIR/migrations/1798900000.sh"

t_section "the module and its public types"
t_file "the paint qmldir exists" "$QMLDIR"
t_contains "it declares the paint module" "module Paint" "$(<"$QMLDIR")"

DECLARED="$(awk '$1 == "singleton" { print $2 } $1 != "singleton" && NF && $1 != "module" { print $1 }' "$QMLDIR" | LC_ALL=C sort | paste -sd' ' -)"
t_eq "the qmldir declares exactly the seven public types" \
  "Exec Icons PaintController PaintSurface PaintWindow Paths ShellState" "$DECLARED"
t_eq "every entry is version 1.0" "0" \
  "$(awk '$1 == "singleton" && $3 != "1.0" { n++ } $1 != "singleton" && NF && $1 != "module" && $2 != "1.0" { n++ } END { print n + 0 }' "$QMLDIR")"

for file in PaintController PaintSurface PaintWindow; do
  t_file "$file.qml exists" "$PAINT/$file.qml"
done
t_eq "the four shim singletons are the only singletons" \
  "singleton Paths 1.0 Paths.qml
singleton ShellState 1.0 ShellState.qml
singleton Exec 1.0 Exec.qml
singleton Icons 1.0 Icons.qml" \
  "$(grep -E '^singleton ' "$QMLDIR")"
t_eq "the window is a QtObject holder, not a second Window root" "QtObject {" \
  "$(grep -m1 '^[A-Z]' "$PAINT/PaintWindow.qml" | sed 's/ *$//')"
t_contains "the window exposes the real Window through a property" "property Window window:" \
  "$(<"$PAINT/PaintWindow.qml")"

t_section "the surface keeps pixel restores off putImageData"
t_contains "one blit helper owns the pixel restore path" "function _blit(ctx, image, x, y)" \
  "$(<"$PAINT/PaintSurface.qml")"
t_contains "the helper uses drawImage because putImageData is a Qt no-op" \
  "ctx.drawImage(image, x, y)" "$(<"$PAINT/PaintSurface.qml")"
t_eq "no putImageData call survives" "0" \
  "$(grep -c 'putImageData(' "$PAINT/PaintSurface.qml" || true)"
t_contains "flood fill writes only the changed crop" \
  "ctx.drawImage(image, bounds.x, bounds.y, bounds.w, bounds.h," \
  "$(<"$PAINT/PaintSurface.qml")"
t_contains "undo restores through the helper" "root._blit(ctx, tile.before, tile.x, tile.y)" \
  "$(<"$PAINT/PaintSurface.qml")"
t_contains "redo restores through the helper" "root._blit(ctx, entry.after.data, entry.after.x, entry.after.y)" \
  "$(<"$PAINT/PaintSurface.qml")"

t_section "the drawing area starts at the largest connected output"
t_contains "the window reads the host screen model" "VbHost.screens" \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "and hands it to the model's largest-monitor helper" "Model.largestMonitorSize(" \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "the primary screen is the compositor-less fallback" "Ui.primaryScreen !== null" \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "the model reads the monitor's pixel width" "list[i].width" "$(<"$PAINT/PaintModel.js")"
t_eq "no physical monitor dimension leaks into the default" "0" \
  "$(grep -c 'physicalWidth\\|physicalHeight' "$PAINT/PaintModel.js" || true)"

t_section "the three appearances and the shared components"
t_contains "Paint uses the shared appearance resolver" "Appearance.isDark" \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "and the shared system choice" '["light", "dark", "system"]' "$(<"$APPEARANCE")"
t_contains "Paint reuses the shared document palette" "CanvasTheme.palette" \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "Paint reuses the shared HSV picker" "ColorPicker {" "$(<"$PAINT/PaintWindow.qml")"
t_contains "the picker is namespaced for Paint's probe" 'objectNamePrefix: "paint"' \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "a system switch recolors the sheet, not only the chrome" "onPaperChanged:" \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "and remaps palette ink with it" "root._remapInk(root.ink, previousDark, root.dark)" \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "preferences record which appearance the ink belongs to" "inkDark: root.dark" \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "a restored palette ink follows the current appearance" \
  "if (savedInkDark !== root.dark)" "$(<"$PAINT/PaintWindow.qml")"
t_file "the shared palette lives in common" "$PALETTE"
t_file "the shared picker lives in common" "$PICKER"
t_file "the shared appearance lives in common" "$APPEARANCE"

t_section "the compact chrome follows Canvas's toolbar and menu"
t_contains "the top bar owns undo" 'objectName: "paintUndoButton"' "$(<"$PAINT/PaintWindow.qml")"
t_contains "the top bar owns redo" 'objectName: "paintRedoButton"' "$(<"$PAINT/PaintWindow.qml")"
t_contains "the top bar owns clear" 'objectName: "paintClearButton"' "$(<"$PAINT/PaintWindow.qml")"
t_contains "clear follows whether the raster has pixels" \
  'enabled: surface.canClear' "$(<"$PAINT/PaintWindow.qml")"
t_contains "and refuses a blank sheet" 'if (!surface.canClear) return false' \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "the surface derives clearability from its raster" \
  'readonly property bool canClear: {' "$(<"$PAINT/PaintSurface.qml")"
t_contains "a released stroke makes Clear actionable" \
  'void root._drawing' "$(<"$PAINT/PaintSurface.qml")"
t_contains "the top bar owns fit" 'objectName: "paintFitButton"' "$(<"$PAINT/PaintWindow.qml")"
t_contains "the top bar owns icon-only save" 'objectName: "paintSaveButton"' "$(<"$PAINT/PaintWindow.qml")"
t_contains "and icon-only save as" 'objectName: "paintSaveAsButton"' "$(<"$PAINT/PaintWindow.qml")"
t_contains "save is gated on an edited, named document" 'enabled: root.canSave' \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "a named, clean document cannot save" 'root.currentPath !== "" && root.dirty' \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "there is one theme button, not three chips" 'objectName: "paintThemeButton"' \
  "$(<"$PAINT/PaintWindow.qml")"
t_eq "the old theme chips are gone" "0" "$(grep -c 'ThemeChip' "$PAINT/PaintWindow.qml" || true)"
t_eq "the canvas-size chooser is gone" "0" \
  "$(grep -c 'Canvas size…' "$PAINT/PaintWindow.qml" || true)"
t_contains "New canvas is immediate" 'label: "New canvas"' \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "New uses the monitor-sized default" 'root.newDocument()' \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "opening the app creates its canvas silently" \
  'root.newDocument(request.width, request.height, false)' \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "an explicit New still announces the canvas" \
  'if (announce !== false) root.notify("New canvas "' \
  "$(<"$PAINT/PaintWindow.qml")"
t_eq "no size dialog state remains" "0" \
  "$(grep -c 'sizeOpen\|applySize\|usePreset' "$PAINT/PaintWindow.qml" || true)"
t_contains "the top bar can enter focus mode" 'objectName: "paintFocusButton"' \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "focus hides chrome behind edge bands" 'property bool focusMode: false' \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "and reveals it from the top edge" 'root.hoverNearTop' \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "focus uses the viewer's eye pair" 'name: root.focusMode ? "eye-closed" : "eye"' \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "clear is always red" 'colorKey: "red"' "$(<"$PAINT/PaintWindow.qml")"
t_contains "the app menu is the shared ContextMenu" 'objectName: "paintMenu"' \
  "$(<"$PAINT/PaintWindow.qml")"
for label in "Export PNG" "Export JPG" "Export WebP" "Export PPM"; do
  t_contains "the menu carries $label as its own row" "label: \"$label\"" \
    "$(<"$PAINT/PaintWindow.qml")"
  t_eq "the $label row has no trailing ellipsis" "0" \
    "$(grep -c "label: \"$label…\"" "$PAINT/PaintWindow.qml" || true)"
done
t_contains "exports require an edit" 'enabled: root.dirty' \
  "$(<"$PAINT/PaintWindow.qml")"
t_eq "the bottom format chips are gone" "0" "$(grep -c 'FormatChip' "$PAINT/PaintWindow.qml" || true)"
t_contains "the bottom bar has a black tile" 'objectName: "paintBlackInk"' \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "the palette has a two-row split" 'root.paletteColors.slice(0, 8)' \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "the second row holds the rest" 'root.paletteColors.slice(8)' \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "white fills the rows to an even count" 'CanvasTheme.colors.concat(["white"])' \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "every ink tile shares one 22px component" 'component InkTile: Rectangle' \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "the brush width lane is color-tile height" 'objectName: "paintBrushSlider"' \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "the width lane spans the palette block" 'width: paletteColumns.width' \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "the slider is a track-only lane" 'trackOnly: true' \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "the readout owns the top tile row" 'objectName: "paintBrushReadout"' \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "the readout text scales with the tile" \
  'font.pixelSize: Math.max(1, Math.round(height * 0.55))' \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "the brush lane uses the shared slider" 'SliderRow {' \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "the shared slider supplies the pixel readout" 'displaySuffix: " px"' \
  "$(<"$PAINT/PaintWindow.qml")"
t_eq "the brush lane has no leading icon" "0" \
  "$(sed -n '/objectName: "paintBrushSlider"/,/^            }/p' "$PAINT/PaintWindow.qml" | grep -c 'name:' || true)"
t_eq "the old bespoke slider is gone" "0" \
  "$(grep -c 'component BrushSlider' "$PAINT/PaintWindow.qml" || true)"
t_contains "the right side is contextual zoom and cursor only" 'objectName: "paintContextReadout"' \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "and reads the surface cursor position" "surface.cursorX" \
  "$(<"$PAINT/PaintWindow.qml")"
t_eq "the old brush footprint cursor is gone" "0" \
  "$(grep -c 'brushCursor' "$PAINT/PaintSurface.qml" || true)"

t_section "the tool rail no longer duplicates color picking"
t_eq "Pick color is not a tool" "0" \
  "$(grep -c 'id: "picker"' "$PAINT/PaintTools.js" || true)"
t_contains "the custom ink tile still opens the picker" 'objectName: "paintCustomInk"' \
  "$(<"$PAINT/PaintWindow.qml")"

t_section "the spray tool is a first-class drawing operation"
t_contains "the tool catalog names spray" 'id: "spray"' "$(<"$PAINT/PaintTools.js")"
t_file "the spray glyph ships" "$SHELL_DIR/assets/icons/spray.svg"
t_contains "spray dabs are generated in the model" "function sprayPoints" \
  "$(<"$PAINT/PaintModel.js")"
t_contains "the surface queues spray samples" 'kind: "spray"' "$(<"$PAINT/PaintSurface.qml")"
t_contains "spray is clipped to its undo tile" "ctx.rect(tile.x, tile.y, tile.w, tile.h)" \
  "$(<"$PAINT/PaintSurface.qml")"
t_contains "spray keeps depositing while held" "property Timer sprayClock" \
  "$(<"$PAINT/PaintSurface.qml")"
t_contains "the spray clock repeats" "repeat: true" \
  "$(<"$PAINT/PaintSurface.qml")"
t_contains "and only while a spray stroke is live" 'running: root._drawing && root._stroke !== null && root._stroke.kind === "spray"' \
  "$(<"$PAINT/PaintSurface.qml")"

t_section "the fast path batches work instead of writing per event"
t_contains "preference writes are debounced" "prefsClock.restart()" \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "the deferred snapshot still has one writer" "function _writePreferences" \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "a released operation is flushed before undo" \
  'root._paintPending(ctx)' "$(<"$PAINT/PaintSurface.qml")"
t_contains "the raster commit is immediate so saves see it" "Canvas.Immediate" \
  "$(<"$PAINT/PaintSurface.qml")"
t_contains "the surface owns pointer panning" "function beginPan(x, y)" \
  "$(<"$PAINT/PaintSurface.qml")"
t_contains "a live stroke is a GPU shape" "id: brushPreview" \
  "$(<"$PAINT/PaintSurface.qml")"
t_eq "the pencil is not pinned to one pixel" "0" \
  "$(grep -c 'if (root.tool === "pencil") return 1' "$PAINT/PaintSurface.qml" || true)"
t_contains "the pencil shares the selected width" \
  'return Math.max(1, root.brushSize)' "$(<"$PAINT/PaintSurface.qml")"
t_contains "the preview is scaled exactly like the raster" \
  '? root._stroke.width * root.zoom : 1' "$(<"$PAINT/PaintSurface.qml")"
t_eq "the preview has no one-pixel screen floor" "0" \
  "$(grep -c 'Math.max(1, root._stroke.width \* root.zoom)' "$PAINT/PaintSurface.qml" || true)"
t_eq "the dot preview has no two-pixel floor" "0" \
  "$(grep -c 'Math.max(2, root._stroke.width \* root.zoom)' "$PAINT/PaintSurface.qml" || true)"
t_contains "the shape polyline is not a canvas repaint" "PathPolyline { path: root._strokePreviewPath }" \
  "$(<"$PAINT/PaintSurface.qml")"
t_contains "the raster receives the stroke once on release" 'kind: "brushStroke"' \
  "$(<"$PAINT/PaintSurface.qml")"
t_contains "the whole stroke has one undo entry" "tiles: [tile]" \
  "$(<"$PAINT/PaintSurface.qml")"
t_contains "spray previews on a document-resolution canvas" "id: sprayPreview" \
  "$(<"$PAINT/PaintSurface.qml")"
t_contains "spray preview shares committed dab coordinates" \
  "ctx.fillRect(Math.round(dab.x), Math.round(dab.y), dab.size, dab.size)" \
  "$(<"$PAINT/PaintSurface.qml")"
t_contains "the raster receives the spray once on release" 'kind: "sprayStroke"' \
  "$(<"$PAINT/PaintSurface.qml")"
t_contains "the model bounds the committed polyline" "function pointsBounds" \
  "$(<"$PAINT/PaintModel.js")"
t_contains "the paper is a separate QML layer" "id: paperSheet" \
  "$(<"$PAINT/PaintSurface.qml")"
t_contains "the artwork canvas is transparent" "ctx.clearRect(0, 0, root.docWidth, root.docHeight)" \
  "$(<"$PAINT/PaintSurface.qml")"
t_eq "a theme switch never repaints the raster" "0" \
  "$(grep -c 'surface.recolorPaper' "$PAINT/PaintWindow.qml" || true)"
t_eq "no dead paper recolor helper remains" "0" \
  "$(grep -c 'function recolorPaper' "$PAINT/PaintModel.js" || true)"
t_eq "no dead segment merger remains" "0" \
  "$(grep -c 'function mergeSegments' "$PAINT/PaintModel.js" || true)"

t_section "fit, popups and document projects"
t_contains "fit animates both zoom and position" "function zoomFitAnimated" \
  "$(<"$PAINT/PaintSurface.qml")"
t_contains "and the fit button uses it" "surface.zoomFitAnimated()" \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "zoom actions share one animated view" "property NumberAnimation viewAnim" \
  "$(<"$PAINT/PaintSurface.qml")"
t_contains "wheel zoom keeps its pointer pivot" "root._moveView(next, 0, 0, { docX:" \
  "$(<"$PAINT/PaintSurface.qml")"
t_contains "reset zoom animates too" "surface.zoomResetAnimated()" \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "the view animation obeys motion policy" "if (!MotionPolicy.enabled" \
  "$(<"$PAINT/PaintSurface.qml")"
t_contains "and stops when motion is turned off mid-glide" \
  "if (!MotionPolicy.enabled) root._finishViewMove()" \
  "$(<"$PAINT/PaintSurface.qml")"
t_contains "popup cards fade with motion enabled" "Behavior on opacity" \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "the fade obeys the shared motion policy" "enabled: MotionPolicy.enabled" \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "toasts sit in the lower-right" 'content.width - width - 16' \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "toasts glide like Canvas" 'Behavior on progress' \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "toasts lift into place" 'Translate { y: 12 * (1 - toastCard.progress) }' \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "the close prompt is plain" 'text: "Your changes will be lost"' \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "the close prompt actions share the padded width" \
  'width: (parent.width - 2 * parent.spacing) / 3' \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "and no dead spacer pads the card bottom" \
  '// The three actions share the full padded card width' \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "projects are a documented JSON snapshot" "vibranium-paint" \
  "$(<"$PAINT/PaintModel.js")"
t_contains "the project has a version" "version: 1" "$(<"$PAINT/PaintModel.js")"
t_contains "the menu can save a drawing project" 'id: "saveJson"' \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "and open one through the file picker" "function openProjectPicker" \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "the project store embeds the transparent artwork" "toDataURL(\"image/png\")" \
  "$(<"$PAINT/PaintSurface.qml")"
t_contains "load restores the embedded artwork" "art.loadImage(root._pendingImageUrl)" \
  "$(<"$PAINT/PaintSurface.qml")"
t_contains "the window adopts artwork without owning dimensions" \
  'surface.loadArtwork(project.image)' "$(<"$PAINT/PaintWindow.qml")"
t_eq "the window never overrides surface dimensions" "0" \
  "$(grep -c 'surface.loadProject(' "$PAINT/PaintWindow.qml" || true)"
t_contains "the fill closes its antialias seam" "Model.floodFill(image, op.x, op.y, op.color, 24, 1)" \
  "$(<"$PAINT/PaintSurface.qml")"
t_contains "the shape preview is a document-resolution canvas" 'id: shapePreview' \
  "$(<"$PAINT/PaintSurface.qml")"
t_contains "cropped to the shape's own bounds" 'readonly property var rect: root.shapeRect' \
  "$(<"$PAINT/PaintSurface.qml")"
t_contains "the crop is painted at document coordinates" \
  'ctx.translate(-rect.x, -rect.y)' "$(<"$PAINT/PaintSurface.qml")"
t_contains "and draws from the press point" \
  'ctx.moveTo(p.x0, p.y0)' "$(<"$PAINT/PaintSurface.qml")"
t_eq "both ellipse paths use Qt's bounding-box signature" "2" \
  "$(grep -c 'ctx.ellipse(b.x, b.y, b.w, b.h)' "$PAINT/PaintSurface.qml" || true)"
t_eq "no seven-argument HTML5 ellipse call survives" "0" \
  "$(grep -c 'ctx.ellipse([^)]*Math.PI' "$PAINT/PaintSurface.qml" || true)"
t_contains "the preview and the commit share the round stroke" \
  'ctx.lineJoin = "round"' "$(<"$PAINT/PaintSurface.qml")"
t_contains "and the same bounding-box ellipse geometry" \
  'ctx.ellipse(b.x, b.y, b.w, b.h)' "$(<"$PAINT/PaintSurface.qml")"
t_contains "the preview stays up until the commit is painted" \
  'root._shapeCommitting = true' "$(<"$PAINT/PaintSurface.qml")"

# The spray and shape overlays are primed while idle so a first press cannot
# be the frame that allocates their canvas or makes the sheet flicker clear.
t_contains "the spray overlay is cropped too" 'readonly property var rect: root.sprayRect' \
  "$(<"$PAINT/PaintSurface.qml")"
t_contains "the spray overlay idles at a transparent sliver" \
  'opacity: active ? 1 : 0.0001' "$(<"$PAINT/PaintSurface.qml")"
t_contains "the shape overlay idles the same way" \
  'opacity: root._preview !== null ? 1 : 0.0001' \
  "$(<"$PAINT/PaintSurface.qml")"
t_contains "both overlays are primed when the sheet resets" \
  'sprayPreview.requestPaint()' "$(<"$PAINT/PaintSurface.qml")"
t_contains "the spray preview paints immediately, not cooperatively" \
  'renderStrategy: Canvas.Immediate' "$(<"$PAINT/PaintSurface.qml")"

t_section "fill skips work it does not need"
t_contains "a blank sheet is marked on reset" 'root._blank = true' \
  "$(<"$PAINT/PaintSurface.qml")"
t_contains "a flat sheet remembers its color" 'property string _uniformColor: ""' \
  "$(<"$PAINT/PaintSurface.qml")"
t_contains "history records the blank and flat state" 'entry.beforeBlank = root._blank' \
  "$(<"$PAINT/PaintSurface.qml")"
t_contains "a uniform fill paints one rectangle instead of reading pixels" \
  'if (root._blank || root._uniformColor !== "")' \
  "$(<"$PAINT/PaintSurface.qml")"
t_contains "refilling with the flat color is a no-op" \
  'root._uniformColor.toLowerCase() === String(op.color).toLowerCase()' \
  "$(<"$PAINT/PaintSurface.qml")"
t_contains "a whole-canvas flood remembers its flat result" \
  'const uniformAfter = result.changed === root.docWidth * root.docHeight' \
  "$(<"$PAINT/PaintSurface.qml")"
t_contains "undo restores the flat state for the next bucket" \
  'root._paintUniform(ctx, entry.beforeBlank === true, entry.beforeUniform)' \
  "$(<"$PAINT/PaintSurface.qml")"
t_contains "the fill uses packed pixels for its exact match" 'Uint32Array(data.buffer, 0, pixels)' \
  "$(<"$PAINT/PaintModel.js")"
t_contains "and writes a whole run at once" 'view.fill(fillPacked' \
  "$(<"$PAINT/PaintModel.js")"
t_contains "the seam pass reuses the visible mask" 'seen[pixel - 1] = 2' \
  "$(<"$PAINT/PaintModel.js")"

t_section "chrome and the width lane spawn settled"
t_contains "chrome motion waits for the first layout" 'property bool chromeReady: false' \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "the bottom bar behavior is gated on it" 'enabled: MotionPolicy.enabled && root.chromeReady' \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "showing the window arms the gate after layout" 'chromeClock.restart()' \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "hiding the window disarms it again" 'root.chromeReady = false' \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "the width lane uses the compact shared slider" 'compact: true' \
  "$(<"$PAINT/PaintWindow.qml")"
t_contains "the shared slider has a track-only lane" \
  'property bool trackOnly: false' "$(<"$SLIDER")"
t_contains "a compact or track-only slider is one 22px swatch high" \
  'implicitHeight: (root.compact || root.trackOnly) ? 22 : 42' "$(<"$SLIDER")"
t_contains "a track-only slider fills that swatch" \
  'height: root.trackOnly ? root.height' "$(<"$SLIDER")"
t_contains "its readout sits above the track at the start" \
  'horizontalAlignment: root.compact ? Text.AlignLeft : Text.AlignRight' \
  "$(<"$SLIDER")"
t_contains "and its track is the dense 4px lane unless track-only" \
  'height: root.trackOnly ? root.height : (root.compact ? 4 : 8)' \
  "$(<"$SLIDER")"

t_section "all four requested save formats exist"
for format in png jpg webp ppm; do
  t_contains "the $format format is in the catalog" "id: \"$format\"" "$(<"$PAINT/PaintModel.js")"
done
t_contains "the save picker offers PNG" '{ name: "PNG", globs: ["*.png"] }' "$(<"$PAINT/PaintWindow.qml")"
t_contains "the save picker offers JPEG" '{ name: "JPEG", globs: ["*.jpg", "*.jpeg"] }' "$(<"$PAINT/PaintWindow.qml")"
t_contains "the save picker offers WebP" '{ name: "WebP", globs: ["*.webp"] }' "$(<"$PAINT/PaintWindow.qml")"
t_contains "the save picker offers PPM" '{ name: "PPM", globs: ["*.ppm"] }' "$(<"$PAINT/PaintWindow.qml")"
t_contains "the native picker shield blocks the canvas" \
  'objectName: "paintExternalPickerShield"' "$(<"$PAINT/PaintWindow.qml")"

t_section "the vb-shell client publishes Paint and dispatches only its fixed verbs"
t_contains "the client knows the paint bus name" '"org.vibranium.Paint"' "$(<"$VB_SHELL")"
PAINT_SPEC="$(sed -n '/_APP_CALL_SPEC = {/,/^}/p' "$VB_SHELL" | sed -n '/    "paint": {/,/    "textEditor": {/p')"
t_contains "its public verb list is new and status" '"new": {"usage": "new"' "$PAINT_SPEC"
t_contains "the status verb is in the list" '"status": {"usage": "status", "description": "Paint status"' "$PAINT_SPEC"
t_contains "new routes to the standalone app action" 'elif verb == "new" and app_id in ("textEditor", "canvas", "paint", "documentViewer"):' "$(<"$VB_SHELL")"
t_eq "no Paint file installs its own IpcHandler" "" \
  "$(grep -RInE '^[[:space:]]*IpcHandler[[:space:]]*\{' "$PAINT" || true)"

t_section "the standalone controller stays lazy"
t_contains "the controller Loader starts gated on boot readiness" \
  'active: root._bootReady && root._loadWindow' "$(<"$PAINT/PaintController.qml")"
t_contains "and loads asynchronously" 'asynchronous: true' "$(<"$PAINT/PaintController.qml")"
t_contains "the controller holds the window in a Loader" 'id: windowLoader' \
  "$(<"$PAINT/PaintController.qml")"
t_contains "it accepts a pending request when the window maps" 'acceptPendingRequest' \
  "$(<"$PAINT/PaintController.qml")"

t_section "the catalog and the desktop entry agree"
t_contains "paint is an allowed app id" '"paint": {' "$PAINT_SPEC"
t_contains "the client documents new" '"usage": "new", "description": "Open Paint with a blank canvas"' "$(<"$CATALOG")"
t_contains "the client documents status" '"description": "Paint status"' "$(<"$CATALOG")"
t_contains "and the per-app help examples" '"examples": ["vb-shell app call paint new", "vb-shell app call paint status"]' "$(<"$CATALOG")"

t_file "the desktop entry exists" "$DESKTOP"
desktop_field() { sed -n "s/^$1=//p" "$DESKTOP" | head -1; }
t_eq "the entry is an Application" "Application" "$(desktop_field Type)"
t_eq "it activates the standalone app with the opened file" "@EXECUTABLE@ %F" "$(desktop_field Exec)"
t_eq "it is D-Bus activatable" "true" "$(desktop_field DBusActivatable)"
t_eq "it is a raster graphics application" "Graphics;2DGraphics;RasterGraphics;" "$(desktop_field Categories)"
t_not_empty "it names an icon" "$(desktop_field Icon)"
t_contains "and is searchable by keyword" "paint;drawing;sketch;" \
  "$(desktop_field Keywords)"
t_eq "and only appears on Hyprland" "Hyprland;" "$(desktop_field OnlyShowIn)"
t_eq "it claims no file association Paint cannot open" "" "$(desktop_field MimeType)"

t_section "the upgrade migrations leave the entry to the generation"
t_file "the Paint migration exists" "$MIGRATION"
t_file "the consolidated migration exists" "$MIGRATION"
t_file "the Paint desktop entry ships in the component share" \
  "$VIBRANIUM_DIR/src/apps/paint/share/org.vibranium.Paint.desktop"
t_file_not_contains "the consolidated migration no longer copies the entry" 'apps_dir/paint.desktop' "$MIGRATION"
t_file_not_contains "it no longer refreshes the desktop database" 'update-desktop-database' "$MIGRATION"
t_contains "it exits successfully" 'exit 0' "$(<"$MIGRATION")"

t_summary
