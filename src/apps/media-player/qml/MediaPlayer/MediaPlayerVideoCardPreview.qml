pragma ComponentBehavior: Bound

import QtQuick
import "MediaPlayerMeta.js" as Meta

// Poster/snapshot loader for a video or audio card in the strip or welcome
// shelf. The window's thumbnail queue supplies the shared VideoPreviewQueue
// so every card competes for the same decoder slot.
Loader {
  id: cardPreview

  required property var queue
  required property string path
  required property bool requested

  // qmllint disable missing-property
  readonly property bool ready: item?.status === Image.Ready
  // qmllint enable missing-property
  active: Meta.isMedia(cardPreview.path)
  anchors.fill: parent

  sourceComponent: VideoPreview {
    queue: cardPreview.queue.videoPreviews
    path: cardPreview.path
    // An audio container has no video frame to decode. Asking the poster
    // queue anyway paid a full ffmpeg start per card that could only fail;
    // the music glyph is the card's preview.
    requested: cardPreview.requested && !Meta.isAudio(cardPreview.path)
    fillMode: Image.PreserveAspectCrop
  }
}
