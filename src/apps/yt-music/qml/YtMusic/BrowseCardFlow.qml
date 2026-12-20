pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Music 1.0

Flow {
  id: root

  required property YtMusicController controller
  required property Flickable viewport
  required property var cards
  readonly property int tileWidth: root.controller !== null
    ? root.controller.cardWidthForWidth(root.width) : 168

  readonly property real topInContent: {
    const content = root.viewport.contentItem
    let offset = 0
    for (let item = root; item !== null && item !== content; item = item.parent)
      offset += item.y
    return offset
  }
  readonly property real viewportTop: root.viewport.contentY - root.topInContent
  property bool positioned: false
  onPositioningComplete: positioned = true

  Repeater {
    model: root.cards
    onModelChanged: root.positioned = false

    delegate: Item {
      id: slot

      required property var modelData
      required property int index

      readonly property bool hiddenItem: root.controller !== null
        && root.controller.isItemHidden(slot.modelData)
      // An on-screen card finishes its hide animation before the flow
      // collapses its slot. Offscreen cards can collapse immediately.
      property bool fadeDone: false
      onHiddenItemChanged: if (!slot.hiddenItem) slot.fadeDone = false
      readonly property bool collapsed: slot.hiddenItem
        && (loader.item === null || slot.fadeDone)

      function finishFade() {
        const card = loader.item as MediaCard
        if (slot.hiddenItem && card !== null && card.opacity <= 0.01)
          slot.fadeDone = true
      }

      Connections {
        target: loader.item as MediaCard
        function onOpacityChanged() { slot.finishFade() }
      }

      width: root.tileWidth
      height: slot.collapsed ? 0 : width
      visible: !slot.collapsed

      Loader {
        id: loader
        anchors.fill: parent
        onLoaded: slot.finishFade()
        active: root.positioned && !slot.collapsed
          && slot.y + slot.height >= root.viewportTop - 240
          && slot.y <= root.viewportTop + root.viewport.height + 240

        sourceComponent: MediaCard {
          modelData: slot.modelData
          index: slot.index
          controller: root.controller
          cardWidth: root.tileWidth
          siblings: root.cards
        }
      }
    }
  }
}
