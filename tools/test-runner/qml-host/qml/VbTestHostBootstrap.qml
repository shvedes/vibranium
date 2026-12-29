pragma ComponentBehavior: Bound

import QtQml

// Inert test doubles for the C++ context properties that production app
// main.cpp files inject through QQmlContext::setContextProperty. Loaded
// by vb-qml-host before the target QML; properties are exposed on the
// root engine context so pragma Singleton product QML (which cannot see
// QML-declared shims) resolves them normally.
//
// These are deliberately inert: no process launch, no D-Bus, no file
// writes, no timers. Any facade can be replaced per test through
// VB_QML_CONTEXT_JSON or by setting VbContext.testHost / surfaceContext.
QtObject {
  id: root

  readonly property int annotationToken: 0
  property string probeMode: ""
  property string probeOpenPath: ""
  property string driveFile: ""
  property bool startHidden: false
  property bool startNew: false
  property bool startNewWindow: false
  property bool capsLock: false
  property var app: null

  signal event(var payload)
  signal annotationCancelled(var payload)
  signal annotationDone(int flowId, string path)
  signal mprisCommand(string action, real value)
  signal jobFinished(var payload)
  signal jobProgress(string jobKey, real percent)

  function quitNow() {}
  function noteSessionDirty() {}
  function toggleCapsLock() { root.capsLock = !root.capsLock; return root.capsLock }
  function beginAnnotationLocal(path, savePath, flowId) { return true }

  // Presentation facade (vbPresentation) with the state/intent/generation
  // surface MediaPlayerController and MediaPlayerWindow subscribe to.
  readonly property QtObject presentation: QtObject {
    id: pres

    property string state: "hidden"
    property string intent: "hidden"
    property int generation: 1

    // QML emits stateChanged/intentChanged/generationChanged
    // automatically when the properties are assigned.
    function _setIntent(next) {
      pres.intent = next
      if (next === "visible")
        pres.state = "loading"
      else if (next === "hidden")
        pres.state = "hidden"
      else if (next === "closing")
        pres.state = "closing"
    }

    function present() { pres._setIntent("visible"); return true }
    function hide() { pres._setIntent("hidden"); return true }
    function toggle() {
      if (pres.intent === "visible") { pres.hide(); return "hidden" }
      pres.present()
      return "visible"
    }
    function close() { pres._setIntent("closing"); return true }
    function ready(gen) {
      if (pres.state === "loading")
        pres.state = "visible"
    }
    function failed(gen) { pres.state = "hidden" }
    function hidden(gen) { pres.state = "hidden" }
  }

  // SurfaceContext / TestHost injection seam (proposal-v5 §4.2).
  // Consumed via VbContext.surfaceContext / VbContext.testHost, both null
  // in production. All fields are null/empty here so product QML falls
  // through to its ordinary bindings.
  readonly property QtObject surfaceContext: QtObject {
    property var screen: null
    property string statePath: ""
    property string sessionPath: ""
    function facade(name) { return null }
  }

  readonly property QtObject testHost: QtObject {
    property string statePath: ""
    property string sessionPath: ""
    property var presentation: root.presentation
    property var bridge: root
    property var backend: null
    property var facades: ({})
    function facade(name) { return root.testHost.facades[name] ?? null }
    function reset() {
      root.testHost.statePath = ""
      root.testHost.sessionPath = ""
      root.testHost.backend = null
      root.testHost.facades = ({})
    }
  }

  // Exposed under these context property names by vb-qml-host.
  property var vbTextEditor: root
  property var vbMediaPlayer: root
  property var vbPaint: root
  property var vbFileManager: root
  property var vbTextEditorBackend: null
  property var vbMediaPlayerBackend: null
  property var vbFileManagerBackend: null
  property var vbPresentation: root.presentation
  property var vbSurfaceContext: root.surfaceContext
  property var vbTestHost: root.testHost
}
