pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Effects

// Share the transcript capture across the sharp centre and the blur bands.
Item {
  id: root

  required property Item sourceItem
  required property real blurTop
  required property real blurBottom
  readonly property bool supported: GraphicsInfo.api !== GraphicsInfo.Software

  ShaderEffectSource {
    id: capture
    sourceItem: root.supported && root.visible ? root.sourceItem : null
    hideSource: sourceItem !== null
    visible: false
  }

  // A live capture re-grabs only while its texture is marked dirty,
  // and that flag is set by the layer renderer's own sync — dormant
  // between grabs, so animations inside the source subtree (the
  // pane's cue color/scale Behaviors, its scroll glide) never set
  // it: the texture held the pre-switch frame through the whole
  // transition and jumped at settle (pixel-probed: two
  // mid-transition grabs were identical, the settled grab was not).
  // scheduleUpdate alone cannot grab either (same dirty gate), but
  // flipping `live` marks the texture dirty on every change, so
  // alternate it per frame while the effect is up. The cost is one
  // subtree re-render per frame, bounded to surfaces actually
  // showing the blurred transcript. A timer drives it rather than a
  // FrameAnimation: the toggle must land before a frame renders,
  // and a frame clock only ticks for frames the window is already
  // drawing — the hidden subtree's own animations request none.
  Timer {
    interval: 16
    repeat: true
    running: capture.sourceItem !== null
    onTriggered: {
      capture.live = !capture.live
      capture.scheduleUpdate()
    }
  }

  MultiEffect {
    anchors.fill: parent
    source: capture
    autoPaddingEnabled: false
    maskEnabled: true
    maskSource: lyricsSharpMask
    maskThresholdMin: 0.5
    maskSpreadAtMin: 0.5
  }

  MultiEffect {
    anchors.fill: parent
    source: capture
    autoPaddingEnabled: false
    blurEnabled: true
    blur: 0.3
    blurMax: 32
    maskEnabled: true
    maskSource: lyricsBlurLightMask
    maskThresholdMin: 0.5
    maskSpreadAtMin: 0.5
  }

  MultiEffect {
    anchors.fill: parent
    source: capture
    autoPaddingEnabled: false
    blurEnabled: true
    blur: 0.6
    blurMax: 32
    maskEnabled: true
    maskSource: lyricsBlurMediumMask
    maskThresholdMin: 0.5
    maskSpreadAtMin: 0.5
  }

  MultiEffect {
    anchors.fill: parent
    source: capture
    autoPaddingEnabled: false
    blurEnabled: true
    blur: 0.95
    blurMax: 32
    maskEnabled: true
    maskSource: lyricsBlurHeavyMask
    maskThresholdMin: 0.5
    maskSpreadAtMin: 0.5
  }

  // Sharp centre: full between the bands, gone where the light blur takes
  // over.
  Rectangle {
    id: lyricsSharpMask

    anchors.fill: parent
    visible: false
    layer.enabled: true
    layer.smooth: true

    gradient: Gradient {
      GradientStop { position: 0; color: Qt.rgba(1, 1, 1, 0) }
      GradientStop { position: root.blurTop * 0.7; color: Qt.rgba(1, 1, 1, 0) }
      GradientStop { position: root.blurTop; color: Qt.rgba(1, 1, 1, 1) }
      GradientStop { position: root.blurBottom; color: Qt.rgba(1, 1, 1, 1) }
      GradientStop { position: root.blurBottom + (1 - root.blurBottom) * 0.3; color: Qt.rgba(1, 1, 1, 0) }
      GradientStop { position: 1; color: Qt.rgba(1, 1, 1, 0) }
    }
  }

  // Light blur: the whole band, handing over from the sharp copy.
  Rectangle {
    id: lyricsBlurLightMask

    anchors.fill: parent
    visible: false
    layer.enabled: true
    layer.smooth: true

    gradient: Gradient {
      GradientStop { position: 0; color: Qt.rgba(1, 1, 1, 1) }
      GradientStop { position: root.blurTop * 0.7; color: Qt.rgba(1, 1, 1, 1) }
      GradientStop { position: root.blurTop; color: Qt.rgba(1, 1, 1, 0) }
      GradientStop { position: root.blurBottom; color: Qt.rgba(1, 1, 1, 0) }
      GradientStop { position: root.blurBottom + (1 - root.blurBottom) * 0.3; color: Qt.rgba(1, 1, 1, 1) }
      GradientStop { position: 1; color: Qt.rgba(1, 1, 1, 1) }
    }
  }

  // Medium blur: the outer two-thirds of the band.
  Rectangle {
    id: lyricsBlurMediumMask

    anchors.fill: parent
    visible: false
    layer.enabled: true
    layer.smooth: true

    gradient: Gradient {
      GradientStop { position: 0; color: Qt.rgba(1, 1, 1, 1) }
      GradientStop { position: root.blurTop * 0.3; color: Qt.rgba(1, 1, 1, 1) }
      GradientStop { position: root.blurTop * 0.65; color: Qt.rgba(1, 1, 1, 0) }
      GradientStop { position: root.blurBottom + (1 - root.blurBottom) * 0.35; color: Qt.rgba(1, 1, 1, 0) }
      GradientStop { position: root.blurBottom + (1 - root.blurBottom) * 0.7; color: Qt.rgba(1, 1, 1, 1) }
      GradientStop { position: 1; color: Qt.rgba(1, 1, 1, 1) }
    }
  }

  // Heavy blur: the outer edge, where the transcript leaves the screen.
  Rectangle {
    id: lyricsBlurHeavyMask

    anchors.fill: parent
    visible: false
    layer.enabled: true
    layer.smooth: true

    gradient: Gradient {
      GradientStop { position: 0; color: Qt.rgba(1, 1, 1, 1) }
      GradientStop { position: root.blurTop * 0.12; color: Qt.rgba(1, 1, 1, 1) }
      GradientStop { position: root.blurTop * 0.45; color: Qt.rgba(1, 1, 1, 0) }
      GradientStop { position: root.blurBottom + (1 - root.blurBottom) * 0.55; color: Qt.rgba(1, 1, 1, 0) }
      GradientStop { position: root.blurBottom + (1 - root.blurBottom) * 0.88; color: Qt.rgba(1, 1, 1, 1) }
      GradientStop { position: 1; color: Qt.rgba(1, 1, 1, 1) }
    }
  }
}
