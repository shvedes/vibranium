import QtQuick
import QtTest
import Quickshell
import qs.common
import qs.features.apps.fileManager

Item {
  id: probe

  readonly property string fixture: Quickshell.env("VB_FM_ARCHIVE_UI_ROOT")
  property var manager: null
  property int phase: 0
  property int archiveId: 0
  property var selectedLabel: null

  function check(condition, message) {
    if (!condition) throw new Error(message)
  }

  function findNamed(item, name) {
    if (!item) return null
    if (item.objectName === name) return item
    for (const child of item.children ?? []) {
      const match = findNamed(child, name)
      if (match) return match
    }
    return null
  }

  function hasText(item, text) {
    if (!item) return false
    return item.text === text || item.children.some(child => probe.hasText(child, text))
  }

  function openWindow() {
    probe.manager = contentComponent.createObject(probe)
    probe.manager.window.visible = true
    probe.manager._navigate(probe.fixture, false)
  }

  TestCase { id: pointer; when: false }
  Component { id: contentComponent; FileManagerWindow {} }
  Component.onCompleted: {
    console.log("##KV## probe.error=")
    probe.openWindow()
  }

  Timer {
    interval: 35
    repeat: true
    running: true
    onTriggered: {
      const fm = probe.manager
      const content = fm?.window?.contentItem
      if (!content) return
      try {
        if (probe.phase === 0) {
          if (fm.loading || fm.dir !== probe.fixture || !FileManagerBackend.archiveCapabilities) return
          const format = FileManagerBackend.archiveCapabilities.formats.find(option => option.id === "tar")
          if (!format?.enabled) {
            console.log("##KV## skipped=The backend was built without TAR support")
            stop()
            console.log("##DONE##")
            return
          }
          fm._selectIndex(fm.rows.findIndex(row => row.name === "source.bin"), 0, true)
          probe.selectedLabel = probe.findNamed(content, "fileManagerStatusSelectedLabel")
          fm._runArchive({ command: "archiveCompress" }, {
            sources: [probe.fixture + "/source.bin"],
            destination: probe.fixture,
            name: "background",
            format: "tar"
          })
          probe.archiveId = FileManagerBackend.archiveTask.id
          probe.phase = 1
        } else if (probe.phase === 1) {
          const toast = probe.findNamed(content, "fileManagerArchiveToast")
          if (!toast?.visible || !FileManagerBackend.archiveTask?.progress) return
          const outputIndex = fm._viewModelRows.findIndex(row => row.name === "background.tar")
          const output = fm._viewModelRows[outputIndex]
          if (!output) return
          const item = fm.listViewRef?.itemAtIndex(outputIndex)
          if (!item || output.size <= 0) return
          probe.check(output.pending && !fm.rows.some(row => row.name === output.name),
            "staged output entered the actionable listing")
          if (!probe.hasText(item, output.name) || !probe.hasText(item, output.typeLabel)) return
          const sourceIndex = fm._displayRowIndex(fm.rows.findIndex(row => row.name === "source.bin"), false)
          probe.check(outputIndex < sourceIndex && fm._interactiveRowIndex(outputIndex, false) === null,
            "the staged entry did not sort with the regular files")
          probe.check(probe.selectedLabel !== null
            && probe.findNamed(content, "fileManagerStatusSelectedLabel") === probe.selectedLabel
            && probe.selectedLabel.text === "source.bin", "the archive displaced the selected file")
          probe.check(fm._entryInkOpacity(output) === 0.5, "the staged entry was not dimmed")
          console.log("##KV## outputVisibleWhileWriting=true")
          probe.check(FileManagerBackend.archiveBusy, "archive finished before the input check")
          stop()
          pointer.mouseClick(probe.findNamed(content, "fileManagerSettingsButton"))
          probe.check(fm.settingsOpen, "archive work swallowed the settings click")
          fm._closeSettings()
          fm._focusView()
          pointer.keyClick(Qt.Key_L, Qt.ControlModifier)
          probe.check(fm.pathEditing, "archive work swallowed Ctrl+L")
          fm._closePathEditor()
          fm._runTransfer([probe.fixture + "/source.bin"], probe.fixture + "/copies", false, false, {})
          probe.check(fm.operationBusy && FileManagerBackend.archiveBusy, "foreground copy displaced the archive")
          probe.phase = 2
          start()
        } else if (probe.phase === 2) {
          if (fm.operationBusy) return
          // A one-file copy is intentionally silent now. A real failure would
          // still carry a card and label, so an empty label is success here.
          probe.check(fm.operationLabel === "" || fm.operationLabel.startsWith("Copied"),
            "foreground copy reported a failure")
          probe.check(FileManagerBackend.archiveBusy, "foreground copy waited for the archive")
          probe.manager = null
          fm.destroy()
          Qt.callLater(probe.openWindow)
          probe.phase = 3
        } else if (probe.phase === 3) {
          if (fm.loading) return
          probe.check(FileManagerBackend.archiveTask?.id === probe.archiveId,
            "closing the window lost the running archive")
          const cancel = probe.findNamed(content, "fileManagerArchiveToastCancel")
          if (!cancel?.visible) return
          pointer.mouseClick(cancel)
          probe.check(FileManagerBackend.archiveTask.cancelling, "archive cancel was not reachable")
          probe.phase = 4
        } else if (probe.phase === 4) {
          if (FileManagerBackend.archiveBusy) return
          probe.check(FileManagerBackend.archiveTask?.cancelled, "archive did not cancel")
          if (fm._viewModelRows.some(row => row.name === "background.tar")) return
          MotionPolicy.debugForceOn = true
          fm._runArchive({ command: "archiveCompress" }, {
            sources: [probe.fixture + "/source.bin"],
            destination: probe.fixture,
            name: "finished",
            format: "tar"
          })
          probe.phase = 5
        } else if (probe.phase === 5) {
          if (!fm._pendingRows.some(row => row.name === "finished.tar")) return
          FileManagerApp.setPref("view", "icons")
          probe.phase = 6
        } else if (probe.phase === 6) {
          const index = fm._viewModelRows.findIndex(row => row.name === "finished.tar")
          if (index < 0) return
          const tile = fm.gridViewRef?.itemAtIndex(index)
          const art = probe.findNamed(tile, "fileManagerGridArt")
          const checkerboard = probe.findNamed(art, "fileManagerGridCheckerboard")
          if (!checkerboard?.available) return
          const pixels = checkerboard.getContext("2d").getImageData(12, 12, 9, 1).data
          if (pixels[3] === 0) return
          probe.check(pixels[35] === 0, "the checkerboard squares did not alternate")
          const sourceIndex = fm._viewModelRows.findIndex(row => row.name === "source.bin")
          const sourceTile = fm.gridViewRef.itemAtIndex(sourceIndex)
          if (!sourceTile) return
          probe.check(checkerboard.width === art.width && checkerboard.height === art.height,
            "the checkerboard did not fill the icon box")
          probe.check(!probe.findNamed(sourceTile, "fileManagerGridCheckerboard"),
            "a regular file displayed a checkerboard")
          FileManagerBackend.request("delete", { paths: [Quickshell.env("VB_FM_ARCHIVE_GATE")] })
          probe.phase = 7
        } else if (probe.phase === 7) {
          const output = fm.rows.find(row => row.name === "finished.tar")
          if (!output) return
          const opacity = fm._entryInkOpacity(output)
          if (opacity <= 0.5 || opacity >= 1) return
          const index = fm._viewModelRows.indexOf(output)
          const tile = fm.gridViewRef?.itemAtIndex(index)
          if (!tile) return
          const checkerboard = probe.findNamed(tile, "fileManagerGridCheckerboard")
          probe.check(checkerboard && Math.abs(checkerboard.parent.opacity - 2 * (1 - opacity)) < 0.01,
            "the checkerboard did not blend into the icon box as the icon faded in")
          probe.phase = 8
        } else if (probe.phase === 8) {
          const output = fm.rows.find(row => row.name === "finished.tar")
          if (!output || fm._entryInkOpacity(output) !== 1) return
          const index = fm._viewModelRows.indexOf(output)
          const tile = fm.gridViewRef?.itemAtIndex(index)
          if (!tile) return
          probe.check(!probe.findNamed(tile, "fileManagerGridCheckerboard"),
            "the published file retained its checkerboard")
          console.log("##KV## outputCheckerboard=true")
          MotionPolicy.debugForceOn = false
          MotionPolicy.debugDisabled = true
          fm._queueOutputFades([{ path: output.path, entry: output }])
          probe.check(fm._entryInkOpacity(output) === 1,
            "reduced motion did not skip the fade")
          console.log("##KV## outputFaded=true")
          console.log("##KV## concurrentArchive=passed")
          stop()
          console.log("##DONE##")
        }
      } catch (error) {
        console.log("##KV## probe.error=phase " + probe.phase + " " + error)
        stop()
        console.log("##DONE##")
      }
    }
  }
}
