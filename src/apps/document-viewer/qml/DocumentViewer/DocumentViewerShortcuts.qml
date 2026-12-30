pragma ComponentBehavior: Bound

import QtQuick

// Keyboard shortcuts owned by the Document Viewer window. All actions and
// gating flags stay on the window holder (win); this component only binds
// the key sequences to those actions.
Item {
  id: shortcuts

  property var win: null

  Shortcut {
    sequence: "Ctrl+O"
    enabled: win.shortcutsEnabled
    onActivated: win.requestOpenPicker()
  }
  Shortcut {
    sequence: "Ctrl+S"
    enabled: win.shortcutsEnabled
    onActivated: win.save()
  }
  Shortcut {
    sequence: "Ctrl+Shift+S"
    enabled: win.shortcutsEnabled
    onActivated: win.saveAs()
  }
  Shortcut {
    sequence: "Ctrl+Z"
    enabled: win.shortcutsEnabled
    onActivated: win.undo()
  }
  Shortcut {
    sequence: "Ctrl+Shift+Z"
    enabled: win.shortcutsEnabled
    onActivated: win.redo()
  }
  Shortcut {
    sequence: "Ctrl+Y"
    enabled: win.shortcutsEnabled
    onActivated: win.redo()
  }
  Shortcut {
    sequence: "Ctrl+F"
    enabled: win.shortcutsEnabled
    onActivated: win.openSearch()
  }
  Shortcut {
    sequence: "Ctrl+C"
    enabled: win.shortcutsEnabled && win.hasSelectionText
    onActivated: win.copySelection()
  }
  Shortcut {
    sequence: "F3"
    enabled: win.shortcutsEnabled
    onActivated: win.nextMatch()
  }
  Shortcut {
    sequence: "Ctrl+G"
    enabled: win.shortcutsEnabled
    onActivated: win.nextMatch()
  }
  Shortcut {
    sequence: "Ctrl+="
    enabled: win.shortcutsEnabled
    onActivated: win.zoomIn()
  }
  Shortcut {
    sequence: "Ctrl+-"
    enabled: win.shortcutsEnabled
    onActivated: win.zoomOut()
  }
  Shortcut {
    sequence: "Ctrl+0"
    enabled: win.shortcutsEnabled
    onActivated: win.setFitMode("fitPage")
  }
  Shortcut {
    sequence: "F9"
    enabled: win.shortcutsEnabled
    onActivated: win.toggleSidebar()
  }
  Shortcut { sequence: "Alt+1"; enabled: win.shortcutsEnabled; onActivated: win.focusTabNumber(1) }
  Shortcut { sequence: "Alt+2"; enabled: win.shortcutsEnabled; onActivated: win.focusTabNumber(2) }
  Shortcut { sequence: "Alt+3"; enabled: win.shortcutsEnabled; onActivated: win.focusTabNumber(3) }
  Shortcut { sequence: "Alt+4"; enabled: win.shortcutsEnabled; onActivated: win.focusTabNumber(4) }
  Shortcut { sequence: "Alt+5"; enabled: win.shortcutsEnabled; onActivated: win.focusTabNumber(5) }
  Shortcut { sequence: "Alt+6"; enabled: win.shortcutsEnabled; onActivated: win.focusTabNumber(6) }
  Shortcut { sequence: "Alt+7"; enabled: win.shortcutsEnabled; onActivated: win.focusTabNumber(7) }
  Shortcut { sequence: "Alt+8"; enabled: win.shortcutsEnabled; onActivated: win.focusTabNumber(8) }
  Shortcut { sequence: "Alt+9"; enabled: win.shortcutsEnabled; onActivated: win.focusTabNumber(9) }
  Shortcut { sequence: "Alt+0"; enabled: win.shortcutsEnabled; onActivated: win.focusTabNumber(10) }
  Shortcut {
    sequence: "Ctrl+,"
    enabled: win.window?.visible === true
      && !win.externalPickerOpen && !win.menuOpen && !win.contextMenuOpen
      && !win.tabMenuOpen && !win.sidebarMenuOpen
      && (win.activeDialog === "" || win.settingsOpen)
    onActivated: {
      if (win.settingsOpen) win.closeSettings()
      else if (win.activeDialog === "") win.openSettings()
    }
  }
  Shortcut {
    sequence: "Ctrl+W"
    enabled: win.shortcutsEnabled && win.hasDoc
    onActivated: win._closeTab(Number(vbDocumentViewer.activeTabId) || 0)
  }
  Shortcut {
    sequence: "Ctrl+D"
    enabled: win.shortcutsEnabled && win.hasDoc
    onActivated: win.setTwoPageView(!win.twoPageView)
  }
  Shortcut {
    sequence: "Ctrl+I"
    enabled: win.window?.visible === true && win.hasDoc
      && !win.externalPickerOpen && !win.settingsOpen && !win.menuOpen
      && !win.contextMenuOpen && !win.tabMenuOpen && !win.sidebarMenuOpen
      && (win.activeDialog === "" || win.activeDialog === "properties")
    onActivated: {
      if (win.activeDialog === "properties") win.cancelDialog()
      else if (win.activeDialog === "") win.openPropertiesDialog()
    }
  }
  Shortcut {
    sequences: ["Ctrl+?", "Ctrl+Shift+/", "Ctrl+/"]
    enabled: win.window?.visible === true && !win.externalPickerOpen
      && !win.settingsOpen && !win.menuOpen && !win.contextMenuOpen
      && !win.tabMenuOpen && !win.sidebarMenuOpen
      && (win.activeDialog === "" || win.activeDialog === "shortcuts")
    onActivated: {
      if (win.activeDialog === "shortcuts") win.cancelDialog()
      else if (win.activeDialog === "") win.activeDialog = "shortcuts"
    }
  }
  }
