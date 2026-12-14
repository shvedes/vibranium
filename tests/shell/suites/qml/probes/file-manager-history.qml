// Probe: undo/redo for rename, trash, copy and move against a real fixture.
// The suite creates VB_FM_HISTORY_DIR and isolates XDG_DATA_HOME so the
// temporary Trash never touches the user’s own trash.
import QtQuick
import QtTest
import Quickshell
import qs.features.apps.fileManager
import qs.common

Item {
  id: probe
  width: 1180
  height: 760

  readonly property string fixture: String(Quickshell.env("VB_FM_HISTORY_DIR") ?? "")
  readonly property string dest: probe.fixture + "/dest"
  property var fm: null
  property int phase: 0
  property int tick: 0
  property int undoWait: 0

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value).replace(/\n/g, "\\n"))
  }

  function stat(path, callback) {
    FileManagerBackend.request("stat", { path: path }, () => callback(true),
      () => callback(false))
  }

  function statPair(a, expectA, b, expectB, label, next) {
    probe.stat(a, aExists => {
      probe.stat(b, bExists => {
        probe.kv(label, aExists === expectA && bExists === expectB)
        probe.phase = next
        probe.tick = 0
      })
    })
  }

  function sendUndo(shift) {
    const modifiers = Qt.ControlModifier | (shift ? Qt.ShiftModifier : 0)
    keyboard.keyClick(Qt.Key_Z, modifiers)
    return probe.fm._historyBusy
  }

  TestCase { id: keyboard; when: false }

  Component { id: fmComp; FileManagerWindow {} }

  Component.onCompleted: {
    probe.kv("probe.error", "")
    MotionPolicy.debugForceOn = true
    FileManagerApp.setPref("view", "details")
    FileManagerApp.setPref("sidebarOpen", false)
    FileManagerApp.setPref("preview", false)
    probe.fm = fmComp.createObject(probe, {})
    probe.fm.window.visible = true
    probe.phase = 1
    timer.start()
  }

  Timer {
    id: timer
    interval: 90
    repeat: true
    running: false

    onTriggered: {
      probe.tick++
      try {
        const fm = probe.fm
        if (probe.phase === 1) {
          if (!FileManagerBackend.ready || !fm?.window?.contentItem) return
          fm._navigate(probe.fixture, false)
          probe.phase = 2
          probe.tick = 0
          return
        }
        if (probe.phase === 2) {
          if (fm.loading || fm.dir !== probe.fixture || fm.rows.length < 4) {
            if (probe.tick > 60) {
              probe.kv("load.timeout", fm.dir + " rows=" + fm.rows.length)
              timer.stop()
              console.log("##DONE##")
            }
            return
          }
          const path = probe.fixture + "/rename.txt"
          fm.selectedPaths = [path]
          fm.selectedPath = path
          fm._renameSelection()
          fm.renameDraft = "renamed.txt"
          fm._commitRename()
          probe.phase = 3
          probe.tick = 0
          return
        }
        if (probe.phase === 3) {
          if (fm.renameBusy || fm.renamingPath !== "" || fm.loading) return
          probe.statPair(probe.fixture + "/renamed.txt", true,
            probe.fixture + "/rename.txt", false, "rename.landed", 4)
          return
        }
        if (probe.phase === 4) {
          if (fm._historyBusy) return
          probe.kv("rename.history", fm._undoStack.length > 0)
          probe.sendUndo(false)
          probe.phase = 5
          probe.tick = 0
          return
        }
        if (probe.phase === 5) {
          if (fm._historyBusy || fm.loading) return
          probe.statPair(probe.fixture + "/rename.txt", true,
            probe.fixture + "/renamed.txt", false, "rename.undo", 6)
          return
        }
        if (probe.phase === 6) {
          if (fm._historyBusy) return
          probe.sendUndo(true)
          probe.phase = 7
          probe.tick = 0
          return
        }
        if (probe.phase === 7) {
          if (fm._historyBusy || fm.loading) return
          probe.statPair(probe.fixture + "/renamed.txt", true,
            probe.fixture + "/rename.txt", false, "rename.redo", 8)
          return
        }
        if (probe.phase === 8) {
          if (fm._historyBusy) return
          const path = probe.fixture + "/trash.txt"
          fm.selectedPaths = [path]
          fm.selectedPath = path
          fm._trashSelection()
          probe.phase = 9
          probe.tick = 0
          return
        }
        if (probe.phase === 9) {
          if (fm.operationBusy || fm.loading || fm._historyBusy) return
          probe.stat(probe.fixture + "/trash.txt", exists => {
            probe.kv("trash.landed", exists === false)
            probe.kv("trash.history", fm._undoStack.length > 0)
            probe.sendUndo(false)
            probe.phase = 10
            probe.tick = 0
          })
          return
        }
        if (probe.phase === 10) {
          if (fm._historyBusy || fm.loading) return
          probe.stat(probe.fixture + "/trash.txt", exists => {
            probe.kv("trash.undo", exists === true)
            probe.sendUndo(true)
            probe.phase = 11
            probe.tick = 0
          })
          return
        }
        if (probe.phase === 11) {
          if (fm._historyBusy || fm.loading) return
          probe.stat(probe.fixture + "/trash.txt", exists => {
            probe.kv("trash.redo", exists === false)
            fm._navigate(probe.dest, false)
            probe.phase = 12
            probe.tick = 0
          })
          return
        }
        if (probe.phase === 12) {
          if (fm.loading || fm.dir !== probe.dest) return
          fm.selectedPaths = []
          fm.clipboardPaths = [probe.fixture + "/copy.txt"]
          fm.clipboardCut = false
          fm._paste()
          probe.phase = 13
          probe.tick = 0
          return
        }
        if (probe.phase === 13) {
          if (probe.tick < 8 || fm.operationBusy || fm.loading || fm._historyBusy) return
          probe.stat(probe.dest + "/copy.txt", exists => {
            probe.kv("copy.landed", exists === true)
            const canUndo = fm._undoStack.length > 0
            probe.kv("copy.history", canUndo)
            // The history push is the operation's completion edge, which can
            // land a turn after the file becomes visible. Undo refuses an
            // empty stack by design, so wait for it instead of racing it.
            if (!canUndo && ++probe.undoWait <= 40) return
            probe.undoWait = 0
            const accepted = probe.sendUndo(false)
            probe.kv("keyboard.undoAccepted", accepted)
            probe.phase = 14
            probe.tick = 0
          })
          return
        }
        if (probe.phase === 14) {
          if (fm._historyBusy || fm.loading) return
          probe.stat(probe.dest + "/copy.txt", exists => {
            probe.kv("copy.undo", exists === false)
            // _redo() also refuses while the backend is busy (the stat above
            // and the post-undo reload both use it) or the shortcut is
            // unavailable, so wait for those too, not only the redo stack.
            if ((fm._redoStack.length === 0 || FileManagerBackend.busy
                || !fm.historyShortcutAvailable) && ++probe.undoWait <= 200) return
            probe.undoWait = 0
            const accepted = probe.sendUndo(true)
            probe.kv("keyboard.redoAccepted", accepted)
            probe.phase = 15
            probe.tick = 0
          })
          return
        }
        if (probe.phase === 15) {
          if (fm._historyBusy || fm.loading) return
          probe.stat(probe.dest + "/copy.txt", exists => {
            probe.kv("copy.redo", exists === true)
            fm.clipboardPaths = [probe.fixture + "/move.txt"]
            fm.clipboardCut = true
            fm._paste()
            probe.phase = 16
            probe.tick = 0
          })
          return
        }
        if (probe.phase === 16) {
          if (probe.tick < 8 || fm.operationBusy || fm.loading || fm._historyBusy) return
          probe.statPair(probe.dest + "/move.txt", true,
            probe.fixture + "/move.txt", false, "move.landed", 17)
          return
        }
        if (probe.phase === 17) {
          if (fm._historyBusy) return
          probe.kv("move.history", fm._undoStack.length > 0)
          const accepted = probe.sendUndo(false)
          probe.kv("move.undoAccepted", accepted)
          probe.phase = 18
          probe.tick = 0
          return
        }
        if (probe.phase === 18) {
          if (fm._historyBusy || fm.loading) return
          probe.statPair(probe.fixture + "/move.txt", true,
            probe.dest + "/move.txt", false, "move.undo", 19)
          return
        }
        if (probe.phase === 19) {
          if (fm._historyBusy) return
          if ((FileManagerBackend.busy || !fm.historyShortcutAvailable)
              && ++probe.undoWait <= 200) return
          probe.undoWait = 0
          const accepted = probe.sendUndo(true)
          probe.kv("move.redoAccepted", accepted)
          probe.phase = 20
          probe.tick = 0
          return
        }
        if (probe.phase === 20) {
          if (fm._historyBusy || fm.loading) return
          probe.statPair(probe.dest + "/move.txt", true,
            probe.fixture + "/move.txt", false, "move.redo", 21)
          return
        }
        if (probe.phase === 21) {
          probe.kv("history.finalUndoDepth", fm._undoStack.length)
          probe.kv("history.finalRedoDepth", fm._redoStack.length)
          timer.stop()
          console.log("##DONE##")
        }
      } catch (error) {
        probe.kv("probe.error", error)
        timer.stop()
        console.log("##DONE##")
      }
    }
  }

}
