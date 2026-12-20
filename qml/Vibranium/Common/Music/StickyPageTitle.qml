pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// The title has one visual host above both the scrolling content and the bar.
Item {
  id: root

  required property Flickable flickable
  required property Item sourceSlot
  required property real sourceX
  required property real sourceY
  required property string title
  required property int titleSize
  property string listenersText: ""
  // Optional transform anchor (content-Y of a divider in the
  // header): when set, progress starts as that line reaches the
  // pinned bar's bottom edge instead of the title approaching.
  property real anchorY: -1

  readonly property Item titleItem: heading
  readonly property bool hasListeners: root.listenersText !== ""
  readonly property real sourceHeight: heading.height
    + (root.hasListeners ? 2 + Math.ceil(expandedListenersMetrics.height) : 0)
  readonly property real compactScale: 17 / root.titleSize
  // Monthly-audience size at rest, scaled with the heading so the
  // two lines keep their proportion at any title size.
  readonly property int listenersRestSize: Math.round(root.titleSize * 0.27)
  // Null-safe slot/scroll reads: required hosts are always supplied
  // in practice, but bare construction (probes) must not throw.
  readonly property real _slotW: root.sourceSlot !== null
    && root.sourceSlot !== undefined ? root.sourceSlot.width : 0
  readonly property real _slotH: root.sourceSlot !== null
    && root.sourceSlot !== undefined ? root.sourceSlot.height : 0
  readonly property real scrollY: root.flickable !== null
    && root.flickable !== undefined && root.flickable.contentItem
    ? -root.flickable.contentItem.y : 0
  // Shallow headers start at scroll zero and use the height shed by the
  // title as a minimum scroll distance. Deep headers scroll freely first.
  // Anchored: fold starts one title-block height before the
  // anchor line reaches the bar, while the whole block is still
  // visible below the bar instead of already half off-screen.
  readonly property real startY: root.anchorY >= 0
    ? Math.min(root.sourceY,
        root.sourceY - (root.anchorY - bar.height - root._slotH))
    : Math.min(root.sourceY, barSlot.y + 90)
  readonly property real startScroll: root.sourceY - root.startY
  readonly property real travel: Math.max(root.startY - barSlot.y,
    root._slotH - barSlot.height)
  readonly property real progress: root.visible
    ? Math.max(0, Math.min(1, (root.scrollY - root.startScroll) / root.travel)) : 0

  objectName: "stickyPageTitle"
  visible: root.sourceSlot !== null && root.sourceSlot !== undefined
    && root.sourceSlot.visible && root.title !== ""
  clip: true

  Item {
    id: bar

    objectName: "stickyPageBar"
    width: parent.width
    height: 52
    opacity: root.progress
    visible: opacity > 0

    Rectangle {
      anchors.fill: parent
      color: Ui.tint("background_0", 0.92)
    }
    Rectangle {
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.bottom: parent.bottom
      height: 1
      // When an anchor line is supplied, the standalone border
      // below draws this edge instead (no double line at pin).
      visible: root.anchorY < 0
      color: Ui.tint("foreground_1", 0.08)
    }
    Item {
      id: barSlot

      objectName: "stickyPageBarSlot"
      x: 24
      y: (bar.height - height) / 2
      width: Math.max(0, bar.width - 2 * x)
      height: heading.height * root.compactScale
        + (root.hasListeners ? 2 + Math.ceil(compactListenersMetrics.height) : 0)
    }
  }

  // The pinned bar's bottom border, anchored to the divider line
  // under the title block: invisible while the header is at rest
  // (the resting line crossed the hero's buttons), it appears the
  // moment the anchor reaches the bar's bottom edge and sticks
  // there as the pinned bar's border for the rest of the transform.
  Rectangle {
    objectName: "stickyBarBorder"

    x: 0
    width: root.width
    height: 1
    visible: root.anchorY >= 0 && root.visible
      && root.anchorY - root.scrollY <= bar.height
    // Travels with the anchor line while it scrolls up; the
    // moment it reaches the bar's bottom edge it sticks there.
    y: Math.max(bar.height - 1, root.anchorY - root.scrollY - 1)
    color: Ui.tint("foreground_1", 0.08)
  }

  Item {
    id: block

    objectName: "stickyPageTitleBlock"
    x: root.sourceX + (barSlot.x - root.sourceX) * root.progress
    y: root.progress > 0
      ? root.startY + (barSlot.y - root.startY) * root.progress
      : root.sourceY - root.scrollY
    width: root._slotW + (barSlot.width - root._slotW) * root.progress
    height: root._slotH + (barSlot.height - root._slotH) * root.progress

    Text {
      id: heading

      objectName: "stickyPageHeading"
      width: block.width / scale
      height: Math.ceil(headingMetrics.height)
      scale: 1 + (root.compactScale - 1) * root.progress
      transformOrigin: Item.TopLeft
      verticalAlignment: Text.AlignVCenter
      text: root.title
      textFormat: Text.PlainText
      color: Ui.solid("foreground_0")
      font.family: Ui.fontFamily
      font.pixelSize: root.titleSize
      font.weight: Font.Black
      elide: Text.ElideRight
      maximumLineCount: 1
    }

    Text {
      id: listeners

      objectName: "stickyPageListeners"
      visible: root.hasListeners
      y: heading.height * heading.scale + 2
      width: block.width
      height: root.hasListeners ? block.height - y : 0
      verticalAlignment: Text.AlignVCenter
      text: root.listenersText
      textFormat: Text.PlainText
      color: Ui.tint("foreground_0", 0.65)
      font.family: Ui.fontFamily
      // Bigger at rest, small again once pinned in the bar:
      // interpolated from the same progress as the heading shrink.
      font.pixelSize: Math.round(root.listenersRestSize
        - (root.listenersRestSize - Ui.fontS) * root.progress)
      elide: Text.ElideRight
      maximumLineCount: 1
    }
  }

  // Measure the slots independently of the animated listener font.
  FontMetrics { id: headingMetrics; font: heading.font }
  FontMetrics {
    id: expandedListenersMetrics
    font.family: Ui.fontFamily
    font.pixelSize: root.listenersRestSize
  }
  FontMetrics {
    id: compactListenersMetrics
    font.family: Ui.fontFamily
    font.pixelSize: Ui.fontS
  }
}
