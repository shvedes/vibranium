#!/bin/bash
# Suite: canvas - the Canvas app's real QML surface, driven headlessly.
#
# The JS suites cover the document model and the theme tables. This one builds
# the actual CanvasWindow, Surface, StylePanel, Toolbar, Minimap and CropDialog
# and drives their functions across an event loop: tools, selection, style,
# undo, groups, locking, tabs, text resizing, crop state, file persistence,
# recovery, export guards and the measured layout of the chrome.
#
# The probe is ordinary CanvasWindow code; the driver owns the expected values.
# The window is hidden, and every writable XDG/VIBRANIUM root points into this
# suite's private work directory, so the run neither reads nor writes the
# session's Canvas preferences, recent list or recovery file.

RUNNER_RESULTS="${SHELL_TEST_RESULTS:-}"

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/qmlprobe.sh"

t_init "canvas" "the Canvas app: model actions, tabs, surface gestures, panel, file I/O and layout"

require_qs
require_tools mktemp rm mkdir grep sed awk base64

WORK="$(mktemp -d "${TMPDIR:-/tmp}/vb-shell-canvas.XXXXXX")"
ISOLATION="$WORK/env"
mkdir -p "$ISOLATION/config" "$ISOLATION/state/vibranium" \
  "$ISOLATION/cache/vibranium" "$ISOLATION/data" "$ISOLATION/run" \
  "$ISOLATION/state/vibranium/canvas"
export XDG_RUNTIME_DIR="$ISOLATION/run"
export XDG_CONFIG_HOME="$ISOLATION/config"
export XDG_STATE_HOME="$ISOLATION/state"
export XDG_CACHE_HOME="$ISOLATION/cache"
export XDG_DATA_HOME="$ISOLATION/data"
export VIBRANIUM="$ISOLATION/data"
export VIBRANIUM_STATE="$ISOLATION/state/vibranium"
export VIBRANIUM_CACHE="$ISOLATION/cache/vibranium"
export VIBRANIUM_RUNTIME="$ISOLATION/run"
# A real one-pixel PNG proves the export path loads the asset instead of
# painting the filename placeholder that a missing image used to produce.
export CANVAS_TEST_PNG="$WORK/pixel.png"
export CANVAS_TEST_OUT="$WORK/export.png"
printf '%s' 'iVBORw0KGgoAAAANSUhEUgAAAEAAAABAAQMAAACQp+OdAAAAA1BMVEX/AAAZ4gk3AAAAD0lEQVQoz2NgGAWjgHwAAAJAAAGMxat3AAAAAElFTkSuQmCC' \
  | base64 -d > "$CANVAS_TEST_PNG"

_QP_CFG="$(qp_setup)"

cleanup() {
  qp_teardown
  if [[ -n ${WORK:-} && -d $WORK ]]; then rm -rf "$WORK"; fi
  if [[ -z $RUNNER_RESULTS && -n ${SHELL_TEST_RESULTS:-} ]]; then
    rm -f "$SHELL_TEST_RESULTS"
  fi
}
trap_add cleanup
t_section "the probe reaches ##DONE## against a private filesystem"
if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/canvas.qml" 40; then
  t_no "the Canvas probe reached ##DONE##" "$(printf 'probe did not finish.\n%s' "$(qp_out | tail -40)")"
  t_summary
  exit $?
fi
qp_assert "the probe itself did not error" probe.error ""
t_eq "the recovery path is inside the suite's private state root" \
  "$VIBRANIUM_STATE/canvas-recovery.json" "$(qp_get probe.recoveryPath)"
t_eq "the probe built against the suite's private state root" \
  "$VIBRANIUM_STATE" "$(qp_get probe.stateRoot)"
t_file "the image export wrote a PNG file" "$CANVAS_TEST_OUT"
t_eq "the exported PNG is not empty" true \
  "$([[ -s $CANVAS_TEST_OUT ]] && echo true || echo false)"
qp_assert "the exported image source was loaded before capture" export.imageLoaded true
qp_assert "the export canvas cleared its pending path" export.pendingCleared true
qp_assert "and the export retired (canvas collapsed after the save verdict)" export.canvasRetired true

# ---------------------------------------------------------------- facade
t_section "the resident facade and the app gateway"
qp_assert "the facade's id is canvas" app.tag canvas
qp_assert "the facade reports readiness without building a window" app.ready true
qp_assert "Canvas starts hidden" app.visible false
qp_assert "status reports the same hidden state" app.status.visible false
qp_assert "status reports an idle, not-yet-built controller" app.status.controller idle
qp_assert "a relative path is refused over IPC" app.open.relativeError invalid-argument
qp_assert "an absolute path is accepted as itself" app.asPath.absolute /tmp/a.canvas
qp_assert "a file: URL is decoded to an absolute path" app.asPath.file "/tmp/a b.canvas"
qp_assert "a relative path normalizes to empty" app.asPath.relative ""
qp_assert "closing an already hidden Canvas is a no-op success" app.close.hidden true
qp_assert "the facade registered the canvas id" app.registry true
qp_assert "Registry.get reads the facade's tag" app.registered.tag canvas
qp_assert "Registry.call reaches the facade's status verb" app.registry.call true

t_section "the lazy controller queues requests until its window exists"
qp_assert "the controller has not built a window yet" controller.window.idle true
qp_assert "localhost names a local file" app.asPath.localhost /tmp/a.canvas
qp_assert "nonlocal authorities are refused" app.asPath.remote ""
qp_assert "relative file URLs are refused" app.asPath.relativeUrl ""
qp_assert "absolute paths preserve literal percent escapes" app.asPath.literalPercent /tmp/a%20b.canvas
qp_assert "the cold facade accepts a new-document request" app.new.accepted true
qp_assert "an open request is accepted while the window loads" app.open.replaced accepted
qp_assert "only the latest request reaches the window" app.request.latest open
qp_assert "close succeeds during loading" app.close.loading true
qp_assert "close retires the pending request" app.request.retired true

# ---------------------------------------------------------------- window
t_section "the window's initial contract"
qp_assert "a fresh window has one tab" win.tabs 1
qp_assert "and that tab is active" win.active true
qp_assert "tab ids carry the tab: prefix" win.tab.id.prefix true
qp_assert "the first tab is Untitled" win.tab.name Untitled
qp_assert "the native window starts hidden" win.window.visible false
qp_assert "the native window is titled Canvas" win.window.title Canvas
qp_assert "the default canvas window is 1280 wide" win.window.width 1280
qp_assert "and 860 high" win.window.height 860
qp_assert "the drawing defaults to black ink" win.default.color black
qp_assert "with full opacity" win.default.opacity 1
qp_assert "the active page has an id" win.page.id true
qp_assert "keyboard shortcuts stay off while Canvas is hidden" win.shortcuts.enabled false
qp_assert "the inspector dock is 276 wide" win.styleDock.width 276
qp_assert "an empty document reports no content" win.hasContent.empty false
qp_assert "one shape makes it contentful" win.hasContent.one true
qp_assert "an empty selection uses the arc style snapshot" win.snapshot.kind arc
qp_assert_match "the selected shape is addressed by shape: id" win.primary.id '^shape:'
qp_assert "the visible top-level shape count is one" win.visibleShapes 1

# ---------------------------------------------------------------- editing
t_section "selection, style, undo and grouping"
qp_assert "selecting one shape leaves one selected" select.one 1
qp_assert "applyStyle writes color to the selection" style.applied red
qp_assert "and updates the default for the next shape" style.default red
qp_assert "applyStyle writes opacity to the selection" style.opacity 0.55
qp_assert "undo restores the color before the opacity edit" undo.color red
qp_assert "undo restores full opacity" undo.opacity 1
qp_assert "redo reapplies the opacity edit" redo.opacity 0.55
qp_assert "grouping two shapes selects the group" group.selection 1
qp_assert "the primary shape is the group" group.type group
qp_assert "ungrouping selects both children" ungroup.selection 2
qp_assert "and the primary shape is a geo again" ungroup.type geo
qp_assert "lock sets the lock flag" lock.value true
qp_assert "locking clears the selection" lock.selection 0
qp_assert "a locked shape cannot be selected" lock.cannotSelect 0
qp_assert "the context menu offers unlock all for a locked page" lock.unlockEnabled true
qp_assert "unlock all clears the lock" lock.unlocked true
qp_assert "and stops offering itself" lock.unlockDisabledAfter true
qp_assert "bring-to-front raises the selected shape" front.index true
qp_assert "send-to-back lowers it" back.index true
qp_assert "duplicate creates one shape" duplicate.count 1
qp_assert "and selects the duplicate" duplicate.selection 1
qp_assert "the duplicate is offset by 18,18" duplicate.offset true
qp_assert "nudge moves by the requested delta" nudge.position 33,23
qp_assert "resetRotation zeroes rotation" reset.rotation 0
qp_assert "resetStyle clears the flip" reset.flip false
qp_assert "removeSelection removes the shape" delete.removed true

t_section "clipboard, export guards and clear-all"
qp_assert "copySelection accepts a non-empty selection" copy.selected true
qp_assert "and fills the internal clipboard" copy.clipboard true
qp_assert "pasting that clipboard creates a shape" paste.result true
qp_assert "and selects it" paste.selection 1
qp_assert "the first paste is offset by 20,20" paste.offset 30,30
qp_assert "an empty document refuses PNG export" export.empty false
qp_assert "an image-bearing document refuses SVG export" export.imageSvg false
qp_assert "clearAll removes every visible shape" clear.shapes 0
qp_assert "and clears the selection" clear.selection 0
qp_assert "undo restores the cleared shapes" clear.undo 2

# ---------------------------------------------------------------- keys
t_section "the canvas key handler"
qp_assert "G is accepted" key.geo true
qp_assert "and selects the shape tool" key.tool.geo geo
qp_assert "Q is accepted" key.sticky true
qp_assert "and toggles the sticky tool lock" key.locked true
qp_assert "Delete is accepted" key.delete true
qp_assert "and removes the selected shape" key.removed 0
qp_assert "an arrow key nudges by one" key.nudge 1
qp_assert "Shift+arrow nudges by ten" key.nudge.shift 11
qp_assert "with no selection an arrow key pans the camera" key.pan true
qp_assert "Escape leaves no selection" key.escape 0

# ---------------------------------------------------------------- context
t_section "the context menu's action table"
qp_assert "the menu publishes 14 actions" context.count 14
qp_assert "edit is enabled for a text shape" context.edit true
qp_assert "duplicate is enabled for a single shape" context.duplicate true
qp_assert "group needs two shapes" context.group false
qp_assert "ungroup needs a group" context.ungroup false
qp_assert "crop needs an image" context.crop false
qp_assert "resetRotation needs a selection" context.resetRotation false
qp_assert "edit is disabled with no selection" context.emptyEdit false
qp_assert "paste is available even with no selection" context.emptyPaste true
qp_assert "requestContextMenu opens the menu" context.open true
qp_assert "running a context action closes it" context.closed true

# ---------------------------------------------------------------- tabs
t_section "tabs are independent documents"
qp_assert "newTab adds a second tab" tab.afterNew 2
qp_assert "and activates it" tab.newActive true
qp_assert "the second tab is named Untitled 2" tab.newName "Untitled 2"
qp_assert "switching back activates the first tab" tab.backActive true
qp_assert "the untouched first tab has no shapes" tab.firstShapes 0
qp_assert "the second tab keeps its one shape" tab.secondShapes 1
qp_assert "and keeps its selection" tab.secondSelection 1
qp_assert "and keeps its camera zoom" tab.secondCamera 2
qp_assert "closing an inactive tab leaves one" tab.closeInactive 1
qp_assert "and activates the remaining tab" tab.closeActive true
qp_assert "closing a pristine tab needs no prompt" tab.dirtyClose false
qp_assert "closing a dirty tab opens the prompt" tab.prompt true
qp_assert "with both tabs still present" tab.dirtyCount 2
qp_assert "cancel keeps both tabs" tab.cancelCount 2
qp_assert "discard closes the dirty tab" tab.discardCount 1
qp_assert "newDocument reuses a pristine tab" tab.pristineNew 1
qp_assert "newDocument opens a tab when the active one is dirty" tab.dirtyNew 2
qp_assert "closing the window prompts for a dirty background tab" tab.windowCloseNeedsPrompt true
qp_assert "the close prompt targets the dirty tab" tab.windowCloseTargetsDirty true
qp_assert "cancelling the close keeps both tabs" tab.windowCloseCancelKeepsTabs true
qp_assert "the next untitled name avoids the open names" tab.nameSecond "Untitled 3"
qp_assert "filename extraction takes the basename" tab.filename a.canvas

# ---------------------------------------------------------------- surface
t_section "the surface: creation, selection, movement and hit testing"
qp_assert "a drag on empty canvas shows one draft shape" surface.draft 1
qp_assert "release commits the shape" surface.created true
qp_assert "and selects it" surface.selected 1
qp_assert "the drawn rectangle is 0,0,100,100" surface.geometry 0,0,100,100
qp_assert "the selection exposes nine handles" surface.handles 9
qp_assert "style applies to the live shape" surface.liveColor red
qp_assert "including opacity" surface.liveOpacity 0.55
qp_assert "dragging the shape enters move mode" surface.moveMode move
qp_assert "without starting a marquee" surface.moveMarquee true
qp_assert "and translates it by the pointer delta" surface.moveGeometry 10,10
qp_assert "the frontmost shape wins the hit test" hit.foreground true
qp_assert "empty space selects the shape behind it" hit.background true
qp_assert "a selected background's handle cannot steal a foreground click" hit.handleOverForeground true
qp_assert "a handle over a shape behind the selection still resizes it" hit.handleOverBackground true
qp_assert "a selected child moves from its whole area" hit.childArea true
qp_assert "a text resize keeps auto-size on" text.auto true
qp_assert "and re-hugs the measured glyph width" text.hugsWidth true
qp_assert "and height" text.hugsHeight true
qp_assert_match "the text grew past its original scale" text.fontScale '^[2-9](\.|$)'
qp_assert "multi-selection scales the first text" text.multiFirst true
qp_assert "and the second text" text.multiSecond true
qp_assert "shrinking stops at the minimum scale" text.shrinkScale 0.15
qp_assert "shrinking keeps auto-size on" text.shrinkAuto true
qp_assert "and still snaps the box to the glyph metrics in width" text.shrinkHugsWidth true
qp_assert "or height" text.shrinkHugsHeight true
qp_assert "dragging empty canvas with Select starts a pan" surface.emptyDragMode pan
qp_assert "and moves the camera like Hand" surface.emptyDragCamera true
qp_assert "while keeping the selection intact" surface.emptyDragSelection 1
qp_assert "clicking empty canvas still clears the selection" surface.emptyClickSelection 0
qp_assert "editing a frame opens a compact popup" frame.popupCompact true
qp_assert "the popup is a normal control width" frame.popupWidth 260
qp_assert "and height" frame.popupHeight 34
qp_assert "the popup sits above the frame title" frame.popupAboveTitle true
qp_assert "the popup aligns with the frame's left edge" frame.popupAlignsLeft true
qp_assert "the popup clears the title glyphs" frame.popupTitleGap 8
qp_assert "and edits the title without wrapping" frame.popupNoWrap true
qp_assert "the popup uses chrome text for contrast" frame.popupTextColor "$(qp_get frame.popupChromeText)"
qp_assert "a frame title above the box is a hit target" frame.titleHit true
qp_assert "Fit starts a real camera animation" fit.running true
qp_assert "and marks the camera as fitting" fit.animating true
qp_assert "Fit lands when motion is disabled mid-flight" fit.finishesWhenDisabled true

# ---------------------------------------------------------------- panel
t_section "the inspector's action gating and opacity control"
qp_assert "the panel is 276 wide" panel.width 276
qp_assert "nothing is enabled without a selection" panel.noSelectionEnabled false
qp_assert "group is enabled with two shapes" panel.twoGroup true
qp_assert "align is enabled with two shapes" panel.twoAlign true
qp_assert "distribute is disabled with only two shapes" panel.twoDistribute false
qp_assert "edit is disabled for two geo shapes" panel.twoEdit false
qp_assert "crop is disabled for two geo shapes" panel.twoCrop false
qp_assert "distribute is enabled with three shapes" panel.threeDistribute true
qp_assert "ungroup is enabled for a group" panel.groupUngroup true
qp_assert "crop is enabled for an image" panel.imageCrop true
qp_assert "edit is not an image action" panel.imageEditEnabled false
qp_assert "a non-select tool disables shape actions" panel.toolDisabled true
qp_assert "the panel reads the selected shape's opacity" panel.opacity 0.55
qp_assert "and its ink" panel.opacityInk "#1d1d1d"
qp_assert "the ink is a valid hex color" panel.opacityHex true
qp_assert "resetOpacity returns the shape to full opacity" panel.opacityReset 1
qp_assert "the opacity strip maps 25% to 0.25" panel.opacityAt 0.25
qp_assert "a zero-width press changes nothing" panel.badWidth 0.25
qp_assert "the custom color field accepts a hex" panel.acceptHex true
qp_assert "and applies it" panel.hexColor "#00ff00"
qp_assert "it rejects a non-color" panel.rejectedHex true
qp_assert "the custom picker starts closed" panel.customOpen false
qp_assert "openCustom opens it" panel.customOpened true
qp_assert "closeCustom closes it" panel.customClosed true
qp_assert "the separate opacity swatch is gone" panel.opacitySwatch false
qp_assert "the opacity header names the control" panel.opacityHeaderText Opacity
qp_assert "and shows the live percentage" panel.opacityPercent 25%
qp_assert "the header sits above its strip" panel.opacityHeaderAboveBar true
qp_assert "the selected color tile shows the alpha checker" panel.colorCheckerVisible true
qp_assert "and its fill carries the live alpha" panel.colorFillAlpha 0.25
qp_assert "the custom tile previews its own alpha" panel.customCheckerVisible true
qp_assert "the opacity control sits under the color grid" panel.opacityUnderColors true
qp_assert "and spans its width" panel.opacityFullWidth true
qp_assert "the Style title has a section rule" panel.titleRule true
qp_assert "and it starts after the title" panel.titleRuleStartsAfterTitle true
qp_assert "the opacity strip uses the normal foreground" panel.opacityFillForeground true
qp_assert "the hue anchor follows global rounding" panel.hueAnchorRadius 0
qp_assert "the color preview follows global rounding" panel.colorPreviewRadius 0
qp_assert "the expected picker radius matches the policy" panel.expectedRadius 0
qp_assert "all four fill chips are present" panel.fillChips 4
qp_assert "and each keeps a resting border" panel.fillRestingBorders true
qp_assert "the three dash chips fill their row" panel.dashChips 3
qp_assert "in three columns" panel.dashColumns 3
qp_assert "that reach the pane's right edge" panel.dashSpansPane true
qp_assert "a shape without a label hides label placement" panel.labelRevealPlain false
qp_assert "a shape with a label reveals it" panel.labelRevealText true
qp_assert "label placement buttons span the pane" panel.labelAlignSpan 252
qp_assert "and the vertical row does too" panel.labelValignSpan 252
qp_assert "arrow kind buttons span the pane" panel.arrowKindSpan 252
qp_assert "line spline buttons span the pane" panel.lineSplineSpan 252
qp_assert "the action slot for duplicate exists" panel.actionSlot true
qp_assert "and is enabled for the current selection" panel.actionEnabled true
qp_assert "the text style section reveals for a text selection" panel.textStyleReveal true
qp_assert "with measured content height" panel.textStyleHeight 49
qp_assert "three text-style chips fill the row" panel.richChips 3
qp_assert "and span the panel's content width" panel.richSpan 252
qp_assert "three text-align chips fill the row" panel.alignChips 3
qp_assert "and span the panel's content width" panel.alignSpan 252
qp_assert "the measured row width is the inspector content width" panel.contentWidth 252

# ---------------------------------------------------------------- files
t_section "saving, opening, autosave and recovery"
qp_assert "saving writes the document" file.save true
qp_assert "and records the path" file.currentPath true
qp_assert "and clears dirty" file.clean true
qp_assert "the saved JSON carries one shape" file.savedShapes 1
qp_assert_match "the document name comes from the filename" file.savedName '^vb-canvas-probe-[0-9]+$'
qp_assert "the tab records the saved path" file.tabPath true
qp_assert "saving again succeeds" file.resave true
qp_assert "and writes both shapes" file.resavedShapes 2
qp_assert "autosave writes the current file" file.autosaveShapes 3
qp_assert "autosave preserves an external edit" file.autosavePreservesExternalEdit true
qp_assert "opening an already-open path succeeds" file.openExisting true
qp_assert "without duplicating a tab" file.existingTabs true
qp_assert "and switches to the tab that owns it" file.existingActive true
qp_assert "opening a missing file is refused" file.missing false
qp_assert "opening malformed JSON is refused" file.invalid false
qp_assert "opening a second document succeeds" file.openCopy true
qp_assert "and creates a tab" file.copyTab true
qp_assert "with the same three shapes" file.copyShapes 3
qp_assert "autosave writes the recovery file for an unsaved document" file.recoveryWritten true
qp_assert "recovery detection finds it" file.recoveryDetected true
qp_assert "restoreRecovery restores its shape" file.recoveredShapes 1
qp_assert "and marks the document dirty" file.recoveredDirty true
qp_assert "recovery is cleared after restore" file.recoveryCleared true
qp_assert "a corrupt recovery file is not advertised" file.recoveryCorrupt true
qp_assert "a discarded untitled tab has recovery to drop" file.recoveryDiscardReady true
qp_assert "saving another tab keeps the owner's recovery" file.saveKeepsOtherRecovery true
qp_assert "closing that saved tab keeps it too" file.closeSavedTabKeepsRecovery true
qp_assert "discarding the tab clears its recovery snapshot" file.recoveryDiscardClears true
qp_assert "recovery records private image ownership" file.recoveryTracksImage true
qp_assert "the private image is available until discard" file.privateImageBeforeDiscard true
qp_assert "discard deletes the private image file" file.privateImageDeleted true
qp_assert "discard preserves an image referenced by a saved drawing" file.savedImagePreserved true
t_file "discard preserves the original import source" "$CANVAS_TEST_PNG"
qp_assert "and the tab set survives the discard" file.recoveryDiscardReopens true

# ---------------------------------------------------------------- aux
t_section "crop, toolbar, minimap and zoom readout"
qp_assert "the crop dialog resolves its shape" crop.shape true
qp_assert "and its image asset" crop.asset true
qp_assert "and reads the source width" crop.imageW 400
qp_assert "the stored crop loads its left edge" crop.loadedLeft 0.25
qp_assert "and right edge" crop.loadedRight 0.75
qp_assert "inverted crop edges are clamped" crop.clamped true
qp_assert "setImageCrop writes the top edge" crop.applied 0.2
qp_assert "a full crop is removed rather than stored" crop.fullRemoved true
qp_assert "the crop title is larger than body copy" crop.titleSize 18
qp_assert "the crop card has no close button" crop.hasClose false
qp_assert "the crop footer has no reset button" crop.hasReset false
qp_assert "apply is disabled until the crop changes" crop.applyInitiallyDisabled true
qp_assert "and becomes available after a change" crop.applyEnabled true
qp_assert "the dirty crop state is exposed" crop.cropDirty true
qp_assert "the crop footer buttons stay inside the card" crop.footerFits true
qp_assert "the crop footer sits on the card edge" crop.bottomGap 14
qp_assert "crop handles follow global rounding" crop.handleRadius 0
qp_assert "the expected crop radius matches the policy" crop.expectedRadius 0
qp_assert "the toolbar publishes 13 tools" toolbar.tools 13
qp_assert "in their stable order" toolbar.ids "select,hand,draw,eraser,arrow,text,note,image,line,highlight,laser,frame,geo"
qp_assert "the rail is 52 wide" toolbar.width 52
qp_assert "the shape palette starts closed" toolbar.palette false
qp_assert "the palette is grouped into five sections" toolbar.geoSections 5
qp_assert "and the sections are in display order" toolbar.geoLabels "Basic,Polygons,Arrows,Marks,Decorative"
qp_assert "the toolbar knew the selected shape geometry" toolbar.selectedGeo rectangle
qp_assert "and the rail draws that geometry" toolbar.activeGeo rectangle
qp_assert "the minimap is 196 by 132" minimap.size 196x132
qp_assert "and is bound to the document host" minimap.host true
qp_assert "the minimap swallows canvas right-clicks" minimap.inputBlocksRight true
qp_assert "the minimap scales with the live canvas zoom" minimap.zoomScales true
qp_assert "and stays centered on the live camera" minimap.zoomCenters true
qp_assert "dragging converts screen delta through the live scale" minimap.dragCamera "110,220"
qp_assert "the zoom readout is present" zoom.readout true
qp_assert "the selection export collects its image sources" export.imageSources 1
qp_assert "switching to the move tool clears the selection" tool.selectionAfterHand 0

# ---------------------------------------------------------------- layout
t_section "dash styles, theme mode, size floors and palette arming"
qp_assert "the duplicate Draw style is gone" dash.hasDraw false
qp_assert "the dash picker offers three styles" dash.count 3
qp_assert "in their stable order" dash.ids "solid,dashed,dotted"
qp_assert "the XL dotted gap keeps the dot chain tight" dash.xlDottedGap 32.5
qp_assert "the light choice enables the light palette" theme.light true
qp_assert "cycling reaches dark" theme.dark true
qp_assert "and then follows the system palette" theme.system true
qp_assert "the system option uses the monitor icon" theme.icon monitor
qp_assert "the theme tooltip names only the mode" theme.tip System
qp_assert "a creation tool draws over the object beneath it" create.overObjectCount true
qp_assert "the new box is selected automatically" create.overObjectSelects true
qp_assert "and the one-shot tool hands back Select" create.finishesTool true
qp_assert "so the next drag on the new box moves it" create.autoBoxMode move
qp_assert "the object follows that drag" create.autoBoxMoved true
qp_assert "Q keeps the creation tool armed" create.stickyKeepsTool true
qp_assert "so a press on the selected box draws instead of moving" create.stickyDrawsAgain true
qp_assert "the draw tool stays armed after a stroke" draw.keepsTool true
qp_assert "and leaves no selection box" draw.noBox true
qp_assert "drawing over a previous stroke draws again" draw.drawsOverStroke true
qp_assert "the editor is open before the tool finishes" finish.editorOpen true
qp_assert "finishing a tool leaves an open text editor alone" finish.editorStays true
qp_assert "and arms Select" finish.toolSelect true
qp_assert "clicking Select keeps the selection" tool.selectKeepsSelection true
qp_assert "arming another tool drops it" tool.switchClears true
qp_assert "a tiny drag still produces a usable geometry" size.geoMin true
qp_assert "a too-short arrow is discarded" size.arrowMin true

# ---------------------------------------------------------------- invariants
t_section "state ownership, request identity and asset lifetime"
qp_assert "theme mode derives dark on the same turn" theme.derivedDark true
qp_assert "and follows the system palette" theme.derivedSystem true
qp_assert "returning to light clears it" theme.derivedLight true
qp_assert "the canvas surface opens the text editor" tool.geoEditorOpen true
qp_assert "arming a geometry commits an open text editor" tool.geoCommitsEditor true
qp_assert "and arms the requested geometry" tool.geoArmed true
qp_assert "replacing a document advances its generation" doc.epochAdvances true
qp_assert "a style chip applies live during text editing" style.editingAppliesLive true
qp_assert "cancelling the editor rolls the style back" style.editingCancelRestores true
qp_assert "imported images live in the Canvas state directory" image.persistentDir "$VIBRANIUM_STATE/canvas"
qp_assert "stored image filenames use an unprefixed id" image.filename true
qp_assert "only one image import can be active" image.singleFlight true
qp_assert "switching tabs retires the import" image.tabSwitchCancels true
qp_assert "and keeps the tab set stable" image.tabSwitchRestores true
qp_assert "a clipboard read does not follow a tab switch" clipboard.tabSwitchCancels true
qp_assert "a new tab starts at its save point" tabs.newSavePoint true
qp_assert "a new export retires the pending one" export.retired true
qp_assert "and takes over the export canvas" export.replaced true
qp_assert "retiring clears the canvas state" export.cleared true
qp_assert "a selection export ignores images outside it" export.selectionIgnoresImages true
qp_assert "a page export ignores images on other pages" export.pageIgnoresOffPageImages true
qp_assert "and finds the image on its own page" export.pageFindsImage true
qp_assert "the menu guard ignores a stale export selection" export.pageGuardIgnoresSelection true
qp_assert "an export stays on the page it started from" export.capturedPage true
qp_assert "the editor is open before autosave runs" file.autosaveEditorOpen true
qp_assert "autosave leaves a saved file alone during an open edit" file.autosaveSkipsEditing true
qp_assert "a document can reach a save point" file.savePoint true
qp_assert "editing past the save point dirties it" file.editedDirty true
qp_assert "undo back to the save point is clean" file.undoClean true
qp_assert "redo past it is dirty again" file.redoDirty true
qp_assert "and writes it after the edit commits" file.autosaveAfterEditor true
qp_assert "a note keeps its own 40px floor" size.noteMin "40,40"
qp_assert "and resizing through its anchor does not collapse it" size.noteResizeMin true
qp_assert "choosing Shape while another tool is active does not open the palette" toolbar.paletteInactive true
qp_assert "clicking the already-active Shape opens it" toolbar.paletteActive true
qp_assert "and clicking it again closes it" toolbar.paletteClosed true

t_section "the visible chrome's measured layout"
t_match "the tab strip has at least one chip" '^[1-9][0-9]*$' "$(qp_get layout.chips)"
qp_assert "the chip count matches the open tabs" layout.tabsMatch true
qp_assert "every tab has a label" layout.labelsMatch true
qp_assert "a tab chip is 28 high" layout.chipHeight 28
qp_assert "the new-tab button is also 28 high" layout.newTabHeight 28
qp_assert "and its glyph is larger than body copy" layout.newTabIconSize 18
qp_assert "the new-tab button has no tooltip" layout.newTabTip ""
qp_assert "the tab close button has no tooltip" layout.closeTabTip ""
qp_assert "the tab close glyph turns red on hover" layout.closeTabHoverColor red
qp_assert "the hover raster itself is red" layout.closeTabHoverIconColor red
qp_assert "and its crossfade follows motion policy" layout.closeTabHoverGated true
qp_assert "the hover raster starts transparent" layout.closeTabHoverRest 0
qp_assert "the top bar's hairline is opaque" layout.topBarBorderAlpha 1
qp_assert "the tool rail's hairline is opaque" layout.toolbarBorderAlpha 1
qp_assert "the inspector's hairline is opaque" layout.styleBorderAlpha 1
qp_assert "the minimap's hairline is opaque" layout.minimapBorderAlpha 1
qp_assert "the light minimap edge keeps its contrast" layout.minimapBorderContrast true
qp_assert "the minimap sits under the style dock" layout.minimapBelowStyle true
qp_assert "the focus reveal band is wider" layout.hoverBand 32
qp_assert "the top bar swallows clicks over its empty space" layout.topBarShield true
qp_assert "the tool rail swallows clicks over its empty space" layout.toolbarShield true
qp_assert "the style dock swallows clicks over its empty space" layout.styleShield true
qp_assert "the tab strip is centered in the top bar" layout.tabsCentered true
qp_assert "the strip grows to the right, never backwards" layout.leftGrowing true
qp_assert "tab labels are left-aligned" layout.labelLeft 1
qp_assert "the clear-all button exists" layout.clear true
qp_assert "it is transparent" layout.clearColor "#00000000"
qp_assert "named clear" layout.clearName clear
qp_assert "and is red because the page has content" layout.clearColorKey red
qp_assert "the zoom readout exists in the window chrome" layout.zoom true
qp_assert "and contains exactly one text child" layout.zoomChildren 1
qp_assert "the focus-mode dock has animated shut" layout.focusDock 0
qp_assert "focus mode hides the top bar" layout.focusTop false
qp_assert "the tool rail is hidden too" layout.focusToolbar false
qp_assert "and so is the style pane" layout.focusStyle false
qp_assert "the top bar is parked above the window" layout.focusTopHidden true
qp_assert "the tool rail is parked past the left edge" layout.focusToolbarHidden true
qp_assert "the style dock still exists while hidden" layout.styleDockExists true
qp_assert "hovering the top edge brings the top bar back" layout.focusTopReveal true
qp_assert "hovering the left edge brings the rail back" layout.focusToolbarReveal true
qp_assert "hovering the right edge brings the styles back" layout.focusStyleReveal true
qp_assert "closing the only tab closes the window's document set" layout.closeLastTabs 0
qp_assert "and leaves no active tab" layout.closeLastActive true
qp_assert "the top bar exists" layout.topBar true
qp_assert "the file menu exists" layout.fileMenu true
qp_assert "the context menu exists" layout.contextMenu true
qp_assert "the help card exists" layout.help true
qp_assert "the prompt card exists" layout.prompt true
qp_assert "the toast exists" layout.toast true
qp_assert "the toast text is larger than body copy" layout.toastFont 13
qp_assert "a dirty tab names itself in accent" layout.dirtyLabelAccent true

t_summary
