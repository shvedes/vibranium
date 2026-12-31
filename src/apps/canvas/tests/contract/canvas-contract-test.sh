#!/bin/bash
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../../.. && pwd)"
  export VB_REPO_ROOT
fi
# Suite: canvas-contract - the parts of Canvas that are wiring rather than
# behavior: the module declaration, the vb-shell allowlist and D-Bus
# dispatch, the desktop/MIME installation, and the shipped font.
#
# The qml suite drives the real window and the JS suites drive the model. This
# one catches the defects those cannot see: a qmldir entry that points at the
# wrong type, a desktop entry that opens the wrong verb, a MIME glob that no
# longer matches the filename, or an app-call command that is missing from the
# host's fixed dispatch table.

source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"

t_init "canvas-contract" "Canvas registration, client verbs, desktop/MIME integration and shipped assets"

require_tools awk sed grep sort tr wc cut file

CANVAS="$VIBRANIUM_DIR/src/apps/canvas/qml/Canvas"
QMLDIR="$CANVAS/qmldir"
VB_SHELL="$VIBRANIUM_DIR/src/commands/vb-shell"
DESKTOP="$VIBRANIUM_DIR/src/apps/canvas/share/org.vibranium.Canvas.desktop"
MIME_XML="$VIBRANIUM_DIR/data/skel/applications/x-vibranium-canvas.xml"
MIME_INSTALL="$VIBRANIUM_DIR/data/system/install/post-install/14-mime-packages.sh"
CANVAS_MIGRATION="$VIBRANIUM_DIR/migrations/1798900000.sh"
FONT="$CANVAS/assets/PatrickHand-Regular.ttf"
OFL="$CANVAS/assets/OFL.txt"

t_section "the module and the eleven declared types"
t_file "the canvas qmldir exists" "$QMLDIR"
t_contains "it declares the canvas module" "module Canvas" "$(<"$QMLDIR")"

DECLARED="$(awk '$1 == "singleton" { print $2 } $1 != "singleton" && NF && $1 != "module" { print $1 }' "$QMLDIR" | LC_ALL=C sort | paste -sd' ' -)"
t_eq "the qmldir declares exactly the eleven public types" \
  "CanvasController CanvasCropDialog CanvasMinimap CanvasStylePanel CanvasSurface CanvasToolbar CanvasWindow Exec Icons Paths ShellState" \
  "$DECLARED"
t_eq "every entry is version 1.0" "0" \
  "$(awk '$1 == "singleton" && $3 != "1.0" { n++ } $1 != "singleton" && NF && $1 != "module" && $2 != "1.0" { n++ } END { print n + 0 }' "$QMLDIR")"

for file in CanvasController CanvasCropDialog CanvasMinimap \
  CanvasStylePanel CanvasSurface CanvasToolbar CanvasWindow; do
  t_file "$file.qml exists" "$CANVAS/$file.qml"
done
t_eq "the four shim singletons are the only singletons" \
  "singleton Paths 1.0 Paths.qml
singleton ShellState 1.0 ShellState.qml
singleton Exec 1.0 Exec.qml
singleton Icons 1.0 Icons.qml" \
  "$(grep -E '^singleton ' "$QMLDIR")"
t_eq "the window is a QtObject holder, not a second Window root" "QtObject {" \
  "$(grep -m1 '^[A-Z]' "$CANVAS/CanvasWindow.qml")"
t_contains "the window exposes the real Window through a property" "property Window window: win" \
  "$(<"$CANVAS/CanvasWindow.qml")"
t_contains "the window owns the font loader beside the surface" \
  'source: Qt.resolvedUrl("assets/PatrickHand-Regular.ttf")' "$(<"$CANVAS/CanvasWindow.qml")"
t_contains "and falls back to the same family the model quotes" \
  'drawFont.name !== "" ? drawFont.name : "Patrick Hand"' "$(<"$CANVAS/CanvasWindow.qml")"

t_section "the window and surface publish the behavior the qml suite drives"
for method in acceptPendingRequest requestClose newDocument openPath copySelection pasteClipboard \
  duplicateSelection removeSelection clearAll resetRotation resetStyle nudge panBy applyStyle \
  applyAction beginEdit commitEdit cancelEdit undo redo select toggleSelection primaryShape \
  visibleShapes styleSnapshot save saveAs beginExport _saveTo _readText _writeText _checkRecovery \
  restoreRecovery; do
  t_contains "CanvasWindow.$method is present" "function $method(" "$(<"$CANVAS/CanvasWindow.qml")"
done
for method in document currentView worldAt handlePositions press move release; do
  t_contains "CanvasSurface.$method is present" "function $method(" "$(<"$CANVAS/CanvasSurface.qml")"
done
t_contains "the surface exposes the nine-handle selection geometry" "function handlePositions()" \
  "$(<"$CANVAS/CanvasSurface.qml")"
t_contains "the pattern hook forwards the shape-scaled tile" \
  'patternFor: (hex, tile) => root._patternFor(ctx, hex, tile)' "$(<"$CANVAS/CanvasSurface.qml")"
t_contains "the style panel gates actions through actionEnabled" "function actionEnabled(id)" \
  "$(<"$CANVAS/CanvasStylePanel.qml")"
t_contains "the style panel routes color entry through the shared picker" \
  "ColorPicker {" "$(<"$CANVAS/CanvasStylePanel.qml")"
t_contains "the shared picker owns the one code entry point" "function _applyCode(text)" \
  "$(<"$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/ColorPicker.qml")"
t_contains "the crop dialog clamps crop fractions" "function _clampCrop()" \
  "$(<"$CANVAS/CanvasCropDialog.qml")"

t_section "the vb-shell client publishes Canvas and dispatches only its fixed verbs"
t_contains "the client knows the canvas bus name" '"org.vibranium.Canvas"' "$(<"$VB_SHELL")"
CANVAS_SPEC="$(sed -n '/_APP_CALL_SPEC = {/,/^}/p' "$VB_SHELL" | sed -n '/    "canvas": {/,/    "paint": {/p')"
t_contains "its public verb list is openPath, new and status" '"openPath": {' "$CANVAS_SPEC"
t_contains "the new verb is in the list" '"new": {"usage": "new"' "$CANVAS_SPEC"
t_contains "the status verb is in the list" '"status": {"usage": "status", "description": "Canvas status"' "$CANVAS_SPEC"
t_contains "openPath without a path routes to opening the app" 'if verb == "openPath":' "$(<"$VB_SHELL")"
t_contains "openPath validates an absolute path or file: URL" \
  '"error": "absolute path or file: URL required"' "$(<"$VB_SHELL")"
t_eq "no Canvas file installs its own IpcHandler" "" \
  "$(grep -RInE '^[[:space:]]*IpcHandler[[:space:]]*\{' "$CANVAS" || true)"

t_section "the standalone controller stays lazy"
t_contains "the controller Loader starts gated on boot readiness" \
  'active: root._bootReady && root._loadWindow' "$(<"$CANVAS/CanvasController.qml")"
t_contains "and loads asynchronously" 'asynchronous: true' \
  "$(<"$CANVAS/CanvasController.qml")"
t_contains "the controller holds the window in a Loader, not at startup" \
  'id: windowLoader' "$(<"$CANVAS/CanvasController.qml")"
t_contains "it accepts a pending request when the window maps" \
  'acceptPendingRequest' "$(<"$CANVAS/CanvasController.qml")"
t_not_contains "no Canvas file registers a shell Registry facade" 'Registry.register("canvas"' \
  "$(cat "$CANVAS"/*.qml)"

t_section "the desktop entry and the MIME database agree on *.canvas"
t_file "the desktop entry exists" "$DESKTOP"
t_file "the shared-mime-info file exists" "$MIME_XML"
desktop_field() { sed -n "s/^$1=//p" "$DESKTOP" | head -1; }
t_eq "the entry is an Application" "Application" "$(desktop_field Type)"
t_eq "it activates the standalone app with the opened file" \
  "@EXECUTABLE@ %F" "$(desktop_field Exec)"
t_eq "it is D-Bus activatable" "true" "$(desktop_field DBusActivatable)"
t_eq "it registers the Canvas MIME type" "application/x-vibranium-canvas;" "$(desktop_field MimeType)"
t_eq "it is a graphics application" "Graphics;2DGraphics;VectorGraphics;" "$(desktop_field Categories)"
t_eq "and only appears on Hyprland" "Hyprland;" "$(desktop_field OnlyShowIn)"
t_contains "the MIME file declares the same type" \
  '<mime-type type="application/x-vibranium-canvas">' "$(<"$MIME_XML")"
t_contains "with the .canvas glob" '<glob pattern="*.canvas"/>' "$(<"$MIME_XML")"
t_contains "and the format magic at the start of the file" \
  '<match value="vibranium.canvas" type="string" offset="0:512"/>' "$(<"$MIME_XML")"
t_contains "the post-install copies every application XML" \
  'for pkg in "$VIBRANIUM"/data/skel/applications/*.xml; do' "$(<"$MIME_INSTALL")"
t_contains "refreshes the MIME database" 'update-mime-database' "$(<"$MIME_INSTALL")"
t_contains "refreshes the desktop database" 'update-desktop-database' "$(<"$MIME_INSTALL")"
t_contains "and makes Canvas the default handler" \
  'xdg-mime default canvas.desktop application/x-vibranium-canvas' "$(<"$MIME_INSTALL")"

t_section "the upgrade migration registers the MIME type; the entry ships with the generation"
t_file "the Canvas migration exists" "$CANVAS_MIGRATION"
t_file "the Canvas desktop entry ships in the component share" "$DESKTOP"
t_file_not_contains "it leaves the desktop entry to the generation" 'apps_dir/canvas.desktop' "$CANVAS_MIGRATION"
t_contains "and the MIME package" 'mime_packages/x-vibranium-canvas.xml' "$(<"$CANVAS_MIGRATION")"
t_contains "it refreshes the MIME database" 'update-mime-database "$mime_dir"' "$(<"$CANVAS_MIGRATION")"
t_file_not_contains "it no longer refreshes the desktop database" 'update-desktop-database' "$CANVAS_MIGRATION"
t_contains "and sets Canvas as the .canvas handler" \
  'xdg-mime default canvas.desktop application/x-vibranium-canvas' "$(<"$CANVAS_MIGRATION")"
t_contains "it respects the XDG data home" 'XDG_DATA_HOME:-$HOME/.local/share' "$(<"$CANVAS_MIGRATION")"

t_section "the shipped handwriting font and its license"
t_file "the Patrick Hand font ships beside the app" "$FONT"
t_file "its OFL license ships too" "$OFL"
t_eq "the font is non-empty" "true" "$([[ -s $FONT ]] && echo true || echo false)"
t_contains "the font is a real TrueType file" "TrueType Font data" "$(file -b "$FONT")"
t_contains "the license names the font's copyright holder" \
  'Patrick Wagesreiter' "$(<"$OFL")"
t_contains "and the SIL Open Font License version" \
  'SIL OPEN FONT LICENSE Version 1.1' "$(<"$OFL")"

t_section "the inspector, crop card, camera and picker polish contracts"
THEME="$SHELL_DIR/common/image/CanvasTheme.js"
MODEL="$CANVAS/CanvasModel.js"
STYLE="$CANVAS/CanvasStylePanel.qml"
CROP="$CANVAS/CanvasCropDialog.qml"
SURFACE="$CANVAS/CanvasSurface.qml"
TOOLBAR="$CANVAS/CanvasToolbar.qml"
t_eq "the fill catalog has no legacy duplicate" "0" \
  "$(grep -c '{ id: "fill"' "$THEME" || true)"
t_contains "the shape catalog is grouped for display" "var geoSections = [" "$(<"$THEME")"
t_contains "the inspector switches section height in one frame" "implicitHeight: shown ? revealContent.implicitHeight : 0" "$(<"$STYLE")"
t_contains "and opacity without a tween" "opacity: shown ? 1 : 0" "$(<"$STYLE")"
t_eq "the reveal wrapper has no height tween" "0" "$(grep -c 'Behavior on height' "$STYLE" || true)"
t_contains "through one reveal wrapper" "component RevealSection: Item" "$(<"$STYLE")"
t_contains "the canvas picker uses the shared color editor" 'objectNamePrefix: "canvas"' "$(<"$STYLE")"
t_contains "the hue anchor follows global rounding" \
  'objectName: root.objectNamePrefix + "HueAnchor"' \
  "$(<"$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/ColorPicker.qml")"
t_contains "the color preview follows global rounding" \
  'objectName: root.objectNamePrefix + "ColorPreview"' \
  "$(<"$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/ColorPicker.qml")"
t_contains "the opacity strip uses the foreground ink" 'objectName: "canvasOpacityBarFill"' "$(<"$STYLE")"
t_contains "the crop handles follow global rounding" "radius: RoundingPolicy.radius" "$(<"$CROP")"
t_eq "the crop card has no close affordance" "0" \
  "$(grep -c 'canvasCropClose\|closeCrop' "$CROP" || true)"
t_eq "the crop footer has no reset button" "0" \
  "$(grep -c 'canvasCropReset\|label: "Reset"' "$CROP" || true)"
t_contains "the crop apply is gated by a changed crop" "enabled: root.cropDirty" "$(<"$CROP")"
t_contains "the crop card sizes itself around the image" "readonly property real _cardHeight" "$(<"$CROP")"
t_contains "the crop preview leaves room for the handles" "anchors.topMargin: 14" "$(<"$CROP")"
t_contains "the crop footer owns its action strip" "id: cropButtons" "$(<"$CROP")"
t_contains "the grid menu drops the dot qualifier" 'root.grid ? "Hide grid" : "Show grid"' "$(<"$CANVAS/CanvasWindow.qml")"
t_eq "Canvas does not keep a recent-document list" "0" \
  "$(grep -c '_recent\|_addRecent\|Recent' "$CANVAS/CanvasWindow.qml" || true)"
t_contains "the native picker gets an app-wide blocking veil" 'objectName: "canvasExternalPickerShield"' "$(<"$CANVAS/CanvasWindow.qml")"
t_contains "the veil is tied to the picker request" "externalPickerOpen: root._pickerId !== 0" "$(<"$CANVAS/CanvasWindow.qml")"
t_contains "the new-tab glyph uses the larger icon size" "iconSize: 18" "$(<"$CANVAS/CanvasWindow.qml")"
t_contains "focus mode has an auto-hidden top bar" "readonly property bool topBarShown" "$(<"$CANVAS/CanvasWindow.qml")"
t_contains "and an auto-hidden tool rail" "readonly property bool toolbarShown" "$(<"$CANVAS/CanvasWindow.qml")"
t_contains "and an auto-hidden style pane" "readonly property bool styleDockShown" "$(<"$CANVAS/CanvasWindow.qml")"
t_contains "closing the last tab quits through the controller" "controller.requestQuit()" "$(<"$CANVAS/CanvasWindow.qml")"
t_contains "the context menu can unlock the whole page" 'id: "unlockAll"' "$(<"$CANVAS/CanvasWindow.qml")"
t_contains "the toolbar can draw the selected geometry" "property string activeGeo" "$(<"$TOOLBAR")"
t_contains "the palette consumes the grouped catalog" "model: Theme.geoSections" "$(<"$TOOLBAR")"
t_contains "the palette preview has one fixed pen width" "ctx.lineWidth = 2 /" "$(<"$TOOLBAR")"
t_contains "handles only win over the selection they belong to" "function _selectionOwns(id)" "$(<"$SURFACE")"
t_contains "the box hit walk descends into containers" "function _boundsAt(s, world, tol)" "$(<"$SURFACE")"
t_contains "the selection's own area wins over objects behind it" "!root._hitIsAboveSelection(pointerHit)" "$(<"$SURFACE")"
t_eq "a text resize never becomes a fixed manual box" "0" \
  "$(grep -c 'text.autoSize = false' "$SURFACE" || true)"
t_contains "a text resize re-hugs the measured glyphs" \
  'const tw = Math.max(8, metrics.width + 2)' "$(<"$SURFACE")"
t_contains "selection export checks image readiness" "function _waitForExportImages(timedOut)" "$(<"$CANVAS/CanvasWindow.qml")"
t_contains "and collects image assets from the selection" "function _exportImageSources(palette)" "$(<"$CANVAS/CanvasWindow.qml")"
t_contains "image completion advances the export" "onImageLoaded: root._waitForExportImages(false)" "$(<"$CANVAS/CanvasWindow.qml")"
t_contains "and has a named image loader for the export canvas" 'objectName: "canvasExportCanvas"' "$(<"$CANVAS/CanvasWindow.qml")"
t_contains "the duplicate Draw dash is no longer offered" 'var dashes = [' "$(<"$THEME")"
t_eq "no Draw option survives in the dash catalog" "0" \
  "$(sed -n '/var dashes = \[/,/^]/p' "$THEME" | grep -c '{ id: "draw"' || true)"
t_eq "dash gaps no longer track the full stroke width" "0" \
  "$(grep -h 'width \* 2.1' "$THEME" "$MODEL" | wc -l | tr -d ' ')"
t_contains "legacy Draw documents normalize to Solid" 'if (s.dash === "draw") s.dash = "solid"' "$(<"$MODEL")"
t_contains "the theme switch has a system choice" \
  'Appearance.MODES.indexOf(String(state.themeMode))' "$(<"$CANVAS/CanvasWindow.qml")"
t_contains "and shows the monitor icon for it" 'root.themeMode === "system" ? "monitor"' "$(<"$CANVAS/CanvasWindow.qml")"
t_eq "the surface no longer cross-fades two palettes" "0" "$(grep -c 'fadeT\|_fadeFrom\|_paintedOnce' "$SURFACE" || true)"
t_eq "creation no longer yields to an existing selection" "0" "$(grep -c '_isCreationTool' "$SURFACE" || true)"
t_contains "a finished box is selected and the one-shot tool ends" 'root.host.finishTool()' "$(<"$SURFACE")"
t_contains "imported images use the shared Canvas asset path" '_imageAssetDir: Paths.canvasImagesDir' "$(<"$CANVAS/CanvasWindow.qml")"
t_contains "the asset path is under Vibranium state" 'readonly property string canvasImagesDir: root.vibraniumState + "/canvas"' "$(<"$SHELL_DIR/common/Paths.qml")"
t_contains "image import carries a request identity" 'const seq = ++root._imageSeq' "$(<"$CANVAS/CanvasWindow.qml")"
t_contains "the import identity reaches the scale stage" 'root._scaleImage(source, out, seq)' "$(<"$CANVAS/CanvasWindow.qml")"
t_contains "a stale export grab checks its generation" 'seq !== root._exportSeq' "$(<"$CANVAS/CanvasWindow.qml")"
t_contains "autosave never writes an open text transaction" 'root._editBase !== null && root.currentPath !== ""' "$(<"$CANVAS/CanvasWindow.qml")"
t_contains "a picker result never lands in another tab" 'targetTab !== root.activeTabId' "$(<"$CANVAS/CanvasWindow.qml")"
t_contains "or in a same-tab document reload" 'targetEpoch !== root._docEpoch' "$(<"$CANVAS/CanvasWindow.qml")"
t_contains "a closed tab releases its document" 'closing.destroy()' "$(<"$CANVAS/CanvasWindow.qml")"
t_contains "and freehand strokes get no box" 's.type !== "draw" && s.type !== "highlight"' "$(<"$SURFACE")"
t_contains "finishing a tool leaves an inline editor open" 'function finishTool()' "$(<"$CANVAS/CanvasWindow.qml")"
t_contains "and the per-selection size floor is explicit" "function _selectionMinSize()" "$(<"$SURFACE")"
t_contains "the shape palette only toggles when already active" 'root.tool === "geo" ? !root.geoOpen' "$(<"$TOOLBAR")"
t_eq "the tab dirty dot no longer overlaps the title" "0" "$(grep -c 'anchors.rightMargin: 29' "$CANVAS/CanvasWindow.qml" || true)"
t_contains "the dirty tab names itself in accent" 'tabChip.modelData.dirty ? Ui.solid("accent")' "$(<"$CANVAS/CanvasWindow.qml")"
t_contains "the toast uses the large body size" 'objectName: "canvasToastLabel"' "$(<"$CANVAS/CanvasWindow.qml")"
t_contains "and that label is fontL" 'font.pixelSize: Ui.fontL' "$(<"$CANVAS/CanvasWindow.qml")"

t_section "the document format constants and file extension"
MODEL="$CANVAS/CanvasModel.js"
t_contains "the model's format id is vibranium.canvas" 'var FORMAT = "vibranium.canvas"' "$(<"$MODEL")"
t_contains "the clipboard envelope has its own format id" \
  'var CLIP_FORMAT = "vibranium.canvas.clipboard"' "$(<"$MODEL")"
t_contains "the model version is 1" 'var VERSION = 1' "$(<"$MODEL")"
t_contains "the reader accepts the legacy vibranium.draw format" \
  'format !== "vibranium.draw"' "$(<"$MODEL")"
t_contains "a newer version is refused" \
  'document is from a newer Canvas version' "$(<"$MODEL")"
t_contains "the picker is limited to canvas files" '{ name: "Canvas", globs: ["*.canvas"] }' \
  "$(<"$CANVAS/CanvasWindow.qml")"
t_contains "and offers legacy JSON as a second filter" '{ name: "Legacy Canvas JSON", globs: ["*.json"] }' \
  "$(<"$CANVAS/CanvasWindow.qml")"

t_summary
