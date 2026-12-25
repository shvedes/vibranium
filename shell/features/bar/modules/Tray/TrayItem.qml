pragma ComponentBehavior: Bound
import QtQuick
import qs.common
import qs.features.bar.control
import Vibranium.Common.Ui 1.0

// One status notifier icon. Left-click activates (or opens the menu for
// menu-only items), middle-click secondary-activates, right-click opens
// the item's DBusMenu, the wheel scrolls it. Its hint is one declarative
// ToolTipRequest served by the bar's shared surface host; the request retires
// itself when the item or the tray goes away.
MouseArea {
  id: root

  property var item: null
  property var barWindow: null

  // Live bar metrics - the same tokens the shared Icon primitive paints from,
  // read straight off Bar so a tray icon scales with bar height and preset
  // exactly like every normal module's does.
  readonly property int _slot: BarControl.iconSlot
  readonly property int _canvas: BarControl.iconCanvas
  readonly property real _dpr: Window.window ? Window.window.devicePixelRatio : 1

  signal menuRequested(var item, var anchor)

  // The tray suppresses its items' hints while it is collapsing or while one
  // of their menus is the item's context. Passthrough only: the request
  // below binds it to ToolTipRequest.suppressed, so Tray.qml is the sole
  // writer and this item owns no gate of its own.
  property bool tipSuppressed: false

  // 1 = full slot. Hidden items animate from 0 to 1 with the tray slide;
  // pinned items stay at 1 so their slot never collapses.
  property real reveal: 1
  readonly property real _shown: Math.max(0, Math.min(1, root.reveal))

  implicitWidth: Math.round(root._slot * root._shown)
  implicitHeight: root._slot
  clip: true
  hoverEnabled: true
  cursorShape: Qt.ArrowCursor
  acceptedButtons: Qt.LeftButton | Qt.RightButton | Qt.MiddleButton

  function tooltipText() {
    if (!root.item) return ""
    return root.item.tooltipTitle || root.item.title || root.item.id
  }

  onClicked: event => {
    if (event.button === Qt.LeftButton) {
      if (root.item && root.item.onlyMenu) {
        // A menu-only item takes the left click for its menu.
        root.menuRequested(root.item, root)
      } else if (root.item) {
        // The item's own verb (usually raise its window).
        root.item.activate()
      }
    } else if (event.button === Qt.MiddleButton) {
      if (root.item) root.item.secondaryActivate()
    } else if (event.button === Qt.RightButton) {
      if (root.item) root.menuRequested(root.item, root)
    }
    event.accepted = true
  }

  onWheel: event => {
    if (root.item && typeof root.item.scroll === "function")
      root.item.scroll(event.angleDelta.y > 0 ? 1 : -1, false)
    event.accepted = true
  }

  // Use Image (not IconImage) so sourceSize can be set for DPR-crisp
  // rasterization at the live canvas size, exactly like common/ui/Icon.qml
  // (canvas * DPR physical, canvas logical). IconImage has no sourceSize
  // and would stretch the raster.
  Image {
    anchors.verticalCenter: parent.verticalCenter
    // Anchored to the slot's right edge while the slot opens, so the glyph
    // slides out from behind its right neighbor and settles centered.
    x: root.width - root._slot + (root._slot - root._canvas) / 2
    width: root._canvas
    height: root._canvas
    sourceSize: Qt.size(root._canvas * root._dpr, root._canvas * root._dpr)
    // Loaded synchronously: SNI icons are small local images/theme icons,
    // and an async load would pop each icon in a frame late as the tray's
    // clip reveals it during the slide - a visible hitch.
    mipmap: true
    fillMode: Image.PreserveAspectFit
    smooth: true
    asynchronous: false
    cache: true
    // The service's own icon, used as given: theme names arrive as
    // image://icon/..., pixmap data as image://qspixmap/..., and some
    // exporters send a plain file path. The guard covers the window
    // where a recycled delegate has no modelData yet.
    source: root.item ? root.item.icon || "" : ""
  }

  ToolTipRequest {
    host: root.barWindow ? root.barWindow.toolTipHost : null
    anchor: root
    window: root.barWindow
    active: root.containsMouse && root.tooltipText() !== ""
    suppressed: root.tipSuppressed
    text: root.tooltipText()
  }
}
