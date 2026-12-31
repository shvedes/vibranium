#!/bin/bash
# Suite: the shared context-menu library's source contract.
#
# Placement arithmetic is covered by suites/js/context-menu-placement.test.mjs;
# the shared card's layout and activation by suites/qml/context-menu-test.sh.
# This suite reads the contracts that cannot be driven offscreen: one styling
# owner, the motion gate, wheel containment, the activation guard and the
# surface host's claim/net/focus responsibilities.

source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"

t_init "context-menu" "one library owns rows, placement, fade, dismissal and the surface host"

CM="$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/ContextMenu.qml"
CM_SRC="$(<"$CM")"
PLACE="$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/ContextMenuPlace.js"
PLACE_SRC="$(<"$PLACE")"
SURFACE="$SHELL_DIR/common/ui/ContextMenuSurface.qml"
SURFACE_SRC="$(<"$SURFACE")"
QLDIR="$(<"$SHELL_DIR/common/qmldir")"
UI_QLDIR="$(<"$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/qmldir")"
UI="$(<"$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/Ui.qml")"

t_section "the library is a self-contained, registered feature"
t_file "the menu type exists" "$CM"
t_file "the placement engine exists" "$PLACE"
t_file "the surface host exists" "$SURFACE"
t_contains "the menu is exported from Vibranium.Common.Ui" \
  "ContextMenu 1.0 ContextMenu.qml" "$UI_QLDIR"
t_contains "the surface host is exported too" \
  "ContextMenuSurface 1.0 ui/ContextMenuSurface.qml" "$QLDIR"
t_contains "the placement engine is a pure library" ".pragma library" "$PLACE_SRC"
t_not_contains "and has no Qt imports" "import Qt" "$PLACE_SRC"

t_section "the card owns one row rhythm and one styling source"
t_contains "the row height is a shared token" "property int rowHeight: Ui.menuRowH" "$CM_SRC"
t_contains "the row gap is a shared token" "property int rowGap: Ui.menuRowGap" "$CM_SRC"
t_contains "the card inset is a shared token" "property int padding: Ui.menuPad" "$CM_SRC"
t_contains "the row inset is the spacing step" "property int rowPadding: Ui.m" "$CM_SRC"
t_contains "separators are records, not caller chrome" \
  "readonly property bool isSeparator" "$CM_SRC"
t_contains "a separator owns its vertical breathing" \
  "property int separatorHeight: Ui.menuSepH" "$CM_SRC"
t_contains "and an inset from both edges" \
  "property int separatorInset: root.rowPadding" "$CM_SRC"
t_contains "its delegate is taller than the hairline" \
  "height: entryRow.isSeparator ? root.separatorHeight : root.rowHeight" "$CM_SRC"
t_contains "the hairline is inset on both sides" \
  "anchors.leftMargin: root.separatorInset" "$CM_SRC"
t_contains "and centered in the separator box" \
  "anchors.verticalCenter: parent.verticalCenter" "$CM_SRC"
t_contains "disabled rows are a record field" \
  "readonly property bool rowEnabled: modelData.enabled !== false" "$CM_SRC"
t_contains "check and radio indicators are owned here" \
  'entryRow.indicator === "radio"' "$CM_SRC"
t_contains "themed icons and image sources share one row" \
  "property bool _painted: false" "$CM_SRC"
t_contains "submenu rows wear the trailing chevron" \
  "visible: entryRow.hasChildren" "$CM_SRC"
t_contains "the chevron direction reads the resolved cascade side" \
  'String(root._cascadeRenderedPlace.side) === "left"' "$CM_SRC"
t_contains "and only the row that owns the open cascade flips" \
  "root._cascadeOwner === entryRow" "$CM_SRC"
t_contains "the glyph follows that side" \
  'text: entryRow.cascadeOpensLeft ? "‹" : "›"' "$CM_SRC"
t_not_contains "no second horizontal boundary calculation is added" \
  "cascadeOpensLeft = entryRow.x" "$CM_SRC"

t_section "the card owns open, placement and fade"
t_not_contains "no unmanaged switch remains" "property bool managed" "$CM_SRC"
t_contains "the card starts faded out" "property real _fadeOpacity: 0" "$CM_SRC"
t_contains "the card opens at a point" "function openAt(x, y)" "$CM_SRC"
t_contains "or hangs off an anchor rectangle" "function openFor(rect)" "$CM_SRC"
t_contains "placement is the shared engine" "Place.place({" "$CM_SRC"
t_contains "anchor placement reads its rectangle" "anchor: root.anchorRect" "$CM_SRC"
t_contains "the card is clamped inside its bounds" \
  "bounds: { width: root.boundWidth, height: root.boundHeight }" "$CM_SRC"
t_contains "the card's own opacity is the fade" "opacity: root._fadeOpacity" "$CM_SRC"
t_contains "and its position is always placed" "x: root._placeResult.x" "$CM_SRC"
t_contains "the fade follows the shared fast token" \
  "duration: Ui.fastMs" "$CM_SRC"
t_contains "the fade respects the global motion policy" \
  "if (!MotionPolicy.enabled)" "$CM_SRC"
t_not_contains "no consumer-facing Behavior is required" \
  "Behavior on opacity" "$CM_SRC"

t_section "activation and scrolling are guarded here"
t_contains "all pointer activation goes through one guard" \
  "onClicked: root.activate(entryRow.modelData)" "$CM_SRC"
t_contains "the guard refuses separators" \
  "entry.separator === true || entry.enabled === false" "$CM_SRC"
t_contains "an accepted row closes before it reports" \
  "if (root.autoClose) root.close()" "$CM_SRC"
t_contains "activation closes exactly once" "root.closed()" "$CM_SRC"
t_contains "the wheel is contained when the list is not scrollable" \
  "if (!flick.interactive) wheel.accepted = true" "$CM_SRC"

t_section "the surface host owns the layer and the interaction"
t_contains "the host is a layer surface" "LayerSurface {" "$SURFACE_SRC"
t_contains "on the popup namespace" 'surface: "vibranium:popup"' "$SURFACE_SRC"
t_contains "it claims the screen while open" \
  "SurfaceClaim.claim(root.claimId, root.close, root)" "$SURFACE_SRC"
t_contains "and releases the claim on close" \
  "SurfaceClaim.release(root._claim)" "$SURFACE_SRC"
t_contains "it drops a claim left by a dying host" \
  "SurfaceClaim.releaseOwner(root)" "$SURFACE_SRC"
t_contains "outside presses are the shared net's job" "DismissNet {" "$SURFACE_SRC"
t_contains "input is grabbed only while open" "active: root.open" "$SURFACE_SRC"
t_contains "Escape reaches one scope" "FocusScope {" "$SURFACE_SRC"
t_contains "and backs out a submenu before closing" \
  "if (root.canGoBack) root.backRequested()" "$SURFACE_SRC"
t_contains "the host places against the screen, not itself" \
  "return s ? s.width : root.width" "$SURFACE_SRC"
t_contains "anchor placement reads the anchor's parent origin" \
  "AnchorMap.mappedRect(root.anchorItem, root.anchorWindow.contentItem)" "$SURFACE_SRC"
t_contains "a point menu opens through the same host" \
  "function openAt(x, y)" "$SURFACE_SRC"
t_not_contains "the host no longer passes a mode switch" "managed:" "$SURFACE_SRC"
t_contains "the card's open binding is never self-closed" \
  "autoClose: false" "$SURFACE_SRC"
t_contains "activation still reaches the consumer" \
  "root.activated(entry)" "$SURFACE_SRC"
t_contains "and only then applies the host's autoClose" \
  "if (root.autoClose && root._samePresentation(generation, snapshot))" "$SURFACE_SRC"

t_section "every consumer uses the shared library"
CANVAS="$VIBRANIUM_DIR/src/apps/canvas/qml/Canvas/CanvasWindow.qml"
CANVAS_SRC="$(<"$CANVAS")"
MEDIA="$VIBRANIUM_DIR/src/apps/media-player/qml/MediaPlayer/MediaPlayerWindow.qml"
MEDIA_OVERLAYS="$VIBRANIUM_DIR/src/apps/media-player/qml/MediaPlayer/MediaPlayerOverlays.qml"
MEDIA_SRC="$(<"$MEDIA")$(<"$MEDIA_OVERLAYS")"
WALLPAPER="$SHELL_DIR/features/wallpaper/WallpaperView.qml"
WALLPAPER_SRC="$(<"$WALLPAPER")"
TRAY="$SHELL_DIR/features/bar/modules/Tray/TrayMenu.qml"
TRAY_SRC="$(<"$TRAY")"

t_contains "the canvas declares the shared card" \
  "objectName: \"canvasContextMenu\"" "$CANVAS_SRC"
t_not_contains "and has no legacy mode switch" "managed:" "$CANVAS_SRC"
t_contains "with the canvas action table as its records" \
  "entries: root.contextActions()" "$CANVAS_SRC"
t_contains "the canvas owns activation, so it owns the close" \
  "autoClose: false" "$CANVAS_SRC"
t_not_contains "the hand-rolled canvas column is gone" \
  "id: contextColumn" "$CANVAS_SRC"
t_not_contains "and so is its local shadow" \
  "SoftShadow { host: contextMenu" "$CANVAS_SRC"

t_contains "the viewer declares the shared card" \
  "objectName: \"mediaContextMenu\"" "$MEDIA_SRC"
t_not_contains "and has no legacy mode switch" "managed:" "$MEDIA_SRC"
t_contains "with the viewer action table as its records" \
  "entries: root.holder.menuEntries" "$MEDIA_SRC"
t_contains "the viewer closes through its own action flag" \
  "autoClose: false" "$MEDIA_SRC"
t_not_contains "the viewer's clamp arithmetic is gone" \
  "Range.clamp(root.menuX" "$MEDIA_SRC"

t_contains "the desktop menu is the shared surface host" \
  "ContextMenuSurface {" "$WALLPAPER_SRC"
t_contains "and keeps its wallpaper claim" \
  "claimId: \"wallpaperMenu\"" "$WALLPAPER_SRC"
t_contains "the desktop point menu opens through the host" \
  "menu.openAt(x, y)" "$WALLPAPER_SRC"
t_not_contains "the desktop surface's local claim is gone" \
  "SurfaceClaim.claim(\"wallpaperMenu\"" "$WALLPAPER_SRC"
t_not_contains "and its local focus scope is gone" \
  "id: menuKeyScope" "$WALLPAPER_SRC"

t_contains "the tray menu is the shared surface host" \
  "ContextMenuSurface {" "$TRAY_SRC"
t_contains "and keeps its tray claim" \
  "claimId: \"trayMenu\"" "$TRAY_SRC"
t_contains "the tray maps DBus entries into shared records" \
  "payload: { entry: e }" "$TRAY_SRC"
t_contains "and lets the host carry its submenu back request" \
  "onBackRequested: root.popSubmenu()" "$TRAY_SRC"
t_not_contains "the tray's old layer surface is gone" \
  "LayerSurface {" "$TRAY_SRC"
t_not_contains "and its old claim token is gone" \
  "_claimToken" "$TRAY_SRC"
t_not_contains "and its old parking code is gone" \
  "requestPark" "$TRAY_SRC"

t_section "consumer-facing metrics stay tokens"
t_contains "the row token exists" "readonly property int menuRowH: 26" "$UI"
t_contains "the gap token exists" "readonly property int menuRowGap: 2" "$UI"
t_contains "the inset token exists" "readonly property int menuPad: 8" "$UI"
t_contains "the separator-height token exists" "readonly property int menuSepH: 10" "$UI"

t_summary
