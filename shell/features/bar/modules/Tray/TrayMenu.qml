pragma ComponentBehavior: Bound
import QtQuick
import Quickshell
import qs.common
import Vibranium.Common.Ui 1.0

// Tray item menu: a shell Pin row on top of the item's DBusMenu (if any). The
// layer surface, screen claim, outside click net, focus scope and placement
// are the shared ContextMenuSurface; this file keeps only the rows. Remote
// entries come from a QsMenuOpener fed the item's DBusMenuHandle; the
// Quickshell.DBusMenu machinery handles the remote protocol (AboutToShow,
// layout updates, click events). Submenu entries push onto a stack with a
// back row leading home - arbitrary depth, no nested popups.
ContextMenuSurface {
  id: root

  property var menuHandle: null
  property var targetItem: null
  // Mirrors the target item's persisted pin state (bound by Tray.qml).
  property bool pinned: false
  signal pinRequested()
  signal menuClosed()

  // Submenu stack: each level is the DBusMenuItem whose children are
  // showing; empty means the root menu.
  property var stack: []
  readonly property var currentHandle: root.stack.length > 0 ? root.stack[root.stack.length - 1] : root.menuHandle
  readonly property var menuEntries: root.currentHandle && opener.children ? opener.children.values : []

  QsMenuOpener {
    id: opener

    menu: root.currentHandle
  }

  function refreshCurrent() {
    // Some applications don't push layout updates on their own; nudge the
    // remote menu to refresh before (re)showing a level.
    const h = root.currentHandle
    if (h && typeof h.updateLayout === "function") h.updateLayout()
  }

  function openFor(item, anchor) {
    if (!item) return
    root.targetItem = item
    root.menuHandle = item.hasMenu ? item.menu : null
    root.anchorItem = anchor
    root.stack = []
    root.contentY = 0
    root.open = true
    root.refreshCurrent()
  }

  onClosed: {
    root.stack = []
    root.menuClosed()
  }

  function pushSubmenu(entry) {
    root.stack = root.stack.concat([entry])
    root.contentY = 0
    Qt.callLater(root.refreshCurrent)
  }

  function popSubmenu() {
    if (root.stack.length === 0) return
    root.stack = root.stack.slice(0, -1)
  }

  // The root level leads with the shell Pin checkbox, then a separator before
  // the application's DBusMenu entries when there are any. Submenus show only
  // a Back row and that submenu's entries. Mapped into the shared menu's
  // record shape here, so the menu itself knows nothing about DBus. `payload`
  // carries the QsMenuEntry untouched - activation still forwards to the
  // application through the entry's own `triggered`.
  readonly property var rows: {
    const out = []
    const entries = root.menuEntries
    if (root.stack.length > 0) {
      // The shipped icon set has no left chevron, so the glyph stays in the
      // label rather than becoming an empty 16px icon slot.
      out.push({ label: "‹ Back", payload: { back: true } })
    } else {
      // Universal row: present for every item even without a DBusMenu.
      out.push({
        label: "Pin",
        indicator: "check",
        checked: root.pinned,
        payload: { pin: true }
      })
      if (entries.length > 0) out.push({ separator: true })
    }
    for (let i = 0; i < entries.length; i++) {
      const e = entries[i]
      if (!e) continue
      out.push({
        label: String(e.text ?? ""),
        iconSource: String(e.icon ?? ""),
        enabled: e.enabled !== false,
        separator: e.isSeparator === true,
        indicator: e.buttonType === QsMenuButtonType.CheckBox ? "check"
          : (e.buttonType === QsMenuButtonType.RadioButton ? "radio" : ""),
        checked: e.checkState === Qt.Checked,
        partial: e.checkState === Qt.PartiallyChecked,
        hasChildren: e.hasChildren === true,
        payload: { entry: e }
      })
    }
    return out
  }

  claimId: "trayMenu"
  entries: root.rows
  autoClose: false
  canGoBack: root.stack.length > 0

  onBackRequested: root.popSubmenu()

  onActivated: entry => {
    const payload = entry.payload ?? ({})
    if (payload.pin === true) {
      // Close before the state write swaps the row list under this handler.
      root.close()
      root.pinRequested()
      return
    }
    if (payload.back === true) {
      root.popSubmenu()
      return
    }
    const target = payload.entry
    if (!target) return
    if (target.hasChildren === true) {
      root.pushSubmenu(target)
      return
    }
    // Emitting the `triggered` signal is how a QsMenuEntry is activated;
    // for a DBusMenuItem the C++ side forwards it to the app as the
    // "clicked" event. Without this, selecting an entry only closed the
    // menu and did nothing.
    if (typeof target.triggered === "function") target.triggered()
    root.close()
  }
}
