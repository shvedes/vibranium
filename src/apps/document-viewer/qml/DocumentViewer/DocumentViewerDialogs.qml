pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// Modal dialog layer. The window holder owns activeDialog/dialogData and
// draft properties; each card only binds to them and calls the holder's
// commit/cancel functions.
Item {
  id: layer

  property var win: null

  Rectangle {
    anchors.fill: parent
    z: 0.5
    visible: layer.win !== null && layer.win.activeDialog !== ""
    color: Ui.tint("background_0", 0.62)

    MouseArea {
      anchors.fill: parent
      acceptedButtons: Qt.AllButtons
      onWheel: wheel => wheel.accepted = true
    }
  }

  Loader {
    anchors.fill: parent
    z: 0
    active: layer.win !== null
    sourceComponent: Component {
      DocumentViewerSettingsDialogs {
        win: layer.win
      }
    }
  }

  Loader {
    anchors.fill: parent
    z: 1
    active: layer.win !== null
    sourceComponent: Component {
      DocumentViewerPromptDialogs {
        win: layer.win
      }
    }
  }

  Loader {
    anchors.fill: parent
    z: 1
    active: layer.win !== null
    sourceComponent: Component {
      DocumentViewerTextDialogs {
        win: layer.win
      }
    }
  }

  Loader {
    anchors.fill: parent
    z: 1
    active: layer.win !== null
    sourceComponent: Component {
      DocumentViewerFormDialogs {
        win: layer.win
      }
    }
  }

  Loader {
    anchors.fill: parent
    z: 1
    active: layer.win !== null
    sourceComponent: Component {
      DocumentViewerSignatureDialogs {
        win: layer.win
      }
    }
  }
}
