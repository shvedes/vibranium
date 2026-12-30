pragma ComponentBehavior: Bound

import QtQuick

// Base card for the welcome screen's recent-media and recent-folder shelves.
// The window owns the welcome page's scroll geometry and session state and
// supplies them here; this card only derives whether its own preview may
// decode. Once admitted it stays warm while it scrolls offscreen, and hiding
// the welcome page ends the session and releases every card's image source.
Rectangle {
  id: previewCard

  required property real shelfY
  required property bool layoutReady
  property bool sessionActive: true
  required property real viewportY
  required property real viewportHeight

  readonly property real previewTop: previewCard.shelfY + previewCard.y
  readonly property bool previewVisible: previewCard.layoutReady
    && previewCard.previewTop < previewCard.viewportY + previewCard.viewportHeight
    && previewCard.previewTop + previewCard.height > previewCard.viewportY
  property bool previewRequested: false
  onPreviewVisibleChanged: {
    if (previewVisible && sessionActive) previewRequested = true
  }
  onSessionActiveChanged: previewRequested = sessionActive && previewVisible
}
