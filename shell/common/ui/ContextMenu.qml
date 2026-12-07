pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Effects
import Quickshell.Widgets
import qs.common
import "ContextMenuPlace.js" as Place

// One shared context menu: the card, the rows, the placement and the pointer
// behavior that every right-click menu in the tree uses - the wallpaper's, the
// image viewer's, the canvas's and the tray's DBusMenu. It exists because
// those had grown copies of the same card with slightly different rhythms; the
// rows, their height, the space between them and the card's padding are now
// one implementation, so a menu cannot look like a stranger to the others.
//
// The type knows nothing about what a row DOES. A caller maps whatever it has
// (a wallpaper action, a viewer action, a canvas command, a DBusMenu entry)
// into the record shape below and handles `activated(entry)`, so the menu is
// usable for a static list and for a remote menu without growing two modes.
//
// The type owns the interaction: open/close, the motion-policy fade, point or
// anchor placement clamped inside `boundWidth` / `boundHeight`, wheel
// containment and activation. A surface-backed host adds the screen claim,
// outside-click net, focus scope and screen geometry on top of that.
//
//   { label: "...",              // the row's text
//     icon: "image",             // themed icon name (optional)
//     iconSource: "file://...",  // image URL instead of a themed name (optional)
//     enabled: false,            // dimmed, blocked cursor, click refused (default: true)
//     separator: true,           // a hairline divider with its own breathing
//                                // instead of a row (default: false)
//     indicator: "check",        // "check" | "radio" | "" - a leading indicator column
//     checked: true,             // fills the indicator
//     partial: true,             // a dash instead of a check (check indicators)
//     hasChildren: true,         // trailing chevron
//     payload: <anything> }      // handed back untouched through `activated`
//
// Scrolling: `maxHeight` caps the visible rows (0 = the whole list). A menu
// that can outgrow the screen - the tray's, whose remote entries are the
// application's business - sets it and gets a flickable; the rest do not and
// pay nothing for it.
Item {
  id: root

  // Rows, in the order they draw. See the record shape above.
  property var entries: []

  property bool open: false
  // Top-left of the card in the bounds' coordinates, for "point" placement.
  property point point: Qt.point(-1, -1)
  // "point" starts at `point`; "anchor" hangs off `anchorRect`.
  property string placement: "point"
  // { x, y, width, height } in the bounds' coordinates.
  property var anchorRect: null
  property string preferred: "bottom"
  property string align: "center"
  property int gap: 6
  property int edge: Ui.s
  // The size the card must stay inside. Defaults to the parent, but a
  // surface-backed host binds the screen so the first pre-configure frame is
  // already placed correctly.
  property real boundWidth: root.parent !== null ? root.parent.width : 0
  property real boundHeight: root.parent !== null ? root.parent.height : 0
  // Close before emitting `activated`. The tray keeps its submenu stack open
  // after a parent row and opts out.
  property bool autoClose: true

  signal closed()

  readonly property bool hasEntries: root.entries !== null
    && root.entries !== undefined && root.entries.length > 0

  // The shared compact rhythm. The row height leaves a 12px label and a 16px
  // glyph a little air above and below, and the gap keeps one row's hover fill
  // off its neighbour's edge.
  property int rowHeight: Ui.menuRowH
  property int rowGap: Ui.menuRowGap
  // Inset from the card's edge to the rows, and from the card's edge to the
  // row's own content.
  property int padding: Ui.menuPad
  property int rowPadding: Ui.m
  // A separator is a hairline with its own breathing: the row gap alone leaves
  // it flush against the neighbouring hover fills. The line centers in this
  // box and stays `separatorInset` off each side, so a divider reads as a
  // break between groups rather than another row.
  property int separatorHeight: Ui.menuSepH
  property int separatorInset: root.rowPadding

  // Rows taller than this are scrolled (0 = no cap).
  property int maxHeight: 0

  // The visible scroll offset. Writable so a caller that swaps the whole list
  // - the tray's submenu stack - can put the new level back at the top.
  property alias contentY: flick.contentY

  // A row was clicked. `entry` is the record it came from, untouched, so the
  // caller dispatches on its own field rather than on an index that a re-mapped
  // list can invalidate between the click and the handler.
  signal activated(var entry)

  // The rows' own size. Width follows the widest row and height the sum, so a
  // caller that does not set a size gets a card that fits its content - and one
  // that does set a width still gets the rows stretched to fill it.
  // A text advance is fractional. Truncating the widest row's implicit width
  // left that row wider than the Flickable viewport, so its right hover border
  // was clipped off the card. Round up: an integer card that holds every row.
  readonly property int contentWidth: Math.ceil(menuCol.implicitWidth)
  readonly property int contentHeight: menuCol.implicitHeight
  readonly property int shownHeight: root.maxHeight > 0
    ? Math.min(root.contentHeight, root.maxHeight) : root.contentHeight

  readonly property var _placeResult: {
    return Place.place({
      mode: root.placement,
      point: { x: root.point.x, y: root.point.y },
      anchor: root.anchorRect,
      bounds: { width: root.boundWidth, height: root.boundHeight },
      size: { width: root.width, height: root.height },
      preferred: root.preferred,
      align: root.align,
      gap: root.gap,
      edge: root.edge
    })
  }

  // The card owns its fade instead of a consumer Behavior. Starting at zero
  // keeps a closed menu from painting while its first layout settles.
  property real _fadeOpacity: 0
  NumberAnimation {
    id: fade
    target: root
    property: "_fadeOpacity"
    duration: Ui.fastMs
    easing.type: Easing.OutCubic
  }

  function _syncOpen() {
    const wanted = root.open && root.hasEntries
    fade.stop()
    if (!MotionPolicy.enabled) {
      root._fadeOpacity = wanted ? 1 : 0
      return
    }
    fade.from = root._fadeOpacity
    fade.to = wanted ? 1 : 0
    fade.start()
  }

  // The one guard every activation goes through, so a disabled or separator
  // record can never fire a consumer action even if it is reached by keyboard
  // or by a test helper.
  function activate(entry) {
    if (!entry || entry.separator === true || entry.enabled === false) return false
    if (root.autoClose) root.close()
    root.activated(entry)
    return true
  }

  function close() {
    if (!root.open) return
    root.open = false
    root.closed()
  }

  function openAt(x, y) {
    root.placement = "point"
    root.point = Qt.point(x, y)
    root.open = true
  }

  function openFor(rect) {
    root.placement = "anchor"
    root.anchorRect = rect
    root.open = true
  }

  onOpenChanged: root._syncOpen()
  onEntriesChanged: root._syncOpen()
  Component.onCompleted: root._syncOpen()

  opacity: root._fadeOpacity
  visible: (root.open && root.hasEntries) || root._fadeOpacity > 0.001

  implicitWidth: root.contentWidth + 2 * root.padding
  implicitHeight: root.shownHeight + 2 * root.padding
  width: implicitWidth
  height: implicitHeight
  x: root._placeResult.x
  y: root._placeResult.y

  // A slight drop shadow lifts the card off whatever sits behind it, giving
  // the menu the volume a flat rectangle lacks. It is a sibling of the card
  // rather than a child: the card clips its children and paints its own
  // surface beneath them, so a child shadow would be clipped and drawn over
  // the card. Declared first so it paints behind the card.
  RectangularShadow {
    anchors.fill: card

    radius: RoundingPolicy.radius
    color: "#66000000"
    // Pixels, not a fraction, so the halo does not grow with the card as
    // its rows change.
    blur: 10
    spread: 1
    offset: ({ x: 0, y: 2 })
  }

  // A capped list owns the wheel; an uncapped card must not leak it to the
  // canvas or image underneath. The Flickable receives it when interactive.
  WheelHandler {
    onWheel: wheel => {
      if (!flick.interactive) wheel.accepted = true
    }
  }

  Card {
    id: card

    objectName: "contextMenuCard"
    anchors.fill: parent

    // A pointer menu is a hairline over the desktop rather than a framed panel:
    // the shared card's 2px edge reads as a box on a surface this small, so the
    // edge here is the 1px faint token every other one in the shell uses.
    border.width: 1

    Flickable {
      id: flick

      objectName: "contextMenuFlick"
      anchors.fill: parent
      anchors.margins: root.padding
      contentWidth: width
      contentHeight: menuCol.implicitHeight
      boundsBehavior: Flickable.StopAtBounds
      clip: true
      // A capped list drags; an uncapped one is exactly as tall as its rows, so
      // there is nothing to drag and the pointer belongs to the rows.
      interactive: root.maxHeight > 0 && root.contentHeight > root.shownHeight

      Column {
        id: menuCol

        width: flick.width
        spacing: root.rowGap

        Repeater {
          model: root.entries

          delegate: Item {
            id: entryRow

            required property var modelData

            objectName: entryRow.isSeparator ? "contextMenuSeparator" : "contextMenuRow"
            readonly property bool isSeparator: modelData.separator === true
            readonly property bool rowEnabled: modelData.enabled !== false
            readonly property string iconName: String(modelData.icon ?? "")
            readonly property string iconSource: String(modelData.iconSource ?? "")
            readonly property bool hasIcon: entryRow.iconName !== "" || entryRow.iconSource !== ""
            readonly property string indicator: String(modelData.indicator ?? "")
            readonly property bool checked: modelData.checked === true
            readonly property bool partial: modelData.partial === true
            readonly property bool hasChildren: modelData.hasChildren === true

            implicitWidth: entryContent.implicitWidth + 2 * root.rowPadding
            // At least as wide as its own content, and as wide as the column
            // when a caller stretches the card. The max() is what keeps this
            // off a binding loop: a row may grow to the column, never shrink to
            // it, so the column's implicit width stays the widest row's
            // intrinsic width and the card sizes from that. A plain
            // `width: menuCol.width` closes the circle (card width <- column
            // implicit width <- row width <- card width) and Qt breaks it by
            // leaving the list 0x0 - a card with no rows in it.
            width: Math.max(entryRow.implicitWidth, menuCol.width)
            height: entryRow.isSeparator ? root.separatorHeight : root.rowHeight

            // A divider is not a row: it takes no hover fill, no cursor and no
            // click, and drawing it at one pixel keeps a long menu's groups from
            // reading as gaps in a list. Its own box carries the breathing and
            // its side inset keeps the hairline clear of the card's edge.
            Rectangle {
              objectName: "contextMenuSeparatorLine"
              anchors.left: parent.left
              anchors.right: parent.right
              anchors.leftMargin: root.separatorInset
              anchors.rightMargin: root.separatorInset
              anchors.verticalCenter: parent.verticalCenter
              visible: entryRow.isSeparator
              height: 1
              radius: RoundingPolicy.radius
              color: Ui.solid("background_3")
              opacity: 0.7
            }

            Rectangle {
              objectName: "contextMenuRowFill"
              anchors.fill: parent
              visible: !entryRow.isSeparator
              // The hover fill is a row's own chrome, so it follows the same
              // rounding as the card it sits in (Qt clamps it to half the row).
              radius: RoundingPolicy.radius
              color: Ui.tint("foreground_0", 0.07)
              // A pointer menu has no keyboard cursor, so the hovered row is
              // the one the cursor is on. It wears the same 1px edge the menu's
              // focus bar carries, so a highlighted row reads the same whether
              // it was reached by a key or by the pointer.
              border.width: 1
              border.color: Ui.solid("background_3")
              opacity: rowMa.containsMouse && entryRow.rowEnabled ? 1 : 0
            }

            // One row of content: optional indicator, optional icon, label,
            // optional chevron. The optional columns are hidden rather than
            // zero-width, because a positioner skips hidden items - a zero-width
            // column would still take its share of the spacing.
            Row {
              id: entryContent

              visible: !entryRow.isSeparator
              anchors.left: parent.left
              anchors.right: parent.right
              anchors.leftMargin: root.rowPadding
              anchors.rightMargin: root.rowPadding
              anchors.verticalCenter: parent.verticalCenter
              spacing: 9
              // Dimming rides the whole row, so the glyph and the label stay one
              // weight instead of the icon reading brighter than its word.
              opacity: entryRow.rowEnabled ? 1 : Ui.disabledOpacity

              // Indicator column (check / radio).
              Item {
                visible: entryRow.indicator !== ""
                width: 16
                height: 16

                Rectangle {
                  anchors.centerIn: parent
                  visible: entryRow.indicator === "radio"
                  width: 12
                  height: 12
                  radius: RoundingPolicy.radius
                  color: "transparent"
                  border.width: 1
                  border.color: Ui.solid("foreground_0")
                  opacity: entryRow.checked ? 1 : 0.7
                }

                Rectangle {
                  anchors.centerIn: parent
                  visible: entryRow.indicator === "radio" && entryRow.checked
                  width: 6
                  height: 6
                  radius: RoundingPolicy.radius
                  color: Ui.solid("foreground_0")
                }

                Rectangle {
                  anchors.centerIn: parent
                  visible: entryRow.indicator === "check"
                  width: 12
                  height: 12
                  radius: RoundingPolicy.radius
                  color: "transparent"
                  border.width: 1
                  border.color: Ui.solid("foreground_0")
                  opacity: 0.7
                }

                Title {
                  level: 5
                  anchors.centerIn: parent
                  visible: entryRow.indicator === "check" && entryRow.checked
                  text: entryRow.partial ? "–" : "✓"
                  color: Ui.solid("foreground_0")
                }
              }

              // Icon column: a themed glyph, or the image URL a remote menu
              // hands over.
              Item {
                visible: entryRow.hasIcon
                width: 16
                height: 16

                Icon {
                  anchors.centerIn: parent
                  visible: entryRow.iconName !== ""
                  name: entryRow.iconName
                  size: 16
                }

                IconImage {
                  id: entryIcon
                  property bool _painted: false
                  anchors.centerIn: parent
                  // First paint waits for the decoded frame; the latch then keeps
                  // the retained raster visible across later source swaps.
                  visible: entryRow.iconSource !== ""
                    && (status === Image.Ready || _painted)
                  width: 16
                  height: 16
                  asynchronous: true
                  // retain/cache are backing-Image properties (IconImage's
                  // documented extension point), not exposed on IconImage itself.
                  backer.retainWhileLoading: true
                  backer.cache: true
                  onStatusChanged: if (status === Image.Ready) entryIcon._painted = true
                  // A DBusMenu icon is an Image.source-ready URL (theme-resolved
                  // or embedded png data), so it needs no themed-name lookup.
                  source: entryRow.iconSource
                }
              }

              Text {
                anchors.verticalCenter: parent.verticalCenter
                text: String(entryRow.modelData.label ?? "")
                color: Ui.solid("foreground_0")
                font.pixelSize: Ui.fontM
                font.family: Ui.fontFamily
              }

              // Submenu chevron.
              Text {
                anchors.verticalCenter: parent.verticalCenter
                visible: entryRow.hasChildren
                text: "›"
                color: Ui.solid("foreground_0")
                opacity: 0.6
                font.pixelSize: Ui.fontM
                font.family: Ui.fontFamily
              }
            }

            MouseArea {
              id: rowMa

              anchors.fill: parent
              hoverEnabled: true
              // A dimmed row still answers the pointer, so the cursor can say
              // why: the blocked cursor over a row that would do nothing reads
              // as "not available" rather than as a dead click. A divider gets
              // the plain arrow, since it is neither.
              cursorShape: entryRow.isSeparator ? Qt.ArrowCursor
                : (entryRow.rowEnabled ? Qt.PointingHandCursor : Qt.ForbiddenCursor)
              onClicked: root.activate(entryRow.modelData)
            }
          }
        }
      }
    }
  }
}
