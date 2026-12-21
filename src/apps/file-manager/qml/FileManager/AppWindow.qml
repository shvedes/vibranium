pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

Window {
  id: root

  property bool presented: false
  property Component contentComponent: null
  property var contentProperties: ({})
  property bool firstFrameReady: true
  property string loadingLabel: "Loading…"
  property bool fadeColdContent: false
  readonly property bool coldFadePending: root.fadeColdContent && !root._coldFadeDone
  signal coldFadeFinished()
  readonly property var contentView: root._contentView
  readonly property bool _waitingForContent: root.presented && root._showWhileLoading
    && (root.contentView === null || (root.fadeColdContent && !root.firstFrameReady))
  readonly property bool loadingContent: root._waitingForContent && !root._coldContentRevealed
  readonly property real loadingOpacity: root.loadingContent ? 1 : 1 - root.contentOpacity
  readonly property real contentOpacity: root.fadeColdContent && root._showWhileLoading
    ? root._coldContentOpacity : 1

  on_WaitingForContentChanged: {
    if (!root._waitingForContent && root.presented && root._showWhileLoading
        && root.fadeColdContent && !root._coldContentRevealed) {
      root._coldContentRevealed = true
      coldFade.start()
    }
  }

  NumberAnimation {
    id: coldFade
    target: root
    property: "_coldContentOpacity"
    from: 0
    to: 1
    duration: MotionPolicy.duration(Ui.normalMs)
    easing.type: Easing.OutCubic
    onFinished: {
      root._coldFadeDone = true
      root.coldFadeFinished()
    }
  }

  signal closeRequested()
  signal contentFailed(string message)

  property var _contentView: null
  property bool _complete: false
  property bool _showWhileLoading: false
  property bool _shown: false
  property bool _coldContentRevealed: false
  property real _coldContentOpacity: 0
  property bool _coldFadeDone: false

  // A surface that fades cold content maps its lightweight loading chrome
  // first on every presentation. The content is attached afterwards, so a
  // retained component never turns a warm open into a wait for the full tree
  // and its first listing before any window exists.
  // No known screen yet (early boot, or a headless/offscreen host with no
  // outputs) does not block presentation: `screen` below resolves to null
  // then, and the compositor picks the output — the same answer
  // WindowScreen.forScreen gives for a screen it does not know. Once a
  // primary screen appears the binding re-screens the window.
  visible: root._complete && root.presented
    && (root._showWhileLoading || ((root.contentComponent === null || root.contentView !== null)
      && (root.firstFrameReady || root._shown)))
  screen: root._screenFor(Ui.primaryScreen)
  color: Ui.solid("background_0")

  // The Qt screen carrying a host screen's name, or null (the
  // compositor's own choice then stands). `Window.screen` is a
  // QQuickScreenInfo and `Ui.primaryScreen` is a host one, so the
  // two cannot be assigned across; matched on the output name.
  function _screenFor(info) {
    if (info === null || info === undefined) return null
    // qmllint disable missing-property
    const list = Qt.application.screens
    // qmllint enable missing-property
    if (list === null || list === undefined) return null
    for (let i = 0; i < list.length; i++) {
      if (String(list[i].name) === String(info.name)) return list[i]
    }
    return null
  }

  function focusWindow() {
    if (!root.visible) return false
    root.requestActivate()
    return true
  }

  function _attachContent() {
    if (!root._complete || !root.presented || root.contentView) return
    const component = root.contentComponent
    if (!component) return
    // A surface that fades its cold content maps its loading chrome first on
    // every presentation, not only while its component happens to compile.
    // Otherwise a retained component made the window wait for the whole
    // content tree and its first listing before it could appear at all.
    if (root.fadeColdContent) root._showWhileLoading = true
    if (component.status === Component.Loading) return
    if (component.status === Component.Ready)
      root._contentView = component.createObject(root, root.contentProperties)
    if (!root._contentView)
      root.contentFailed(component.errorString() || "Could not create the window contents")
  }

  Component.onCompleted: {
    root._complete = true
    if (root.fadeColdContent && root.presented && root.contentView === null)
      root._showWhileLoading = true
    else if (root.contentComponent?.status === Component.Loading)
      root._showWhileLoading = true
    Qt.callLater(root._attachContent)
  }

  onContentComponentChanged: Qt.callLater(root._attachContent)
  onPresentedChanged: {
    if (!root.presented) root._shown = false
    else if (root.fadeColdContent && root.contentView === null)
      root._showWhileLoading = true
    Qt.callLater(root._attachContent)
  }
  onVisibleChanged: {
    if (!visible) return
    root._shown = true
    Qt.callLater(root.focusWindow)
  }

  onClosing: (event) => {
    event.accepted = false
    root.closeRequested()
  }

  Connections {
    target: root.contentComponent
    function onStatusChanged() { Qt.callLater(root._attachContent) }
  }

  Connections {
    target: Ui
    function onPrimaryScreenChanged() { Qt.callLater(root._attachContent) }
  }

  // A surface whose loading chrome is its own status bar leaves the label
  // empty and paints no text here; the window itself still maps its content.
  Text {
    anchors.centerIn: parent
    visible: root.presented && root.loadingOpacity > 0.001
      && root.loadingLabel !== ""
    opacity: root.loadingOpacity
    text: root.loadingLabel
    color: Ui.solid("foreground_1")
    font.family: Ui.fontFamily
    font.pixelSize: Ui.fontM
  }
}
