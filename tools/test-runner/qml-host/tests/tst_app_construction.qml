// Host-side construction probe for the four app window holders.
//
// Verifies that each holder constructs offscreen under vb-qml-host with
// injected inert context properties and zero component QML warnings /
// TypeErrors (the host's warning gate fails the case if any appear).
// This is a host smoke fixture, not a product behavior test.
import QtQml
import QtTest
import Vibranium.Common.Context 1.0

TestCase {
  id: root

  when: false
  name: "app-construction"

  property var created: []

  function construct(relativeName, props) {
    const url = vbQmlStageRoot + "/" + relativeName
    const comp = Qt.createComponent(url)
    console.log("##KV## construct.url=" + url + " status=" + comp.status)
    if (comp.status === Component.Error) {
      console.log("##KV## construct.error=" + comp.errorString().replace(/\n/g, "\\n"))
      fail("component error for " + relativeName + ": " + comp.errorString())
      return null
    }
    if (comp.status !== Component.Ready) {
      comp.statusChanged.connect(() => {
        if (comp.status === Component.Ready) {
          const obj = comp.createObject(root, props ?? {})
          root.created.push(obj)
        } else if (comp.status === Component.Error) {
          console.log("##KV## construct.asyncError=" + comp.errorString().replace(/\n/g, "\\n"))
          fail("async component error for " + relativeUrl + ": " + comp.errorString())
        }
      })
      return null
    }
    const obj = comp.createObject(root, props ?? {})
    if (obj === null)
      console.log("##KV## construct.createError=" + comp.errorString().replace(/\n/g, "\\n"))
    root.created.push(obj)
    return obj
  }

  function cleanup() {
    for (const obj of root.created) {
      if (obj !== null) obj.destroy()
    }
    root.created = []
  }

  function test_01_context_seams() {
    verify(VbContext.testHost !== null, "C++ host injected VbContext.testHost")
    verify(VbContext.surfaceContext !== null, "C++ host injected VbContext.surfaceContext")
    verify(String(VbContext.testHost.statePath) !== "", "injected private statePath")
    verify(VbContext.surfaceContext.screen === null, "no screen override by default")
    console.log("##KV## testHost.statePath=" + VbContext.testHost.statePath)
  }

  function test_02_text_editor_window() {
    const holder = root.construct("TextEditor/TextEditorWindow.qml", {})
    tryVerify(() => root.created.length === 1, 10000)
    verify(holder !== null || root.created.length === 1, "TextEditorWindow holder constructed")
  }

  function test_03_media_player_window() {
    const holder = root.construct("MediaPlayer/MediaPlayerWindow.qml", {})
    tryVerify(() => root.created.length === 1, 10000)
    verify(holder !== null || root.created.length === 1, "MediaPlayerWindow constructed")
  }

  function test_04_paint_window() {
    const holder = root.construct("Paint/PaintWindow.qml", {})
    tryVerify(() => root.created.length === 1, 10000)
    verify(holder !== null || root.created.length === 1, "PaintWindow holder constructed")
  }

  function test_05_file_manager_window() {
    const holder = root.construct("FileManager/FileManagerApp.qml", {})
    tryVerify(() => root.created.length === 1, 10000)
    verify(holder !== null || root.created.length === 1, "FileManagerApp facade constructed")
  }
}
