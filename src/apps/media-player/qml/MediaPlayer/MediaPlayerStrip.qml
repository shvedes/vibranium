pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Effects
import Vibranium.Common.Ui 1.0
import "MediaPlayerMeta.js" as Meta
import "lib/FilePath.js" as FilePath
import "lib/StripMath.js" as StripMath

// The folder filmstrip under the toolbar. The window owns the chrome intent
// (`shown`, `open`), the folder model, the current row and the dock widths;
// this item owns the row's own list, its single scroll clock and the clamping
// of contentX against the live viewport and side docks. It publishes `mounted`
// and `inset` from the sliding body's live geometry so the window's fit band
// and reveal band follow the strip frame by frame rather than with a second
// animation or a guessed duration.
//
// Selection and hover are reported as signals; the window is the single
// writer of `currentIndex` and `stripHovered`. The slot stays mounted for the
// exit slide, keeping its visible thumbnails alive until the clip hides it.
Item {
  id: root

  required property var model
  required property var thumbnails
  required property int currentIndex
  required property int stripH
  required property int cellW
  required property int cellGap
  required property real leftInset
  required property real rightInset
  property bool shown: false
  property bool animOn: true
  property bool selectionLocked: false

  signal selected(int index)
  signal hoverChanged(bool hovered)

  readonly property bool mounted: root.shown || body.y > -body.height
  readonly property real inset: Math.max(0, body.height + body.y
    + Math.min(0, slot.y))

  function centerX(i) {
    return StripMath.centerX(i, root.cellW, root.cellGap, view.width)
  }

  // Keep the row inside its own extent. A drag owns contentX while it lasts;
  // a programmatic glide must not fight it.
  function clamp() {
    const state = StripMath.clampState(view.contentX, view.contentY,
      view.scrollEnd)
    if (!state.badX && !state.badY) return
    scrollAnim.stop()
    if (state.badX) view.contentX = state.x
    if (state.badY) view.contentY = 0
  }

  function scrollTo(x) {
    const to = StripMath.clampState(x, 0, view.scrollEnd).x
    scrollAnim.stop()
    if (!root.animOn) {
      view.contentX = to
      return
    }
    scrollAnim.from = view.contentX
    scrollAnim.to = to
    scrollAnim.start()
  }

  // Reveal placement: the current frame is simply there when the strip
  // appears, with no glide from wherever the last session left the row.
  function snapToCurrent(index) {
    if (!root.shown || index < 0) return
    const wanted = index
    Qt.callLater(function() {
      if (!root.shown || root.currentIndex !== wanted) return
      view.contentX = StripMath.clampState(root.centerX(wanted), 0,
        view.scrollEnd).x
    })
  }

  // The shade rides the sliding body's bottom edge, so it does not hang under
  // an empty slot while the strip is still sliding in.
  RectangularShadow {
    x: slot.x
    y: slot.y + body.y + body.height - 1
    width: slot.width
    height: 1
    visible: root.mounted
    color: "#5c000000"
    blur: 18
    spread: 1
    z: 2.9
  }

  Item {
    id: slot

    anchors.top: parent.top
    anchors.left: parent.left
    anchors.right: parent.right
    anchors.leftMargin: root.leftInset
    anchors.rightMargin: root.rightInset
    height: body.height
    visible: root.mounted
    // A locked strip still owns hover, drag scrolling and the wheel.
    enabled: root.shown
    opacity: root.selectionLocked ? Ui.disabledOpacity : 1
    Behavior on opacity {
      enabled: root.animOn
      NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
    }
    clip: true
    z: 3

    Item {
      id: body

      width: parent.width
      height: root.stripH
      y: root.shown ? 0 : -height
      Behavior on y {
        enabled: root.animOn
        NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
      }

      HoverHandler {
        onHoveredChanged: root.hoverChanged(hovered)
      }

      Rectangle {
        anchors.fill: parent
        color: Ui.solid("background_0")

        Rectangle {
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.bottom: parent.bottom
          height: 1
          color: Ui.tint("foreground_0", 0.15)
        }
      }

      ListView {
        id: view

        readonly property real scrollEnd: Math.max(0, contentWidth - width)
        property real previousScrollEnd: 0

        anchors.fill: parent
        anchors.leftMargin: 8
        anchors.rightMargin: 8
        anchors.topMargin: 6
        anchors.bottomMargin: 7
        orientation: ListView.Horizontal
        spacing: root.cellGap
        clip: true
        // No delegates for a row that cannot show: a closed strip and an
        // annotation capture would each hold a screenful of decodes and
        // their pixmaps for nothing. The mounted slot outlives the exit
        // slide, so closing keeps its thumbnails until the row is gone.
        model: root.mounted ? root.model : []
        boundsBehavior: Flickable.StopAtBounds
        // No hidden preloader: 24 offscreen Images were created before
        // this row and queued ahead of its visible cells on the image
        // thread, so a cold strip showed filenames for 4-5s before the
        // first preview landed. The cacheBuffer below keeps neighbours
        // warm once the visible row has started decoding, which is the
        // priority the strip actually needs.
        cacheBuffer: 480
        onMovementStarted: scrollAnim.stop()
        // The left end rides the slot's left edge. When the strip is at
        // its right end, follow the changing scroll range frame by frame.
        onScrollEndChanged: {
          const keepEnd = !dragging && previousScrollEnd > 0.5
            && contentX >= previousScrollEnd - 0.5
          previousScrollEnd = scrollEnd
          if (keepEnd) {
            scrollAnim.stop()
            contentX = scrollEnd
          }
          root.clamp()
        }
        onContentXChanged: root.clamp()
        onContentYChanged: root.clamp()
        onCountChanged: root.clamp()

        delegate: Item {
          id: thumbCell

          required property int index
          required property string fileUrl
          required property string fileName

          width: root.cellW
          height: view.height
          readonly property bool current: index === root.currentIndex
          readonly property bool previewVisible: x + width > view.contentX
            && x < view.contentX + view.width

          Rectangle {
            anchors.fill: parent
            radius: RoundingPolicy.radius
            // Hover is a hard state change, like the shell's menus: the
            // strip is a row of targets, not a surface to watch light up.
            color: thumbMa.containsMouse
              ? Ui.tint("foreground_0", 0.08) : "transparent"
          }

          Rectangle {
            anchors.top: parent.top
            anchors.topMargin: 5
            anchors.horizontalCenter: parent.horizontalCenter
            width: parent.width - 10
            height: parent.height - 22
            radius: RoundingPolicy.radius
            color: Ui.tint("background_2", 0.90)
            clip: true

            MediaPlayerThumbnailImage {
              queue: root.thumbnails
              // The preview belongs to this cell for as long as the
              // delegate lives. Buffered neighbors yield to visible cells.
              requestedSource: Meta.isMedia(thumbCell.fileName) ? "" : thumbCell.fileUrl
              decodePriority: thumbCell.previewVisible ? 0 : 2
              fadeIn: true
              sourceSize.width: 220
              sourceSize.height: 660
            }

            MediaPlayerVideoCardPreview {
              id: videoThumb
              queue: root.thumbnails
              path: FilePath.pathOf(thumbCell.fileUrl)
              requested: thumbCell.previewVisible
            }

            Icon {
              anchors.centerIn: parent
              visible: videoThumb.active && !videoThumb.ready
              name: Meta.isAudio(thumbCell.fileName) ? "music" : "play"
              size: 21
            }
          }

          Text {
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.bottom: parent.bottom
            anchors.bottomMargin: 0
            text: thumbCell.fileName
            // The current frame is named, not boxed: an accent bold
            // filename is enough of a marker and leaves the thumbnail
            // itself undecorated.
            color: thumbCell.current ? Ui.solid("accent")
              : Ui.tint("foreground_0", 0.62)
            font.pixelSize: Math.max(10, Ui.fontS)
            font.family: Ui.fontFamily
            font.weight: thumbCell.current ? Font.DemiBold : Font.Normal
            elide: Text.ElideMiddle
            horizontalAlignment: Text.AlignHCenter
          }

          MouseArea {
            id: thumbMa

            anchors.fill: parent
            enabled: !root.selectionLocked
            hoverEnabled: true
            cursorShape: Qt.ArrowCursor
            onClicked: root.selected(thumbCell.index)
          }
        }
      }

      // One clock for every contentX move the strip makes: a wheel notch, a
      // keyboard step that recentres the current frame, or a click on a row
      // that is already partly off screen.
      NumberAnimation {
        id: scrollAnim

        target: view
        property: "contentX"
        duration: Ui.normalMs
        easing.type: Easing.OutCubic
      }

      // Wheel over the strip browses the row; it must not fall through to
      // the picture's cursor zoom underneath. NoButton keeps every press
      // and drag going to the list and its cells.
      MouseArea {
        anchors.fill: parent
        acceptedButtons: Qt.NoButton
        onWheel: function(wheel) {
          const delta = wheel.angleDelta.y !== 0
            ? wheel.angleDelta.y : wheel.angleDelta.x
          if (delta === 0) return
          root.scrollTo(StripMath.wheelTarget(view.contentX, delta,
            view.scrollEnd))
          wheel.accepted = true
        }
      }
    }
  }
}
