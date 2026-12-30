pragma ComponentBehavior: Bound

import QtQuick

// Global keyboard bindings for the text editor surface. State and commands
// stay owned by `host`; the find bar and settings panel are passed explicitly
// so shortcuts reach only their declared controls.
Item {
  id: root

  required property var host
  required property var findBar
  required property var settingsPanel

  Shortcut {
    sequence: "Ctrl+N"
    enabled: root.host.shortcutsEnabled
    onActivated: root.host.requestNew()
  }
  Shortcut {
    sequence: "Ctrl+T"
    enabled: root.host.shortcutsEnabled
    onActivated: root.host.newTab()
  }
  Shortcut {
    sequence: "Ctrl+O"
    enabled: root.host.shortcutsEnabled
    onActivated: root.host.requestOpen()
  }
  Shortcut {
    sequence: "Ctrl+S"
    enabled: root.host.shortcutsEnabled
    onActivated: root.host.save()
  }
  Shortcut {
    sequence: "Ctrl+Shift+S"
    enabled: root.host.shortcutsEnabled
    onActivated: root.host.saveAs()
  }
  Shortcut {
    sequence: "Ctrl+Z"
    enabled: root.host.shortcutsEnabled
    onActivated: root.host.undo()
  }
  Shortcut {
    sequence: "Ctrl+Shift+Z"
    enabled: root.host.shortcutsEnabled
    onActivated: root.host.redo()
  }
  Shortcut {
    sequence: "Ctrl+Y"
    enabled: root.host.shortcutsEnabled
    onActivated: root.host.redo()
  }
  Shortcut {
    sequence: "Ctrl+F"
    enabled: root.host.shortcutsEnabled && !root.host.vimActive
    onActivated: root.findBar.openFind("find")
  }
  Shortcut {
    sequence: "Ctrl+H"
    enabled: root.host.shortcutsEnabled
    onActivated: root.findBar.openFind("replace")
  }
  Shortcut {
    sequence: "F3"
    enabled: root.host.shortcutsEnabled
    onActivated: root.findBar.findNext()
  }
  Shortcut {
    sequence: "Shift+F3"
    enabled: root.host.shortcutsEnabled
    onActivated: root.findBar.findPrevious()
  }
  Shortcut {
    sequence: "Ctrl+G"
    enabled: root.host.shortcutsEnabled
    onActivated: root.findBar.openFind("goto")
  }
  // Vim owns Ctrl+W as a window-command prefix. The close-tab binding is
  // for the default editor grammar only.
  Shortcut {
    sequence: "Ctrl+W"
    enabled: root.host.shortcutsEnabled && !root.host.vimEnabled
    onActivated: root.host.closeTabAt(root.host.activeTabId)
  }
  // Alt+1..9 jumps to the matching position in the tab strip.
  Shortcut { sequence: "Alt+1"; enabled: root.host.shortcutsEnabled; onActivated: root.host._activateTabNumber(1) }
  Shortcut { sequence: "Alt+2"; enabled: root.host.shortcutsEnabled; onActivated: root.host._activateTabNumber(2) }
  Shortcut { sequence: "Alt+3"; enabled: root.host.shortcutsEnabled; onActivated: root.host._activateTabNumber(3) }
  Shortcut { sequence: "Alt+4"; enabled: root.host.shortcutsEnabled; onActivated: root.host._activateTabNumber(4) }
  Shortcut { sequence: "Alt+5"; enabled: root.host.shortcutsEnabled; onActivated: root.host._activateTabNumber(5) }
  Shortcut { sequence: "Alt+6"; enabled: root.host.shortcutsEnabled; onActivated: root.host._activateTabNumber(6) }
  Shortcut { sequence: "Alt+7"; enabled: root.host.shortcutsEnabled; onActivated: root.host._activateTabNumber(7) }
  Shortcut { sequence: "Alt+8"; enabled: root.host.shortcutsEnabled; onActivated: root.host._activateTabNumber(8) }
  Shortcut { sequence: "Alt+9"; enabled: root.host.shortcutsEnabled; onActivated: root.host._activateTabNumber(9) }
  Shortcut {
    sequence: "Ctrl+Shift+L"
    enabled: root.host.shortcutsEnabled
    onActivated: root.host.toggleLineNumbers()
  }
  Shortcut {
    sequence: "Alt+Z"
    enabled: root.host.shortcutsEnabled
    onActivated: root.host.toggleWordWrap()
  }
  Shortcut {
    sequence: "Ctrl+Shift+B"
    enabled: root.host.shortcutsEnabled
    onActivated: root.host.toggleStatusBar()
  }
  Shortcut {
    sequence: "Ctrl+="
    enabled: root.host.shortcutsEnabled
    onActivated: root.host.zoomBy(1)
  }
  Shortcut {
    sequence: "Ctrl+-"
    enabled: root.host.shortcutsEnabled
    onActivated: root.host.zoomBy(-1)
  }
  Shortcut {
    sequence: "Ctrl+0"
    enabled: root.host.shortcutsEnabled
    onActivated: root.host.resetZoom()
  }
  Shortcut {
    sequence: "Ctrl+,"
    enabled: root.host.shortcutsEnabled
    onActivated: root.host.settingsOpen ? root.host.closeSettings() : root.host.openSettings()
  }
  Shortcut {
    objectName: "textEditorSettingsEscape"
    sequence: "Escape"
    enabled: root.host.settingsOpen
    onActivated: root.settingsPanel.fontMenuOpen
      ? root.settingsPanel.closeFontDropdown() : root.host.closeSettings()
  }
  Shortcut {
    sequence: "F11"
    enabled: root.host.shortcutsEnabled
    onActivated: root.host.toggleFocusMode()
  }
  // The close guard is modal and its buttons deliberately do not take
  // focus; keyboard users still get Escape to cancel and Enter to save.
  Shortcut {
    sequence: "Escape"
    enabled: root.host.closePromptOpen
    onActivated: root.host.cancelPrompt()
  }
  Shortcut {
    sequence: "Return"
    enabled: root.host.closePromptOpen
    onActivated: root.host.confirmSave()
  }
  Shortcut {
    sequence: "Enter"
    enabled: root.host.closePromptOpen
    onActivated: root.host.confirmSave()
  }
}
