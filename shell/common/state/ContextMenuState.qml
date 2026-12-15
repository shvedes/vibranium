pragma Singleton

import QtQuick
import Quickshell

Singleton {
  id: root

  // How many qs.common ContextMenus are currently open, shell-wide.
  // The ContextMenu type is the sole publisher (open/close/destroy);
  // shared hover surfaces (IconButton, music TrackRow/MediaCard)
  // read `anyOpen` to stay inert while a menu is up somewhere else:
  // a disabled ancestor does not stop HoverHandlers, and an open
  // menu's own rows must keep hovering, so the gate lives in the
  // hover sources, keyed on this one fact.
  property int openCount: 0
  readonly property bool anyOpen: root.openCount > 0

  // Modal dialogs (credits, delete-confirm) publish here the same
  // way: hover surfaces behind them gate on `hoverBlocked` (menus
  // or dialogs), while IconButton keeps the menu-only gate above
  // so buttons inside a dialog still hover.
  property int dialogCount: 0
  readonly property bool hoverBlocked: root.openCount + root.dialogCount > 0
}
