pragma ComponentBehavior: Bound

import QtQuick
import qs.features.apps.fileManager

Item {
  id: probe

  readonly property var manager: FileManagerApp.controller?.window ?? null
  property int phase: 0
  property int testIndex: 0
  property int initialPid: 0
  property int pid: 0
  property int printWait: 0
  property var ids: []
  readonly property var cases: [
    "copy", "move", "delete", "trash", "restoreTrash", "emptyTrash",
    "archiveCompress", "archiveExtract", "archiveResolve",
    "mkdir", "newFile", "rename", "mount", "unmount", "unlock"
  ]

  function check(condition, message) {
    if (!condition) throw new Error(message)
  }

  function submit(command) {
    if (command === "archiveCompress" || command === "archiveExtract") {
      check(FileManagerBackend.startArchive({ command: command }, {}), command + " was refused")
      return FileManagerBackend.archiveTask.id
    }
    return probe.manager._mutate(command, {}, null, null)
  }

  function release(id, cancelled) {
    FileManagerBackend.request("releaseMutation", { target: id, expectedCancelled: cancelled === true })
  }

  Connections {
    target: FileManagerBackend
    function onEvent(frame) {
      if (frame.event === "ready") probe.pid = frame.pid
    }
  }

  Component.onCompleted: {
    console.log("##KV## probe.error=")
    FileManagerApp.show()
  }

  Timer {
    interval: 25
    running: true
    repeat: true
    onTriggered: {
      const fm = probe.manager
      try {
        switch (probe.phase) {
        case 0: {
          if (!fm || !probe.pid || !FileManagerBackend.ready) return
          // The session discovers printers on its own as it becomes ready,
          // without waiting for a menu or dialog. That startup snapshot is
          // what makes the first row menu able to offer Print immediately.
          if (FileManagerBackend.printStatus === null) {
            check(++probe.printWait < 80, "startup print status never arrived")
            return
          }
          check(FileManagerBackend.printStatus.available === true
            && FileManagerBackend.printStatus.defaultPrinter === "P1",
            "startup print status has no usable default")
          const printRows = [{ name: "x.pdf", path: "/tmp/x.pdf", pathKey: "x",
            mime: "application/pdf", isDir: false, broken: false }]
          const printLabels = fm._printMenuEntries(printRows, "main")
          check(printLabels !== null
            && printLabels.map(entry => entry.label).join("|") === "Print|Print as…",
            "the startup snapshot did not produce print menu entries")
          console.log("##KV## printStartup=true")
          probe.initialPid = probe.pid
          check(FileManagerApp.close(), "idle close was refused")
          check(!FileManagerApp.visible && !FileManagerBackend.ready, "idle close left the session open")
          FileManagerApp.show()
          probe.phase = 1
          return
        }
        case 1:
          if (!fm || !FileManagerBackend.ready || probe.pid === probe.initialPid) return
          // The restarted session is live again. Queued work already owns
          // a pending entry and must only be counted once toward admission.
          {
            const backend = FileManagerBackend
            const capacity = backend.maxPendingRequests
            const pending = Object.keys(backend._pending).length
            backend.maxPendingRequests = pending + 2
            const first = backend.request("ping", {})
            const second = backend.request("ping", {})
            check(first && second && !backend.request("ping", {}), "wrong admission count")
            backend.maxPendingRequests = capacity
            check(backend._wireBytes("aé文😀") === 10, "wire limit counted UTF-16 units")
          }
          // Cancel a live decode and immediately request the same key. The
          // obsolete reply must leave the replacement queued for the slot.
          {
            const backend = FileManagerBackend
            const obsolete = () => { probe.phase = -1 }
            const job = backend.subscribeThumbnail("same", {}, 2, obsolete)
            backend._pumpThumbnails()
            backend.unsubscribeThumbnail(job, obsolete)
            backend.subscribeThumbnail("same", {}, 2, () => { probe.phase = 2 })
            probe.phase = 10
          }
          return
        case 2: {
          if (probe.testIndex === probe.cases.length) {
            probe.phase = 5
            return
          }
          const command = probe.cases[probe.testIndex]
          const id = probe.submit(command)
          probe.ids = [id]
          check(id && FileManagerBackend.busy, command + " did not register")
          check(!FileManagerApp.close() && FileManagerApp.visible && FileManagerBackend.ready,
            command + " allowed close while active")
          const cancellable = probe.testIndex < 9
          check(fm.closePrompt?.accept === (cancellable ? "Stop and close" : "Keep working"),
            command + " showed the wrong close action")
          if (command === "archiveCompress") {
            check(fm._operationTitle(fm.archiveTask) === "Preparing…", "compression skipped preparation")
            FileManagerBackend.request("runMutation", { target: id })
            probe.phase = 3
          } else {
            probe.release(id)
            probe.phase = 4
          }
          return
        }
        case 3:
          if (fm.archiveTask?.phase !== "running") return
          check(fm._operationTitle(fm.archiveTask) === "Compressing…", "compression kept the preparation title")
          probe.release(probe.ids[0])
          probe.phase = 4
          return
        case 4:
          if (FileManagerBackend.busy) return
          check(fm.closePrompt === null && FileManagerApp.visible && FileManagerBackend.ready,
            probe.cases[probe.testIndex] + " replayed the intercepted close")
          ++probe.testIndex
          probe.phase = 2
          return
        case 5:
          probe.ids = [probe.submit("archiveExtract"), probe.submit("copy")]
          fm.prompt = { kind: "properties" }
          fm.promptOpen = true
          check(!FileManagerApp.hide() && fm.closePrompt !== null, "concurrent work did not guard hide")
          probe.release(probe.ids[0])
          probe.phase = 6
          return
        case 6:
          if (FileManagerBackend.operationCount !== 1) return
          check(fm.closePrompt !== null && FileManagerApp.visible, "first completion dismissed the guard")
          probe.release(probe.ids[1])
          probe.phase = 7
          return
        case 7:
          if (FileManagerBackend.busy) return
          check(fm.closePrompt === null && fm.promptOpen && fm.prompt.kind === "properties",
            "intercepted close changed the underlying prompt")
          fm._closePrompt()
          probe.ids = [probe.submit("archiveCompress"), probe.submit("delete"), probe.submit("rename")]
          check(!FileManagerApp.close(), "concurrent close bypassed confirmation")
          const capacity = FileManagerBackend.maxPendingRequests
          FileManagerBackend.maxPendingRequests = Object.keys(FileManagerBackend._pending).length
          fm._promptAccept()
          FileManagerBackend.maxPendingRequests = capacity
          check(FileManagerBackend.closingAfterOperations && FileManagerApp.visible,
            "confirmation closed the window before terminal replies")
          probe.release(probe.ids[0], true)
          probe.release(probe.ids[1], true)
          probe.phase = 8
          return
        case 8:
          if (FileManagerBackend.operationCount !== 1) return
          check(FileManagerApp.visible && FileManagerBackend.ready && fm.archiveTask?.cancelled,
            "confirmed close dropped uncancellable work or failed to cancel compression")
          probe.release(probe.ids[2])
          probe.phase = 9
          return
        case 9:
          if (FileManagerApp.visible || FileManagerBackend.stopping) return
          check(!FileManagerBackend.ready && !FileManagerBackend.failed, "planned shutdown failed")
          console.log("##KV## lifecycle=passed")
          stop()
          console.log("##DONE##")
          return
        }
      } catch (error) {
        console.log("##KV## probe.error=phase " + probe.phase + " " + error)
        stop()
        console.log("##DONE##")
      }
    }
  }
}
