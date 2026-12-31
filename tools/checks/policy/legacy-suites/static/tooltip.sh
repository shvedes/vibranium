#!/bin/bash
# Suite: the shared tooltip library's source contract.
#
# The placement arithmetic is covered exhaustively by
# suites/js/tooltip-placement.test.mjs. What cannot be driven offscreen is the
# QML half: reparenting off the anchor, the opacity-only fade, the motion gate,
# the delayed reveal and the content snapshot that outlives a close. This suite
# reads those contracts out of the real sources so a rewrite that drops one is a
# failure rather than a visual surprise.

source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"

t_init "tooltip" "one library owns placement, fade, delay, lifecycle and the surface backend"

TIPTIP="$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/ToolTip.qml"
TIPTIP_SRC="$(<"$TIPTIP")"
TIPJS="$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/ToolTip.js"
TIPJS_SRC="$(<"$TIPJS")"
TIPREQ="$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/ToolTipRequest.qml"
TIPREQ_SRC="$(<"$TIPREQ")"
QLDIR="$(<"$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/qmldir")"
UI="$(<"$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/Ui.qml")"

t_section "the library is a self-contained, registered feature"

t_contains "the type is exported from Vibranium.Common.Ui" "ToolTip 1.0 ToolTip.qml" "$QLDIR"
t_contains "the request is exported too" "ToolTipRequest 1.0 ToolTipRequest.qml" "$QLDIR"
t_contains "the placement engine is a pure library" ".pragma library" "$TIPJS_SRC"
t_contains "the placement engine is exported for module consumers" \
  "ToolTipPlace 1.0 ToolTip.js" "$QLDIR"

t_section "rendering is detached from the anchor"
t_contains "the bubble owns a stable layer" "property bool autoPlace: true" "$TIPTIP_SRC"
t_contains "the window content is the default surface" \
  "readonly property Item _windowContent" "$TIPTIP_SRC"
t_contains "and the bubble reparents onto it" "root.parent = surface" "$TIPTIP_SRC"
t_contains "placement reads the anchor's parent origin" \
  "root._pointInBounds(item.parent, item.x, item.y)" "$TIPTIP_SRC"
t_not_contains "the anchor's own scale is not part of its position" \
  "item.scale" "$TIPTIP_SRC"
t_not_contains "the bubble never scales with an anchor" "scale:" "$TIPTIP_SRC"
t_not_contains "and never rotates with one" "rotation:" "$TIPTIP_SRC"

t_section "visibility is one opacity fade, gated by the motion policy"
t_contains "the only Behavior is on opacity" "Behavior on opacity" "$TIPTIP_SRC"
t_contains "gated by the global switch" "enabled: MotionPolicy.enabled" "$TIPTIP_SRC"
t_contains "the fade follows the shared fast token" \
  "NumberAnimation { duration: Ui.fastMs" "$TIPTIP_SRC"
t_contains "the item mounts until the fade ends" "visible: opacity > 0" "$TIPTIP_SRC"
t_contains "the target is the request plus placement" \
  "opacity: root._shown && root.hasContent && root.placed" "$TIPTIP_SRC"
t_not_contains "position is never animated" "Behavior on x" "$TIPTIP_SRC"
t_not_contains "nor is the other axis" "Behavior on y" "$TIPTIP_SRC"
t_not_contains "and there is no transform animation" "Behavior on scale" "$TIPTIP_SRC"

t_section "content outlives the closing edge"
t_contains "the label is snapshotted" "property string _label" "$TIPTIP_SRC"
t_contains "the rows are snapshotted" "property var _lines" "$TIPTIP_SRC"
t_contains "the request is captured on reveal" "root._capture()" "$TIPTIP_SRC"
t_contains "the snapshot retires only at zero opacity" \
  "if (opacity > 0) return" "$TIPTIP_SRC"
t_contains "the last anchor is retained through the fade" \
  "property Item _placedOn: null" "$TIPTIP_SRC"
t_contains "and read back when the live anchor is gone" \
  "readonly property Item _placeItem" "$TIPTIP_SRC"

t_section "the reveal delay belongs to the library"
t_contains "one reveal timer" "id: revealTimer" "$TIPTIP_SRC"
t_contains "on the shared delay" "interval: root.delay" "$TIPTIP_SRC"
t_contains "the delay is a token" "property int delay: Ui.toolTipDelay" "$TIPTIP_SRC"
t_contains "a pending reveal is not restarted by content" \
  "if (revealTimer.running) return" "$TIPTIP_SRC"
t_contains "an empty request never opens" "if (!root.open || root.suppressed) return" "$TIPTIP_SRC"

t_section "placement is the shared environment-aware engine"
t_contains "the engine decides the side and the corner" "Place.place({" "$TIPTIP_SRC"
t_contains "the preference travels with the request" "preferred: root.side" "$TIPTIP_SRC"
t_contains "the bounds are live" "bounds: { width: b.width, height: b.height }" "$TIPTIP_SRC"
t_contains "the border inset is part of the fit" "edge: root.edge" "$TIPTIP_SRC"
t_contains "the anchor box is the untransformed one" "width: item.width" "$TIPTIP_SRC"
t_contains "the available width caps the content" "readonly property real _availableW" "$TIPTIP_SRC"
t_contains "a consumer can narrow the cap" "property int maxWidth: Ui.toolTipMaxWidth" "$TIPTIP_SRC"
t_contains "the engine exists" "function place(spec)" "$TIPJS_SRC"
t_contains "it tries the request first" "var order = candidates(preferred)" "$TIPJS_SRC"
t_contains "then the opposite side" "var list = [first, opposite(first)]" "$TIPJS_SRC"
t_contains "and clamps the cross axis" "clamp(point.x, edge, maxX)" "$TIPJS_SRC"
t_contains "the vertical axis is clamped too" "clamp(point.y, edge, maxY)" "$TIPJS_SRC"
t_contains "the whole bubble must fit on its axis" \
  "y >= edge && y + height <= bounds.height - edge" "$TIPJS_SRC"

t_section "the surface backend shares the same request and content"
t_contains "a request pushes a snapshot" "host._serve(root," "$TIPREQ_SRC"
t_contains "and retires itself on destruction" \
  "Component.onDestruction: root._drop()" "$TIPREQ_SRC"
t_contains "the anchor's window travels with it" "window: root.window" "$TIPREQ_SRC"
t_contains "every content change repushes" "onLinesChanged: if (root.active) root._push()" "$TIPREQ_SRC"

t_section "every consumer goes through the library"
ICON="$(<"$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/IconButton.qml")"
BAR="$(<"$SHELL_DIR/features/bar/ToolTipHost.qml")"
MODULE="$(<"$SHELL_DIR/features/bar/BarModule.qml")"
TRAY="$(<"$SHELL_DIR/features/bar/modules/Tray/TrayItem.qml")"
VOLUME="$(<"$SHELL_DIR/features/bar/modules/Volume/Volume.qml")"
AUDIO="$(<"$VIBRANIUM_DIR/src/apps/audio-settings/qml/AudioSettings/AudioSettingsWindow.qml")"
CANVAS="$(<"$VIBRANIUM_DIR/src/apps/canvas/qml/Canvas/CanvasToolbar.qml")"
CANVAS_PANEL="$(<"$VIBRANIUM_DIR/src/apps/canvas/qml/Canvas/CanvasStylePanel.qml")"
MEDIA="$(<"$VIBRANIUM_DIR/src/apps/media-player/qml/MediaPlayer/MediaPlayerWindow.qml")$(<"$VIBRANIUM_DIR/src/apps/media-player/qml/MediaPlayer/MediaPlayerChrome.qml")"
EDIT="$(<"$VIBRANIUM_DIR/src/apps/media-player/qml/MediaPlayer/MediaPlayerEditPanel.qml")"
VIDEO="$(<"$VIBRANIUM_DIR/src/apps/media-player/qml/MediaPlayer/MediaPlayerVideoTransport.qml")"

t_contains "IconButton uses the shared tooltip" "ToolTip {" "$ICON"
t_not_contains "and owns no bubble" "tipBubble" "$ICON"
t_not_contains "nor a private delay timer" "tipTimer" "$ICON"
t_contains "the bar host renders the shared bubble" "autoPlace: false" "$BAR"
t_contains "and places it with the shared engine" "ToolTipPlace.place({" "$BAR"
t_contains "bar modules request declaratively" "ToolTipRequest {" "$MODULE"
t_contains "the tray requests declaratively" "ToolTipRequest {" "$TRAY"
t_contains "the volume pills request declaratively" "ToolTipRequest {" "$VOLUME"
t_contains "the mixer uses the shared tooltip" "ToolTip {" "$AUDIO"
t_not_contains "and owns no tip box" "tipBox" "$AUDIO"
t_contains "the canvas rail uses the shared tooltip" "ToolTip {" "$CANVAS"
t_contains "the canvas inspector uses it too" "ToolTip {" "$CANVAS_PANEL"
t_contains "the viewer toolbar uses it" "ToolTip {" "$MEDIA"
t_contains "the edit dock uses it" "ToolTip {" "$EDIT"
t_contains "the transport read-out uses it" "ToolTip {" "$VIDEO"
t_empty "no ToolTipBind reference survives" \
  "$(grep -rl 'ToolTipBind' "$SHELL_DIR" 2>/dev/null || true)"
t_empty "no hand-rolled tip bubble survives" \
  "$(grep -rl 'tipBubble\|tipBox\|_tipAnchor' "$SHELL_DIR" 2>/dev/null || true)"

t_section "the shell has one set of tooltip tokens"
t_contains "the delay is shared" "readonly property int toolTipDelay" "$UI"
t_contains "so is the gap" "readonly property int toolTipGap" "$UI"
t_contains "the border inset" "readonly property int toolTipEdge" "$UI"
t_contains "and the content cap" "readonly property int toolTipMaxWidth" "$UI"

t_summary
