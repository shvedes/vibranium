pragma ComponentBehavior: Bound
import QtQuick
// qmllint disable import
import Quickshell.Hyprland
// qmllint enable import
import Quickshell.Wayland
import qs.common
import "AnchorMap.js" as AnchorMap
import Vibranium.Common.Ui 1.0

// A context menu that needs a surface of its own: the tray's DBusMenu and the
// desktop's right-click menu. The bar's 30px strip cannot hold the tray card,
// and the wallpaper lives on the Background layer where its card would paint
// behind every window. Both need the same full-screen transparent overlay, so
// that overlay, the screen claim, the outside-click net, the Escape scope and
// the parking against the screen are owned here, once.
//
// Consumers declare entries and handle `activated`; they do not create a
// LayerSurface, grab focus, clamp against a mapping surface or release a claim.
// Point menus call `openAt(x, y)`; anchored menus set `anchorWindow` and
// `anchorItem` and call `open = true` (the tray), letting the placement engine
// put the card under or above the bar.
//
// ACTIVATION follows the ContextMenu/Dropdown contract: `activated(entry)`
// is emitted while the surface is still open, and the host's own close is
// generation-guarded the same way - a handler that closes the surface or
// synchronously re-opens/re-anchors it (close then open, `openAt`, or a new
// anchorItem/anchorWindow) is not killed by the trailing close; doing
// nothing closes as before when `autoClose` is set.
LayerSurface {
  id: root

  property bool open: false
  // Claim id names the role in SurfaceClaim, not this object.
  property string claimId: "contextMenu"

  // An anchored menu names the item and the window it lives in. The host maps
  // the anchor's untransformed box onto the screen and lets the menu hang off
  // the bar edge. A point menu leaves both null and uses `point`.
  property var anchorWindow: null
  property Item anchorItem: null
  property string barPosition: "top"
  property point point: Qt.point(0, 0)

  property var entries: []
  property int maxHeight: 480
  property bool autoClose: true
  // Escape backs out of one menu level before closing.
  property bool canGoBack: false

  signal activated(var entry)
  signal backRequested()
  signal closed()

  property alias contentY: menu.contentY

  // The screen can be bound by the consumer (the wallpaper already has one) or
  // inherited from the bar window that owns the anchor (the tray).
  function anchorScreen(): var {
    try {
      const w = root.anchorWindow
      return w ? w.screen : null
    } catch (e) { return null }
  }
  screen: root.anchorScreen()

  function grabWindows(): var {
    try {
      const w = root.anchorWindow
      return w ? [root, w] : [root]
    } catch (e) { return [root] }
  }

  // The screen's size, not this surface's: a mapping LayerSurface starts at a
  // 100x100 placeholder, and clamping against that put the card in the corner.
  readonly property real _screenW: {
    try {
      const s = root.screen
      // qmllint disable missing-property
      return s ? s.width : root.width
      // qmllint enable missing-property
    } catch (e) { return root.width }
  }
  readonly property real _screenH: {
    try {
      const s = root.screen
      // qmllint disable missing-property
      return s ? s.height : root.height
      // qmllint enable missing-property
    } catch (e) { return root.height }
  }

  // The anchor's parent origin plus its own x/y, so the anchor's press scale is
  // not a move. The bar's strip is the top or bottom edge of the screen.
  // AnchorMap.mappedRect reads every ancestor's geometry (ToolTip._watchPosition's
  // dependency set) before mapping, which subscribes this binding to ancestor
  // moves: a bar layout shift or scroll re-parks an open menu even when the
  // anchor's own x/y are unchanged.
  readonly property var anchorRect: {
    if (root.anchorItem === null || root.anchorWindow === null)
      return ({ x: root.point.x, y: root.point.y, width: 1, height: 1 })
    try {
      const mapped = AnchorMap.mappedRect(root.anchorItem, root.anchorWindow.contentItem)
      if (mapped === null)
        return ({ x: 0, y: 0, width: 0, height: 0 })
      return ({
        x: mapped.x,
        y: root.barPosition === "bottom" ? root._screenH - root.anchorWindow.height : 0,
        width: mapped.width,
        height: root.anchorWindow.height
      })
    } catch (e) {
      return ({ x: 0, y: 0, width: 0, height: 0 })
    }
  }

  visible: root.open || menu.visible
  surface: "vibranium:popup"
  WlrLayershell.keyboardFocus: root.open
    ? WlrKeyboardFocus.OnDemand : WlrKeyboardFocus.None

  // One visit at a time: a menu summoned while this one is open replaces it.
  property var _claim: null
  function _takeClaim() {
    if (root._claim !== null) return
    root._claim = SurfaceClaim.claim(root.claimId, root.close, root)
  }
  function _releaseClaim() {
    if (root._claim === null) return
    SurfaceClaim.release(root._claim)
    root._claim = null
  }

  function close() {
    if (!root.open) return
    root.open = false
  }

  // The generation guard for the activation close below, mirroring the
  // menu's own: bumped on every transition to open and on an explicit
  // openAt while open; the anchor snapshot catches a re-anchor done by
  // property assignment (the tray's openFor) with no transition at all.
  property int _openGeneration: 0

  function _presentationSnapshot() {
    return ({
      anchorItem: root.anchorItem,
      anchorWindow: root.anchorWindow,
      x: root.point.x,
      y: root.point.y
    })
  }

  function _samePresentation(generation, snapshot) {
    return root.open && generation === root._openGeneration
      && root.anchorItem === snapshot.anchorItem
      && root.anchorWindow === snapshot.anchorWindow
      && root.point.x === snapshot.x && root.point.y === snapshot.y
  }

  function openAt(x, y) {
    const wasOpen = root.open
    root.point = Qt.point(x, y)
    root.anchorItem = null
    // A point-open must not keep feeding anchorScreen/grabWindows from
    // the window a previous anchored open named.
    root.anchorWindow = null
    root.open = true
    if (wasOpen) root._openGeneration++
  }

  onOpenChanged: {
    if (root.open) {
      root._openGeneration++
      root._takeClaim()
      Qt.callLater(function() {
        if (root.open) keyScope.forceActiveFocus()
      })
    } else {
      root._releaseClaim()
      root.closed()
    }
  }
  Component.onDestruction: {
    root._releaseClaim()
    SurfaceClaim.releaseOwner(root)
  }

  // Outside-click dismissal: input is routed to the menu and its bar window
  // while open; a click anywhere else clears the grab and closes.
  // qmllint disable import
  HyprlandFocusGrab {
    active: root.open
    windows: root.grabWindows()
    onCleared: root.close()
  }
  // qmllint enable import

  DismissNet {
    gate: root.open
    onDismissed: root.close()
  }

  ContextMenu {
    id: menu

    open: root.open
    entries: root.entries
    maxHeight: root.maxHeight
    // The card never closes itself: the host owns the one open flag, so an
    // activation cannot break the card's binding to it. The host applies
    // `autoClose` after the consumer has seen the activation, guarded by
    // the presentation snapshot so a handler that re-opened or re-anchored
    // this surface synchronously is not closed by the trailing close.
    autoClose: false
    placement: root.anchorItem !== null && root.anchorWindow !== null
      ? "anchor" : "point"
    point: root.point
    anchorRect: root.anchorRect
    boundWidth: root._screenW
    boundHeight: root._screenH
    preferred: root.barPosition === "bottom" ? "top" : "bottom"
    edge: Ui.s
    onActivated: entry => {
      const generation = root._openGeneration
      const snapshot = root._presentationSnapshot()
      root.activated(entry)
      if (root.autoClose && root._samePresentation(generation, snapshot))
        root.close()
    }
  }

  FocusScope {
    id: keyScope

    anchors.fill: parent
    focus: root.open

    Keys.onEscapePressed: event => {
      if (root.canGoBack) root.backRequested()
      else root.close()
      event.accepted = true
    }
  }
}
