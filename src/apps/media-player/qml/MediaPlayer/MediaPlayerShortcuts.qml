pragma ComponentBehavior: Bound

import QtQuick
import "lib/AnnotationCatalog.js" as AnnotationCatalog

// Keyboard shortcuts for the Media Player window. The window owns every verb
// and every guard property; this item only routes keys and shortcuts to those
// actions. It carries no MouseArea, so it never takes a pointer event and
// never competes with the viewport's drag; `focus: true` makes it the item
// the window hands the keyboard to, which is what the window's
// `onActiveChanged` claims.
//
// Window shortcuts, not focus-dependent Keys: panel sliders and the text
// field own focus while they are used, and saving or undoing must not go dead
// in that time. Undo and redo stay off while text is being edited so the
// field keeps its own Ctrl+Z. The holder supplies the live loader/surface
// items so the guards stay bound to the same state the actions read.
Item {
  id: root

  required property var holder
  required property var playback
  required property var annotations
  required property var editPanel

  anchors.fill: parent
  focus: true

  Shortcut {
    sequence: "Ctrl+E"
    enabled: root.holder.imageLoaded && !root.holder.exportBusy && root.holder.dialogMode === ""
    onActivated: root.holder.toggleEdit()
  }
  // The video's adjustment dock is the video-mode twin of Ctrl+E: one
  // sequence, and the mode decides which dock it owns.
  Shortcut {
    sequence: "Ctrl+E"
    enabled: root.holder.mediaShortcuts && root.playback.item?.canAdjust === true
    onActivated: root.holder.toggleVideoAdjustments()
  }
  Shortcut {
    sequence: "Ctrl+V"
    enabled: !root.holder.exportBusy && root.holder.dialogMode === "" && root.annotations?.textActive !== true
      && !root.holder.videoMarkupTextActive && !root.holder.editMode && !root.holder.hasEdits()
    onActivated: root.holder.requestPaste()
  }
  Shortcut {
    sequence: "Ctrl+C"
    // A focused annotation field owns the letter for its own selection;
    // the picture copy resumes when that field is not composing.
    enabled: root.holder.hasEdits() && !root.holder.cropActive && !root.holder.exportBusy
      && root.annotations?.textActive !== true && !root.holder.videoMarkupTextActive && root.holder.dialogMode === ""
      && !(root.holder.editMode && root.editPanel.pickerOpen && root.editPanel.codeFocused)
    onActivated: root.holder.copyEdited()
  }
  Shortcut {
    sequence: "Ctrl+S"
    enabled: root.holder.hasEdits() && !root.holder.cropActive && !root.holder.exportBusy
      && root.holder.dialogMode === ""
    onActivated: root.holder.saveEdited()
  }
  Shortcut {
    sequence: "Ctrl+Shift+S"
    enabled: root.holder.hasEdits() && !root.holder.cropActive && !root.holder.exportBusy
      && root.holder.dialogMode === ""
    onActivated: root.holder.openSaveDialog()
  }
  Shortcut {
    sequence: "Ctrl+Z"
    enabled: root.holder.editHistoryShortcuts
    onActivated: root.holder.undoEdit()
  }
  Shortcut {
    sequence: "Ctrl+Shift+Z"
    enabled: root.holder.editHistoryShortcuts
    onActivated: root.holder.redoEdit()
  }
  Shortcut {
    sequence: "Ctrl+Y"
    enabled: root.holder.editHistoryShortcuts
    onActivated: root.holder.redoEdit()
  }
  Shortcut {
    sequence: "Escape"
    enabled: root.holder.dialogMode !== ""
    autoRepeat: false
    onActivated: root.holder._cancelDialog()
  }
  Shortcut {
    sequence: "Escape"
    enabled: root.holder.cropActive && root.holder.dialogMode === ""
    onActivated: root.holder.cancelCrop()
  }
  // Chrome and info are window shortcuts for the same reason as the edit
  // verbs: they must not go dead because a slider or a field holds focus.
  // Ctrl+H is the mnemonic twin of the toolbar's existing auto-hide eye
  // (the bars slide away once the pointer leaves); Tab is the hard hide.
  Shortcut {
    sequence: "Ctrl+H"
    enabled: root.holder.dialogMode === "" && !root.holder.videoMarkupTextActive
    onActivated: root.holder.autoHideChrome = !root.holder.autoHideChrome
  }
  // Info rides the same layer as the chrome toggle: a focused slider must
  // not swallow the letter, and the rail closes from the keyboard the way
  // the toolbar button opens it. I is free here; no annotation tool
  // claims it.
  Shortcut {
    sequence: "I"
    enabled: root.holder.hasFile && root.holder.dialogMode === "" && !root.holder.cropActive
      && root.annotations?.textActive !== true && !root.holder.videoMarkupTextActive
      && !(root.holder.editMode && root.editPanel.pickerOpen && root.editPanel.codeFocused)
    onActivated: root.holder.toggleInfo()
  }
  // Fullscreen is a window verb like the chrome toggles: after a click on
  // the toolbar (or on a video control) focus is parked on a button and a
  // key handler no longer sees the letter. A text surface keeps its own
  // keys, so the shortcut steps out while one is composing.
  Shortcut {
    sequences: ["F", "F11"]
    enabled: root.holder.dialogMode === "" && root.annotations?.textActive !== true && !root.holder.videoMarkupTextActive
      && !(root.holder.editMode && root.editPanel.pickerOpen && root.editPanel.codeFocused)
    onActivated: root.holder.toggleFullscreen()
  }
  // R is a window verb, not a key-handler one: after the picker settles,
  // focus can still be parked on a panel control, and a focus-dependent R
  // goes dead while the toolbar button keeps working. The picker's code
  // field keeps the letter only while its card is open and the field is
  // focused; save dialogs and annotation captions keep it as before.
  Shortcut {
    sequence: "R"
    enabled: root.holder.hasFile && root.holder.dialogMode === "" && !root.holder.cropActive
      && root.annotations?.textActive !== true && !root.holder.videoMarkupTextActive
      && !(root.holder.editMode && root.editPanel.pickerOpen && root.editPanel.codeFocused)
    onActivated: root.holder.resetViewFit()
  }
  // Rotation is the one image/video command with a shared chord. The
  // handlers above own the mode-specific transform; these shortcuts only
  // route the key and preserve the controls' disabled states.
  Shortcut {
    sequence: "Ctrl+R"
    enabled: root.holder.rotationShortcutAvailable
    autoRepeat: false
    onActivated: root.holder.rotateWithShortcut(1)
  }
  Shortcut {
    sequence: "Ctrl+Shift+R"
    enabled: root.holder.rotationShortcutAvailable
    autoRepeat: false
    onActivated: root.holder.rotateWithShortcut(-1)
  }
  // Home is the same kind of window verb: the startup page is a destination
  // whether focus sits on the picture, a toolbar button or a panel slider.
  // A caption or the picker's code field keeps Home for its own cursor.
  Shortcut {
    sequence: "Home"
    enabled: root.holder.hasFile && root.holder.dialogMode === "" && !root.holder.annotateSession
      && !root.holder.cropActive && root.annotations?.textActive !== true && !root.holder.videoMarkupTextActive
      && !(root.holder.editMode && root.editPanel.pickerOpen && root.editPanel.codeFocused)
    onActivated: root.holder.requestHome()
  }

  Shortcut {
    sequence: "Left"
    enabled: root.holder.mediaShortcuts
    onActivated: root.playback.item?.seekBy(-5000)
  }
  Shortcut {
    sequence: "Right"
    enabled: root.holder.mediaShortcuts
    onActivated: root.playback.item?.seekBy(5000)
  }
  Shortcut {
    sequence: ","
    enabled: root.holder.mediaShortcuts && root.playback.item?.hasVideo === true
      && root.playback.item?.playing === false
    onActivated: root.playback.item?.stepFrame(-1)
  }
  Shortcut {
    sequence: "."
    enabled: root.holder.mediaShortcuts && root.playback.item?.hasVideo === true
      && root.playback.item?.playing === false
    onActivated: root.playback.item?.stepFrame(1)
  }
  // Space is the player's transport, not the focused control's activator.
  // The transport buttons opt out of click focus, and this shortcut keeps
  // the key working even after a click lands on a control that still has
  // the window's focus through some other path.
  Shortcut {
    sequence: "Space"
    enabled: root.holder.mediaShortcuts
    autoRepeat: false
    onActivated: root.playback.item?.togglePlayback()
  }
  // Q quits from the image and video viewer through the window's close
  // guard: clean files leave at once, unsaved edits take the save prompt.
  // Dialogs and text entry keep the letter.
  Shortcut {
    sequence: "Q"
    enabled: root.holder.hasFile && root.holder.dialogMode === "" && !root.holder._homeTransition
      && root.annotations?.textActive !== true && !root.holder.videoMarkupTextActive
      && !(root.holder.editMode && root.editPanel.pickerOpen && root.editPanel.codeFocused)
    onActivated: root.holder.requestClose()
  }

  Shortcut {
    sequence: "Ctrl+Left"
    enabled: root.holder.mediaShortcuts
    onActivated: root.holder.prevImage()
  }
  Shortcut {
    sequence: "Ctrl+Right"
    enabled: root.holder.mediaShortcuts
    onActivated: root.holder.nextImage()
  }
  Shortcut {
    sequence: "Up"
    enabled: root.holder.mediaShortcuts
    onActivated: root.playback.item?.stepVolume(1)
  }
  Shortcut {
    sequence: "Down"
    enabled: root.holder.mediaShortcuts
    onActivated: root.playback.item?.stepVolume(-1)
  }

  Keys.onPressed: function(event) {
    if (root.holder.dialogMode !== "" || root.holder.videoMarkupTextActive) return
    // Alt+arrows turn. Claimed here rather than as a window Shortcut so
    // a focused annotation text field keeps its own Alt+Left/Right
    // cursor movement instead of spinning the picture.
    if ((event.modifiers & Qt.AltModifier)
        && (event.key === Qt.Key_Left || event.key === Qt.Key_Right)) {
      event.accepted = true
      if (root.holder.imageLoaded && !root.holder.exportBusy)
        root.holder.rotateEdit(event.key === Qt.Key_Left ? -1 : 1)
      return
    }
    // A modified letter belongs to a window verb, not to a tool key:
    // Ctrl+H is the chrome toggle and must not select the hand on its
    // way through. Modified keys are left to the Shortcuts above.
    if (event.modifiers & (Qt.ControlModifier | Qt.AltModifier | Qt.MetaModifier)) return
    if (root.holder.editMode && root.annotations?.textActive !== true) {
      // One catalog owns the letters, their tips and the tool ids. The
      // event text is the printable key, so a layout that reports the
      // letter separately from its key code still selects the tool.
      const tool = AnnotationCatalog.toolForShortcut(event.text)
      if (tool !== "") {
        event.accepted = true
        root.holder.setEditTool(tool)
        return
      }
    }
    switch (event.key) {
    // Bare arrows browse. Alt+arrows were claimed as turns above.
    case Qt.Key_Left: if (!root.holder.isMedia) root.holder.prevImage(); break
    case Qt.Key_Right: if (!root.holder.isMedia) root.holder.nextImage(); break
    case Qt.Key_Plus: case Qt.Key_Equal: if (!root.holder.isMedia) root.holder.zoomIn(); break
    case Qt.Key_Minus: if (!root.holder.isMedia) root.holder.zoomOut(); break
    case Qt.Key_0: if (!root.holder.isMedia) root.holder.zoomActual(); break
    case Qt.Key_R: root.holder.resetViewFit(); break
    // Space is owned by the video Shortcut above. Repeating it here
    // would toggle twice if a focus change let both paths see the key.
    case Qt.Key_Tab: root.holder.uiHidden = !root.holder.uiHidden; break
    case Qt.Key_Escape:
      // The menu is the top layer while it is up, so Escape dismisses it
      // before it reaches the window state.
      if (root.holder.menuOpen) {
        root.holder.closeMenu()
        break
      }
      if (root.holder.slideOpen) {
        root.holder.slideOpen = false
        break
      }
      if (root.holder.editMode) {
        root.holder.toggleEdit()
        break
      }
      // The media docks are temporary lanes like the edit dock: close
      // the one on top before Escape reaches fullscreen.
      if (root.holder.isMedia) {
        const media = root.playback.item
        if (playback?.trimOpen === true) {
          root.playback.trimOpen = false
          break
        }
        if (playback?.adjustmentsOpen === true) {
          root.playback.adjustmentsOpen = false
          break
        }
      }
      // The window's own `visibility` is the state, not a flag of ours:
      // Escape leaves fullscreen and nothing else, so it cannot close a
      // windowed viewer out from under the user.
      if (root.holder.win.visibility === Window.FullScreen)
        root.holder.toggleFullscreen()
      break
    }
  }
}
