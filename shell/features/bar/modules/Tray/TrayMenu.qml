pragma ComponentBehavior: Bound
import QtQuick
import Quickshell
import qs.common
import Vibranium.Common.Ui 1.0

// DBusMenu popup for a tray item. The layer surface, screen claim, outside
// click net, focus scope and placement are the shared ContextMenuSurface; this
// file keeps only the remote menu. Entries come from a QsMenuOpener fed the
// item's DBusMenuHandle; the Quickshell.DBusMenu machinery handles the remote
// protocol (AboutToShow, layout updates, click events). Submenu entries push
// onto a stack with a back row leading home - arbitrary depth, no nested
// popups.
ContextMenuSurface {
  id: root

  property var menuHandle: null
  signal menuClosed()

  // Submenu stack: each level is the DBusMenuItem whose children are
  // showing; empty means the root menu.
  property var stack: []
  readonly property var currentHandle: root.stack.length > 0 ? root.stack[root.stack.length - 1] : root.menuHandle
  readonly property var menuEntries: opener.children ? opener.children.values : []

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

  function openFor(handle, anchor) {
    if (!handle) return
    root.menuHandle = handle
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

  // The current level's DBusMenu entries, plus a leading Back row while inside
  // a submenu. Mapped into the shared menu's record shape here, so the menu
  // itself knows nothing about DBus. `payload` carries the QsMenuEntry
  // untouched - activation still forwards to the application through the
  // entry's own `triggered`.
  readonly property var rows: {
    const out = []
    if (root.stack.length > 0) {
      // The shipped icon set has no left chevron, so the glyph stays in the
      // label rather than becoming an empty 16px icon slot.
      out.push({ label: "‹ Back", payload: { back: true } })
    }
    const entries = root.menuEntries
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
