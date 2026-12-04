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
