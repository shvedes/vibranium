#!/bin/bash
# Suite: paint - the real Paint surface and window, driven headlessly.
#
# The JS suite pins formats, geometry and the fill algorithm. This one builds
# the production PaintSurface inside an offscreen Window, draws a real stroke,
# saves it in all four requested formats and reads pixels back through the
# eyedropper. The PaintWindow is constructed alongside it, so a broken import
# or a component that only fails at runtime fails here.

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/qmlprobe.sh"

t_init "paint" "Paint: surface painting, four save formats, appearance, undo and the window tree"

require_qs
require_tools mktemp rm file cmp

WORK="$(mktemp -d "${TMPDIR:-/tmp}/vb-shell-paint.XXXXXX")"
ISOLATION="$WORK/env"
mkdir -p "$ISOLATION/config" "$ISOLATION/state/vibranium" \
  "$ISOLATION/cache/vibranium" "$ISOLATION/data" "$ISOLATION/run"
export XDG_RUNTIME_DIR="$ISOLATION/run"
export XDG_CONFIG_HOME="$ISOLATION/config"
export XDG_STATE_HOME="$ISOLATION/state"
export XDG_CACHE_HOME="$ISOLATION/cache"
export XDG_DATA_HOME="$ISOLATION/data"
export VIBRANIUM="$ISOLATION/data"
export VIBRANIUM_STATE="$ISOLATION/state/vibranium"
export VIBRANIUM_CACHE="$ISOLATION/cache/vibranium"
export VIBRANIUM_RUNTIME="$ISOLATION/run"

export PAINT_TEST_PNG="$WORK/paint.png"
export PAINT_TEST_JPG="$WORK/paint.jpg"
export PAINT_TEST_WEBP="$WORK/paint.webp"
export PAINT_TEST_PPM="$WORK/paint.ppm"
export PAINT_TEST_SPRAY_BEFORE="$WORK/spray-before.ppm"
export PAINT_TEST_SPRAY_AFTER="$WORK/spray-after.ppm"
export PAINT_TEST_JSON="$WORK/paint.json"
export PAINT_TEST_DIRTY_PNG="$WORK/dirty.png"

cleanup() {
  qp_teardown
  if [[ -n ${WORK:-} && -d $WORK ]]; then rm -rf "$WORK"; fi
}
trap cleanup EXIT

t_section "the probe reaches ##DONE##"
if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/paint.qml" 40; then
  t_no "the Paint probe reached ##DONE##" "$(printf 'probe did not finish.\n%s' "$(qp_out | tail -40)")"
  t_summary
  exit $?
fi
t_eq "the probe itself did not error" "none" "$(qp_get probe.error)"

t_section "a real stroke paints and can be undone"
t_eq "the stroke committed an undo step" "true" "$(qp_get surface.canUndo.afterStroke)"
t_eq "undo exposed a redo step" "true" "$(qp_get surface.canRedo.afterUndo)"
t_eq "the eyedropper read the stroke ink" "#ff0000" "$(qp_get pick.ink)"
t_eq "undo restores the paper under the stroke" "#101012" "$(qp_get pick.afterUndo)"
t_eq "redo restores the stroke pixels" "#ff0000" "$(qp_get pick.afterRedo)"
t_eq "flood fill writes the new color" "#00ff00" "$(qp_get pick.afterFill)"

t_section "the appearance recolors the paper, not the artwork"
t_eq "the paper pick follows the dark appearance" "#101012" "$(qp_get pick.paper)"

t_section "all four save formats write a real file"
for pair in "png:PNG" "jpg:JPEG" "webp:WebP" "ppm:PPM"; do
  ext="${pair%%:*}"
  name="${pair#*:}"
  t_eq "$name save returned true" "true" "$(qp_get "save.$ext")"
done
t_file "PNG file exists" "$PAINT_TEST_PNG"
t_file "JPEG file exists" "$PAINT_TEST_JPG"
t_file "WebP file exists" "$PAINT_TEST_WEBP"
t_file "PPM file exists" "$PAINT_TEST_PPM"
t_contains "the PNG is a PNG" "PNG image data" "$(file -b "$PAINT_TEST_PNG")"
t_contains "the JPEG is a JPEG" "JPEG image data" "$(file -b "$PAINT_TEST_JPG")"
t_contains "the WebP is a WebP" "WebP image" "$(file -b "$PAINT_TEST_WEBP")"
t_contains "the PPM is Netpbm" "Netpbm" "$(file -b "$PAINT_TEST_PPM")"
t_contains "the saved size is the document size" "64 x 48" "$(file -b "$PAINT_TEST_PNG")"

t_section "spray paints real pixels and is undoable"
t_eq "the probe selected spray" "spray" "$(qp_get surface.sprayTool)"
t_file "the pre-spray snapshot exists" "$PAINT_TEST_SPRAY_BEFORE"
t_file "the post-spray snapshot exists" "$PAINT_TEST_SPRAY_AFTER"
t_eq "the spray changed the saved canvas" "1" \
  "$(cmp -s "$PAINT_TEST_SPRAY_BEFORE" "$PAINT_TEST_SPRAY_AFTER"; echo $?)"
t_eq "the spray is one undoable step" "true" "$(qp_get surface.canUndo.afterSpray)"
t_eq "the whole spray has one history entry" "1" "$(qp_get surface.undoDepth.afterSpray)"
t_eq "a blank sheet follows the appearance without artwork" "#f9fafb" \
  "$(qp_get blank.paper)"

# A project is a real file, read back through the same FileView path the
# menu uses; the PNG payload is the transparent artwork, not the paper.
t_eq "Clear is disabled on a blank sheet" "false" "$(qp_get clear.blankEnabled)"
t_eq "Clear is enabled once there are pixels" "true" "$(qp_get clear.paintedEnabled)"
t_eq "and disabled again after clearing" "false" "$(qp_get clear.clearedEnabled)"
t_eq "a project saves" "true" "$(qp_get json.save)"
t_file "the project file exists" "$PAINT_TEST_JSON"
t_contains "the project names its format" "vibranium-paint" "$(<"$PAINT_TEST_JSON")"
t_contains "the project embeds a PNG data URL" "data:image/png;base64," \
  "$(<"$PAINT_TEST_JSON")"
t_eq "the project opens again" "true" "$(qp_get json.load)"
t_eq "the project keeps its canvas width" "64" "$(qp_get json.width)"
t_eq "New after Open resizes the surface width" "80" \
  "$(qp_get window.newAfterLoadWidth)"
t_eq "New after Open resizes the surface height" "60" \
  "$(qp_get window.newAfterLoadHeight)"

# The release path uses the same live preview object as the drag. A click-sized
# shape would miss both sampled edges; a proper rectangle paints both.
t_eq "a released rectangle keeps its dragged top edge" "#0000ff" \
  "$(qp_get shape.topEdge)"
t_eq "a released rectangle keeps its dragged right edge" "#0000ff" \
  "$(qp_get shape.rightEdge)"
t_eq "fill closes the antialias seam under the outline" "#00ff00" \
  "$(qp_get shape.innerFill)"
t_eq "the transparent artwork survives a project data URL" "#00ff00" \
  "$(qp_get project.restored)"
t_eq "the animated fit settles on its target zoom" "1" \
  "$(qp_get zoom.fit)"
t_eq "the animated wheel zoom settles on its target" "2" \
  "$(qp_get zoom.wheel)"

# A preview that is painted in screen pixels changes stroke weight and
# antialiasing on release. These compare the preview's document crop with the
# committed raster byte for byte, for all three shape tools.
t_section "shape previews are the committed pixels"
for shape in rect ellipse line; do
  t_eq "the $shape preview exposes its crop" "true" "$(qp_get "shape.$shape.previewVisible")"
  t_eq "the $shape preview is fully shown while dragging" "1" \
    "$(qp_get "shape.$shape.previewOpacity")"
  t_eq "the $shape fills the box starting at the press point" "true" \
    "$(qp_get "shape.$shape.anchored")"
  t_eq "the $shape preview and its release are pixel-identical" "0" \
    "$(qp_get "shape.$shape.pixelDiff")"
  t_eq "the $shape preview clears once the commit lands" "true" \
    "$(qp_get "shape.$shape.previewCleared")"
  t_eq "the $shape release is one undo step" "1" \
    "$(qp_get "shape.$shape.undoDepth")"
done
# Qt's Context2D ellipse takes its bounding box, unlike the HTML5 center/radii
# signature. Getting that wrong anchored the ellipse at the box's center and
# made it crawl as the drag grew.
t_eq "the ellipse spans its box from the press corner" \
  '{"x":8,"y":7,"w":40,"h":26}' "$(qp_get shape.ellipse.pixelBounds)"

# The spray overlay is present before the first dab, so pressing cannot be
# the frame that creates a canvas over the sheet.
t_section "the spray overlay is alive before the first dab"
t_eq "the overlay exists" "true" "$(qp_get spray.previewExists)"
t_eq "it is visible while idle" "true" "$(qp_get spray.previewVisible.idle)"
t_eq "but fully transparent" "true" "$(qp_get spray.previewIdle)"
t_eq "with a one-pixel idle texture" "1" "$(qp_get spray.previewIdleWidth)"
t_eq "the first dab shows it" "true" "$(qp_get spray.previewActive)"
SPRAY_WIDE=0
if [[ $(qp_get spray.previewWidth) -gt 1 ]]; then SPRAY_WIDE=1; fi
t_eq "cropped to the dab bounds, not the document" "1" "$SPRAY_WIDE"
t_eq "the preview and its release are pixel-identical" "0" "$(qp_get spray.pixelDiff)"
t_eq "it hides again after the commit" "true" "$(qp_get spray.previewIdleAfter)"
t_eq "the whole spray is one undo step" "1" "$(qp_get spray.undoDepth)"

# A bucket on a fresh transparent sheet takes the rectangle fast path; undo
# must restore the transparent sheet, not a painted one.
t_section "a blank-sheet fill is one rectangle and one undo step"
t_eq "the sheet starts blank" "true" "$(qp_get fill.blankBefore)"
t_eq "the fill leaves it painted" "false" "$(qp_get fill.blankAfter)"
t_eq "the fill is one undo step" "1" "$(qp_get fill.blankUndoDepth)"
t_eq "the whole sheet takes the fill color" "#00ff00" "$(qp_get fill.blankColor)"
t_eq "undo restores the transparent sheet" "#f9fafb" "$(qp_get fill.blankUndoColor)"

t_section "uniform sheets stay on the fast bucket path"
t_eq "undoing the only stroke restores blank" "true" "$(qp_get fill.undoToBlank)"
t_eq "the sheet then fills as a flat color" "#00ff00" "$(qp_get fill.undoToBlankUniform)"
t_eq "and the pixels match" "#00ff00" "$(qp_get fill.undoToBlankColor)"
t_eq "refilling a flat sheet stays flat" "#0000ff" "$(qp_get fill.uniformRefill)"
t_eq "with the new color" "#0000ff" "$(qp_get fill.uniformRefillColor)"
t_eq "undo restores the previous flat color" "#00ff00" "$(qp_get fill.uniformUndoState)"
t_eq "and its pixels" "#00ff00" "$(qp_get fill.uniformUndoColor)"
t_eq "redo replays the flat fill" "#0000ff" "$(qp_get fill.uniformRedoState)"
t_eq "without a snapshot" "#0000ff" "$(qp_get fill.uniformRedoColor)"

t_section "a pan owns the camera and undo sees the released stroke"
t_eq "the view starts auto-fitted" "true" "$(qp_get pan.autoFitBefore)"
t_eq "panning moves the offset" "true" "$(qp_get pan.moved)"
t_eq "panning leaves auto-fit" "false" "$(qp_get pan.autoFitAfter)"
t_eq "undo accepts an immediately released stroke" "true" \
  "$(qp_get undo.immediateCall)"
t_eq "the stroke is undone, not the previous operation" "0" \
  "$(qp_get undo.immediateDepth)"
t_eq "the undo exposes a redo" "true" "$(qp_get undo.immediateRedo)"
t_eq "the stroke pixels are gone" "#f9fafb" "$(qp_get undo.immediateColor)"

t_section "a fill cannot erase an op that is still queued"
t_eq "the pending stroke survives the fill" "#ff0000" \
  "$(qp_get fill.raceStroke)"
t_eq "the fill covers the blank area" "#00ff00" "$(qp_get fill.raceArea)"
t_eq "a no-op bucket does not emit a change" "0" "$(qp_get fill.noopChanged)"
t_eq "and adds no history step" "$(qp_get fill.noopDepthBefore)" \
  "$(qp_get fill.noopDepthAfter)"

t_section "a decoded project image is adopted on every open"
t_eq "the same image opens twice with its pixels" "#00ff00" \
  "$(qp_get project.reloadColor)"

t_section "dirty follows the saved history position"
t_eq "an edit is dirty before saving" "true" "$(qp_get dirty.beforeSave)"
t_eq "the save wrote a file" "true" "$(qp_get dirty.save)"
t_eq "saving clears dirty" "false" "$(qp_get dirty.afterSave)"
t_eq "undoing away from the save marks dirty" "true" "$(qp_get dirty.afterUndo)"
t_eq "redoing back to the save clears dirty" "false" "$(qp_get dirty.afterRedo)"
t_eq "a queued fill is not dirty before it commits" "false" "$(qp_get close.queuedFillDirty)"
t_eq "closing refuses while the queued fill is unsaved" "false" "$(qp_get close.queuedFillRequest)"
t_eq "the close flush makes the queued fill dirty" "true" "$(qp_get close.queuedFillDirtyAfter)"
t_eq "and the close prompt opens" "true" "$(qp_get close.queuedFillPrompt)"
t_eq "undo restores the pixels a clear removed" "#ff0000" "$(qp_get clear.undoColor)"
t_eq "redo replays the transparent clear" "#f9fafb" "$(qp_get clear.redoColor)"
t_eq "finishGesture ends a shape at its last preview point" "true" \
  "$(qp_get shape.finishRequested)"
t_eq "the finished rectangle keeps its dragged top edge" "#0000ff" \
  "$(qp_get shape.finishTop)"

t_section "the pen follows the width slider"
t_eq "the effective pen width is the chosen size" "12" "$(qp_get pencil.sliderWidth)"
t_eq "the released stroke carries that width" "12" "$(qp_get pencil.opWidth)"
t_eq "the committed stroke is that wide" "#ff0000" "$(qp_get pencil.insideWidth)"
t_eq "and does not overflow it" "#f9fafb" "$(qp_get pencil.outsideWidth)"

# The width lane mirrors the two palette rows: a tile-high readout on the top
# row and a track-only swatch-height slider on the bottom row. The bottom bar
# must already be in its resting place at build time, not animating down from
# the top.
t_section "the bottom bar and its slider spawn settled"
t_eq "the width lane is found" "true" "$(qp_get slider.found)"
t_eq "it uses the compact shared slider" "true" "$(qp_get slider.compact)"
t_eq "it is a track-only lane" "true" "$(qp_get slider.trackOnly)"
t_eq "it is exactly one swatch tall" "22" "$(qp_get slider.height)"
t_eq "and that is the palette tile height" "22" "$(qp_get slider.tileHeight)"
t_eq "the lane spans the whole palette block" \
  "$(qp_get slider.paletteWidth)" "$(qp_get slider.width)"
t_eq "the slider sits on the palette's bottom row" "25" \
  "$(qp_get slider.topDelta)"
t_eq "and ends flush with the palette" "0" "$(qp_get slider.bottomDelta)"
t_eq "the readout is one tile tall" "22" "$(qp_get slider.readoutHeight)"
t_eq "and sits on the top row" "0" "$(qp_get slider.readoutTopDelta)"
t_eq "the readout starts at the lane's left edge" "0" "$(qp_get slider.readoutLeft)"
t_eq "its text scales with the tile" "12" "$(qp_get slider.readoutSize)"
t_eq "the slider surface fills the lower tile" "0" "$(qp_get slider.trackTop)"
t_eq "and is one tile tall" "22" "$(qp_get slider.trackHeight)"
t_eq "with the same swatch radius as the colors" \
  "$(qp_get slider.tileRadius)" "$(qp_get slider.trackRadius)"
t_eq "the bottom bar starts flush with the window's lower edge" "0" \
  "$(qp_get bar.spawnFlush)"
t_eq "chrome motion is not armed during construction" "false" \
  "$(qp_get bar.chromeReadyAtBuild)"

t_section "the window tree builds and the appearance follows"
t_eq "dark mode resolves" "true" "$(qp_get window.dark)"
t_eq "the paper is the dark document ground" "#101012" "$(qp_get window.paper)"
t_eq "an explicit New still announces its canvas" "true" "$(qp_get window.newToast)"
t_contains "the tool label comes from the shared catalog" "Brush" "$(qp_get window.toolLabel)"
GT_ZERO=0
if [[ $(qp_get window.defaultWidth) -gt 0 && $(qp_get window.defaultHeight) -gt 0 ]]; then
  GT_ZERO=1
fi
t_eq "the default canvas has a monitor-sized pair" "1" "$GT_ZERO"
t_eq "the facade is registered under its tag" "paint" "$(qp_get facade.tag)"
t_eq "it starts hidden" "false" "$(qp_get facade.visible.before)"
t_eq "newDocument opens it" "true" "$(qp_get facade.new)"
t_eq "and the facade reports visible" "true" "$(qp_get facade.visible.after)"
t_eq "the async controller built a window" "true" "$(qp_get facade.controller)"
t_eq "opening Paint does not announce the starter canvas" "false" \
  "$(qp_get facade.startupToast)"
t_eq "the pending request reached the window" "320" "$(qp_get facade.docWidth)"
t_eq "with both dimensions" "200" "$(qp_get facade.docHeight)"
t_contains "status reports the open document size" '"width":320' "$(qp_get facade.status)"
t_eq "close hides a clean document" "true" "$(qp_get facade.close)"
t_eq "and the facade is hidden again" "false" "$(qp_get facade.visible.closed)"

t_summary
