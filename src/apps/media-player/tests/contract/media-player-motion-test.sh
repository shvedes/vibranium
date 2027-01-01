#!/bin/bash
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../../.. && pwd)"
  export VB_REPO_ROOT
fi
# Suite: media-player-motion - the viewer's chrome, tool and motion contracts.
#
# The window is an overlay-chrome viewer again: a full-width toolbar that can
# auto-hide, a full-width status bar over the bottom of the picture, and a
# full-height edit dock. Fullscreen always reveals the bars on edge hover;
# the toolbar's eye toggle opts a window into the same behaviour.
#
# This is a SOURCE suite, not a headless QML probe. The holder builds a native
# QtQuick Window whose screen is bound through WindowScreen.forScreen(
# Ui.primaryScreen); under QT_QPA_PLATFORM=offscreen Quickshell.screens is
# empty (tests/shell/README.md), so there is no screen to attach the window to
# and no probe can construct it. Every assertion below is therefore a static
# read of the real source; each names that limitation where it is made.
source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"
t_init "media-player-motion" "overlay chrome, hover reveal, solid bars, file-switch fade, guarded close"
WINDOW="$VIBRANIUM_DIR/src/apps/media-player/qml/MediaPlayer/MediaPlayerWindow.qml"
FACADE="$VIBRANIUM_DIR/src/apps/media-player/qml/MediaPlayer/MediaPlayerController.qml"
ICON="$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/Icon.qml"
PANEL="$VIBRANIUM_DIR/src/apps/media-player/qml/MediaPlayer/MediaPlayerEditPanel.qml"
INFO_PANEL="$VIBRANIUM_DIR/src/apps/media-player/qml/MediaPlayer/MediaPlayerInfoPanel.qml"
INFO="$VIBRANIUM_DIR/src/apps/media-player/qml/MediaPlayer/MediaPlayerInfo.js"
ANNOTATIONS="$VIBRANIUM_DIR/src/apps/media-player/qml/MediaPlayer/MediaPlayerAnnotations.qml"
META="$VIBRANIUM_DIR/src/apps/media-player/qml/MediaPlayer/MediaPlayerMeta.js"
CATALOG="$SHELL_DIR/common/image/AnnotationCatalog.js"
PAINT="$SHELL_DIR/common/image/AnnotationPaint.js"
SLIDER="$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/SliderRow.qml"
TOOLTIP="$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/ToolTip.qml"
COMMON_QLDIR="$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/qmldir"
ICONS="$SHELL_DIR/assets/icons"
DESKTOP="$VIBRANIUM_DIR/src/apps/media-player/share/org.vibranium.MediaPlayer.desktop"
LAUNCHER="$VIBRANIUM_DIR/src/commands/vb-app-imageviewer"
t_file "the media player controller exists" "$FACADE"
t_file "the shared icon exists" "$ICON"
t_file "the media player window source exists" "$WINDOW"
t_file "the edit panel source exists" "$PANEL"
t_file "the info panel source exists" "$INFO_PANEL"
t_file "the info parser exists" "$INFO"
t_file "the annotation surface source exists" "$ANNOTATIONS"
t_file "the metadata library exists" "$META"
t_file "the annotation catalog exists" "$CATALOG"
t_file "the shared painter exists" "$PAINT"
t_file "the shared slider source exists" "$SLIDER"
t_file "the desktop entry exists" "$DESKTOP"
t_eq "the old zenity launcher wrapper is gone" "false" \
  "$([ -e "$LAUNCHER" ] && echo true || echo false)"
for icon in chevron-left chevron-right zoom-in zoom-out update save-all undo-2 redo-2 hand info; do
  t_file "the Lucide $icon icon is shipped" "$ICONS/$icon.svg"
done
CROP="$VIBRANIUM_DIR/src/apps/media-player/qml/MediaPlayer/MediaPlayerCropOverlay.qml"
SRC="$(<"$WINDOW")"
ICON_SRC="$(<"$ICON")"
PANEL_SRC="$(<"$PANEL")"
CROP_SRC="$(<"$CROP")"
INFO_PANEL_SRC="$(<"$INFO_PANEL")"
INFO_SRC="$(<"$INFO")"
DESKTOP_SRC="$(<"$DESKTOP")"
ANN_SRC="$(<"$ANNOTATIONS")"
META_SRC="$(<"$META")"
INFO_SERVICE_SRC="$(<"$VIBRANIUM_DIR/src/apps/media-player/qml/MediaPlayer/MediaPlayerInfoService.qml")"
EXPORTER_SRC="$(<"$VIBRANIUM_DIR/src/apps/media-player/qml/MediaPlayer/MediaPlayerExporter.qml")"
THUMB_QUEUE_SRC="$(<"$VIBRANIUM_DIR/src/apps/media-player/qml/MediaPlayer/MediaPlayerThumbnailQueue.qml")"; THUMB_IMAGE_SRC="$(<"$VIBRANIUM_DIR/src/apps/media-player/qml/MediaPlayer/MediaPlayerThumbnailImage.qml")"
STRIP="$VIBRANIUM_DIR/src/apps/media-player/qml/MediaPlayer/MediaPlayerStrip.qml"; STRIP_LIB="$VIBRANIUM_DIR/src/apps/media-player/qml/MediaPlayer/lib/StripMath.js"; FILE_PATH_LIB="$VIBRANIUM_DIR/src/apps/media-player/qml/MediaPlayer/lib/FilePath.js"
t_file "the filmstrip component source exists" "$STRIP"
t_file "the filmstrip geometry library exists" "$STRIP_LIB"
t_file "the shared path decoder exists" "$FILE_PATH_LIB"
STRIP_SRC="$(<"$STRIP")"; STRIP_LIB_SRC="$(<"$STRIP_LIB")"; STRIP_SPLIT_SRC="$SRC$STRIP_SRC$STRIP_LIB_SRC$(<"$FILE_PATH_LIB")"
RECENT_LIB="$VIBRANIUM_DIR/src/apps/media-player/qml/MediaPlayer/lib/RecentList.js"; RECENT_LIB_SRC="$(<"$RECENT_LIB")"
RECENT_MEDIA_CARD="$VIBRANIUM_DIR/src/apps/media-player/qml/MediaPlayer/components/MediaPlayerRecentMediaCard.qml"; RECENT_FOLDER_CARD="$VIBRANIUM_DIR/src/apps/media-player/qml/MediaPlayer/components/MediaPlayerRecentFolderCard.qml"
WELCOME_CARD="$VIBRANIUM_DIR/src/apps/media-player/qml/MediaPlayer/MediaPlayerWelcomePreviewCard.qml"
IMAGEWORKER_SRC="$(<"$VIBRANIUM_DIR/src/apps/media-player/src/imageworker.cpp")"
MEDIALIB_SRC="$(<"$VIBRANIUM_DIR/src/lib/mediainfo/src/mediainfo.cpp")"
CATALOG_SRC="$(<"$CATALOG")"
PAINT_SRC="$(<"$PAINT")"
SLIDER_SRC="$(<"$SLIDER")"
TOOLTIP_SRC="$(<"$TOOLTIP")"
COMMON_QLDIR_SRC="$(<"$COMMON_QLDIR")"
SHORTCUTS="$VIBRANIUM_DIR/src/apps/media-player/qml/MediaPlayer/MediaPlayerShortcuts.qml"; SHORTCUTS_SRC="$(<"$SHORTCUTS")"
WELCOME="$VIBRANIUM_DIR/src/apps/media-player/qml/MediaPlayer/MediaPlayerWelcome.qml"; WELCOME_SRC="$(<"$WELCOME")"
OVERLAYS="$VIBRANIUM_DIR/src/apps/media-player/qml/MediaPlayer/MediaPlayerOverlays.qml"; OVERLAYS_SRC="$(<"$OVERLAYS")"
CHROME="$VIBRANIUM_DIR/src/apps/media-player/qml/MediaPlayer/MediaPlayerChrome.qml"; CHROME_SRC="$(<"$CHROME")"
CHROME_INSTANCE="$(awk '/MediaPlayerChrome \{/{flag=1} flag{print} flag&&/^      \}/{exit}' "$WINDOW")"
VIEWPORT="$VIBRANIUM_DIR/src/apps/media-player/qml/MediaPlayer/MediaPlayerViewport.qml"; VIEWPORT_SRC="$(<"$VIEWPORT")"; STAGE="$VIBRANIUM_DIR/src/apps/media-player/qml/MediaPlayer/MediaPlayerImageStage.qml"; STAGE_SRC="$(<"$STAGE")"; VIEW_MATH="$VIBRANIUM_DIR/src/apps/media-player/qml/MediaPlayer/lib/ViewMath.js"; VIEW_MATH_SRC="$(<"$VIEW_MATH")"; SPLIT_SRC="$SRC$VIEWPORT_SRC$STAGE_SRC$VIEW_MATH_SRC"
t_section "the holder exposes one gate read from the global switch"
t_contains "the holder declares animOn from MotionPolicy" "readonly property bool animOn: MotionPolicy.enabled" "$SRC"
t_section "every owned Behavior carries the policy gate and shared tokens"
UNGUARDED="$(awk '
  /Behavior on / {
    if ($0 ~ /enabled: /) next
    waiting = $0
    next
  }
  waiting && /enabled: .*root.animOn/ { waiting = ""; next }
  waiting && /^ +}/ { print waiting; waiting = "" }
' "$WINDOW")"
t_eq "every viewer Behavior is gated by motion policy" "" "$UNGUARDED"
t_contains "a file switch fades the incoming picture" "property NumberAnimation photoFade: NumberAnimation" "$SRC"
t_contains "still photos use the non-blocking decoder" "id: staticImage" "$STAGE_SRC"
t_contains "only GIF takes the animated loader" 'readonly property bool isAnimated: /\.gif$/i.test(root.currentFileName)' "$SRC"
t_contains "the switch latch is rechecked after the source assignment" "root._noteSwitchLanded()" "$SRC"
PHOTO_FADE_BLOCK="$(awk '/property NumberAnimation photoFade/ { inside = 1 } inside { print } inside && /^  }$/ { exit }' "$WINDOW")"
t_contains "the switch fade uses the shared motion duration" "duration: MotionPolicy.duration(Ui.normalMs)" "$PHOTO_FADE_BLOCK"
t_contains "the switch fade shares the out curve" "easing.type: Easing.OutCubic" "$PHOTO_FADE_BLOCK"
t_contains "the rotation tween uses the 500ms OutExpo motion preset" \
  "NumberAnimation { duration: MotionPolicy.scaled(500); easing.type: Easing.OutExpo }" "$SRC"

t_section "the toolbar splits navigation from session controls"
t_not_contains "the useless window title is gone" 'text: "IMAGE VIEWER"' "$SRC"
t_not_contains "the brand copy is gone" "IMAGE VIEWER" "$SRC"
t_contains "the window title is the app, not the file" 'title: "Media Player"' "$SRC"
t_contains "the holder declares the chrome geometry" \
  "readonly property int toolbarMinW: Math.ceil(chrome.liveToolbarRow.implicitWidth + 24)" "$SRC"
t_contains "a fill spacer separates the two clusters" "Item { Layout.fillWidth: true }" "$CHROME_SRC"
NAV_LINE="$(grep -n 'tip:.*"Previous file (Left)"' "$CHROME" | head -1 | cut -d: -f1)"
SPACER_LINE="$(grep -n 'Item { Layout.fillWidth: true }' "$CHROME" | head -1 | cut -d: -f1)"
EDIT_LINE="$(grep -n 'id: imageEditBtn' "$CHROME" | head -1 | cut -d: -f1)"
t_eq "navigation and scale sit before the spacer" "true" \
  "$([ -n "$NAV_LINE" ] && [ -n "$SPACER_LINE" ] && [ "$NAV_LINE" -lt "$SPACER_LINE" ] && echo true || echo false)"
t_eq "the session controls sit after it" "true" \
  "$([ -n "$SPACER_LINE" ] && [ -n "$EDIT_LINE" ] && [ "$SPACER_LINE" -lt "$EDIT_LINE" ] && echo true || echo false)"
t_contains "divider leading space animates with toolbar presence" \
  "Layout.leftMargin: (divider.parent === toolbarRow ? 9 : 4) * divider.presence" "$CHROME_SRC"
t_contains "divider trailing space animates with toolbar presence" "Layout.rightMargin: 4 * divider.presence" "$CHROME_SRC"
EDIT_DIVIDER_LINE="$(grep -n 'id: imageEditBtn' "$CHROME" | head -1 | cut -d: -f1)"
AUTOHIDE_LINE="$(grep -n 'tip: root.holder.autoHideChrome ? "Keep bars visible (Ctrl+H)"' "$CHROME" | head -1 | cut -d: -f1)"
EDIT_END_LINE="$(awk -v start="$EDIT_DIVIDER_LINE" 'NR > start && /ToolDivider \{\}/ { print NR; exit }' "$CHROME")"
t_eq "a separator closes the Edit group" "true" \
  "$([ -n "$EDIT_END_LINE" ] && [ "$EDIT_END_LINE" -lt "$AUTOHIDE_LINE" ] && echo true || echo false)"
t_contains "previous uses a Lucide chevron-left" 'names: ["chevron-left"]' "$CHROME_SRC"
t_contains "next uses a Lucide chevron-right" 'names: ["chevron-right"]' "$CHROME_SRC"
t_contains "the arrows are quiet without a picture" \
  "readonly property bool canStepFile: root.hasFile && !root._homeTransition" "$SRC"
t_contains "zoom out uses Lucide zoom-out" 'names: ["zoom-out"]' "$CHROME_SRC"
t_contains "zoom in uses Lucide zoom-in" 'names: ["zoom-in"]' "$CHROME_SRC"
t_not_contains "the Fit to window button is gone" 'tip: "Fit to window"' "$CHROME_SRC"
t_contains "reset view uses the refresh glyph" 'names: ["update"]' "$CHROME_SRC"
t_contains "rotation uses the Lucide rotate pair" 'names: ["rotate-ccw"]' "$CHROME_SRC"
t_contains "the second rotation uses Lucide rotate-cw" 'names: ["rotate-cw"]' "$CHROME_SRC"
t_contains "the edit affordance stays a pencil/brush icon" 'name: "pencil"' "$CHROME_SRC"
t_contains "the auto-hide state shows a closed eye" \
  'name: root.holder.autoHideChrome ? "eye-closed" : "eye"' "$CHROME_SRC"
t_contains "the auto-hide glyph takes the accent while active" \
  'colorKey: parent.active ? "accent" : "foreground_0"' "$CHROME_SRC"
t_contains "fullscreen follows the live compositor state" \
  'names: root.holder.fullscreen ? ["minimize"] : ["maximize"]' "$CHROME_SRC"
t_contains "the topbar rotation pair waits for a decoded, idle image" \
  "enabled: root.holder.imageLoaded && !root.holder.editMode && !root.holder.exportBusy" "$CHROME_SRC"
t_contains "the topbar info toggle names both states and its key" \
  'tip: root.holder.infoOpen ? "Hide file info (I)" : "File info (I)"' "$CHROME_SRC"
t_contains "the info toggle is active while the rail is open" "active: root.holder.infoOpen" "$CHROME_SRC"
t_contains "the toggle lives beside Edit in the top bar" \
  'tip: root.holder.infoOpen ? "Hide file info (I)"' "$CHROME_SRC"
t_contains "toolbar controls are a reasonable 18px" "size: 18" "$CHROME_SRC"

t_section "auto-hide and edge hover drive both bars"
t_contains "the holder declares the auto-hide preference" "property bool autoHideChrome: editPrefs.autoHide === true" "$SRC"
t_contains "pinning is off in fullscreen" "readonly property bool chromePinned: !root.autoHideChrome && !root.fullscreen" "$SRC"
t_contains "the toolbar reveals on the top edge" "&& (root.chromePinned || root.hoverNearTop || root.hoverNearStrip" "$SRC"
t_contains "the strip band is gated to the picture" "root.hoverNearStrip = overPicture" "$SRC"
t_contains "the strip excludes both side rails" "const overPicture = point.position.x > root.infoDockWidth" "$SRC"
t_contains "the top bar band is only the toolbar height" "<= (overEditDock ? root.editTopReveal : root.topBarH)" "$SRC"
t_contains "the edit dock has a shallower reveal band" "readonly property int editTopReveal: 28" "$SRC"
t_contains "the shallow band starts at the dock's edge" "const overEditDock = point.position.x >= dockLeft" "$SRC"
t_not_contains "the edit dock is no longer cut out by x alone" "root.hoverNearTop = point.position.x < dockLeft" "$SRC"
t_contains "the strip needs a picture reveal or a pinned chrome" \
  "&& (root.chromePinned || root.stripHovered || root.hoverNearStrip)" "$SRC"
t_contains "an open popover also holds the bar" "|| root.stripHovered || root.slideOpen)" "$SRC"
t_contains "the status bar reveals on the bottom edge" \
  "&& (root.chromePinned || root.hoverNearBottom || root.statusbarHovered)" "$SRC"
t_contains "the edge probe is passive" "HoverHandler {" "$SRC"
t_contains "the strip reveal is the toolbar band, not the image top" "&& point.position.y < root.topBarH" "$SRC"
t_contains "the reveal band is the whole status bar height" "readonly property int edgeRevealBottom: root.statusBarH" "$SRC"
t_contains "the whole bottom band reveals the status bar" "point.position.y >= content.height - root.edgeRevealBottom" "$SRC"
t_contains "the edit dock's footer is not a status-bar reveal zone" \
  "root.hoverNearBottom = point.position.x < dockLeft" "$SRC"
t_contains "the toolbar tracks its own hover" "root.holder.toolbarHovered = hovered" "$CHROME_SRC"
t_contains "the status bar tracks its own hover" "root.holder.statusbarHovered = hovered" "$CHROME_SRC"
t_contains "the toolbar slides offscreen when hidden" "y: root.holder.topbarShown ? 0 : -height - 2" "$CHROME_SRC"
t_contains "the status bar slides offscreen when hidden" "y: root.holder.statusbarShown ? 0 : height + 2" "$CHROME_SRC"
t_contains "the status strip is anchored to the window bottom" "anchors.bottom: parent.bottom" "$CHROME_SRC"
t_contains "the eye toggle is active in auto-hide mode" "active: root.holder.autoHideChrome" "$CHROME_SRC"
t_contains "the toggle explains its current action" 'tip: root.holder.autoHideChrome ? "Keep bars visible (Ctrl+H)"' "$CHROME_SRC"
t_contains "Ctrl+H drives that same auto-hide toggle" \
  "onActivated: root.holder.autoHideChrome = !root.holder.autoHideChrome" "$SHORTCUTS_SRC"
t_contains "the preference is written with the edit settings" \
  "autoHide: root.autoHideChrome" "$SRC"

t_section "chrome intent is separate from compositor fullscreen"
t_contains "Tab remains the hard hide" "property bool uiHidden: false" "$SRC"
t_contains "fullscreen is read live from the window" \
  "readonly property bool fullscreen: root.win.visibility === Window.FullScreen" "$SRC"
t_not_contains "no imperative chromeVisible latch remains" "chromeVisible" "$SRC"
TOGGLE_FN="$(awk '/function toggleFullscreen\(\)/ { inside = 1 } inside { print } inside && /^  \}$/ { exit }' "$WINDOW")"
t_contains "the fullscreen verb writes visibility" \
  "root.win.visibility =" "$TOGGLE_FN"
t_not_match "the fullscreen verb writes no chrome intent" \
  'uiHidden|chromeVisible|autoHide' "$TOGGLE_FN"

t_section "the bars are solid and the status strip waits for a file"
t_not_contains "the frost backdrop is gone" "component Frost: Item" "$SRC"
t_not_contains "nothing samples the viewport for bar blur" "sourceItem: viewport" "$SRC"
t_contains "the status bar uses the default surface" \
  'color: Ui.solid("background_0")' "$SRC"
t_contains "the status bar only appears with a file" \
  "root.chromeAllowed && root.hasFile" "$SRC"
t_contains "the bar spans the window" "anchors.right: parent.right" "$SRC"
t_contains "the bar is off the bottom when hidden" "y: root.holder.statusbarShown ? 0 : height + 2" "$CHROME_SRC"
t_contains "the status bar keeps the 32px metric" \
  "readonly property int statusBarH: 32" "$SRC"
t_contains "the top bar uses the same default surface" \
  'color: Ui.solid("background_0")' "$SRC"
t_contains "the top bar keeps a faint edge" 'color: Ui.tint("foreground_0", 0.15)' "$CHROME_SRC"
t_contains "the top bar casts a sibling shadow" "y: toolbar.y + toolbar.height - 1" "$CHROME_SRC"
t_contains "that shadow sits over the docks but below the bar" "z: 5.5" "$CHROME_SRC"
t_contains "the chrome wrapper sits above the docks and below the overlays" "z: 6" "$CHROME_INSTANCE"
t_not_contains "the status bar has no shadow sibling" "y: statusbar.y + statusbar.height" "$CHROME_SRC"

t_section "the status bar groups file facts left and view facts right, dot-separated"
t_contains "status uses stable readings" "component StatusReading: Row" "$CHROME_SRC"
t_contains "file size stays bound to its reading" "value: root.holder.fileSizeText" "$CHROME_SRC"
t_contains "folder position stays bound to its reading" "value: root.holder.filePositionText" "$CHROME_SRC"
t_contains "dimensions print as WxH" 'return Math.round(w) + "x" + Math.round(h)' "$META_SRC"
t_contains "dimensions stay bound to their reading" "value: root.holder.dimensionsText" "$CHROME_SRC"
t_contains "zoom changes update only the zoom reading" "value: Format.percent(root.holder.viewScale)" "$CHROME_SRC"
t_not_contains "zoom animation cannot rebuild status delegates" "statusParts" "$SRC"
t_contains "the folder position prints current/total compactly" \
  'return (i + 1) + "/" + n' "$META_SRC"

t_section "the side docks are the only width the picture yields"
t_contains "the dock width is the edit-session geometry" \
  "property real editDockWidth: root.editMode && root.hasFile && !root.uiHidden" "$SRC"
DOCK_BLOCK="$(awk '/id: editDock/ { inside = 1 } inside { print } inside && /^      \}$/ { exit }' "$WINDOW")"
t_contains "the dock starts at the window top" "anchors.top: parent.top" "$DOCK_BLOCK"
t_contains "the dock ends at the window bottom" "anchors.bottom: parent.bottom" "$DOCK_BLOCK"
t_not_contains "the dock no longer reserves the top bar band" \
  "anchors.topMargin: root.topBarH" "$DOCK_BLOCK"
t_not_contains "the dock no longer reserves the status bar band" \
  "anchors.bottomMargin: root.statusBarH" "$DOCK_BLOCK"
t_contains "the panel follows the revealed top bar" \
  "panel.topInset = Qt.binding(() => root.toolbarInset)" "$SRC"
t_contains "the panel follows the revealed status bar" \
  "panel.bottomInset = Qt.binding(() => root.statusInset)" "$SRC"
t_contains "the panel is clipped by the sliding dock" "clip: true" "$SRC"
t_contains "the dock width animates on the policy clock" \
  "Behavior on editDockWidth" "$SRC"
t_contains "the dock animation is gated by MotionPolicy" \
  "enabled: root.animOn" "$SRC"
t_contains "the viewport follows the animated dock width" \
  "anchors.rightMargin: root.holder.editDockWidth" "$VIEWPORT_SRC"
t_contains "the viewport follows the animated info width" \
  "anchors.leftMargin: root.holder.infoDockWidth" "$VIEWPORT_SRC"
t_not_contains "the viewport no longer reserves bar bands" \
  "anchors.topMargin: root.topBarH
        anchors.bottomMargin: root.statusBarH" "$SRC"

t_section "the image reflows with both docks while edit navigation stays live"
t_contains "the pan surface only exists once a file is open" \
  'visible: root.holder.hasFile && !root.holder.isMedia && !root.holder.cropActive' "$VIEWPORT_SRC"
t_contains "the pan surface is disabled on the welcome screen" \
  'enabled: root.holder.hasFile && !root.holder.isMedia && !root.holder.cropActive' "$VIEWPORT_SRC"
t_contains "middle drag pans even while a markup tool owns the left button" \
  'acceptedButtons: Qt.MiddleButton' "$VIEWPORT_SRC"
t_contains "left-button panning is limited to the Move tool while editing" \
  'moveTool ? Qt.LeftButton | Qt.RightButton : Qt.NoButton' "$VIEWPORT_SRC"
t_contains "the annotation surface yields the pointer to Move" \
  'interactive: root.holder.editMode && !root.holder.exportBusy && !root.holder.cropActive' "$STAGE_SRC"
t_contains "entering edit glides the pan back" "root._animatePanToZero()" "$SRC"
t_contains "entering edit returns to fit" "root.fitToWindow = true" "$SRC"
t_contains "the fit reserves chrome only while it is pinned" \
  "readonly property int fitTopTarget: root.hasFile && root.chromeReserved" "$SRC"
t_contains "the bottom band follows the same pinned rule" \
  "readonly property int fitBottomTarget: root.hasFile && !root.isMedia && root.chromeReserved" "$SRC"
t_contains "a pinned strip is part of that reservation" \
  "(root.stripAvailable && root.stripOpen ? root.stripH : 0)" "$SRC"
t_contains "auto-hide bars are overlays" \
  "property real chromeReservation: root.chromePinned ? 1 : 0" "$SRC"
t_contains "the top band is an animatable value" \
  "root.chromeReservation * (root.toolbarInset + root.stripInset)" "$SRC"
t_contains "the bottom band is animatable too" \
  "root.chromeReservation * root.statusInset" "$SRC"
t_contains "the top band eases over a chrome toggle" "Behavior on chromeReservation {" "$SRC"
t_not_contains "the bottom band has no independent tween" "Behavior on fitBottom {" "$SRC"
t_contains "the fit scale tracks both moving bands" \
  "root._fitTopMoving" "$SRC"
t_contains "the scale tracks the bottom band as well" \
  "Math.abs(root.fitBottom - root.fitBottomTarget) > 0.5" "$SRC"
t_contains "the picture fits the uncovered height" \
  "root.viewport.height - root.holder.fitTop - root.holder.fitBottom" "$STAGE_SRC"
t_contains "the raster fits the padded uncovered box" \
  "Math.min(fitW / box.ew, fitH / box.eh)" "$VIEW_MATH_SRC"
t_contains "the vector fits the padded uncovered box" \
  "return fitScale(vw, vh, fitW, fitH, viewportW, degrees)" "$VIEW_MATH_SRC"
t_contains "automatic fit leaves a canvas gap" \
  "readonly property int fitPad: root.fullscreen ? 0 : 24" "$SRC"
t_contains "the gap comes off both fit axes" \
  "fitFreeH - 2 * root.holder.fitPad" "$STAGE_SRC"
t_contains "and off the fit width" \
  "root.viewport.width - 2 * root.holder.fitPad" "$STAGE_SRC"
t_contains "the picture is centred in the uncovered band" \
  "y: img.fitCenterY - height / 2" "$STAGE_SRC"
t_contains "the zoom anchor shares that centre" \
  "y: anchorY - fitCenterY - scale * (localX * s + localY * c)" "$VIEW_MATH_SRC"
t_contains "the image keeps its live pan in the position" \
  "x: root.viewport.width / 2 - width / 2 + img.panLiveX" "$STAGE_SRC"
t_contains "an idle view uses the committed pan" \
  ": root.holder.panX" "$STAGE_SRC"
t_contains "the context menu maps the pointer into content space" \
  "const p = mapToItem(root.content, mouse.x, mouse.y)" "$VIEWPORT_SRC"
t_contains "an edited picture owns no context menu" \
  "if (!root.hasFile || root.hasEdits()) return" "$SRC"
t_contains "unsupported drops warn before release" \
  'text: root.dropSupported ? "Drop to open" : "Unsupported file"' "$STAGE_SRC"
BACKDROP_LINE="$(grep -n 'id: canvasBackdrop' "$STAGE" | head -1 | cut -d: -f1)"
DROP_LINE="$(grep -n 'visible: root.dropActive' "$STAGE" | head -1 | cut -d: -f1)"
PHOTO_LINE="$(grep -n 'id: imageStage' "$STAGE" | head -1 | cut -d: -f1)"
t_eq "the drop highlight sits between the backdrop and the photo" "true" \
  "$([ -n "$BACKDROP_LINE" ] && [ -n "$DROP_LINE" ] && [ -n "$PHOTO_LINE" ] \
    && [ "$BACKDROP_LINE" -lt "$DROP_LINE" ] && [ "$DROP_LINE" -lt "$PHOTO_LINE" ] \
    && echo true || echo false)"
t_contains "the pan reset is a motion-policy animation" \
  "property ParallelAnimation panResetAnim" "$SRC"
ZOOM_BLOCK="$(awk '/function _zoomStep\(/ { inside = 1 } inside { print } inside && /^  }/ { exit }' "$WINDOW")"
t_contains "the zoom step starts from the live scale" \
  "const from = root.viewScale" "$ZOOM_BLOCK"
t_contains "the wheel anchor is captured from the live transform" \
  "root._beginZoomAnchor(px, py, from)" "$ZOOM_BLOCK"
t_contains "cursor anchoring depends on a valid pointer position at any scale" \
  "const anchored = Number.isFinite(px) && Number.isFinite(py)" "$ZOOM_BLOCK"
t_contains "crop refuses every zoom while it owns the view" \
  "if (root.cropActive) return" "$ZOOM_BLOCK"
t_contains "wheel zoom-out keeps the same cursor anchor as zoom-in" \
  "root.holder._zoomStep(delta > 0 ? 1 : -1, wheel.x, wheel.y)" "$VIEWPORT_SRC"
t_contains "wheel zoom-out also keeps its anchor while marking up a photo" \
  "root.holder.zoomOut(anchorX, anchorY)" "$STAGE_SRC"
t_contains "the pan is derived from the animated scale, not tweened separately" \
  "readonly property real panLiveX: root.holder._zoomAnchored" "$STAGE_SRC"
t_not_contains "no second pan tween remains" "zoomPanAnim" "$SRC"
t_contains "the annotation canvas forwards the wheel to the viewer" \
  "root.zoomStepped(wheel.angleDelta.y > 0 ? 1 : -1, p.x, p.y)" "$ANN_SRC"
t_contains "the window handles that step" \
  "onZoomStepped: function(direction, anchorX, anchorY) {" "$STAGE_SRC"
NAV_GATE="$(grep -A2 'readonly property bool canStepFile:' "$WINDOW")"
t_contains "the arrow gate requires multiple files and excludes annotation sessions" \
  "root.folderModel.count > 1 && !root.annotateSession" "$NAV_GATE"
t_contains "the arrow gate excludes crops, exports and unsaved edits" \
  "&& !root.cropActive && !root.exportBusy && !root.hasEdits()" "$NAV_GATE"
t_eq "both navigation verbs share the arrow gate" "2" \
  "$(grep -c 'if (!root.canStepFile) return' "$WINDOW")"
t_eq "both toolbar chevrons share the arrow gate" "2" \
  "$(grep -c 'enabled: root.holder.canStepFile' "$CHROME")"
t_contains "the Edit icon stays accented for unsaved edits" \
  "accent: imageEditBtn.active || (root.holder.hasFile && root.holder.hasEdits())" "$CHROME_SRC"
t_contains "middle-click on Edit resets the image effects" \
  "if (root.holder.hasFile && root.holder.hasEdits()) root.holder.resetAllEdits()" "$CHROME_SRC"
t_contains "middle-click on an open image Edit closes its panel" \
  "if (root.holder.editMode) root.holder.toggleEdit()" "$CHROME_SRC"
t_contains "the toolbar button accepts a middle click" \
  "acceptedButtons: Qt.LeftButton | Qt.RightButton | Qt.MiddleButton" "$CHROME_SRC"
t_contains "a clean navigation keeps the dock open" \
  "const keepEditing = root.editMode && !root.hasEdits()" "$SRC"
t_contains "the new picture starts with an empty document" \
  "if (keepEditing) root._clearEditState()" "$SRC"
t_contains "the new picture gets a fresh blur plate" \
  "if (keepEditing) root._ensureBlurPlate()" "$SRC"
t_contains "file switches still snap the fit" \
  "enabled: root.animOn && !root._snapViewScale" "$SRC"
t_contains "opening a file holds the fit through the decode" \
  "root._switchingFile = true" "$SRC"
t_contains "the incoming image releases the snap after Ready" \
  "root._switchingFile = false" "$SRC"
t_contains "a status-less reopen has a fallback" \
  "property Timer fileSnapFallback" "$SRC"
t_contains "the decode fallback covers a large photo" \
  "interval: 10000" "$SRC"
t_not_contains "a switched image leaves a plain canvas during decode" \
  'text: "Loading image"' "$SRC"
t_contains "the slide clock marks its file switch" \
  "root.loadIndex(index, true)" "$SRC"
t_contains "the outgoing geometry is captured before resetting the view" \
  "x: img.x, y: img.y, width: img.width," "$SRC"
t_contains "the crossfade owns the outgoing frame" "id: slideCrossfade" "$STAGE_SRC"
t_contains "outgoing opacity follows the incoming reveal" \
  "opacity: root.holder._slideFrom !== null ? 1 - root.holder.photoReveal : 0" "$STAGE_SRC"
t_contains "the copy keeps the outgoing scale" \
  'scale: root.holder._slideFrom?.scale ?? img.scale' "$STAGE_SRC"
t_contains "the incoming shadow waits too" \
  "visible: root.holder.hasFile && !root.holder._switchingFile" "$STAGE_SRC"
t_not_contains "the image switch never waits for Info metadata" \
  "!root.infoSettled" "$SRC"
t_contains "the path change clears the panel before the probe answers" \
  "root.infoData = null" "$INFO_SERVICE_SRC"
t_contains "a late answer cannot settle the outgoing picture" \
  "String(img.source) !== String(root.currentFile)" "$SRC"
EDIT_BLOCK="$(awk '/function toggleEdit\(/ { inside = 1 } inside { print } inside && /^  }/ { exit }' "$WINDOW")"
t_contains "the edit toggle changes the mode" \
  "root.editMode = !root.editMode" "$EDIT_BLOCK"
t_not_contains "the edit toggle no longer snaps the image" \
  "_snapViewScale" "$EDIT_BLOCK"

t_section "R and the toolbar restore fit and rotation"
t_contains "R is bound to the reset view" "case Qt.Key_R: root.holder.resetViewFit(); break" "$SHORTCUTS_SRC"
t_contains "Home goes to the startup page" \
  'sequence: "Home"' "$SHORTCUTS_SRC"
t_contains "Home is claimed by the startup action" \
  "onActivated: root.holder.requestHome()" "$SHORTCUTS_SRC"
GO_HOME_BLOCK="$(awk '/function _goHomeNow\(\)/ { inside = 1 } inside { print } inside && /^  }$/ { exit }' "$WINDOW")"
t_not_contains "Home keeps the pinned info rail preference" \
  "root.infoOpen = false" "$GO_HOME_BLOCK"
t_contains "the pinned rail hides during the Home fade" \
  "&& !root._homeTransition && !root.uiHidden" "$SRC"
t_contains "the info toggle is only lit with a picture" \
  "active: root.holder.infoOpen && root.holder.hasFile" "$CHROME_SRC"
t_contains "Home yields to an active text field" \
  "&& !(root.editMode && editPanel.pickerOpen && editPanel.codeFocused)" "$SRC"
t_contains "Home stands down during screenshot annotation" \
  "enabled: root.holder.hasFile && root.holder.dialogMode === \"\" && !root.holder.annotateSession" "$SHORTCUTS_SRC"
t_contains "the reset function returns to fit" \
  "function resetViewFit()" "$SRC"
t_contains "resetting chooses the nearest upright angle" \
  "function _uprightAngle()" "$SRC"
t_contains "a resize refits a moved picture" \
  "function refitAfterResize()" "$SRC"
t_contains "a moved picture follows the new width" \
  "onWidthChanged: root.refitAfterResize()" "$SRC"
t_contains "a moved picture follows the new height" \
  "onHeightChanged: root.refitAfterResize()" "$SRC"
RESIZE_BLOCK="$(awk '/function refitAfterResize\(\)/ { inside = 1 } inside { print } inside && /^  }$/ { exit }' "$WINDOW")"
t_contains "a crop resize reapplies its one-step-out scale" \
  "img.fitScale / root.zoomStep" "$RESIZE_BLOCK"
t_contains "the crop refit waits for the new fit" \
  "Qt.callLater(function()" "$RESIZE_BLOCK"
t_not_contains "a resize does not undo a rotation edit" \
  "rotationAngle" "$RESIZE_BLOCK"
t_contains "resetting glides the pan home" \
  "root._animatePanToZero()" "$SRC"
PAN_BLOCK="$(awk '/property ParallelAnimation panResetAnim/ { inside = 1 } inside { print } inside && /^  }$/ { exit }' "$WINDOW")"
t_contains "the pan reset targets the horizontal offset" \
  'property: "panX"' "$PAN_BLOCK"
t_contains "the pan reset targets the vertical offset" \
  'property: "panY"' "$PAN_BLOCK"
t_contains "the pan reset uses the shared cubic easing" \
  "easing.type: Easing.OutCubic" "$PAN_BLOCK"
t_contains "the toolbar exposes the same reset" \
  'tip: "Reset view (R)"' "$CHROME_SRC"

t_section "rotation morphs like the annotator's document turn"
t_contains "the target angle stays cumulative" \
  "property int rotationAngle: 0" "$SRC"
t_contains "the visible angle is separate" \
  "property real rotationAnim: root.rotationAngle" "$SRC"
t_contains "the rotation tween is gated by the motion policy" \
  "enabled: root.animOn && !root._rotationSnap" "$SRC"
t_contains "the picture paints the animated angle" \
  "rotation: root.holder.rotationAnim" "$STAGE_SRC"
t_contains "the annotation surface follows the same angle" \
  "imageRotation: root.holder.rotationAnim" "$STAGE_SRC"
t_contains "fit uses the animated footprint" \
  "const a = degrees * Math.PI / 180" "$VIEW_MATH_SRC"

t_section "the toolbar keeps its edit and persistence contracts"
t_contains "the edit toggle is active in edit mode" "active: root.holder.editMode" "$STAGE_SRC"
t_contains "the active toggle consumes the accent" \
  'colorKey: parent.active ? "accent" : "foreground_0"' "$CHROME_SRC"
t_not_contains "the old Edit/Done text button is gone" \
  'label: root.editMode ? "Done" : "Edit"' "$SRC"
t_contains "the window reads the shell state section" \
  'ShellState.section("mediaPlayer")' "$SRC"
t_contains "the window writes the shell state section" \
  'ShellState.updateSection("mediaPlayer"' "$SRC"
t_contains "the saved tool is validated against the catalog" \
  "AnnotationCatalog.VIEWER_TOOLS.indexOf(t) >= 0" "$SRC"
t_contains "pen width is restored within its bounds" \
  "Math.max(1, Math.min(32, Number(editPrefs.penWidth) || 3))" "$SRC"
FLUSH_BLOCK="$(awk '
  /function _flushEditPrefs/ { inside = 1 }
  inside {
    print
    depth += gsub(/\{/, "{")
    depth -= gsub(/\}/, "}")
    if (inside && depth == 0) exit
  }
' "$WINDOW")"
t_contains "the last picked ink is stored" "payload.ink = root.editInk" "$FLUSH_BLOCK"
t_contains "the custom tile color is stored" "payload.customInk = root.editCustomInk" "$FLUSH_BLOCK"
t_contains "the ink comes back through a validator" \
  "function _storedInk()" "$SRC"
t_contains "the custom slot comes back through its validator" \
  "function _storedCustomInk()" "$SRC"
t_contains "the custom slot has its own persistence trigger" \
  "onEditCustomInkChanged:" "$SRC"
t_contains "the window applies custom picks to both slots" \
  "root.editCustomInk = color" "$SRC"
t_contains "presets move only the active ink" \
  "panel.inkSelected.connect(function(color) { root.editInk = color })" "$SRC"
t_contains "a malformed stored ink cannot reach the painter" \
  'return /^#[0-9a-f]{6}$/.test(ink) ? ink : "#ff5555"' "$SRC"
t_contains "an ink change is persisted" "onEditInkChanged:" "$SRC"
t_contains "a close flushes the pending preference pair" \
  "root._flushEditPrefs()" "$SRC"
t_contains "the strip toggle is remembered" "strip: root.stripOpen" "$SRC"
t_contains "the info rail is remembered" "info: root.infoOpen" "$SRC"
t_contains "the edit session is remembered" "payload.edit = root.editMode" "$SRC"
t_not_contains "fullscreen is no longer persisted" \
  "fullscreen: root._fullscreenPref" "$SRC"
t_not_contains "fullscreen is not restored when the session maps" \
  "root._restoreFullscreen" "$SRC"
t_contains "an old Pan selection falls back to the brush" \
  'String(editPrefs.tool ?? "brush")' "$SRC"

t_section "Move is restored beside Blur"
t_contains "the catalog leads with Move" 'var VIEWER_TOOLS = ["pan", "brush", "line", "arrow", "arrowCorner", "rect",
  "ellipse", "text", "eraser", "blur"]' "$CATALOG_SRC"
t_contains "Move has its hand icon and H shortcut" \
  'pan: { icon: "hand", key: "H", tip: "Move (H)", label: "Move" }' "$CATALOG_SRC"
t_contains "the catalog answers a tool from a shortcut letter" \
  "function toolForShortcut" "$CATALOG_SRC"
t_contains "the panel builds every tool from the catalog" \
  "model: root.toolList" "$PANEL_SRC"
t_not_contains "no tool action selects an empty pan id" \
  'root.toolSelected("")' "$PANEL_SRC"
t_contains "the window dispatches tool keys through the catalog" \
  "AnnotationCatalog.toolForShortcut(event.text)" "$SHORTCUTS_SRC"
t_not_contains "tool keys are not a second switch table" \
  "case Qt.Key_D:" "$SRC"
t_contains "the annotation surface takes a blurred plate" \
  "property string blurPlateSource" "$ANN_SRC"
t_contains "the surface publishes committed blur regions" \
  "readonly property var blurRects" "$ANN_SRC"
t_contains "the surface publishes the live blur preview" \
  "readonly property var previewBlurRect" "$ANN_SRC"
t_contains "blur regions translate one shared plate texture" \
  "x: -blurRegion.x - root.docOffsetX" "$ANN_SRC"
t_not_contains "dragging a blur region never starts a cropped image decode" \
  "sourceClipRect:" "$ANN_SRC"
t_contains "the blur layer sits below the ink canvas" \
  "id: blurLayer" "$ANN_SRC"
t_contains "the shared painter has bounded plate geometry" \
  "function blurPlateScale" "$PAINT_SRC"
t_contains "the window derives the plate scale" \
  "AnnotationPaint.blurPlateScale(" "$SRC"
t_contains "the window grabs the blurred plate once" \
  "blurPlate.grabToImage(function(result)" "$SRC"
t_contains "the screen layer receives the plate" \
  "blurPlateSource: root.holder.blurPlateUrl" "$STAGE_SRC"
t_contains "the export draws the plate before the ink" \
  "plateK" "$IMAGEWORKER_SRC"
t_contains "the export clips each blur region" \
  "extractArea(plate" "$IMAGEWORKER_SRC"
t_contains "a save waits for the plate" \
  "root._blurWaitExport = dest" "$EXPORTER_SRC"
t_contains "the plate follows a new file" "root._resetBlurPlate()" "$SRC"

t_section "Save and Save as share one row"
t_contains "Save keeps its Lucide disk" 'icon: "save"' "$PANEL_SRC"
t_contains "Save as uses the Lucide save-all" 'icon: "save-all"' "$PANEL_SRC"
t_contains "Save as is named without an ambiguous ellipsis" 'label: "Save as"' "$PANEL_SRC"
t_contains "Copy joins the file actions" \
  'label: root.copyBusy ? "Copying…" : "Copy"' "$PANEL_SRC"
COPY_BLOCK="$(awk '/icon: "copy"/ { inside = 1 } inside { print } inside && /root.copyRequested/ { exit }' "$PANEL")"
t_contains "Copy waits for an actual edit" \
  "enabled: !root.busy && !root.copyBusy && !root.cropActive && root.dirty" "$COPY_BLOCK"
t_contains "Copy animates for the whole background copy" \
  "busy: root.copyBusy" "$COPY_BLOCK"
t_contains "the copy progress starts before the render" \
  "root.copyBusy = true" "$EXPORTER_SRC"
t_contains "the copy progress clears when the clipboard process ends" \
  "root.copyBusy = false" "$EXPORTER_SRC"
t_contains "the panel's Copy pulse follows the copy state" \
  "running: ab.busy && MotionPolicy.enabled" "$PANEL_SRC"
t_contains "three file actions share the row" \
  "width: (parent.width - 12) / 3" "$PANEL_SRC"
t_contains "Copy hands the edited snapshot to the window" \
  "panel.copyRequested.connect(function() { root.copyEdited() })" "$SRC"
t_contains "the copy path renders through the save pipeline" \
  "root._copySnapshot(target)" "$EXPORTER_SRC"
t_contains "the copy uses the typed image clipboard API" \
  "VbHost.copyImageFile(path)" "$SRC"
t_contains "a copy keeps the edit session alive" \
  "if (isCopy) return" "$SRC"

t_section "undo, redo and clear are visible and icon-led"
t_contains "Ctrl+Shift+Z redoes" 'sequence: "Ctrl+Shift+Z"' "$SHORTCUTS_SRC"
t_contains "Ctrl+Z undoes" 'sequence: "Ctrl+Z"' "$SHORTCUTS_SRC"
t_contains "the undo action uses Lucide undo-2" 'icon: "undo-2"' "$PANEL_SRC"
t_contains "the redo action uses Lucide redo-2" 'icon: "redo-2"' "$PANEL_SRC"
t_contains "the clear action carries its own icon" 'icon: "clear"' "$PANEL_SRC"
t_contains "Clear routes to the annotation owner" \
  "return annotations.clear()" "$SRC"
t_contains "Clear cancels any in-flight gesture" \
  "const cancelled = root.cancelInteraction()" "$ANN_SRC"
t_contains "annotation render scale follows display geometry" \
  "xScale: root.displayW / ink.width" "$ANN_SRC"
t_not_contains "zoom leaves the document ink backing untouched" \
  "onViewScaleChanged:" "$ANN_SRC"
t_contains "a live preview counts as visible ink" \
  "annotations.hasStrokes || annotations.preview !== null" "$SRC"
t_contains "a live preview keeps Reset all available" \
  "annotations.preview !== null" "$SRC"

t_section "the annotation surface can keep every drawing tool"
t_contains "shape previews start with both endpoints" \
  'points: root.tool === "brush" ? [p] : [p, p]' "$ANN_SRC"
t_contains "the text tool stages a rectangle" "root.textStart = p" "$ANN_SRC"
t_contains "a dragged text rectangle sizes the field" \
  "function _openTextBox(rect)" "$ANN_SRC"
t_contains "the text box owns a fitted document font" \
  "root.textBoxFont = Math.max(10, Math.min(120" "$ANN_SRC"
t_contains "the release settles the staged text rectangle" \
  "if (root.textStart !== null)" "$ANN_SRC"

t_section "the dock controls are shaped by the requested UI"
t_contains "Markup no longer prints the selected tool name" \
  "MARKUP" "$PANEL_SRC"
t_not_contains "the tool-name readout is gone" "toolLabel" "$PANEL_SRC"
t_contains "the Done action is the filled primary footer button" \
  "primary: true" "$PANEL_SRC"
t_contains "a general Reset sits beside Done" \
  'label: "Reset all"' "$PANEL_SRC"
t_contains "Orientation has a Reset action" \
  'icon: "scan"' "$PANEL_SRC"
t_contains "the panel exposes a reset-view request" \
  "signal resetRequested()" "$PANEL_SRC"
t_contains "Orientation Reset uses the same fit as R" \
  "panel.resetRequested.connect(function() { root.resetViewFit() })" "$SRC"
t_contains "Orientation Reset is disabled at the default view" \
  "enabled: root.viewModified && !root.busy && !root.cropActive" "$PANEL_SRC"
t_contains "the window tells the panel when the view changed" \
  "panel.viewModified = Qt.binding(() => root.viewModified)" "$SRC"
t_contains "the picture host uses its own cropped extent" \
  "width: img.viewW" "$STAGE_SRC"
t_not_contains "the picture host does not read a window-level view size" \
  "width: root.viewW" "$SRC"
t_contains "the raster keeps its natural implicit size" \
  "width: root.holder.isVector ? img.sourceW : implicitWidth" "$STAGE_SRC"
t_contains "the view falls back to the painted raster width" \
  "paintedWidth > 0 ? paintedWidth : sourceW" "$STAGE_SRC"
t_contains "the dock dims while the picture loads" \
  "panel.loading = Qt.binding(() => root._switchingFile)" "$SRC"
t_contains "the dock has a blocking loading veil" \
  "opacity: root.loading ? 1 : 0" "$PANEL_SRC"
t_contains "crop is one dock action" "signal cropRequested()" "$PANEL_SRC"
t_contains "the crop action spans the dock" "onClicked: root.cropRequested()" "$PANEL_SRC"
t_contains "the crop action applies a staged frame" \
  'label: root.cropActive ? "Apply crop"' "$PANEL_SRC"
t_contains "the crop action swallows the secondary press" \
  "if (mouse.button === Qt.LeftButton) ab.clicked()" "$PANEL_SRC"
t_eq "both edit-panel button rows take the secondary press" "2" \
  "$(grep -c 'acceptedButtons: Qt.LeftButton | Qt.RightButton' "$PANEL")"
t_contains "crop has a section of its own" 'text: "CROP"' "$PANEL_SRC"
t_not_contains "pen width has no title" 'label: "Pen width"' "$PANEL_SRC"
t_contains "the adjust controls dim while cropping or exporting" \
  "opacity: root.cropActive || root.busy ? Ui.disabledOpacity : 1" "$PANEL_SRC"
t_contains "the adjust controls become inert while cropping or exporting" \
  "enabled: !root.cropActive && !root.busy" "$PANEL_SRC"
t_eq "adjust, markup and orientation dim in crop and export modes" "3" \
  "$(grep -c 'opacity: root.cropActive || root.busy ? Ui.disabledOpacity : 1' "$PANEL")"
t_eq "all three crop/export-inert groups are disabled" "3" \
  "$(grep -c 'enabled: !root.cropActive && !root.busy' "$PANEL")"
t_contains "the crop overlay lives in the image transform host" \
  "MediaPlayerCropOverlay {" "$STAGE_SRC"
t_contains "the crop mesh spans the image, not the frame" \
  "x: root.width * (index + 1) / 16" "$CROP_SRC"
t_not_contains "the crop mesh does not read the frame width" \
  "root.rect.w * (index + 1) / 16" "$CROP_SRC"
t_not_contains "the mesh is not anchored to the moving frame" \
  "x: root.rect.x + root.rect.w * (index + 1) / 16" "$CROP_SRC"
t_contains "the crop mesh is sixteen divisions" "model: 15" "$CROP_SRC"
t_contains "the crop handles escape the decoder clip" \
  "clip: false" "$CROP_SRC"
t_not_contains "the crop cursor is not left to a hover handler" \
  "HoverHandler {" "$CROP_SRC"
t_contains "the crop handles take their cursors from the shared resize table" \
  "root.spots[grabArea.handleIndex].cur" "$CROP_SRC"
t_contains "the crop frame indices the same eight spots as the region selector" \
  "Tools.resizeSpots()" "$CROP_SRC"
t_contains "the crop handles have a wider catch halo" \
  "readonly property real grabPx: 56" "$CROP_SRC"
t_contains "each grab point owns its pointer surface" \
  "delegate: Item {" "$CROP_SRC"
t_contains "the grab surface matches the region selector's pattern" \
  "preventStealing: true" "$CROP_SRC"
t_contains "the crop layer sits above the annotation surface" \
  "id: cropLayer" "$STAGE_SRC"
t_contains "the crop layer mirrors the picture transform" \
  "scale: img.scale" "$SRC"
ANNOTATIONS_LINE="$(grep -n 'id: annotations' "$STAGE" | head -1 | cut -d: -f1)"
CROP_LAYER_LINE="$(grep -n 'id: cropLayer' "$STAGE" | head -1 | cut -d: -f1)"
t_eq "the crop dim is declared after the ink so it covers it" "true" \
  "$([ -n "$ANNOTATIONS_LINE" ] && [ -n "$CROP_LAYER_LINE" ] && [ "$CROP_LAYER_LINE" -gt "$ANNOTATIONS_LINE" ] && echo true || echo false)"
t_contains "applying crop shifts the document origin" \
  "root.cropOffsetX += frame.x" "$SRC"
t_contains "applying crop shifts the annotation history" \
  "annotations.shiftDocument(-frame.x, -frame.y)" "$SRC"
t_contains "a crop is an undo step" "function undoLastCrop()" "$SRC"
t_contains "annotation takes the strip out of the session" \
  "&& !root.annotateSession && root.folderModel.count > 1" "$SRC"
t_contains "the slideshow needs somewhere to advance" \
  'readonly property bool slideAvailable: root.imageLoaded' "$SRC"
t_contains "a one-image folder keeps the slideshow control quiet" \
  '&& (root.slideActive || root.slideFolder !== ""' "$SRC"
t_contains "the slideshow control binds that availability" \
  "enabled: root.holder.slideAvailable" "$CHROME_SRC"
t_contains "the tip names the one-image folder" \
  '"No other images in this folder"' "$CHROME_SRC"
t_contains "a start with one image is a no-op too" \
  'if (root.slideFolder === "" && !root.otherImageAvailable) return' "$SRC"
t_contains "annotation and crop still disable the slideshow through it" \
  "&& !root.annotateSession && !root.cropActive" "$SRC"
t_contains "zoom out is disabled while cropping" \
  "enabled: root.holder.imageLoaded && !root.holder.cropActive" "$CHROME_SRC"
t_contains "the strip button is disabled while cropping" \
  "enabled: root.holder.hasFile && root.holder.stripAvailable && !root.holder.cropActive" "$CHROME_SRC"
t_contains "crop refuses a new strip toggle" \
  "if (root.cropActive) return" "$SRC"
t_contains "annotation refuses to load another index" \
  "if (root.annotateSession || root.exportBusy" "$SRC"
t_contains "annotation clears the capture temp from recents" \
  "root._forgetRecent(path)" "$SRC"
t_contains "annotation stores its own brush tool" \
  "editPrefs.annotateTool" "$SRC"
t_contains "annotation stores its own ink" \
  "editPrefs.annotateInk" "$SRC"
t_contains "annotation stores its own brush width" \
  "editPrefs.annotatePenWidth" "$SRC"
t_contains "annotation flushes its brush before restoring the normal one" \
  "root._flushAnnotatePrefs()" "$SRC"
t_contains "the annotation start knows when it replaces a session" \
  "if (root.annotateSession) {" "$SRC"
t_contains "a replacement keeps the parked normal brush" \
  "const normal = {" "$SRC"
t_contains "the status position module is absent while annotating" \
  'filePositionText: root.annotateSession ? ""' "$SRC"
t_contains "the exporter clips to the cropped view" "extractArea(base, cropX, cropY" "$IMAGEWORKER_SRC"
t_contains "the palette row is centered as a group" \
  "anchors.horizontalCenter: parent.horizontalCenter" "$PANEL_SRC"
t_contains "enabled tool icons have hover names" \
  "text: tb.tip" "$PANEL_SRC"
t_contains "the Save action's pointer is disabled with the action" \
  "enabled: ab.enabled" "$PANEL_SRC"
t_contains "the disabled Save action has no hover" \
  "hoverEnabled: ab.enabled" "$PANEL_SRC"

t_section "the edit panel lost its title and scrolls on short windows"
t_not_contains "the Edit title is gone" 'text: "Edit"' "$PANEL_SRC"
t_not_contains "the heading and rule are gone" "id: heading" "$PANEL_SRC"
t_contains "the controls own a ScrollBar" "flickable: flick" "$PANEL_SRC"
t_contains "the scrollbar only appears when content overflows" \
  "visible: flick.contentHeight > flick.height" "$PANEL_SRC"
t_contains "the scrolling body follows the top inset smoothly" \
  "anchors.topMargin: root.topInset + 12" "$PANEL_SRC"

t_section "tool state and color tiles follow the requested hover model"
t_contains "the eraser waits for the first committed mark" \
  'enabled: modelData !== "eraser" || root.hasInk' "$PANEL_SRC"
t_contains "erasing the last mark hands the pointer back to Move" \
  "function onHasInkChanged()" "$SRC"
t_contains "that switch selects the hand" \
  'root.setEditTool("pan")' "$SRC"
t_contains "the watch follows the annotation surface" \
  "target: annotations" "$SRC"
t_contains "the panel receives the ink signal" \
  "panel.hasInk = Qt.binding(() => annotations.hasInk)" "$SRC"
t_contains "the annotation surface counts every committed stroke" \
  "readonly property bool hasInk: root._committed.length > 0" "$ANN_SRC"
t_contains "a disabled tool fades instead of disappearing" \
  "opacity: tb.enabled ? 1 : Ui.disabledOpacity" "$PANEL_SRC"
t_contains "a disabled tool has no hover to request one" \
  "hoverEnabled: tb.enabled" "$PANEL_SRC"
t_not_contains "the panel keeps no tooltip state of its own" \
  "_tipAnchor" "$PANEL_SRC"
t_contains "color tiles lift their own color on hover" \
  "? Qt.lighter(swatch.modelData, 1.12) : swatch.modelData" "$PANEL_SRC"
t_contains "color tiles scale slightly on hover" \
  "scale: swatchMa.containsMouse ? 1.05 : 1" "$PANEL_SRC"
t_contains "the custom tile lifts its color on hover" \
  "? Qt.lighter(root.customColor, 1.12) : root.customColor" "$PANEL_SRC"
t_contains "the custom tile scales with the preset tiles" \
  "scale: pickerMa.containsMouse ? 1.05 : 1" "$PANEL_SRC"
t_contains "tool tiles fade their state" \
  "Behavior on opacity {" "$PANEL_SRC"
t_contains "the footer actions fade their enabled state" \
  "opacity: btn.enabled ? 1 : Ui.disabledOpacity" "$PANEL_SRC"
t_contains "footer buttons ease their hover fill" \
  "Behavior on color {" "$PANEL_SRC"
t_contains "small actions ease their hover fill" \
  "ColorAnimation { duration: Ui.fastMs }" "$PANEL_SRC"
t_contains "the dock's action buttons share the hover clock" \
  "enabled: MotionPolicy.enabled" "$PANEL_SRC"
DIALOG_BLOCK="$(<"$VIBRANIUM_DIR/src/apps/media-player/qml/MediaPlayer/MediaPlayerDialogButton.qml")"
t_contains "dialog buttons ease their hover fill" \
  "Behavior on color {" "$DIALOG_BLOCK"
t_contains "dialog hover easing follows the motion policy" \
  "ColorAnimation { duration: Ui.fastMs }" "$DIALOG_BLOCK"


t_section "the adjustment sliders match the bar track and reset on middle/right"
t_contains "the track is an 8px bed, 4px in the compact variant" \
  "height: root.trackOnly ? root.height : (root.compact ? 4 : 8)" "$SLIDER_SRC"
t_contains "the track uses the volume bar's background token" \
  'Ui.solid("background_2")' "$SLIDER_SRC"
t_contains "the fill uses the volume bar's accent" \
  'color: Ui.solid("accent")' "$SLIDER_SRC"
t_contains "middle and right clicks are accepted" \
  "acceptedButtons: Qt.LeftButton | Qt.MiddleButton | Qt.RightButton" "$SLIDER_SRC"
t_contains "non-left clicks reset the modification" \
  "if (mouse.button !== Qt.LeftButton) root.reset()" "$SLIDER_SRC"
t_contains "the bipolar fill starts at the neutral tick" \
  "readonly property real a: Math.min(root.bipolar ? root.resetRatio : 0, root._shownRatio)" "$SLIDER_SRC"
t_contains "a click jumps toward the pointer" \
  "root._setAt(mouse.x)" "$SLIDER_SRC"
t_contains "the jump glides the shared fill ratio" \
  "Behavior on _shownRatio {" "$SLIDER_SRC"
t_contains "a drag hands the fill to the pointer" \
  "enabled: !root._dragging && MotionPolicy.enabled" "$SLIDER_SRC"
t_contains "the drag threshold matches the volume lane" \
  "Math.abs(mouse.x - root._pressX) > 6" "$SLIDER_SRC"

t_section "fit is removed and rotation owns its own toolbar group"
t_contains "the zoom group still exists" 'tip: "Zoom out (-)"' "$CHROME_SRC"
t_contains "toolbar buttons have room between them" "spacing: 5" "$STAGE_SRC"
t_contains "the toolbar waits for a decoded image" \
  'readonly property bool imageLoaded: root.hasFile' "$SRC"
t_contains "zoom out waits for that image" \
  'tip: "Zoom out (-)"' "$CHROME_SRC"
t_contains "edit waits for that image" \
  'enabled: root.holder.imageLoaded && !root.holder.exportBusy' "$CHROME_SRC"
t_contains "the crop commit tweens into the new fit" \
  'function _animateCropView(fromScale)' "$SRC"
t_contains "the crop tween starts at the old scale" \
  'root.zoomFactor = fromScale' "$SRC"
t_contains "crop undo and redo share the tween" \
  'root._animateCropView(fromScale)' "$SRC"
t_contains "the fit behavior allows the crop tween" \
  '!root._fitDriven || root._cropZoomTransition' "$SRC"
ROTATE_LINE="$(grep -n 'tip: "Rotate left (Ctrl+Shift+R)"' "$CHROME" | head -1 | cut -d: -f1)"
ZOOM_LINE="$(grep -n 'tip: "Zoom out (-)"' "$CHROME" | head -1 | cut -d: -f1)"
t_eq "rotation comes before zoom" "true" \
  "$([ -n "$ROTATE_LINE" ] && [ -n "$ZOOM_LINE" ] && [ "$ROTATE_LINE" -lt "$ZOOM_LINE" ] && echo true || echo false)"
t_contains "the reset control uses the refresh glyph" 'names: ["update"]' "$CHROME_SRC"
t_not_contains "no Fit to window tip remains" 'Fit to window' "$SRC"

t_section "reset is enabled only outside the default view"
t_contains "the default view is fit, unpanned and upright" \
  "readonly property bool viewModified: root.hasFile" "$SRC"
t_contains "rotation makes the view modified" \
  "root.rotationNormalized !== 0" "$SRC"
t_contains "a real scale difference makes the view modified" \
  "Math.abs(root.zoomFactor - img.fitScale) > 0.0005" "$SRC"
t_contains "the zoom step is a modest 20 percent" \
  "readonly property real zoomStep: 1.2" "$SRC"
t_contains "the top of the range is 400 percent" \
  "readonly property real zoomMaximum: 4.0" "$SRC"
t_contains "the bottom of the range is 10 percent" \
  "readonly property real zoomMinimum: 0.1" "$SRC"
t_contains "a zoom step starts from the live scale" \
  "const from = root.viewScale" "$SRC"
t_contains "zooming back out returns toward the same fit" \
  ": Math.max(from / step, floor)" "$VIEW_MATH_SRC"
t_contains "the out floor never rises above a very large fit" \
  "const floor = Math.min(minimum, fit)" "$VIEW_MATH_SRC"
t_contains "crop starts one zoom step below the fit" \
  "root.zoomFactor = Math.max(0.000001, img.fitScale / root.zoomStep)" "$SRC"
t_contains "landing on the fit restores the fit mode" \
  "function _settleFitMode()" "$SRC"
t_contains "the fit mode returns only with the image centred" \
  "Math.abs(root.panX) > 0.5" "$SRC"
t_contains "a pan that returns to centre also settles" \
  "if (moved) root.holder._settleFitMode()" "$VIEWPORT_SRC"
t_contains "pan offsets also count" \
  "Math.abs(root.panX) > 0.5" "$SRC"
t_contains "the reset button reads that gate" \
  "enabled: root.holder.imageLoaded && root.holder.viewModified" "$CHROME_SRC"

t_section "zoom and reset share one animated scale"
t_contains "the displayed scale owns a Behavior" "Behavior on viewScale" "$SRC"
t_contains "the image paints the displayed scale" "scale: root.holder.viewScale" "$STAGE_SRC"
t_contains "the annotation surface follows the displayed scale" \
  "viewScale: root.holder.viewScale" "$STAGE_SRC"
t_contains "a turn returns the view to fit" "function _rotateBy(delta)" "$SRC"
t_contains "a turn glides the pan home" \
  "root._animatePanToZero()" "$SRC"

t_section "turns fit in normal view as well as edit mode"
t_contains "rotate CW goes through the fit helper" \
  "function rotateCW() { root._rotateBy(90) }" "$SRC"
t_contains "rotate CCW goes through the fit helper" \
  "function rotateCCW() { root._rotateBy(-90) }" "$SRC"
t_contains "edit rotation uses the same helper" \
  "root._rotateBy(direction < 0 ? -90 : 90)" "$SRC"

t_section "the viewport casts the picture's own shadow"
t_contains "a rectangular shadow exists" "RectangularShadow {" "$SRC"
t_contains "the shadow follows the image x" "x: img.x" "$SRC"
t_contains "the shadow follows the image rotation" "rotation: img.rotation" "$SRC"
t_contains "the shadow follows the image zoom" "scale: img.scale" "$SRC"
t_contains "the shadow sits between the backdrop and the picture" \
  "Between the backdrop and the picture" "$STAGE_SRC"
t_contains "the shadow no longer drops behind the backdrop" \
  "z: 0" "$STAGE_SRC"


t_section "the side docks cast their own edge shadows"
t_contains "the info dock casts its full-width edge shadow" \
  "x: infoDock.x" "$SRC"
t_not_contains "the info shadow is no longer a hairline source" \
  "x: infoDock.x + infoDock.width - 1" "$SRC"
t_contains "the info shadow spans the dock" \
  "height: infoDock.height" "$SRC"
t_contains "the info dock is a wheel surface" \
  "if (delta !== 0) infoPanelLoader.item?.scrollBy(-delta)" "$SRC"
t_contains "the info dock consumes the wheel notch" "wheel.accepted = true" "$SRC"
t_contains "the info panel exposes one clamped scroll offset" \
  "const to = Math.max(0, Math.min(max, flick.contentY + dy))" "$INFO_PANEL_SRC"
t_contains "the info rail glides its scroll" "id: scrollAnim" "$INFO_PANEL_SRC"
t_contains "the glide is a real contentY tween" 'property: "contentY"' "$INFO_PANEL_SRC"
t_contains "reduce motion snaps the rail instead" \
  "if (!MotionPolicy.enabled)" "$INFO_PANEL_SRC"
t_contains "a drag takes the offset back" "onMovementStarted: scrollAnim.stop()" \
  "$INFO_PANEL_SRC"
t_contains "the edit dock owns a shadow" "x: editDock.x" "$SRC"
t_contains "the shadows are faint" 'color: "#48000000"' "$SRC"
t_contains "the shadows are clipped to a visible dock" \
  "visible: infoDock.width > 1" "$SRC"
t_contains "the info panel keeps its own edge" \
  'color: Ui.tint("foreground_0", 0.14)' "$INFO_PANEL_SRC"
t_contains "the edit panel keeps its own edge" \
  'color: Ui.tint("foreground_0", 0.14)' "$PANEL_SRC"

t_section "closing a dirty window asks before it tears the viewer down"
t_contains "the close event is handled, not forwarded blindly" \
  "onClosing: function(close)" "$SRC"
t_contains "the event is refused while the prompt is up" \
  "close.accepted = false" "$SRC"
t_contains "a dirty close opens the prompt" "root._requestClosePrompt()" "$SRC"
t_contains "a clean close goes through the facade" "root._closeWindowNow()" "$SRC"
t_contains "the unsaved prompt offers Save" "root.holder._promptSaveAndClose()" "$OVERLAYS_SRC"
t_contains "the unsaved prompt offers Discard" "root.holder._promptDiscard()" "$OVERLAYS_SRC"
t_contains "edits are judged without requiring the edit dock" \
  "return annotations.dirty || annotations.textActive" "$SRC"
t_contains "the close prompt commits a live text field first" \
  "if (annotations.textActive) annotations._finishText(true)" "$SRC"
t_contains "the prompt is a real in-window modal" "id: dialogCard" "$OVERLAYS_SRC"
t_contains "the modal mounts before its entrance finishes" \
  "visible: root.holder._dialogMounted" "$OVERLAYS_SRC"
t_contains "a dismissed modal takes no input" \
  'enabled: root.holder.dialogMode !== "" || root.holder.dialogReveal > 0' "$OVERLAYS_SRC"
t_contains "the modal fades with the reveal value" \
  "opacity: root.holder.dialogReveal" "$OVERLAYS_SRC"
t_contains "the card lifts into place" \
  "scale: 0.97 + 0.03 * root.holder.dialogReveal" "$OVERLAYS_SRC"
t_contains "the copy survives the close fade" \
  "root.dialogKind = root.dialogMode" "$SRC"
t_contains "the modal unmounts only after the exit" \
  '_dialogMounted: root.dialogMode !== "" || root.dialogReveal > 0' "$SRC"
t_contains "the reveal respects reduced motion" \
  "enabled: root.animOn" "$SRC"
t_contains "a late target probe cannot replace the close prompt" \
  "function _abortSaveProbe()" "$SRC"
t_contains "the close path retires that probe" \
  "root._abortSaveProbe()" "$SRC"

t_section "existing files need an overwrite confirmation"
t_contains "a successful save copies its target" \
  "root._copySavedTarget(target)" "$SRC"
t_contains "the copied form is the path as text" \
  "VbHost.setClipboardText(target)" "$SRC"
t_contains "a pasted picture copies its image bytes" \
  "VbHost.copyImageFile(target)" "$SRC"
t_contains "a pasted picture is remembered as binary" \
  "property bool _clipboardImageSource: false" "$SRC"
t_contains "Save asks before replacing the source" \
  "return root.requestOverwrite(root.currentPath)" "$SRC"
t_contains "the overwrite prompt has its own mode" 'root.dialogMode = "overwrite"' "$SRC"
t_contains "confirming starts the export" "function _confirmOverwrite()" "$SRC"
t_contains "the dialog names Overwrite" 'label: "Overwrite"' "$OVERLAYS_SRC"
t_contains "the dialog names the target" "SU.basename(root.holder.pendingOverwriteTarget)" "$OVERLAYS_SRC"

t_section "Save As is an aligned in-window form"
t_not_contains "the platform FileDialog block is gone" "id: saveDialog" "$SRC"
t_not_match "the dialogs import is gone" '^import QtQuick\.Dialogs' "$SRC"
t_contains "the save form opens in the same modal" 'root.dialogMode = "save"' "$SRC"
t_contains "the folder is a labelled field" "id: folderField" "$OVERLAYS_SRC"
t_contains "the file name is a labelled field" "id: nameField" "$OVERLAYS_SRC"
t_contains "the form validates an absolute folder" \
  "root._normalizeSaveFolder(root.saveFolder)" "$SRC"
t_contains "the form checks an existing target through VbHost.statPath" \
  "const info = VbHost.statPath(path)" "$SRC"
t_contains "a failed stat reports an error instead of sticking" \
  "if (!info || info.ok !== true)" "$SRC"
t_contains "the form asks before replacing a found target" \
  "root.requestOverwrite(path)" "$SRC"
t_eq "both save fields paint the accent selection" "2" \
  "$(grep -c 'selectionColor: Ui.solid("accent")' "$OVERLAYS")"
t_eq "both save fields keep selected text readable" "2" \
  "$(grep -c 'selectedTextColor: Ui.solid("background_0")' "$OVERLAYS")"

t_section "the edit dock fills the hidden bars instead of looking cut off"
t_contains "the panel exposes a top inset" "property real topInset: 0" "$PANEL_SRC"
t_contains "the panel exposes a bottom inset" "property real bottomInset: 0" "$PANEL_SRC"
t_contains "the header follows the top inset" \
  "anchors.topMargin: root.topInset" "$PANEL_SRC"
t_contains "the footer follows the bottom inset" \
  "anchors.bottomMargin: root.bottomInset" "$PANEL_SRC"
t_contains "the window passes the revealed top bar" \
  "panel.topInset = Qt.binding(() => root.toolbarInset)" "$SRC"
t_contains "the window passes the revealed status bar" \
  "panel.bottomInset = Qt.binding(() => root.statusInset)" "$SRC"

t_section "the dock has no section rules or slider hint"
t_not_contains "the middle/right hint is gone" "Middle or right click" "$PANEL_SRC"
t_not_contains "the Rule component is gone" "component Rule" "$PANEL_SRC"
t_not_contains "the ADJUST reset button is gone" "resetAdjustRequested" "$PANEL_SRC"
t_contains "section titles use the larger type step" "font.pixelSize: Ui.fontM" "$PANEL_SRC"
t_contains "section titles are demi-bold" "font.weight: Font.DemiBold" "$PANEL_SRC"

t_section "slider names become reset actions on hover"
t_contains "the slider tracks its own hover" "HoverHandler {" "$SLIDER_SRC"
t_contains "a modified row reveals reset on hover" \
  "readonly property bool resetHovered" "$SLIDER_SRC"
t_contains "the name fades out under the reset action" \
  "opacity: 1 - root._resetMix" "$SLIDER_SRC"
t_contains "the reset action is an underlined accent label" \
  'text: "Reset"' "$SLIDER_SRC"
t_contains "clicking the label resets through moved()" "onClicked: root.reset()" "$SLIDER_SRC"
t_contains "the label hover respects reduced motion" "enabled: MotionPolicy.enabled" "$SLIDER_SRC"

t_section "MediaInfo is an optional, asynchronous sidebar"
t_contains "the window owns the open state" "property bool infoOpen: editPrefs.info === true" "$SRC"
t_contains "the rail starts closed at the compact width" \
  "readonly property int infoDockFullWidth: 300" "$SRC"
t_contains "the rail slides on the policy clock" "Behavior on infoDockWidth" "$SRC"
t_contains "the panel is mounted in a left dock" "id: infoDock" "$SRC"
t_contains "the info panel loads on first reveal" "active: root._infoPanelUsed" "$SRC"
t_contains "the panel follows the revealed top bar" \
  "item.topInset = Qt.binding(() => root.toolbarInset)" "$SRC"
t_contains "the probe runs through the native backend" \
  'root.backend.request("probeFull",' "$INFO_SERVICE_SRC"
t_contains "the probe asks MediaInfo for JSON" 'mediaString("Inform"), mediaString("JSON")' "$MEDIALIB_SRC"
t_contains "the path travels as an argument, not interpolated" \
  "info.Open(mediaPath(path))" "$MEDIALIB_SRC"
t_contains "the probe is prefetched before any rail opens" \
  "const path = root.currentPath" "$SRC"
t_not_contains "the probe no longer waits for the rail" \
  "if (!root.infoReveal || !root.hasFile)" "$SRC"
t_contains "one probe per picture" \
  'if (path === "" || root._infoPath === path) return' "$INFO_SERVICE_SRC"
t_contains "the cache clears when the picture does" 'root._infoPath = ""' "$INFO_SERVICE_SRC"
t_contains "busy starts before the process launch" \
  'root.infoBusy = path !== ""' "$INFO_SERVICE_SRC"
t_contains "the first rail reveal waits for the decoded picture" \
  "&& !root._homeTransition && !root.uiHidden" "$SRC"
t_contains "and still waits for the first decode" \
  "&& (!root._awaitInfoFrame || root.mediaReady || root.isMedia)" "$SRC"
t_contains "a landed frame disarms the first-reveal wait" \
  "root._awaitInfoFrame = false" "$SRC"
t_contains "Home re-arms the wait for the next picture" \
  "root._awaitInfoFrame = true" "$SRC"
t_contains "the image status is the reveal gate" \
  "readonly property bool imageReady: root.hasFile" "$SRC"
t_contains "and landed backend tiles count as ready on that path" \
  "|| (root._tilesMode && tilesGrid.ready))" "$SRC"
t_contains "the reveal is the ready, open, file-backed rail" \
  "root.infoOpen && root.hasFile" "$SRC"
t_contains "a new file refreshes the probe" "root.refreshInfo()" "$SRC"
t_contains "a new file also enters the recent shelf" \
  "root._noteRecent()" "$SRC"
t_contains "a stale process cannot land on a newer file" \
  "seq !== root._seq || root.path !== path" "$INFO_SERVICE_SRC"
t_contains "the parser validates MediaInfo's track list" \
  "const tracks = media && media.track" "$INFO_SRC"
t_contains "the parser builds curated sections" "function sections(data)" "$INFO_SRC"
t_contains "the window hands the parsed payload to the panel" \
  "item.info = Qt.binding(() => root.infoData)" "$SRC"
t_contains "the panel renders those sections" "Info.sections(root.info)" "$INFO_PANEL_SRC"
t_contains "the rail scrolls independently" "flickable: flick" "$INFO_PANEL_SRC"
t_contains "the panel clears a visible bar smoothly" \
  "anchors.topMargin: root.topInset + 14" "$INFO_PANEL_SRC"
t_contains "the panel clears the status bar smoothly" \
  "anchors.bottomMargin: root.bottomInset + 12" "$INFO_PANEL_SRC"
t_contains "the panel exposes a loading state" \
  "property bool busy: false" "$INFO_PANEL_SRC"
t_contains "and a readable error state" \
  'property string error: ""' "$INFO_PANEL_SRC"
t_contains "the info rail is opaque like the edit rail" \
  'color: Ui.solid("background_1")' "$INFO_PANEL_SRC"
t_not_contains "the left edge has no transient Info panel" "infoPeek" "$SRC"
t_contains "the Info dock animates with the pinned reveal" \
  "property real infoDockWidth: root.infoReveal" "$SRC"
t_contains "the format icon owns a legend" "Meta.typeLegend()" "$INFO_PANEL_SRC"
t_contains "the legend is placed below the icon plate" \
  "header.y + iconPlate.y + iconPlate.height + 8" "$INFO_PANEL_SRC"
t_not_contains "the legend no longer titles itself" "FORMAT COLORS" "$INFO_PANEL_SRC"
t_contains "the legend fades like the shared tooltip" \
  "opacity: fileIconHover.enabled && fileIconHover.hovered ? 1 : 0" "$INFO_PANEL_SRC"
t_contains "the legend keeps the tooltip's motion clock" \
  "Behavior on opacity" "$INFO_PANEL_SRC"
t_contains "the legend stacks its dots in three columns" \
  "columns: 3" "$INFO_PANEL_SRC"
INFO_BTN_LINE="$(grep -n 'tip: root.holder.infoOpen ? "Hide file info (I)"' "$CHROME" | head -1 | cut -d: -f1)"
t_eq "the info toggle sits beside Edit in the top bar" "true" \
  "$([ -n "$INFO_BTN_LINE" ] && [ -n "$EDIT_LINE" ] && [ "$INFO_BTN_LINE" -gt "$EDIT_LINE" ] && echo true || echo false)"
STATUS_BLOCK="$(awk '/id: statusbar$/ { inside = 1 } inside { print } inside && /^  }$/ { exit }' "$CHROME")"
t_not_contains "the status bar carries no info toggle" "tip: root.holder.infoOpen" "$STATUS_BLOCK"
t_contains "the status bar blocks pan drags" \
  "acceptedButtons: Qt.AllButtons" "$STATUS_BLOCK"
ICON_PLATE_BLOCK="$(awk '/id: iconPlate/ { inside = 1 } inside { print } inside && /^    \}$/ { exit }' "$INFO_PANEL")"
t_contains "the info header plate is vertically centered" \
  "anchors.verticalCenter: parent.verticalCenter" "$ICON_PLATE_BLOCK"
t_contains "the info label takes the width it needs" \
  "Math.min(64, rowItem.width * 0.4)" "$INFO_PANEL_SRC"
t_contains "a long info value still leaves the label its floor" \
  "rowItem.width - 8 - valueText.implicitWidth" "$INFO_PANEL_SRC"
t_not_contains "the fixed info label column is gone" \
  "width: 82" "$INFO_PANEL_SRC"


t_section "the welcome screen opens the viewer without a wrapper"
t_contains "the desktop activates the standalone app" \
  "DBusActivatable=true" "$DESKTOP_SRC"
t_contains "the desktop execs the app binary with the opened file" \
  "Exec=@EXECUTABLE@ %F" "$DESKTOP_SRC"
t_not_contains "the desktop never names the old wrapper" \
  "vb-app-imageviewer" "$DESKTOP_SRC"
t_contains "the empty state still invites a drop" \
  'text: "Drop an image, video or audio file here"' "$WELCOME_SRC"
t_not_contains "the keycap hints are gone" "KeyCap" "$SRC"
t_contains "the welcome screen is a recent shelf" 'text: "RECENT MEDIA"' "$WELCOME_SRC"
t_contains "the shelf reads the incremental model" "model: root.holder.recentModel" "$WELCOME_SRC"
t_contains "a recent card opens its file" "recentCard.openPath(recentCard.path)" "$(<"$RECENT_MEDIA_CARD")"
t_contains "folders opened from the welcome are recorded" \
  "root._noteRecentFolder(request.dir)" "$SRC"
t_contains "folders persist under their own key" 'ShellState.updateSection("mediaPlayer", { folders: next })' "$SRC"
t_contains "folders get their own recent shelf" 'text: "RECENT FOLDERS"' "$WELCOME_SRC"
t_contains "a recent folder opens its folder" "folderCard.openFolder(folderCard.path)" "$(<"$RECENT_FOLDER_CARD")"
t_contains "a recent folder uses the picture card's plate" \
  "size: Math.round(folderCard.width * 0.23)" "$(<"$RECENT_FOLDER_CARD")"
t_contains "the folder glyph is muted, not accented" \
  "colorKey: \"foreground_0\"" "$CHROME_SRC"
t_contains "the folder plate follows the card rounding" \
  "radius: RoundingPolicy.radius" "$CHROME_SRC"
t_contains "the folder previews are masked to the card" "maskSource: folderPlateMask" "$(<"$RECENT_FOLDER_CARD")"
t_contains "a folder's name rides a full-width translucent foot" \
  "// One full-width strip at the foot, exactly like a" "$(<"$RECENT_FOLDER_CARD")"
t_contains "a recent folder lists its pictures" \
  "id: folderPreview" "$(<"$RECENT_FOLDER_CARD")"
t_contains "a recent folder previews its first pictures" \
  'folderPreview.get(i, "fileUrl")' "$(<"$RECENT_FOLDER_CARD")"
t_contains "the folder stack leans east" "Shear { xAngle: -18 }" "$(<"$RECENT_FOLDER_CARD")"
t_contains "a folder spreads up to five previews across the plate" \
  "Math.min(5, folderPreview.count)" "$(<"$RECENT_FOLDER_CARD")"
t_contains "the slices tile the fan without gaps" \
  "width: previewFan.width / folderPlate.previewCount" "$(<"$RECENT_FOLDER_CARD")"
t_contains "the fan covers the plate's full width" \
  "width: folderPlate.previewFanW" "$(<"$RECENT_FOLDER_CARD")"
t_contains "the end slices overhang the clipped plate" \
  "x: -folderPlate.previewSlant" "$(<"$RECENT_FOLDER_CARD")"
t_contains "the sheared fan is anti-aliased" "layer.samples: 4" "$(<"$RECENT_FOLDER_CARD")"
t_contains "an empty folder falls back to its glyph" \
  "visible: folderPlate.previewCount === 0" "$(<"$RECENT_FOLDER_CARD")"
RECENT_IMAGES_HEAD="$(awk '/text: "RECENT MEDIA"/ { inside = 1 } inside { print } inside && /Layout.fillWidth: true/ { exit }' "$WELCOME")"
t_contains "the recent-image heading rules off to the edge" \
  "Layout.fillWidth: true" "$RECENT_IMAGES_HEAD"
RECENT_FOLDERS_HEAD="$(awk '/text: "RECENT FOLDERS"/ { inside = 1 } inside { print } inside && /Layout.fillWidth: true/ { exit }' "$WELCOME")"
t_contains "the recent-folder heading rules off to the edge" \
  "Layout.fillWidth: true" "$RECENT_FOLDERS_HEAD"
t_contains "a recent picture fills the whole card" \
  "id: recentContent" "$(<"$RECENT_MEDIA_CARD")"
t_contains "its name sits on a full-width translucent foot" \
  'color: Ui.tint("background_0", 0.66)' "$(<"$RECENT_MEDIA_CARD")"
t_contains "the rounded card masks its full-bleed content" \
  "maskSource: recentMask" "$(<"$RECENT_MEDIA_CARD")"
t_not_contains "a recent file has no delete control" \
  "root._removeRecent(recentCard.path)" "$SRC"
t_not_contains "a recent folder has no delete control" \
  "root._removeRecentFolder(folderCard.path)" "$SRC"
t_contains "opening a folder turns the strip on" \
  "if (!root.hasFile) root.stripOpen = true" "$SRC"
t_contains "disk arrays are normalized before the shelves read them" \
  "function _pathList(value)" "$SRC"
t_contains "the normalizer round-trips the sequence wrapper" \
  "JSON.parse(JSON.stringify(list))" "$RECENT_LIB_SRC"
t_contains "the file shelf uses an incremental model" \
  "property ListModel recentModel" "$SRC"
t_contains "deleting one row reuses the other previews" \
  "model.move(found, target, 1)" "$RECENT_LIB_SRC"
t_contains "only the rows that left the list are removed" \
  "while (model.count > wanted.length) model.remove(model.count - 1)" "$RECENT_LIB_SRC"
t_contains "a surviving row keeps its path role" \
  "required property string path" "$(<"$RECENT_MEDIA_CARD")$(<"$RECENT_FOLDER_CARD")"
t_contains "an empty folder ends the folder session" \
  "root._folderSession = false" "$SRC"
t_contains "an empty folder is rejected explicitly" \
  "if (model.count === 0)" "$SRC"
t_contains "an empty folder is pruned from the shelf" \
  "root._removeRecentFolder(request.dir)" "$SRC"
t_contains "recent previews decode at a bounded size" \
  "sourceSize.width: 320" "$(<"$RECENT_MEDIA_CARD")"
t_contains "portrait previews also have a height bound" \
  "sourceSize.height: 960" "$(<"$RECENT_MEDIA_CARD")"
t_contains "preview cover sizing happens after the decode" \
  "width: implicitWidth * coverScale" "$THUMB_IMAGE_SRC"
t_contains "shelf previews wait until the card enters the viewport" \
  "if (previewVisible && sessionActive) previewRequested = true" "$(<"$WELCOME_CARD")$(<"$RECENT_MEDIA_CARD")$(<"$RECENT_FOLDER_CARD")"
t_contains "recent previews only load while the welcome is up" \
  "root.pageShift > 0.5" "$SRC"
t_contains "recent previews start hidden and fade when ready" \
  "opacity: status === Image.Ready ? 1 : 0" "$THUMB_IMAGE_SRC"
t_contains "a warm thumbnail releases the slot immediately" \
  "thumbnail.finishDecode()" "$THUMB_IMAGE_SRC"
t_contains "the preview queue admits only one decode at a time" \
  "root.decodingThumbnail !== null" "$THUMB_QUEUE_SRC"
t_contains "the shelf is capped at eight previews" \
  "list.length > CAP ? list.slice(0, CAP)" "$RECENT_LIB_SRC"
t_contains "the file shelf wraps into rows" "columns: Math.min(4, Math.max(1, root.holder.recentFiles.length))" "$WELCOME_SRC"
t_not_contains "recent entries have no delete glyph" 'name: "remove"' "$SRC"
t_contains "a folder session stays out of the file shelf" \
  "if (root._folderSession || root.slideActive || root.annotateSession) return" "$SRC"
t_contains "opening a folder starts a folder session" \
  "root._folderSession = true" "$SRC"
t_contains "the folder shelf reads an incremental projection of saved state" \
  "model: root.holder.recentFolderModel" "$WELCOME_SRC"
t_contains "every shown file is recorded once, newest first" \
  'ShellState.updateSection("mediaPlayer", { recent: next })' "$SRC"
t_contains "Open keeps the default surface" \
  'label: "Open"' "$WELCOME_SRC"
t_not_match "Open is not accent-filled" \
  'DialogButton \{[^}]*label: "Open"[^}]*primary: true' "$SRC"
t_contains "Open carries its glyph" 'icon: "image"' "$SRC"
t_contains "Open folder carries its glyph" 'icon: "file-folder"' "$SRC"
t_contains "Paste carries its glyph" 'icon: "clipboard"' "$WELCOME_SRC"
t_contains "welcome glyphs resolve through the shared theme Icon" \
  "name: root.icon" "$DIALOG_BLOCK"
t_not_contains "the Image does not read its own source" \
  "source: icon._source" "$ICON_SRC"
t_contains "Paste is gated by the clipboard state" \
  "enabled: root.holder.canPasteClipboard" "$WELCOME_SRC"
t_contains "Open uses the shared chooser" \
  "root.picker.open({" "$SRC"
t_contains "the picker offers the viewer's media types" \
  "Meta.nameFilters(true)" "$SRC"
t_contains "the picker opens in the current folder" \
  'path: root._currentDirectory()' "$SRC"
t_contains "clipboard probing asks for the offered types" \
  "VbHost.clipboardMimeTypes()" "$SRC"
t_contains "clipboard paths must exist" \
  "VbHost.statPath(candidate)" "$SRC"
t_contains "binary clipboard data is written out" \
  "VbHost.saveClipboardData(root.clipboardMime, path)" "$SRC"
t_contains "a pasted path opens directly" \
  'root.clipboardKind === "path"' "$SRC"
t_contains "the paste settles its busy state" \
  "root.pasteBusy = false" "$SRC"
t_contains "the paste checks the saved clipboard file" \
  "if (ok && !root.annotateSession && !root.editMode" "$SRC"
t_contains "a pasted picture is marked as binary data" \
  "root._clipboardImageSource = true" "$SRC"
t_not_contains "no handler reads the stale exitCode property" \
  ".exitCode" "$SRC"
t_contains "the welcome screen rechecks the clipboard on activation" \
  "if (!root.hasFile) root.refreshClipboard()" "$SRC"
t_contains "the welcome column sits above the view pointer surface" \
  "  z: 2" "$VIEWPORT_SRC"
t_contains "the title and subtitle are one tight group" \
  "    spacing: 4" "$WELCOME_SRC"
t_contains "Ctrl+V asks for a clipboard image" \
  'sequence: "Ctrl+V"' "$SHORTCUTS_SRC"
t_contains "the shortcut waits for the asynchronous probe" \
  "function requestPaste()" "$SRC"
t_contains "the probe completes the pending paste" \
  "function _finishPasteRequest()" "$SRC"
t_contains "a failed Ctrl+V explains itself" \
  'Exec.notify("Media Player", "Clipboard has no media"' "$SRC"
t_contains "the dialog shadow follows the close fade" \
  "opacity: root.holder.dialogReveal" "$OVERLAYS_SRC"
t_contains "the dialog shadow disappears with the card" \
  "visible: root.holder.dialogReveal > 0" "$OVERLAYS_SRC"


t_section "the clipboard helpers share the viewer's image table"
t_contains "the picker builds its filter from the image table" \
  "function pickerFilter()" "$META_SRC"
t_contains "an image MIME wins in preference order" \
  "function pasteMime(types)" "$META_SRC"
t_contains "a clipboard path accepts file URLs" \
  "function clipboardPath(value)" "$META_SRC"
t_contains "the path must name a media extension" \
  "MEDIA_EXTENSIONS.includes(ext) ? raw : \"\"" "$META_SRC"


t_section "the info header and sections stop repeating the same facts"
t_not_contains "the header summary binding is gone" 'root.head' "$INFO_PANEL_SRC"
t_not_contains "the header no longer prints a second media line" \
  "return parts.join" "$INFO_PANEL_SRC"
t_contains "only a landed answer builds sections" \
  "root.info !== null ? Info.sections(root.info) : []" "$INFO_PANEL_SRC"
t_contains "the wait is one centered line" \
  'text: "Gathering file details…"' "$INFO_PANEL_SRC"
t_not_contains "no skeleton rows are drawn while gathering" \
  'root.busy ? "-"' "$INFO_PANEL_SRC"
t_contains "the body fades out while it reloads" \
  "opacity: root.busy ? 0 : 1" "$INFO_PANEL_SRC"
t_contains "the placeholder fades with the same clock" \
  "opacity: root.busy ? 1 : 0" "$INFO_PANEL_SRC"
IMAGE_INFO_ROWS="$(sed -n '/const images =/,/for (const \[type, title\]/p' "$INFO")"
t_not_contains "the image section has no second Format row" '_rows(rows, "Format"' "$IMAGE_INFO_ROWS"
t_contains "compression carries the mode and codec together" \
  'add("Compression", ["Compression_Mode", "Format_Compression"],' "$INFO_SRC"
t_contains "the old payload is kept until the new answer lands" \
  "root.infoData = parsed" "$INFO_SERVICE_SRC"


t_section "the ninth color tile is a real color selector"
t_contains "the swatch row ends with its own picker tile" \
  "id: pickerTile" "$PANEL_SRC"
t_contains "a custom ink keeps the tile marked" \
  "readonly property bool customSelectedInk" "$PANEL_SRC"
t_contains "the custom slot is separate from the active ink" \
  "property string customColor" "$PANEL_SRC"
t_contains "the panel receives the saved custom slot" \
  "panel.customColor = Qt.binding(() => root.editCustomInk)" "$SRC"
t_contains "the panel reports custom picks on their own signal" \
  "signal customInkSelected(string color)" "$PANEL_SRC"
t_contains "the picker works in HSV" "property real _hue: 0" "$(<"$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/ColorPicker.qml")"
t_contains "the saturation/value field is painted from the hue" \
  "Qt.hsva(root._hue, 1, 1, 1)" "$(<"$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/ColorPicker.qml")"
t_contains "the picker carries a hue strip" "id: hueField" "$(<"$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/ColorPicker.qml")"
t_contains "a drag reports the picked ink" \
  "root.picked(hex)" "$(<"$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/ColorPicker.qml")"
t_contains "the picker sits outside the clipped scroller" \
  "id: colorPicker" "$PANEL_SRC"
t_contains "the picker anchors to its tile reactively" \
  "readonly property var tilePoint: root._tilePoint()" "$PANEL_SRC"
t_not_contains "the picker no longer maps once" \
  "pickerTile.mapToItem(root, 0, 0)" "$PANEL_SRC"
t_contains "the marker stays visible on light and dark ends" \
  'border.color: "#ffffff"' "$(<"$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/ColorPicker.qml")"
t_contains "a press elsewhere dismisses the picker" \
  "onClicked: root._closePicker()" "$PANEL_SRC"
t_contains "the pipette tile wears the stable custom color" \
  "color: root.customColor" "$PANEL_SRC"
t_contains "the pipette flips to the readable black or white" \
  "colorKey: Color.contrastText(root.customColor)" "$PANEL_SRC"
t_not_contains "the ink-color title is gone" "INK COLOR" "$PANEL_SRC"
t_contains "the picker body is the shared color editor" "ColorPicker {" "$PANEL_SRC"
t_contains "the code accepts every shared color format" \
  'Color.parse(String(text ?? ""))' "$(<"$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/ColorPicker.qml")"
t_contains "an external ink change keeps the field canonical" \
  "root._code = hex.toUpperCase()" "$(<"$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/ColorPicker.qml")"
t_contains "the picker hangs below its button" \
  "Math.min(tilePoint.y + pickerTile.height + 8," "$PANEL_SRC"
t_contains "the sidebar dims behind the picker" \
  "Dimming plate between the panel and the picker" "$PANEL_SRC"
t_contains "the dimmed sidebar takes no hover or clicks" \
  "acceptedButtons: Qt.AllButtons" "$PANEL_SRC"
t_contains "the picker has one close path" "function _closePicker()" "$PANEL_SRC"
t_contains "leaving Edit closes the picker" \
  "root._closePicker()" "$PANEL_SRC"
t_contains "the editor hint travels with its button" \
  "anchorItem: tb" "$PANEL_SRC"
t_contains "the edit panel loads on demand through a URL Loader" \
  'source: Qt.resolvedUrl("MediaPlayerEditPanel.qml")' "$SRC"
t_contains "the loaded panel follows the edit session" \
  "panel.active = Qt.binding(() => root.editMode)" "$SRC"
t_contains "closing the picker settles the code field" \
  "inkPicker.settle()" "$PANEL_SRC"
t_contains "the picker returns the keyboard" "signal keyboardReleased()" "$PANEL_SRC"
t_contains "the picker exposes its code-field focus" \
  "readonly property bool codeFocused: inkPicker.codeFocused" "$PANEL_SRC"
t_contains "the code field always releases focus" \
  "code.releaseFocus()" "$(<"$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/ColorPicker.qml")"
t_contains "picking a color leaves a focused code field" \
  "if (code.focused) root.settle()" "$(<"$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/ColorPicker.qml")"
t_contains "R is a window-wide verb" 'sequence: "R"' "$SHORTCUTS_SRC"
t_contains "a focused picker keeps the letter" \
  "editPanel.pickerOpen && editPanel.codeFocused" "$SRC"
t_not_contains "scrolling no longer skips the close handoff" \
  "onMovementStarted: root._pickerOpen = false" "$PANEL_SRC"
t_contains "the window gives single-letter keys their handler back" \
  "panel.keyboardReleased.connect(function() {" "$SRC"
t_contains "focus returns to the viewer key handler" \
  "keyHandler.forceActiveFocus()" "$SRC"

t_section "chromeless, info and rotation have window shortcuts"
t_contains "Ctrl+H drives the auto-hide toggle" \
  "onActivated: root.holder.autoHideChrome = !root.holder.autoHideChrome" "$SHORTCUTS_SRC"
t_not_contains "Info keeps Ctrl+I free" \
  'sequence: "Ctrl+I"' "$SRC"
t_contains "Info toggles from I" 'sequence: "I"' "$SHORTCUTS_SRC"
t_contains "the rotation tips name their chords" \
  'tip: "Rotate left (Ctrl+Shift+R)"' "$CHROME_SRC"
t_contains "the clockwise turn names Ctrl+R" \
  'tip: "Rotate right (Ctrl+R)"' "$CHROME_SRC"
t_contains "Alt+arrows rotate instead of browsing" \
  "if ((event.modifiers & Qt.AltModifier)" "$SHORTCUTS_SRC"
t_contains "both turns share the edit rotation verb" \
  "root.holder.rotateEdit(event.key === Qt.Key_Left ? -1 : 1)" "$SHORTCUTS_SRC"
t_contains "a plain arrow still browses photos" \
  "case Qt.Key_Left: if (!root.holder.isMedia) root.holder.prevImage(); break" "$SHORTCUTS_SRC"
t_contains "modified keys never fall through to the tool letters" \
  "if (event.modifiers & (Qt.ControlModifier | Qt.AltModifier | Qt.MetaModifier)) return" "$SHORTCUTS_SRC"
t_not_contains "there is no second interface-hide button" \
  'tip: root.uiHidden ? "Show interface' "$SRC"
t_contains "Ctrl+H is the existing auto-hide toggle" \
  'sequence: "Ctrl+H"' "$SHORTCUTS_SRC"

t_section "the image strip previews the folder under the toolbar"
t_contains "the strip is an explicit toggle" "property bool stripOpen: editPrefs.strip === true" "$SRC"
t_contains "a one-image folder has no strip" \
  "readonly property bool stripAvailable: root.hasFile" "$SRC"
t_contains "the strip needs a sibling image" \
  "&& root.folderModel.count > 1" "$SRC"
t_contains "it follows the chrome's reveal" \
  "readonly property bool stripShown: root.stripOpen" "$SRC"
t_contains "it only shows when the folder has siblings" \
  "readonly property bool stripShown: root.stripOpen && root.stripAvailable" "$SRC"
t_contains "the toggle refuses a strip of one" \
  "if (root.annotateSession || !root.stripAvailable) return" "$SRC"
t_contains "the strip button is disabled without siblings or a loaded image" \
  "enabled: root.holder.hasFile && root.holder.stripAvailable && !root.holder.cropActive" "$CHROME_SRC"
t_contains "crop prevents switching thumbnails" \
  "selectionLocked: root.cropActive || root.exportBusy || root.hasEdits()" "$SRC"
STRIP_SLOT="$(sed -n '/id: slot/,/id: body$/p' "$STRIP")"
t_contains "the strip clears the live Info dock" \
  "anchors.leftMargin: root.leftInset" "$STRIP_SLOT"
t_contains "the strip clears the live editing dock" \
  "anchors.rightMargin: root.rightInset" "$STRIP_SLOT"
STRIP_WRAPPER="$(sed -n '/^      MediaPlayerStrip {/,/^      }$/p' "$WINDOW")"
t_contains "the window supplies the left dock width through the strip input" "leftInset: root.infoDockWidth" "$STRIP_WRAPPER"
t_contains "the window supplies the right dock width through the strip input" "rightInset: root.rightDockWidth" "$STRIP_WRAPPER"
t_not_contains "the strip wrapper is not inset by the docks a second time" "anchors.leftMargin" "$STRIP_WRAPPER"
t_not_contains "the strip wrapper has no right dock margin" "anchors.rightMargin" "$STRIP_WRAPPER"
t_contains "the strip inset follows the wrapper's own slide offset" "Math.min(0, root.y)" "$STRIP_SRC"
t_contains "the rightmost scroll position follows the changing viewport" \
  "contentX >= previousScrollEnd - 0.5" "$STRIP_SRC"
t_contains "the current frame centres in the usable strip width" \
  "- viewportW / 2" "$STRIP_LIB_SRC"
t_contains "it lists the open folder while the slot lives" \
  "model: root.mounted ? root.model : []" "$STRIP_SRC"
t_contains "the holder hands its folder model to the strip" \
  "model: root.folderModel" "$SRC"
t_contains "the main model starts on an inert folder" \
  'folder: "file:///dev"' "$SRC"
t_contains "it scrolls horizontally" "orientation: ListView.Horizontal" "$STRIP_SRC"
t_contains "a thumbnail opens its row" "onClicked: root.selected(thumbCell.index)" "$STRIP_SRC"
t_contains "the holder routes the selection back to its index" \
  "onSelected: function(index) { root.selectIndex(index) }" "$SRC"
t_contains "thumbnails decode at the wider cell's bounded size" \
  "sourceSize.width: 220" "$STRIP_SRC"
t_contains "visible strip previews take priority over buffered neighbors" \
  "decodePriority: thumbCell.previewVisible ? 0 : 2" "$STRIP_SRC"
t_contains "visible strip previews survive a file switch" \
  'requestedSource: Meta.isMedia(thumbCell.fileName) ? "" : thumbCell.fileUrl' "$STRIP_SRC"
t_not_contains "no hidden preloader queues ahead of the visible row" \
  "function _stripPreloadIndices()" "$STRIP_SPLIT_SRC"
t_contains "a recycled strip cell starts its fade again" \
  'thumbnail._decodeSource = ""' "$THUMB_IMAGE_SRC"
t_contains "the current frame is scrolled into view" \
  "root._stripScrollTo(root._stripCenterX(i))" "$SRC"
t_contains "a reveal snaps to the current frame" \
  "function _stripSnapToCurrent()" "$SRC"
t_contains "the opening uses the snap instead of a glide" \
  "root._stripSnapToCurrent()" "$SRC"
t_contains "the strip has one animated scroll clock" "id: scrollAnim" "$STRIP_SRC"
t_contains "wheel moves glide instead of jumping" \
  "StripMath.wheelTarget(view.contentX, delta," "$STRIP_SRC"
t_not_contains "the reveal has no separate delay clock" "stripRevealDelay" "$STRIP_SPLIT_SRC"
t_contains "opening reveals the body in the same tick" \
  "onStripShownChanged: if (root.stripShown)" "$SRC"
t_contains "it slides out from behind the bar" \
  "y: root.shown ? 0 : -height" "$STRIP_SRC"
t_contains "the slot outlives the close for one slide" \
  "readonly property bool _stripMounted: root.stripItem.mounted" "$SRC"
t_contains "the strip publishes its mounted state from the sliding body" \
  "readonly property bool mounted: root.shown || body.y > -body.height" "$STRIP_SRC"
t_contains "closing slides the body back up" \
  "y: root.shown ? 0 : -height" "$STRIP_SRC"
t_contains "the slot unmounts after the exit slide" \
  "body.y > -body.height" "$STRIP_SRC"
t_contains "the strip is tall enough for a readable label" \
  "readonly property int stripH: 104" "$SRC"
t_contains "the strip cells are wider" "readonly property int stripCellW: 108" "$SRC"
t_contains "the strip filenames keep a readable size" \
  "font.pixelSize: Math.max(10, Ui.fontS)" "$STRIP_SRC"
t_contains "the current strip row is named in accent bold" \
  "font.weight: thumbCell.current ? Font.DemiBold : Font.Normal" "$STRIP_SRC"
t_not_contains "the current strip row is not a boxed card" \
  'color: thumbCell.current ? Ui.tint("accent", 0.16)' "$STRIP_SRC"
t_not_contains "strip hover no longer eases" \
  'Ui.tint("accent", 0.16)' "$STRIP_SRC"
t_contains "the strip is clamped inside its own row" \
  "function clamp()" "$STRIP_SRC"
t_contains "a stray vertical offset is cleared" \
  "if (state.badY) view.contentY = 0" "$STRIP_SRC"
t_contains "visible row decodes are the strip's first jobs" \
  "queued ahead of its visible cells" "$STRIP_SRC"
t_contains "the row still warms its neighbours" \
  "cacheBuffer: 480" "$STRIP_SRC"
t_eq "the strip and the bounded shelves use the shared thumbnail type" "4" "$(cat "$WINDOW" "$STRIP" "$RECENT_MEDIA_CARD" "$RECENT_FOLDER_CARD" | grep -c 'MediaPlayerThumbnailImage {')"
t_eq "the shared thumbnail type enables the pixmap cache" "1" "$(grep -c 'cache: true' "$VIBRANIUM_DIR/src/apps/media-player/qml/MediaPlayer/MediaPlayerThumbnailImage.qml")"
t_contains "the split thumbnail cards read the window's queue" "queue: root.thumbnails" "$SRC"
SLIDE_PICTURE="$(awk '/id: slidePicture/ { inside = 1 } inside { print } inside && /^      }/ { exit }' "$STAGE")"
t_contains "the bounded outgoing slide stays out of the pixmap cache" \
  "cache: false" "$SLIDE_PICTURE"
t_contains "the strip casts its own edge shadow" \
  'color: "#5c000000"' "$STRIP_SRC"
t_contains "the shade rides the sliding body" \
  "y: slot.y + body.y + body.height - 1" "$STRIP_SRC"
t_contains "hovering the strip keeps the chrome awake" \
  "onHoverChanged: function(hovered) { root.stripHovered = hovered }" "$SRC"
t_contains "the strip reports hover from its own surface" \
  "onHoveredChanged: root.hoverChanged(hovered)" "$STRIP_SRC"
t_contains "the strip cards read the window's thumbnail queue" \
  "queue: root.thumbnails" "$STRIP_SRC"
t_contains "Escape dismisses the slideshow popover first" \
  "if (root.holder.slideOpen) {" "$SHORTCUTS_SRC"
t_contains "the toolbar carries the strip button" \
  "Image strip is unavailable while annotating" "$CHROME_SRC"
t_contains "a disabled strip says why" \
  '"No other images in this folder"' "$CHROME_SRC"
t_contains "the strip's wheel browses instead of zooming" \
  "root.scrollTo(StripMath.wheelTarget(view.contentX, delta," "$STRIP_SRC"
t_contains "the strip visibly dims when an edit blocks selection" \
  "opacity: root.selectionLocked ? Ui.disabledOpacity : 1" "$STRIP_SRC"
t_contains "the selection lock applies to the thumbnail click handler" \
  "enabled: !root.selectionLocked" "$STRIP_SRC"

t_section "the status bar is a read-only strip of facts"
t_not_contains "no control lives on the status bar" "IconBtn {" "$STATUS_BLOCK"
t_not_contains "no hint is attached there" "tip:" "$STATUS_BLOCK"
t_contains "the file's glyph opens the row" 'glyph: "file"' "$STATUS_BLOCK"
t_contains "every fact carries an icon" "name: reading.glyph" "$CHROME_SRC"
t_contains "the reading group stays centred" \
  "Layout.alignment: Qt.AlignVCenter" "$STATUS_BLOCK"
t_contains "the bar itself swallows presses" \
  "acceptedButtons: Qt.AllButtons" "$STATUS_BLOCK"

t_section "fit and geometry move as one motion"
t_contains "the fit stands down while docks or turns travel" \
  "readonly property bool _fitDriven: root.fitToWindow" "$SRC"
t_contains "the scale Behavior is off for that window" \
  "(!root._fitDriven || root._cropZoomTransition)" "$SRC"
t_contains "a turn's live angle drives the fit" \
  "Math.abs(root.rotationAnim - root.rotationAngle) > 0.01" "$SRC"

t_section "zoom is one anchored motion, not scale then correction"
t_contains "the wheel anchor is captured in image space" \
  "function _beginZoomAnchor(px, py, atScale)" "$SRC"
t_contains "the pan derives from the live scale" \
  "readonly property real panLiveX: root.holder._zoomAnchored" "$STAGE_SRC"
t_contains "the anchored pan is committed when it lands" \
  "function _zoomCommit()" "$SRC"
t_contains "a hand on the picture commits the gesture first" \
  "root._zoomCommit()" "$SRC"
t_contains "motion-off steps land in the same tick" \
  "if (!root.animOn) root._zoomCommit()" "$SRC"

t_section "the blur plate is armed by the blur tool, not by Edit"
t_contains "the plate has its own armed flag" \
  "property bool _blurNeeded: false" "$SRC"
t_contains "only the blur tool arms it outside an export wait" \
  '!exportWaiting && (!root.editMode || root.editTool !== "blur")' "$SRC"
t_contains "the plate source waits for that flag" \
  "root._blurNeeded && !root._blurPlateDone" "$SRC"
t_contains "an export waiting for the plate can still arm it" \
  "const exportWaiting = root.exporter.blurWaiting" "$SRC"
t_contains "selecting blur arms it" \
  'if (next === "blur") root._ensureBlurPlate()' "$SRC"

t_section "tooltips fade through one shared primitive"
t_contains "the bubble keeps its last anchor through the fade" \
  "property Item _placedOn: null" "$TOOLTIP_SRC"
t_contains "position is read from the snapshot when the anchor is gone" \
  "readonly property Item _placeItem" "$TOOLTIP_SRC"
t_file "the shared tooltip exists" "$TOOLTIP"
t_contains "the common module exposes it" \
  "ToolTip 1.0 ToolTip.qml" "$COMMON_QLDIR_SRC"
t_contains "a closed hint keeps its label through the fade" \
  "property string _label" "$TOOLTIP_SRC"
t_contains "the bubble fades on the fast token" \
  "Behavior on opacity" "$TOOLTIP_SRC"
t_contains "the bubble mounts until the fade ends" \
  "visible: opacity > 0" "$TOOLTIP_SRC"
t_contains "a hint never takes the pointer" \
  "The bubble takes no pointer input" "$TOOLTIP_SRC"
t_contains "a hint stays clear of the compositor border" \
  "property int edge: Ui.toolTipEdge" "$TOOLTIP_SRC"
t_contains "the bubble owns its stable layer" \
  "property bool autoPlace: true" "$TOOLTIP_SRC"
t_contains "and reparents off the anchor" \
  "root.parent = surface" "$TOOLTIP_SRC"
t_contains "the toolbar hints use the primitive" "ToolTip {" "$CHROME_SRC"
t_contains "the edit panel hint uses the primitive" "ToolTip {" "$PANEL_SRC"
t_contains "toolbar hints anchor to their own button" \
  "anchorItem: ibtn" "$CHROME_SRC"
t_contains "and keep the button's side preference" \
  "side: ibtn.tipAbove ? \"top\" : \"bottom\"" "$CHROME_SRC"

t_section "the slideshow has its own clock, folder and button"
t_contains "the interval is persisted" "property int slideMs" "$SRC"
t_contains "the default is five seconds" "|| 5000" "$SRC"
t_contains "a folder can override the open one" "property string slideFolder" "$SRC"
t_contains "the timer uses the configured interval" "interval: root.slideMs" "$SRC"
t_contains "the timer pauses under modals, exports and the folder picker" \
  "running: root.slideActive && !root.exportBusy && root.dialogMode" "$SRC"
t_contains "the folder picker pauses the clock" \
  "&& !root.slideFolderBusy" "$SRC"
t_contains "a loading folder holds the clock until it has rows" \
  '&& root._folderRequest === null' "$SRC"
t_contains "choosing a folder moves a running show" \
  "if (root.slideActive) root._slideBeginFolder()" "$SRC"
t_contains "advancing wraps the folder" \
  "root.loadIndex(root.currentIndex + 1)" "$SRC"
t_contains "a configured folder replaces the model folder" \
  "root._requestFolder(dir, true)" "$SRC"
t_contains "the folder chooser opens the picker's folder mode" \
  'mode: "folder"' "$SRC"
t_contains "settings ride with the viewer preferences" \
  "slideMs: root.slideMs" "$SRC"
t_contains "the toolbar carries the button" \
  'Slideshow is unavailable while annotating' "$CHROME_SRC"
t_contains "the button reflects the open panel and the running state" \
  "active: root.holder.slideOpen || root.holder.slideActive" "$CHROME_SRC"
t_contains "the panel starts and stops the show" \
  'label: root.holder.slideActive ? "Stop" : "Start"' "$OVERLAYS_SRC"
t_contains "entering Edit stops the timer" "root.stopSlideshow()" "$SRC"
t_file "the play glyph is shipped" "$ICONS/player/play.svg"
t_file "the pause glyph is shipped" "$ICONS/player/pause.svg"


t_section "the file format colour belongs to the header icon"
t_contains "the panel receives the format family" \
  "item.fileTypeKey = Qt.binding(() => root.fileTypeKey)" "$SRC"
t_contains "the panel exposes a format key" \
  'property string fileTypeKey: ""' "$INFO_PANEL_SRC"
t_contains "the header icon takes the file family colour" \
  'colorKey: root.fileTypeKey || "accent"' "$INFO_PANEL_SRC"
t_not_contains "the Format row has no separate colour dot" \
  "formatDot" "$INFO_PANEL_SRC"
t_not_contains "the status bar no longer leads with the format dot" \
  "Ui.solid(root.fileTypeKey)" "$STATUS_BLOCK"

t_section "the info rule and the format row have room to breathe"
t_contains "the header rule is a named element" "id: headerRule" "$INFO_PANEL_SRC"
t_contains "it sits below the header" "anchors.top: header.bottom" "$INFO_PANEL_SRC"
t_contains "it has top padding" "anchors.topMargin: 12" "$INFO_PANEL_SRC"
t_contains "the body starts below the rule" \
  "anchors.top: headerRule.bottom" "$INFO_PANEL_SRC"

t_section "the slideshow button has its own section beside the strip"
STRIP_BTN_LINE="$(grep -n 'Image strip is unavailable while annotating' "$CHROME" | head -1 | cut -d: -f1)"
SLIDE_BTN_LINE="$(grep -n 'Slideshow is unavailable while annotating' "$CHROME" | head -1 | cut -d: -f1)"
t_eq "the slideshow sits after the strip and before the session toggles" "true" \
  "$([ -n "$STRIP_BTN_LINE" ] && [ -n "$SLIDE_BTN_LINE" ] && [ -n "$EDIT_LINE" ] \
    && [ "$SLIDE_BTN_LINE" -gt "$STRIP_BTN_LINE" ] && [ "$SLIDE_BTN_LINE" -lt "$EDIT_LINE" ] \
    && echo true || echo false)"
t_contains "idle slides use the images glyph" \
  'names: [root.holder.slideActive ? "pause" : "images"]' "$CHROME_SRC"
t_file "the images glyph is shipped" "$ICONS/images.svg"
t_not_contains "the panel has no title of its own" 'text: "SLIDESHOW"' "$SRC"
t_contains "a chosen folder is accented" \
  'color: root.holder.slideFolder !== "" ? Ui.solid("accent")' "$OVERLAYS_SRC"
t_eq "all four popover buttons share one width" "4" \
  "$(grep -c 'width: (parent.width - parent.spacing) / 2' "$OVERLAYS")"
t_contains "the popover owns hover while it is open" "z: 24.1" "$OVERLAYS_SRC"
t_contains "the hover catcher takes no button" "acceptedButtons: Qt.NoButton" "$OVERLAYS_SRC"

t_section "Home unloads the picture, not the viewer"
t_contains "the toolbar ends with Home" 'tip: "Home"' "$CHROME_SRC"
t_contains "Home asks the window to unload" "onClicked: root.holder.requestHome()" "$CHROME_SRC"
t_contains "the request is a real function" "function requestHome()" "$SRC"
t_contains "a dirty picture opens the unsaved prompt" "root._homePending = true" "$SRC"
t_contains "the prompt names leaving the image" \
  "before leaving this image?" "$OVERLAYS_SRC"
t_contains "discard lands on the welcome page" "root._goHomeNow()" "$SRC"
t_contains "unloading clears the picture" "root.currentFile = \"\"" "$SRC"
t_contains "unloading stops a show" "root.stopSlideshow()" "$SRC"
t_contains "unloading drops the edit session" "root.discardEdits()" "$SRC"
t_contains "unloading closes the rail without forgetting it" \
  "readonly property bool infoReveal: root.infoOpen && root.hasFile" "$SRC"
t_contains "unloading resets the view" "root.panX = 0" "$SRC"
t_contains "cancelling a home save returns to the home prompt" \
  "const reopen = root._closeAfterSave || root._homeAfterSave" "$SRC"
t_contains "a failed home save reopens the prompt" \
  "root.saveError = \"Could not start the save.\"" "$SRC"
t_contains "the folder already listed opens without another Ready" \
  "String(root.folderModel.folder) === url" "$SRC"
t_contains "Home drops a folder that was still loading" \
  'root._folderRequest = null' "$SRC"
HOME_LINE="$(grep -n 'tip: "Home"' "$CHROME" | head -1 | cut -d: -f1)"
FULL_LINE="$(grep -n 'tip: root.holder.fullscreen ? "Leave fullscreen (F)"' "$CHROME" | head -1 | cut -d: -f1)"
t_eq "Home owns the last, separated section" "true" \
  "$([ -n "$HOME_LINE" ] && [ -n "$FULL_LINE" ] && [ "$HOME_LINE" -gt "$FULL_LINE" ] && echo true || echo false)"
ZOOM_IN_LINE="$(grep -n 'tip: "Zoom in (+)"' "$CHROME" | head -1 | cut -d: -f1)"
RESET_VIEW_LINE="$(grep -n 'tip: "Reset view (R)"' "$CHROME" | head -1 | cut -d: -f1)"
t_eq "fullscreen now sits after zoom in at the left" "true" \
  "$([ -n "$ZOOM_IN_LINE" ] && [ -n "$FULL_LINE" ] && [ "$FULL_LINE" -gt "$ZOOM_IN_LINE" ] && echo true || echo false)"
t_eq "fullscreen sits before reset view in the left cluster" "true" \
  "$([ -n "$FULL_LINE" ] && [ -n "$RESET_VIEW_LINE" ] && [ "$FULL_LINE" -lt "$RESET_VIEW_LINE" ] && echo true || echo false)"
t_contains "Home is disabled while a save or annotation owns the surface" \
  "enabled: root.holder.hasFile && !root.holder.exportBusy && !root.holder.annotateSession" "$CHROME_SRC"
t_contains "Home refuses to leave an annotation session" \
  "|| root.annotateSession || root.cropActive || root._homeTransition) return false" "$SRC"
t_file "the home glyph is shipped" "$ICONS/home.svg"

t_section "the welcome page can open a whole folder"
t_contains "the shelf has an Open folder action" 'label: "Open folder"' "$WELCOME_SRC"
t_contains "it opens the directory picker" "onClicked: root.holder.openFolderPicker()" "$WELCOME_SRC"
t_contains "the folder picker carries its title" 'title: "Open Folder"' "$SRC"
t_contains "a chosen folder is listed" "function openFolder(dir)" "$SRC"
t_contains "the ready model opens its first frame" "root._settleFolderRequest" "$SRC"
t_contains "the first row becomes the picture" "root.loadIndex(0)" "$SRC"
t_contains "an empty folder is reported" '"No supported media in "' "$SRC"

t_section "both bars are pointer surfaces of their own"
t_eq "the toolbar and the status bar swallow presses" "2" "$(grep -c 'acceptedButtons: Qt.AllButtons' "$CHROME")"
t_eq "both bars swallow wheel notches as well" "2" "$(grep -c 'onWheel: function(wheel) { wheel.accepted = true }' "$CHROME")"
t_contains "the toolbar catcher sits under its controls" "The controls are later" "$CHROME_SRC"
t_contains "the status bar catcher covers the strip" "reach the pan surface under the window" "$CHROME_SRC"

t_section "a hint at the window edge stays inside it"
t_contains "the tooltip keeps clear of the window border" \
  "property int edge: Ui.toolTipEdge" "$TOOLTIP_SRC"
t_contains "it fits against the live bounds" \
  "root._availableW" "$TOOLTIP_SRC"
t_contains "and defers the side decision to the engine" \
  "preferred: root.side" "$TOOLTIP_SRC"
t_contains "with the same border inset" "edge: root.edge" "$TOOLTIP_SRC"
t_contains "so a flip is geometric, not animated" "root._placeResult" "$TOOLTIP_SRC"
t_not_contains "and never animated" "Behavior on x" "$TOOLTIP_SRC"

t_section "the window floor follows the mounted chrome"
t_contains "the picture keeps a real minimum width" \
  "readonly property int minViewW: root.isMedia ? 560 : 340" "$SRC"
t_contains "the floor accounts for the pinned info rail" \
  "+ (root.infoPinned ? root.infoDockFullWidth : 0)" "$SRC"
t_contains "the floor accounts for the edit dock" \
  "+ (root.editMode && root.hasFile ? root.editDockFullWidth : 0)" "$SRC"
t_contains "the height floor reserves chrome only while pinned" \
  "root.chromeReserved ? root.topBarH : 0" "$SRC"
t_contains "the height floor counts a pinned strip" \
  "root.chromeReserved && root.stripOpen && root.stripAvailable" "$SRC"
t_contains "the holder hands the computed floor to the window" \
  "minimumWidth: root.minW" "$SRC"

t_section "the slideshow popover hangs from its own icon"
t_contains "the icon is addressable" "id: slideBtn" "$CHROME_SRC"
t_contains "the panel maps to the button's centre" \
  "root.toolbar.x + root.toolbarRow.x + root.slideBtn.x + root.slideBtn.width / 2" "$OVERLAYS_SRC"
SLIDE_PANEL_BLOCK="$(awk '/id: slidePanel/ { inside = 1 } inside { print } inside && /^  }$/ { exit }' "$OVERLAYS")"
t_not_contains "the panel no longer hugs the window's right edge" \
  "anchors.right: parent.right" "$SLIDE_PANEL_BLOCK"

t_section "the reset title is the label's own hover"
t_eq "the shared slider row has exactly one hover handler" "1" \
  "$(grep -c 'HoverHandler' "$SLIDER")"
LABEL_HOST_BLOCK="$(awk '/id: labelHost/ { inside = 1 } inside { print } inside && /^  }$/ { exit }' "$SLIDER")"
t_contains "the label host owns the reset hover" "HoverHandler" "$LABEL_HOST_BLOCK"
t_contains "the title hover arms the crossfade" \
  "id: labelHover" "$LABEL_HOST_BLOCK"


t_section "the canvas ground is the picture's own blur"
t_contains "the blurred backdrop exists behind the stage" "id: canvasBackdrop" "$STAGE_SRC"
t_contains "the decode is bounded to a 256px long side" \
  "Math.max(width, height) / 256" "$STAGE_SRC"
t_contains "the blur runs on the small layer" "blurEnabled: true" "$SRC"
t_contains "the small layer is composited up" "scale: ground.shrink" "$STAGE_SRC"
t_contains "the canvas blur is heavier" "blurMax: 96" "$SRC"
t_contains "the canvas blur reaches full strength" "blur: 1.0" "$SRC"
t_contains "the background wash keeps it subordinate" \
  'Ui.tint("background_0", 0.64)' "$STAGE_SRC"
t_contains "the blur keeps its frame through a resize decode" \
  "retainWhileLoading: true" "$STAGE_SRC"
t_contains "the backdrop waits for the matching source" \
  "String(canvasBackdrop.source) !== String(root.currentFile)" "$SRC"
t_contains "the backdrop follows the same reveal as the picture" \
  "opacity: (1 - root.holder.pageShift) * root.holder.photoOpacity" "$STAGE_SRC"

t_section "Home fades the viewer into the welcome"
t_contains "one shift drives the fade" "property real homeShift: 0" "$SRC"
t_contains "the page follows the shift only during a home fade" \
  "readonly property real pageShift: root._homeTransition" "$SRC"
t_contains "the image stage fades with the page" \
  "opacity: 1 - root.holder.pageShift" "$STAGE_SRC"
t_contains "the welcome fades in place" "opacity: root.holder.pageShift" "$WELCOME_SRC"
t_contains "the welcome no longer slides in" "x: 0" "$SRC"
t_not_contains "the stage no longer slides" \
  "transform: Translate { x: -root.pageShift * viewport.width }" "$SRC"
t_not_contains "the welcome no longer travels from the right" \
  "x: (1 - root.pageShift) * parent.width" "$SRC"
t_contains "a loaded picture always means the viewer page" \
  "? root.homeShift : (root.hasFile ? 0 : 1)" "$SRC"
t_contains "a file landing snaps the shift" "root.homeShift = 0" "$SRC"
t_contains "the welcome hides as soon as a file lands" \
  "visible: !root.holder.hasFile || root.holder._homeTransition" "$WELCOME_SRC"
t_contains "the welcome page is centred when it lands" \
  "x: (parent.width - width) / 2" "$WELCOME_SRC"
t_contains "a short window can scroll to the folder shelf" \
  "id: welcomePage" "$WELCOME_SRC"
t_contains "the welcome page only scrolls when it must" \
  "interactive: contentHeight > height" "$WELCOME_SRC"
t_contains "the landing is deferred until the slide ends" \
  "onFinished: root._finishHome()" "$SRC"
t_contains "the delayed end clears the picture" "function _finishHome()" "$SRC"
t_contains "a new file cancels the delayed clear" "root._cancelHome()" "$SRC"


t_section "video mode"
t_contains "video is loaded on demand" 'source: Qt.resolvedUrl("VideoPlayback.qml")' "$VIEWPORT_SRC"
t_contains "photos bypass the video loader" "active: root.holder.isMedia && !root.holder._homeTransition && root.holder.win.visible" "$VIEWPORT_SRC"
t_contains "video selection gates out the photo decoder" 'source: root.holder.isMedia || root.holder.isAnimated || root.holder._tilesMode' "$STAGE_SRC"
VIDEO_SRC="$(cat "$(dirname "$WINDOW")"/{VideoPlayback,MediaPlayerVideoTransport,MediaPlayerVideoSeekBar,MediaPlayerVideoTrimBar,MediaPlayerVideoVolumeSlider}.qml)"
t_contains "a seek click or drag commits immediately on release" \
  "onReleased: mouse => root._commit(root.ratioAt(mouse.x))" "$VIDEO_SRC"
t_contains "the seek fill follows the pointer until the backend catches up" \
  "? root.requestedRatio : root.progress" "$VIDEO_SRC"
t_contains "trim transforms the same seek fill" \
  "readonly property real endRatio: (1 - root.trimReveal) * root.shownRatio" "$VIDEO_SRC"
t_contains "video controls follow the viewer's auto-hide policy" \
  "item.autoHideControls = Qt.binding(() => !root.holder.chromePinned)" "$VIEWPORT_SRC"
t_contains "video blur samples the decoded output" "sourceItem: output" "$VIDEO_SRC"
t_contains "recent videos use the shared video preview loader" \
  "id: recentVideo" "$(<"$RECENT_MEDIA_CARD")"
t_contains "recent video requests follow the welcome card lifetime" \
  "requested: recentCard.previewRequested" "$(<"$RECENT_MEDIA_CARD")"
t_contains "the video dock is hosted above the strip at window level" \
  "item.adjustmentDockHost = root.content" "$VIEWPORT_SRC"
t_contains "the video dock follows the toolbar's live edge" \
  "item.adjustmentTopInset = Qt.binding(() => root.holder.toolbarInset)" "$VIEWPORT_SRC"
t_contains "video mode excludes the status band" "statusbarShown: root.chromeAllowed && root.hasFile && !root.isMedia" "$SRC"
t_contains "video exposes both effect classes" \
  "readonly property bool effectsApplied: root.hasVideo && (root.gradeApplied || root.markupApplied)" "$VIDEO_SRC"
t_contains "video effects keep the Edit icon accented" \
  "accent: videoEditBtn.active || root.playback.item?.effectsApplied === true" "$CHROME_SRC"
t_contains "middle-click on the video Edit control resets both effects" \
  "playback.resetEffects()" "$CHROME_SRC"
t_contains "middle-click on an open video Edit closes its dock" \
  "playback.adjustmentsOpen = false" "$CHROME_SRC"
t_contains "the video reset neutralizes the grade and clears markup" \
  "root.grade = PhotoAdjust.defaults()" "$VIDEO_SRC"
t_contains "trim mode accents the trim control" \
  'colorKey: root.trimOpen ? "accent" : "foreground_0"' "$VIDEO_SRC"
t_contains "a modified video view is one state" \
  "readonly property bool videoViewModified: root.hasVideo" "$VIDEO_SRC"
t_contains "a modified video view accents the rotate control" \
  'colorKey: root.viewModified ? "accent" : "foreground_0"' "$VIDEO_SRC"
t_not_contains "the rotate control keeps its ground for hover" \
  "bright: root.videoViewModified" "$VIDEO_SRC"
t_contains "the time readout toggles on click" \
  "function toggleTimeDisplay()" "$VIDEO_SRC"
t_contains "the time mode is persisted" \
  "timeRemaining: root.showRemaining" "$VIDEO_SRC"
t_contains "the remaining readout is written as a negative remainder" \
  'root.showRemaining ? "-" + root.clock(total - current)' "$VIDEO_SRC"
t_contains "the speed selector has a fixed slot" \
  "implicitWidth: 56" "$VIDEO_SRC"
t_contains "the transport glyph follows pending autoplay" \
  'name: root.transportPlaying ? "pause" : "play"' "$VIDEO_SRC"
t_contains "the seekbar receives buffer progress" \
  "bufferProgress: player.bufferProgress" "$VIDEO_SRC"
t_contains "the seekbar paints the buffered remainder" \
  "root.bufferedRatio > root.shownRatio" "$VIDEO_SRC"
t_contains "Ctrl+R rotates clockwise everywhere" \
  'sequence: "Ctrl+R"' "$SHORTCUTS_SRC"
t_contains "Ctrl+Shift+R rotates counter-clockwise everywhere" \
  'sequence: "Ctrl+Shift+R"' "$SHORTCUTS_SRC"
t_contains "both rotation chords share one router" \
  "root.holder.rotateWithShortcut(1)" "$SHORTCUTS_SRC"
t_contains "the trim save control waits for the picker" \
  "enabled: root.canSaveTrim && !root.trimPickerBusy" "$VIDEO_SRC"
t_contains "the trim reset control waits for the picker" \
  "enabled: root.trimJob === null && !root.trimPickerBusy" "$VIDEO_SRC"
t_contains "the window binds the trim picker state" \
  'item.trimPickerBusy = Qt.binding(() => root.holder.pickBusy' "$VIEWPORT_SRC"

t_summary
