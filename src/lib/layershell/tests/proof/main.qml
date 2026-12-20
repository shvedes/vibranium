import QtQuick
import QtQuick.Controls
import QtQuick.Window
import Vibranium.LayerShell 1.0

// Plain QtQuick proof window (no Vibranium.Common: had not landed when
// this harness was written). The layer request is applied in
// Component.onCompleted, before visible=true creates the platform window.
Window {
    id: win
    visible: false
    width: 1280
    height: 800
    color: "transparent"
    title: "vb-layer-shell-proof"

    Component.onCompleted: {
        if (!proofNoLayer) {
            try {
                LayerShell.apply(win, "vibranium:proof", 3, 15, 1, -1)
                console.log("PROOF_LAYER_APPLIED")
            } catch (e) {
                console.log("PROOF_LAYER_APPLY_FAILED " + e + " type=" + typeof LayerShell.apply)
            }
        }
        win.visible = true
        console.log("PROOF_OVERLAY_VISIBLE layerRequested=" + (!proofNoLayer))
    }

    Shortcut {
        sequence: "Esc"
        context: Qt.ApplicationShortcut
        onActivated: {
            console.log("PROOF_ESC_CLOSE")
            win.close()
        }
    }

    MouseArea {
        anchors.fill: parent
        onClicked: {
            console.log("PROOF_CLICK_DISMISS")
            win.close()
        }
    }

    Rectangle {
        anchors.centerIn: parent
        width: 480
        height: 190
        radius: 12
        color: "#f2f4f8"

        MouseArea {
            anchors.fill: parent
            onClicked: {}
        }

        Column {
            anchors.fill: parent
            anchors.margins: 24
            spacing: 16

            Text {
                text: "vb-layer-shell proof"
                font.pixelSize: 22
                font.bold: true
            }

            TextField {
                id: input
                width: parent.width
                placeholderText: "type here (keyboard focus check)"
                onTextChanged: console.log("PROOF_TEXT " + text)
                onActiveFocusChanged: console.log("PROOF_FOCUS active=" + activeFocus)
            }

            Text {
                text: "Esc dismisses. Clicking outside the card dismisses."
                font.pixelSize: 13
            }
        }
    }

    Timer {
        interval: 400
        running: true
        repeat: false
        onTriggered: {
            input.forceActiveFocus()
            console.log("PROOF_FOCUS_REQUESTED active=" + input.activeFocus)
        }
    }
}
