pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import QtQuick.Effects
import Vibranium.Common.Ui 1.0
import "../Vibranium/Common/Core/text/Format.js" as Format

// The Media Player's pinned chrome: the overlay top toolbar, its sibling
// shadow, the bottom status bar, and the shared button/divider/reading
// components they both draw with. All state and verbs stay with the holder;
// this item binds to `root.holder` and routes every action back, publishing
// the live bar geometry through aliases so the filmstrip, info/edit docks
// and overlays follow the same sliding surfaces without reaching inside.
Item {
  id: root

  required property var holder
  required property var playback

  readonly property alias liveToolbar: toolbar
  readonly property alias liveToolbarRow: toolbarRow
  readonly property alias liveSlideBtn: slideBtn
  readonly property alias liveStatusbar: statusbar
  // The strip is a sibling of this item, so it follows the bar's live edge
  // through a published value rather than an anchor across the boundary.
  readonly property real toolbarBottom: toolbar.y + toolbar.height

  anchors.fill: parent

  // -- icon-only toolbar button: a static row control that lightens on hover,
  // dims when disabled, and wears the accent while its mode is active --
  component IconBtn: Rectangle {
    id: ibtn

    property string tip: ""
    property bool active: false
    // Status-bar controls sit on the bottom edge, so their hint opens upward.
    property bool tipAbove: false
    property bool present: true
    property real presence: ibtn.present ? 1 : 0
    property real enabledOpacity: ibtn.enabled ? 1 : Ui.disabledOpacity

    signal clicked()
    signal rightClicked()
    signal middleClicked()

    width: 34
    height: 32
    radius: RoundingPolicy.radius
    Layout.alignment: Qt.AlignVCenter
    Layout.preferredWidth: 34 * ibtn.presence
    Layout.minimumWidth: 0
    Layout.leftMargin: ibtn.parent === toolbarRow ? 5 * ibtn.presence : 0
    visible: ibtn.presence > 0
    clip: ibtn.presence < 1
    opacity: ibtn.presence * ibtn.enabledOpacity
    Behavior on presence {
      enabled: root.holder.animOn
      Glide { ms: Ui.normalMs }
    }
    Behavior on enabledOpacity {
      enabled: root.holder.animOn
      NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
    }

    color: !ibtn.enabled ? "transparent"
      : ibtn.active
        ? (ima.pressed ? Ui.tint("accent", 0.32)
          : (ima.containsMouse ? Ui.tint("accent", 0.26) : Ui.tint("accent", 0.18)))
        : (ima.pressed ? Ui.tint("foreground_0", 0.18)
          : (ima.containsMouse ? Ui.tint("foreground_0", 0.12) : "transparent"))
    border.width: ibtn.active ? 1 : 0
    border.color: Ui.tint("accent", 0.55)

    Behavior on color { enabled: root.holder.animOn; ColorAnimation { duration: Ui.fastMs } }
    Behavior on border.width {
      enabled: root.holder.animOn
      NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
    }
    Behavior on border.color { enabled: root.holder.animOn; ColorAnimation { duration: Ui.fastMs } }

    MouseArea {
      id: ima

      anchors.fill: parent
      enabled: ibtn.enabled && ibtn.present
      hoverEnabled: ima.enabled
      acceptedButtons: Qt.LeftButton | Qt.RightButton | Qt.MiddleButton
      cursorShape: Qt.ArrowCursor

      onClicked: function(mouse) {
        if (mouse.button === Qt.MiddleButton)
          ibtn.middleClicked()
        else if (mouse.button === Qt.RightButton)
          ibtn.rightClicked()
        else
          ibtn.clicked()
      }
    }

    Accessible.role: Accessible.Button
    Accessible.name: ibtn.tip

    // The hint belongs to the button for placement but reparents to the
    // window's content item, so no toolbar or dock can paint over it.
    ToolTip {
      anchorItem: ibtn
      text: ibtn.tip
      side: ibtn.tipAbove ? "top" : "bottom"
      open: ima.containsMouse
      // Below the modal, like the window-level hint layer this replaces.
      z: 30
    }
  }

  // A toolbar glyph that can carry the accent without swapping its source in
  // one frame. Icon recolors by resolving a different SVG url, which cannot be
  // interpolated, so the foreground raster stays put and a second, accent-
  // colored raster fades over it. The transition is bound to MotionPolicy like
  // every other Behavior here: off means the accent arrives and leaves at once.
  component AccentIcon: Item {
    id: fade

    property string name: ""
    property bool accent: false
    property int size: 18

    width: fade.size
    height: fade.size

    Icon {
      name: fade.name
      size: fade.size
      anchors.centerIn: parent
      colorKey: "foreground_0"
    }
    Icon {
      name: fade.name
      size: fade.size
      anchors.centerIn: parent
      colorKey: "accent"
      opacity: fade.accent ? 1 : 0
      Behavior on opacity {
        enabled: root.holder.animOn
        NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
      }
    }
  }

  // A 1px gap between two groups of buttons. Its size comes from the layout it
  // sits in rather than from the row it divides, so a divider cannot push the
  // row past the window edge when a group gains a button. The side margins
  // are the breathing room around the line; spacing alone puts it too close to
  // the neighbouring glyphs.
  component ToolDivider: Rectangle {
    id: divider

    property bool present: true
    property real presence: divider.present ? 1 : 0

    Layout.preferredWidth: divider.presence
    Layout.minimumWidth: 0
    Layout.preferredHeight: 18
    Layout.leftMargin: (divider.parent === toolbarRow ? 9 : 4) * divider.presence
    Layout.rightMargin: 4 * divider.presence
    Layout.alignment: Qt.AlignVCenter
    visible: divider.presence > 0
    opacity: divider.presence
    color: Ui.tint("foreground_0", 0.13)
    Behavior on presence {
      enabled: root.holder.animOn
      Glide { ms: Ui.normalMs }
    }
  }

  component StatusReading: Row {
    id: reading

    required property string glyph
    required property string value
    property bool separator: true
    property real tone: 0.78
    property real maxTextWidth: Infinity
    // A caller-owned hide (the busy glyph takes this reading's slot);
    // empty values hide regardless.
    property bool show: true

    visible: reading.show && reading.value !== ""
    spacing: 6
    Layout.alignment: Qt.AlignVCenter

    Rectangle {
      anchors.verticalCenter: parent.verticalCenter
      visible: reading.separator
      width: 4
      height: 4
      radius: 2
      color: Ui.tint("foreground_0", 0.28)
    }

    Icon {
      name: reading.glyph
      size: 13
      anchors.verticalCenter: parent.verticalCenter
      opacity: 0.62
    }

    Text {
      anchors.verticalCenter: parent.verticalCenter
      text: reading.value
      color: Ui.tint("foreground_0", reading.tone)
      font.pixelSize: Ui.fontM
      font.family: Ui.fontFamily
      elide: Text.ElideMiddle
      width: Math.min(implicitWidth, reading.maxTextWidth)
    }
  }

  // ---- overlay top toolbar ----
  //
  // All controls live in one right-aligned cluster. There is no title and
  // no left-side brand: the picture and the status bar already say what
  // this window is. The bar overlays the image so it can slide away without
  // re-fitting the picture; fullscreen always auto-hides it, and the
  // auto-hide toggle enables the same behaviour in a window. The surface
  // is solid so controls never pick up the picture's colours through it;
  // a faint edge and a soft drop shadow do the separation instead.
  Rectangle {
    id: toolbar

    anchors.left: parent.left
    anchors.right: parent.right
    height: root.holder.topBarH
    y: root.holder.topbarShown ? 0 : -height - 2
    color: Ui.solid("background_0")
    z: 6

    Behavior on y {
      enabled: root.holder.animOn
      NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
    }

    HoverHandler {
      onHoveredChanged: root.holder.toolbarHovered = hovered
    }

    Rectangle {
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.bottom: parent.bottom
      height: 1
      color: Ui.tint("foreground_0", 0.15)
    }

    // The bar itself swallows presses: a drag that starts on its empty
    // area must not pan the picture underneath. The controls are later
    // siblings, so they stay above this catcher.
    MouseArea {
      anchors.fill: parent
      acceptedButtons: Qt.AllButtons
      onWheel: function(wheel) { wheel.accepted = true }
    }

    RowLayout {
      id: toolbarRow

      anchors.fill: parent
      anchors.leftMargin: 12
      anchors.rightMargin: 12
      spacing: 0

      // Navigation, orientation and scale belong together on the left.
      // Keeping them off the right leaves that side to the session-level
      // toggles, where the eye no longer has to parse a nine-button stack.
      IconBtn {
        // Video browsing lives in the transport lane for same-family
        // steps; these chevrons stay available to cross into an image.
        Layout.leftMargin: 0
        tip: root.holder.isMedia ? "Previous file (Ctrl+Left)" : "Previous file (Left)"
        // `hasFile`, not `imageLoaded`: the arrows stay usable while the
        // next frame is still decoding, but they go quiet the moment Home
        // starts and stay quiet on the welcome page.
        enabled: root.holder.canStepFile
        onClicked: root.holder.prevImage()
        Icon { names: ["chevron-left"]; size: 18; anchors.centerIn: parent }
      }
      IconBtn {
        tip: root.holder.isMedia ? "Next file (Ctrl+Right)" : "Next file (Right)"
        enabled: root.holder.canStepFile
        onClicked: root.holder.nextImage()
        Icon { names: ["chevron-right"]; size: 18; anchors.centerIn: parent }
      }

      ToolDivider { present: !root.holder.isMedia }

      // The edit dock owns orientation while it is open, so these two are
      // visibly disabled rather than removed: the control stays where the
      // hand last found it, and the dock's section is the live one.
      IconBtn {
        present: !root.holder.isMedia
        tip: "Rotate left (Ctrl+Shift+R)"
        enabled: root.holder.imageLoaded && !root.holder.editMode && !root.holder.exportBusy
        onClicked: root.holder.rotateCCW()
        Icon { names: ["rotate-ccw"]; size: 18; anchors.centerIn: parent }
      }
      IconBtn {
        present: !root.holder.isMedia
        tip: "Rotate right (Ctrl+R)"
        enabled: root.holder.imageLoaded && !root.holder.editMode && !root.holder.exportBusy
        onClicked: root.holder.rotateCW()
        Icon { names: ["rotate-cw"]; size: 18; anchors.centerIn: parent }
      }

      ToolDivider { present: !root.holder.isMedia }

      IconBtn {
        present: !root.holder.isMedia
        tip: "Zoom out (-)"
        enabled: root.holder.imageLoaded && !root.holder.cropActive
        onClicked: root.holder.zoomOut()
        Icon { names: ["zoom-out"]; size: 18; anchors.centerIn: parent }
      }
      IconBtn {
        present: !root.holder.isMedia
        tip: "Zoom in (+)"
        enabled: root.holder.imageLoaded && !root.holder.cropActive
        onClicked: root.holder.zoomIn()
        Icon { names: ["zoom-in"]; size: 18; anchors.centerIn: parent }
      }
      // Photos keep the top-bar fullscreen control because they have no
      // seek lane; video owns the same verb in its transport. The glyph
      // follows the live compositor state, not the last click.
      IconBtn {
        present: !root.holder.isMedia
        tip: root.holder.fullscreen ? "Leave fullscreen (F)" : "Fullscreen (F)"
        onClicked: root.holder.toggleFullscreen()
        Icon {
          names: root.holder.fullscreen ? ["minimize"] : ["maximize"]
          size: 18
          anchors.centerIn: parent
        }
      }
      IconBtn {
        present: !root.holder.isMedia
        tip: "Reset view (R)"
        enabled: root.holder.imageLoaded && root.holder.viewModified && !root.holder.cropActive
        onClicked: root.holder.resetViewFit()
        Icon { names: ["update"]; size: 18; anchors.centerIn: parent }
      }

      ToolDivider { present: !root.holder.isMedia }

      // The strip is a browsing aid, so it sits with the other navigation
      // controls rather than with the session toggles on the right.
      IconBtn {
        tip: root.holder.annotateSession
          ? "Image strip is unavailable while annotating"
          : !root.holder.stripAvailable
            ? (root.holder.isMedia ? "No other media in this folder" : "No other images in this folder")
            : (root.holder.stripOpen ? "Hide file strip" : "File strip")
        active: root.holder.stripOpen && root.holder.stripAvailable
        enabled: root.holder.hasFile && root.holder.stripAvailable && !root.holder.cropActive
        onClicked: root.holder.toggleStrip()
        Icon {
          name: "grid"
          size: 18
          anchors.centerIn: parent
          colorKey: parent.active ? "accent" : "foreground_0"
        }
      }
      // Slideshow. A click opens its settings while idle and stops a
      // running show; a right click always opens the settings.
      IconBtn {
        id: slideBtn

        present: !root.holder.isMedia
        tip: root.holder.annotateSession
          ? "Slideshow is unavailable while annotating"
          : !root.holder.slideActive && root.holder.slideFolder === ""
            && !root.holder.otherImageAvailable
            ? "No other images in this folder"
            : root.holder.slideActive ? "Stop slideshow" : "Slideshow"
        enabled: root.holder.slideAvailable
        active: root.holder.slideOpen || root.holder.slideActive
        onClicked: {
          if (root.holder.slideActive) root.holder.stopSlideshow()
          else root.holder.slideOpen = !root.holder.slideOpen
        }
        onRightClicked: {
          if (!root.holder.annotateSession) root.holder.slideOpen = !root.holder.slideOpen
        }
        Icon {
          names: [root.holder.slideActive ? "pause" : "images"]
          size: 18
          anchors.centerIn: parent
          colorKey: parent.active ? "accent" : "foreground_0"
        }
      }

      Item { Layout.fillWidth: true }

      IconBtn {
        id: imageEditBtn

        present: !root.holder.isMedia
        tip: root.holder.editMode
          ? (root.holder.hasEdits() ? "Done editing (Ctrl+E) — middle-click resets"
            : "Done editing (Ctrl+E)")
          : (root.holder.hasFile && root.holder.hasEdits()
            ? "Edit image (Ctrl+E) — middle-click resets" : "Edit image (Ctrl+E)")
        active: root.holder.editMode
        enabled: root.holder.imageLoaded && !root.holder.exportBusy
        onClicked: root.holder.toggleEdit()
        // Middle-click is the quick exit for an open session: clear the
        // document's effects and put the dock away, so the next click on
        // Edit starts from a clean panel. With the dock closed it still
        // resets in place without reopening the panel.
        onMiddleClicked: {
          if (root.holder.hasFile && root.holder.hasEdits()) root.holder.resetAllEdits()
          if (root.holder.editMode) root.holder.toggleEdit()
        }
        AccentIcon {
          name: "pencil"
          size: 18
          anchors.centerIn: parent
          accent: imageEditBtn.active || (root.holder.hasFile && root.holder.hasEdits())
        }
      }
      IconBtn {
        id: videoEditBtn

        // Colour adjustments need a picture to grade: an audio file has
        // no dock to open, so the control stays out of its toolbar
        // instead of sitting there disabled under a video label.
        present: root.holder.isMedia && root.playback.item?.hasVideo === true
        tip: root.playback.item?.effectsApplied === true
          ? "Video adjustments (Ctrl+E) — middle-click resets"
          : "Video adjustments (Ctrl+E)"
        active: root.playback.item?.adjustmentsOpen === true
        enabled: root.playback.item?.canAdjust === true
        onClicked: root.holder.toggleVideoAdjustments()
        // The video twin of imageEditBtn: markup and a grade survive the
        // dock closing, so the glyph keeps the accent, and a middle click
        // resets both effect classes in place.
        onMiddleClicked: {
          const playback = root.playback.item
          if (!playback) return
          if (playback.effectsApplied === true) playback.resetEffects()
          // The same quick exit as the photo Edit control: a reset while
          // the dock is open also closes it.
          if (playback.adjustmentsOpen === true) playback.adjustmentsOpen = false
        }
        AccentIcon {
          name: "settings-general"
          size: 18
          anchors.centerIn: parent
          accent: videoEditBtn.active || root.playback.item?.effectsApplied === true
        }
      }
      IconBtn {
        tip: root.holder.infoOpen ? "Hide file info (I)" : "File info (I)"
        active: root.holder.infoOpen && root.holder.hasFile
        enabled: root.holder.hasFile
        onClicked: root.holder.toggleInfo()
        Icon {
          name: "info"
          size: 18
          anchors.centerIn: parent
          colorKey: parent.active ? "accent" : "foreground_0"
        }
      }

      ToolDivider {}

      // Auto-hide is an opt-in for windowed use; fullscreen always reveals
      // on edge hover. The closed eye is the auto-hiding state.
      IconBtn {
        tip: root.holder.autoHideChrome ? "Keep bars visible (Ctrl+H)"
          : "Auto-hide bars (Ctrl+H)"
        active: root.holder.autoHideChrome
        onClicked: root.holder.autoHideChrome = !root.holder.autoHideChrome
        Icon {
          // The shipped eye pair is part of the recolorable set, so use
          // the single-name path: the `names` fallback chain bypasses
          // Icons.url and would leave the active glyph foreground-colored.
          name: root.holder.autoHideChrome ? "eye-closed" : "eye"
          size: 18
          anchors.centerIn: parent
          colorKey: parent.active ? "accent" : "foreground_0"
        }
      }

      // The welcome page is a destination, not a transient state, so Home
      // owns the last section rather than sitting among the view toggles.
      ToolDivider {}
      IconBtn {
        tip: "Home"
        enabled: root.holder.hasFile && !root.holder.exportBusy && !root.holder.annotateSession
        onClicked: root.holder.requestHome()
        Icon { names: ["home"]; size: 18; anchors.centerIn: parent }
      }
    }
  }

  // Cast from the underside of the toolbar. A sibling at z 5.5 sits above
  // the open docks (z 5) but below the toolbar itself (z 6), so the docks
  // receive the shade while the bar stays clean.
  RectangularShadow {
    x: toolbar.x
    y: toolbar.y + toolbar.height - 1
    width: toolbar.width
    height: 1
    visible: root.holder.topbarShown
    color: "#5c000000"
    blur: 18
    spread: 1
    z: 5.5
  }

  // ---- status bar ----
  //
  // Full width and pinned to the bottom. It is solid like the toolbar, but
  // deliberately has no shadow of its own: the bottom edge of the window
  // already closes the composition. It only appears once a picture exists,
  // so opening the viewer slides it up from below instead of showing an
  // empty strip on the welcome screen.
  // The slot is anchored to the window's bottom; only the strip inside it
  // carries the reveal offset. Putting the offset on a bottom-bound y made
  // every window resize animate the bar toward the new height, so it
  // visibly detached from the bottom edge and caught up a moment later.
  Item {
    id: statusbarSlot

    visible: !root.holder.isMedia
    anchors.left: parent.left
    anchors.right: parent.right
    anchors.bottom: parent.bottom
    height: root.holder.statusBarH
    z: 6

    Rectangle {
      id: statusbar

      anchors.left: parent.left
      anchors.right: parent.right
      height: parent.height
      y: root.holder.statusbarShown ? 0 : height + 2
      color: Ui.solid("background_0")

      Behavior on y {
        enabled: root.holder.animOn
        NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
      }

      HoverHandler {
        onHoveredChanged: root.holder.statusbarHovered = hovered
      }

      Rectangle {
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: parent.top
        height: 1
        color: Ui.tint("foreground_0", 0.14)
      }

      // The bar owns its whole rect: a drag begun on its empty area must not
      // reach the pan surface under the window. Nothing later in this stack
      // is a control, so the catcher can cover all of it.
      MouseArea {
        anchors.fill: parent
        acceptedButtons: Qt.AllButtons
        onWheel: function(wheel) { wheel.accepted = true }
      }

      RowLayout {
        id: statusRow

        anchors.fill: parent
        anchors.leftMargin: 14
        anchors.rightMargin: 14
        spacing: 10

        // The file's own facts stay on the left: the name, then the size and
        // its place in the folder, each with its own icon. A faint dot
        // between each pair keeps a long name from reading as part of the
        // size. This is a layout, not a plain Row: the shared line height
        // comes from the icons too, so every item sits on the centre line.
        RowLayout {
          spacing: 8
          Layout.alignment: Qt.AlignVCenter

          StatusReading {
            glyph: "file"
            value: root.holder.currentFileName
            separator: false
            maxTextWidth: root.holder.win.width * 0.35
          }

          StatusReading {
            glyph: "package"
            value: root.holder.fileSizeText
            tone: 0.58
          }

          StatusReading {
            glyph: "file-folder"
            value: root.holder.filePositionText
            tone: 0.58
          }
        }

        Item { Layout.fillWidth: true }

        // The view's readings sit on the right: resolution and zoom.
        Row {
          spacing: 9
          Layout.alignment: Qt.AlignVCenter

          StatusReading {
            glyph: "crop"
            value: root.holder.dimensionsText
            separator: false
          }

          // While the picture loads, the zoom reading's slot
          // belongs to the busy glyph: the percentage would only
          // be measuring a fit that has not landed yet.
          Row {
            spacing: 6
            visible: root.holder._imageLoading
            anchors.verticalCenter: parent.verticalCenter

            Rectangle {
              width: 4
              height: 4
              radius: 2
              anchors.verticalCenter: parent.verticalCenter
              visible: root.holder.dimensionsText !== ""
              color: Ui.tint("foreground_0", 0.28)
            }

            BusySpinner {
              size: 13
              opacity: 0.62
              anchors.verticalCenter: parent.verticalCenter
              // A genuine busy indicator, not decoration: it
              // turns at its set pace even with shell animations
              // off (BusySpinner's documented exemption).
              running: root.holder._imageLoading
            }
          }

          StatusReading {
            glyph: "search"
            show: !root.holder._imageLoading
            value: Format.percent(root.holder.viewScale)
            separator: root.holder.dimensionsText !== ""
          }
        }
      }
    }
  }
}
