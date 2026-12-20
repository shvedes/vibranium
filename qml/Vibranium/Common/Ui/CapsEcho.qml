pragma ComponentBehavior: Bound

import QtQuick
import "CapsJitter.js" as CapsJitter
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Context 1.0

// Per-glyph echo row with the caps-lock jump: one cell per character of
// `text`, masked or plain faces crossfading in the shared slot, and while
// `capsActive` every glyph taking its own pose from the tick. The tick is
// the only pose clock, so a tick moves every glyph without touching the
// model, and a transform-only pose keeps the row's measure (and any
// recentring) blind to the motion.
//
// The two hosts differ in layout and gating only, and both are inputs here:
// InputField paints this row only while its caps paint is up (visible
// bound there, left-aligned at spacing 0, timer following visibility),
// while PasswordBox's row is its standing echo (always visible, centred
// at spacing 6 with an eased recentre, font 24, `animated` gating the
// timer and the tweens). `initialIntervalMs` preserves each host's first
// tick delay: 0 draws the first interval from CapsJitter.nextInterval,
// PasswordBox's original fixed 110 passes explicitly.
Item {
  id: root

  // Stable probe handle; capsEchoOf in textinput.qml finds the row by it.
  objectName: "capsEcho"

  // The string being echoed; the model holds one row per character.
  property string text: ""
  // Every glyph masked (passwordCharacter) or plain.
  property bool masked: false
  property bool capsActive: false
  // Host kill switch for the timer and the tweens, layered over the motion
  // policy exactly as PasswordBox's `animated` gates its row. The jitter
  // pose functions themselves do not read it, matching the originals: with
  // animation off a hand-driven tick still poses the glyphs, snapped.
  property bool animated: true
  property int fontSize: 24
  property color textColor: VbContext.theme.color("foreground_0")
  property string passwordCharacter: Ui.passwordEcho
  // Share of CapsJitter's reference pose (see CapsJitter.poseScale).
  property real capsScale: 1
  property real spacing: 0
  // Centred rows recentre on the eased `recenterMs` leg; left-aligned rows
  // sit at x 0 and the leg never runs.
  property bool centered: false
  property int recenterMs: Ui.fastMs
  // First timer interval before the irregular cadence takes over.
  property int initialIntervalMs: 0

  // Per-glyph jump state. A tick is a new random pose; glyph i's pose is
  // derived from the tick and its index.
  property int tick: 0

  // The one shared smoothing leg between two poses, published so hosts
  // (and probes) can read the duration the cells' Behaviors run on.
  readonly property int poseDurationMs: MotionPolicy.duration(CapsJitter.poseMs())

  function jitterX(i) {
    if (!MotionPolicy.enabled || !root.capsActive) return 0
    return CapsJitter.offsetX(i, root.tick, root.capsScale)
  }

  function jitterY(i) {
    if (!MotionPolicy.enabled || !root.capsActive) return 0
    return CapsJitter.offsetY(i, root.tick, root.capsScale)
  }

  function syncModel() {
    const len = root.text.length
    while (capsModel.count > len) capsModel.remove(capsModel.count - 1)
    while (capsModel.count < len) capsModel.append({})
  }

  Component.onCompleted: root.syncModel()
  onTextChanged: root.syncModel()

  clip: true

  Timer {
    id: capsJitterTimer

    // Probe handle: textinput.qml stops this timer to drive poses by hand.
    objectName: "capsJitterTimer"

    repeat: true
    running: MotionPolicy.enabled && root.animated && root.capsActive
      && root.text.length > 0 && root.visible
    interval: root.initialIntervalMs > 0 ? root.initialIntervalMs
      : CapsJitter.nextInterval(root.capsScale)
    onTriggered: {
      root.tick += 1
      interval = CapsJitter.nextInterval(root.capsScale)
    }
  }

  ListModel {
    id: capsModel
  }

  Row {
    id: capsRow

    // Probe handle for the row's recentre motion.
    objectName: "capsGlyphRow"

    x: root.centered ? (root.width - width) / 2 : 0
    anchors.verticalCenter: parent.verticalCenter
    spacing: root.spacing

    Behavior on x {
      enabled: root.centered && MotionPolicy.enabled
      NumberAnimation {
        objectName: "capsRowRecenterAnim"
        duration: root.recenterMs
        easing.type: Easing.OutCubic
      }
    }

    Repeater {
      model: capsModel

      Item {
        id: capsCell

        required property int index

        readonly property bool masked: root.masked
        // charAt always returns a string; direct indexing of a QML text
        // value can yield undefined during a model/text update and log a
        // QString assignment warning per departing glyph.
        readonly property string plainText: {
          const value = String(root.text ?? "")
          const at = capsCell.index
          return at >= 0 && at < value.length ? value.charAt(at) : ""
        }
        // The symbol this cell currently paints, for readers that measure
        // the row instead of sampling its two faces.
        readonly property string glyphChar: capsCell.masked
          ? root.passwordCharacter : capsCell.plainText

        // The cell takes the width of the face in front, tweened, so a
        // centred row's eased recentring follows the symbol fading in
        // instead of snapping to its measure.
        width: capsCell.masked ? capsMask.implicitWidth : capsPlain.implicitWidth
        height: Math.max(capsMask.implicitHeight, capsPlain.implicitHeight)

        Behavior on width {
          enabled: MotionPolicy.enabled && root.animated
          NumberAnimation {
            duration: Ui.fastMs
            easing.type: Easing.OutCubic
          }
        }

        // The tick is the only source of the pose. The one shared leg
        // smooths between two poses and deliberately outlives a tick, so
        // consecutive poses blend - the original look.
        property real jx: root.jitterX(capsCell.index)
        property real jy: root.jitterY(capsCell.index)

        Behavior on jx {
          enabled: MotionPolicy.enabled && root.animated
          NumberAnimation {
            duration: root.poseDurationMs
            easing.type: Easing.OutCubic
          }
        }
        Behavior on jy {
          enabled: MotionPolicy.enabled && root.animated
          NumberAnimation {
            duration: root.poseDurationMs
            easing.type: Easing.OutCubic
          }
        }

        transform: Translate {
          x: capsCell.jx
          y: capsCell.jy
        }

        // Two faces in one slot: the mask and the character crossfade on
        // the reveal switch, so a mode change is a fade rather than a
        // frame of different glyphs.
        Text {
          id: capsMask

          anchors.centerIn: parent
          text: root.passwordCharacter
          opacity: capsCell.masked ? 1 : 0
          color: root.textColor
          font.pixelSize: root.fontSize
          font.family: Ui.fontFamily

          Behavior on opacity {
            enabled: MotionPolicy.enabled && root.animated
            NumberAnimation {
              duration: Ui.fastMs
              easing.type: Easing.OutCubic
            }
          }
        }

        Text {
          id: capsPlain

          anchors.centerIn: parent
          text: capsCell.plainText
          opacity: capsCell.masked ? 0 : 1
          color: root.textColor
          font.pixelSize: root.fontSize
          font.family: Ui.fontFamily

          Behavior on opacity {
            enabled: MotionPolicy.enabled && root.animated
            NumberAnimation {
              duration: Ui.fastMs
              easing.type: Easing.OutCubic
            }
          }
        }
      }
    }
  }
}
