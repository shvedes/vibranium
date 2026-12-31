pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Effects
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Context 1.0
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
// { label: "...", // the row's text
// shortcut: "Ctrl+S", // trailing muted shortcut text (optional)
// icon: "image", // themed icon name (optional)
// iconSource: "file://...", // image URL instead of a themed name (optional)
// swatch: "#e03131", // live color chip in the icon slot (optional)
// enabled: false, // dimmed, blocked cursor, click refused (default: true)
// disabledTip: "...", // why it is refused, shown while hovered (optional)
// separator: true, // a hairline divider with its own breathing
// // instead of a row (default: false)
// indicator: "check", // "check" | "radio" | "" - a leading indicator column
// checked: true, // fills the indicator
// partial: true, // a dash instead of a check (check indicators)
// hasChildren: true, // trailing chevron (implied by `cascade`)
// cascade: [ {...},... ], // nested entries shown in a hovered cascade
// // (aliases: `children`, `submenu`; optional)
// payload: <anything> } // handed back untouched through `activated`
//
// A non-empty `cascade` opens a nested ContextMenu on the row's right after
// `cascadeHoverMs`. Nested entries use the same record shape. An entry with
// `hasChildren` but no nested records keeps the chevron and emits `activated`,
// which lets a remote menu supply its children before opening it.
//
// Scrolling: `maxHeight` caps the visible rows (0 = the whole list). A menu
// that can outgrow the screen - the tray's, whose remote entries are the
// application's business - sets it and gets a flickable; the rest do not and
// pay nothing for it.
//
// ACTIVATION CONTRACT (identical in ContextMenu and Dropdown)
// Activation emits `activated(entry)` first, while the surface is still
// open, and closes only afterwards. The trailing close is guarded: the
// opener captures its open-generation and anchor before the emit, and
// closes after it only if the generation is unchanged, the surface is
// still open, and the anchor is the same. A handler may therefore close
// the surface itself, or synchronously re-open/re-anchor it (close then
// open, or an explicit openAt/openFor/show), without a trailing close
// killing the new presentation; doing nothing closes as before. Merely
// reassigning the same anchor while already open is not a re-open: close
// first, or re-anchor, to keep the surface up. On the auto-close path
// `closed` therefore always follows `activated`.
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
  // Close after emitting `activated`, subject to the generation guard in
  // the header. The tray keeps its submenu stack open after a parent row
  // and opts out.
  property bool autoClose: true
  // Hover delay for a nested cascade. The shared default is deliberately short.
  property int cascadeHoverMs: 100

  signal closed()

  readonly property bool hasEntries: root.entries !== null
    && root.entries !== undefined && root.entries.length > 0
  readonly property bool _shown: root.open && root.hasEntries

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
  // Floor for the card width: an anchored menu never presents narrower
  // than the control it hangs off, but wider entries still widen it (up
  // to the bounds). The default keeps even a short menu (or a
  // single-entry cascade) at a full-size card instead of collapsing
  // to its widest label.
  property real minWidth: 190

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
  // Measure intrinsic widths separately so a cascade can shrink its rendered
  // rows to the available space and grow again when space becomes available.
  readonly property int contentWidth: {
    let widest = 0
    for (const row of menuCol.children) widest = Math.max(widest, row.implicitWidth)
    return Math.ceil(widest)
  }
  readonly property int contentHeight: menuCol.implicitHeight
  readonly property int shownHeight: root.maxHeight > 0
    ? Math.min(root.contentHeight, root.maxHeight) : root.contentHeight

  // Bumped on every transition to open and on every explicit re-anchor
  // while open (openAt/openFor). The activation guard compares it across
  // the `activated` emit: a handler that re-opened or re-anchored moved it,
  // so the trailing close must not fire.
  property int _openGeneration: 0

  function _anchorSnapshot() {
    const a = root.anchorRect
    return ({
      placement: root.placement,
      pointX: root.point ? root.point.x : 0,
      pointY: root.point ? root.point.y : 0,
      hasAnchor: a !== null && a !== undefined,
      anchorX: a ? Number(a.x) || 0 : 0,
      anchorY: a ? Number(a.y) || 0 : 0,
      anchorW: a ? Number(a.width) || 0 : 0,
      anchorH: a ? Number(a.height) || 0 : 0,
      // A handler that opens a cascade is presenting something new too:
      // the trailing close must not take it down either.
      cascadeOpen: root._cascadeOpen,
      cascadeOwner: root._cascadeOwner
    })
  }

  function _sameAnchor(s) {
    const now = root._anchorSnapshot()
    return now.placement === s.placement
      && now.pointX === s.pointX && now.pointY === s.pointY
      && now.hasAnchor === s.hasAnchor
      && now.anchorX === s.anchorX && now.anchorY === s.anchorY
      && now.anchorW === s.anchorW && now.anchorH === s.anchorH
      && now.cascadeOpen === s.cascadeOpen
      && now.cascadeOwner === s.cascadeOwner
  }

  function _isUnchanged(generation, snapshot) {
    return root.open && generation === root._openGeneration
      && root._sameAnchor(snapshot)
  }

  function _closeIfUnchanged(generation, snapshot) {
    if (root._isUnchanged(generation, snapshot)) root.close()
  }

  // Internal placement override used by recursive cascades. Normal menus use
  // ContextMenuPlace; a cascade already receives its clamped local origin.
  property var _placeOverride: null
  property point _boundsOrigin: Qt.point(root.x, root.y)
  property var _ancestorBounds: null

  // The hovered row's entries and geometry. Cascade placement works in the
  // window's coordinates and is converted back to the parent's coordinates.
  property bool _cascadeOpen: false
  property var _cascadeEntries: []
  property var _cascadeOwner: null
  property var _cascadePendingRow: null
  property var _hoveredRow: null
  readonly property bool pointerInside: menuHover.hovered

  // Aliases are intentionally record-level: consumers can map a native tree,
  // a DBus tree or their own action table without a wrapper type. QML hands
  // nested QVariantLists to JS, which are array-like but not Array.isArray.
  function _asList(value) {
    if (value === null || value === undefined) return []
    if (Array.isArray(value)) return value
    if (typeof value !== "object" || value.length === undefined) return []
    const out = []
    const len = Number(value.length) || 0
    for (let i = 0; i < len; i++) out.push(value[i])
    return out
  }

  function _entryCascade(entry) {
    if (entry === null || entry === undefined) return []
    if (entry.cascade !== null && entry.cascade !== undefined
        && _asList(entry.cascade).length > 0) return _asList(entry.cascade)
    if (entry.children !== null && entry.children !== undefined
        && _asList(entry.children).length > 0) return _asList(entry.children)
    if (entry.submenu !== null && entry.submenu !== undefined
        && _asList(entry.submenu).length > 0) return _asList(entry.submenu)
    if (entry.childEntries !== null && entry.childEntries !== undefined
        && _asList(entry.childEntries).length > 0) return _asList(entry.childEntries)
    return []
  }

  function _hasCascade(entry) {
    if (entry === null || entry === undefined) return false
    return root._entryCascade(entry).length > 0
  }

  function _canOpenCascade(entry) {
    if (entry === null || entry === undefined) return false
    if (entry.separator === true || entry.enabled === false) return false
    return root._hasCascade(entry)
  }

  function _sameEntry(a, b) {
    if (a === b) return true
    if (a === null || a === undefined || b === null || b === undefined) return false
    if (a.payload !== null && a.payload !== undefined
        && b.payload !== null && b.payload !== undefined
        && a.payload === b.payload) return true
    return String(a.label ?? "") === String(b.label ?? "")
      && String(a.icon ?? "") === String(b.icon ?? "")
      && String(a.iconSource ?? "") === String(b.iconSource ?? "")
  }

  function _findRow(entry) {
    const rows = []
    function walk(item) {
      if (item === null || item === undefined) return
      if (item.objectName === "contextMenuRow" && root._sameEntry(item.modelData, entry)) rows.push(item)
      const kids = item.children || []
      for (let i = 0; i < kids.length; i++) walk(kids[i])
    }
    walk(menuCol)
    return rows.length > 0 ? rows[0] : null
  }

  function _cancelCascadeOpen() {
    if (_cascadeOpenTimer !== null && _cascadeOpenTimer !== undefined) _cascadeOpenTimer.stop()
    _cascadePendingRow = null
  }

  function _cancelCascadeClose() {
    if (_cascadeCloseTimer !== null && _cascadeCloseTimer !== undefined) _cascadeCloseTimer.stop()
  }

  function _closeCascade() {
    _cancelCascadeOpen()
    _cancelCascadeClose()
    _cascadeOpen = false
    _cascadeEntries = []
    _cascadeOwner = null
  }

  function _openCascade(row) {
    if (row === null || row === undefined || !root._canOpenCascade(row.modelData)) return false
    _cancelCascadeOpen()
    _cancelCascadeClose()
    _cascadeEntries = root._entryCascade(row.modelData).slice()
    _cascadeOwner = row
    _cascadeOpen = true
    return true
  }

  function _scheduleCascade(row) {
    _cancelCascadeOpen()
    _cancelCascadeClose()
    if (row === null || row === undefined || !root._canOpenCascade(row.modelData)) {
      root._closeCascade()
      return
    }
    if (_cascadeOpen && _cascadeOwner === row) return
    if (_cascadeOpen && _cascadeOwner !== row) root._closeCascade()
    _cascadePendingRow = row
    _cascadeOpenTimer.interval = Math.max(0, root.cascadeHoverMs)
    _cascadeOpenTimer.start()
  }

  function _scheduleCascadeClose() {
    _cancelCascadeOpen()
    if (!_cascadeOpen) return
    _cascadeCloseTimer.restart()
  }

  function _cascadeChildPointerInside(): bool {
    if (cascadeLoader.item === null || cascadeLoader.item === undefined) return false
    const item = cascadeLoader.item
    if (item.pointerInside) return true
    if (typeof item._cascadeChildPointerInside === "function") return item._cascadeChildPointerInside()
    return false
  }

  function _onCascadePointerInside(inside) {
    if (inside) root._cancelCascadeClose()
    else root._scheduleCascadeClose()
  }

  function _cascadeActivated(entry) {
    const generation = root._openGeneration
    const snapshot = root._anchorSnapshot()
    root.activated(entry)
    if (!root._isUnchanged(generation, snapshot)) return
    if (root.autoClose) root.close()
    else root._closeCascade()
  }

  function _onRowEntered(row) {
    _hoveredRow = row
    root._cancelCascadeClose()
    root._scheduleCascade(row)
  }

  function _onRowExited(row) {
    if (_hoveredRow === row) _hoveredRow = null
    if (_cascadePendingRow === row) root._cancelCascadeOpen()
    if (_cascadeOwner === row) root._scheduleCascadeClose()
  }

  readonly property var _cascadeSize: {
    const item = cascadeLoader.item
    if (item === null || item === undefined) return ({ width: 0, height: 0 })
    return ({ width: Math.max(item.implicitWidth, item.minWidth),
      height: item.implicitHeight })
  }

  readonly property var _cascadeRenderedPlace: {
    const rowY = root._cascadeOwner
      ? flick.y + menuCol.y + root._cascadeOwner.y - flick.contentY : 0
    return Place.cascadePlace({
      parent: { x: root._boundsOrigin.x, y: root._boundsOrigin.y,
        width: root.width, height: root.height },
      ancestors: root._ancestorBounds,
      rowY: root._boundsOrigin.y + rowY,
      // Entry-to-entry alignment is the engine's contract: the
      // child card's first entry sits padding+border (the card's
      // 1px edge) below its top, so the engine aims that far
      // above the owner row's top.
      entryInset: root.padding + 1,
      size: root._cascadeSize,
      bounds: { width: root.boundWidth, height: root.boundHeight },
      edge: root.edge,
      gap: root.gap
    })
  }

  readonly property var _cascadeLocalPlace: {
    const p = root._cascadeRenderedPlace
    return ({ x: p.x - root._boundsOrigin.x, y: p.y - root._boundsOrigin.y })
  }

  readonly property var _placeResult: {
    if (root._placeOverride !== null && root._placeOverride !== undefined) {
      return ({
        x: Number(root._placeOverride.x) || 0,
        y: Number(root._placeOverride.y) || 0,
        side: "cascade"
      })
    }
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
    fade.stop()
    if (!MotionPolicy.enabled) {
      root._fadeOpacity = root._shown ? 1 : 0
      return
    }
    fade.from = root._fadeOpacity
    fade.to = root._shown ? 1 : 0
    // A plain fade both ways; dismissal is the quicker of the two
    // so a closed menu never lingers as a ghost over the surface.
    fade.duration = root._shown ? Ui.fastMs
      : Math.max(1, Math.round(Ui.fastMs * 0.5))
    fade.start()
  }

  // The one guard every activation goes through, so a disabled or separator
  // record can never fire a consumer action even if it is reached by keyboard
  // or by a test helper. An entry with its own cascade opens it instead of
  // emitting a leaf activation. A leaf emits first and closes after, under
  // the header's generation guard.
  function activate(entry) {
    if (!entry || entry.separator === true || entry.enabled === false) return false
    if (root._hasCascade(entry)) return root._openCascade(root._findRow(entry))
    const generation = root._openGeneration
    const snapshot = root._anchorSnapshot()
    root.activated(entry)
    if (root.autoClose) root._closeIfUnchanged(generation, snapshot)
    return true
  }

  function close() {
    if (!root.open) return
    root.open = false
    root._closeCascade()
    root.closed()
  }

  function openAt(x, y) {
    const wasOpen = root.open
    root.placement = "point"
    root.point = Qt.point(x, y)
    root.open = true
    // Already open: no onOpenChanged fires, so the re-anchor bumps the
    // generation itself (see the header contract).
    if (wasOpen) root._openGeneration++
  }

  function openFor(rect) {
    const wasOpen = root.open
    root.placement = "anchor"
    root.anchorRect = rect
    root.open = true
    if (wasOpen) root._openGeneration++
  }

  onOpenChanged: {
    if (root.open) {
      root._openGeneration++
      VbContext.contextMenu.openCount++
      return
    }
    VbContext.contextMenu.openCount = Math.max(0, VbContext.contextMenu.openCount - 1)
    root._closeCascade()
    root._hoveredRow = null
  }
  Component.onDestruction: {
    if (root.open)
      VbContext.contextMenu.openCount = Math.max(0, VbContext.contextMenu.openCount - 1)
  }
  onEntriesChanged: root._closeCascade()
  on_ShownChanged: root._syncOpen()
  Component.onCompleted: root._syncOpen()

  opacity: root._fadeOpacity
  visible: root._shown || root._fadeOpacity > 0.001

  implicitWidth: root.contentWidth + 2 * root.padding
  implicitHeight: root.shownHeight + 2 * root.padding
  // The card width follows the widest entry (never below `minWidth`) and
  // yields only to the bounds: placement may clamp the position, but a
  // card wider than its bounds would spill past the far edge no matter
  // where it starts. A cascade assigns this width itself (the renderer
  // clamps it to the space beside its parent), which still wins.
  readonly property real _fittedWidth: root.boundWidth > 0
    ? Math.min(Math.max(root.implicitWidth, root.minWidth),
        Math.max(0, root.boundWidth - 2 * root.edge))
    : Math.max(root.implicitWidth, root.minWidth)
  readonly property real _fittedHeight: root.boundHeight > 0
    ? Math.min(root.implicitHeight,
        Math.max(0, root.boundHeight - 2 * root.edge))
    : root.implicitHeight
  width: root._fittedWidth
  height: root._fittedHeight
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

  // The card stays hovered while its row MouseAreas receive the pointer.
  // Cascade parents use that state to keep the child open over its rows.
  HoverHandler {
    id: menuHover

    blocking: false
    onHoveredChanged: if (!hovered) root._scheduleCascadeClose()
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
      interactive: root.contentHeight > height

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
            readonly property string iconColor: String(modelData.iconColor ?? "")
            readonly property int iconRotation: Number(modelData.iconRotation) || 0
            readonly property string iconSource: String(modelData.iconSource ?? "")
            readonly property string swatch: String(modelData.swatch ?? "")
            readonly property bool hasSwatch: entryRow.swatch !== ""
            readonly property bool hasIcon: !entryRow.hasSwatch
              && (entryRow.iconName !== "" || entryRow.iconSource !== "")
            readonly property string indicator: String(modelData.indicator ?? "")
            readonly property string shortcut: String(modelData.shortcut ?? "")
            readonly property bool checked: modelData.checked === true
            readonly property bool partial: modelData.partial === true
            readonly property bool hasCascade: root._hasCascade(modelData)
            readonly property bool hasChildren: modelData.hasChildren === true || entryRow.hasCascade
            // The open child's resolved side is the only direction source. A
            // cascade that flips past the parent's left edge points back the
            // other way, and a geometry or ancestor change moves it with the
            // placement rather than through a second calculation.
            readonly property bool cascadeOpensLeft: root._cascadeOpen
              && root._cascadeOwner === entryRow
              && String(root._cascadeRenderedPlace.side) === "left"

            implicitWidth: entryRow.isSeparator ? 0 : entryContent.implicitWidth + 2 * root.rowPadding
            width: menuCol.width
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
              // The fill also stays lit while the pointer is in
              // this row's open cascade submenu: the row is still
              // the hovered branch even though the cursor left it.
              opacity: (rowMa.containsMouse
                  || (root._cascadeOpen && root._cascadeOwner === entryRow
                      && root._cascadeChildPointerInside()))
                && entryRow.rowEnabled ? 1 : 0
            }

            // One row of content: optional indicator, optional icon, label,
            // optional right-pinned shortcut text and chevron. The optional
            // columns are hidden rather than zero-width, because a positioner
            // skips hidden items - a zero-width column would still take its
            // share of the spacing. Absent shortcut and chevron contribute
            // exactly nothing to the measured width.
            Item {
              id: entryContent

              visible: !entryRow.isSeparator
              anchors.left: parent.left
              anchors.right: parent.right
              anchors.leftMargin: root.rowPadding
              anchors.rightMargin: root.rowPadding
              anchors.verticalCenter: parent.verticalCenter
              readonly property real leadingWidth: (entryRow.indicator !== "" ? indicatorColumn.width + leadingContent.spacing : 0)
                + (entryRow.hasSwatch ? swatchColumn.width + leadingContent.spacing : 0)
                + (entryRow.hasIcon ? iconColumn.width + leadingContent.spacing : 0)
              readonly property real trailingWidth: (entryRow.hasChildren
                  ? leadingContent.spacing + cascadeChevron.implicitWidth : 0)
                + (entryRow.shortcut !== ""
                  ? leadingContent.spacing + entryShortcut.implicitWidth : 0)
              implicitWidth: entryLabel.implicitWidth + leadingWidth + trailingWidth
              // Dimming rides the whole row, so the glyph and the label stay one
              // weight instead of the icon reading brighter than its word.
              opacity: entryRow.rowEnabled ? 1 : Ui.disabledOpacity

              Row {
                id: leadingContent

                anchors.left: parent.left
                anchors.verticalCenter: parent.verticalCenter
                spacing: 9

                // Indicator column (check / radio).
                Item {
                  id: indicatorColumn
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

                // Live color chip: used by palette entries so the menu
                // shows the actual color instead of a check box.
                Item {
                  id: swatchColumn
                  visible: entryRow.hasSwatch
                  width: 16
                  height: 16

                  Rectangle {
                    objectName: "contextMenuSwatch"
                    anchors.centerIn: parent
                    width: 14
                    height: 14
                    radius: 3
                    color: entryRow.swatch
                    border.width: 1
                    border.color: entryRow.checked
                      ? Ui.solid("accent") : Ui.tint("foreground_0", 0.35)
                  }
                }

                // Icon column: a themed glyph, or the image URL a remote menu
                // hands over.
                Item {
                  id: iconColumn
                  visible: entryRow.hasIcon
                  width: 16
                  height: 16

                  // A plain Image: the Quickshell IconImage wrapper this
                  // replaced added no behaviour here beyond the backing
                  // Image (its backer alias), whose retain/cache
                  // properties are set directly now.
                  Image {
                    id: entryIcon
                    objectName: "contextMenuIconImage"
                    property bool _painted: false
                    anchors.centerIn: parent
                    // First paint waits for the decoded frame; the latch then keeps
                    // the retained raster visible across later source swaps.
                    visible: entryRow.iconSource !== ""
                      && (status === Image.Ready || _painted)
                    width: 16
                    height: 16
                    asynchronous: true
                    retainWhileLoading: true
                    cache: true
                    onStatusChanged: if (status === Image.Ready) entryIcon._painted = true
                    // A DBusMenu icon is an Image.source-ready URL (theme-resolved
                    // or embedded png data), so it needs no themed-name lookup.
                    source: entryRow.iconSource
                  }

                  Icon {
                    objectName: "contextMenuIconGlyph"
                    anchors.centerIn: parent
                    // The image URL is the resolved icon and the glyph is only
                    // its fallback: no source, or a source that failed to
                    // decode. One slot therefore paints one icon, never two.
                    visible: entryRow.iconName !== ""
                      && (entryRow.iconSource === "" || entryIcon.status === Image.Error)
                    name: entryRow.iconName
                    colorKey: entryRow.iconColor !== "" ? entryRow.iconColor : "foreground_0"
                    rotation: entryRow.iconRotation
                    size: 16
                  }
                }

                Text {
                  id: entryLabel
                  objectName: "contextMenuRowLabel"
                  anchors.verticalCenter: parent.verticalCenter
                  width: Math.min(implicitWidth, Math.max(0,
                    entryContent.width - entryContent.leadingWidth - entryContent.trailingWidth))
                  elide: Text.ElideRight
                  text: String(entryRow.modelData.label ?? "")
                  color: Ui.solid("foreground_0")
                  font.pixelSize: Ui.fontM
                  font.family: Ui.fontFamily
                }
              } // leading content

              // Submenu chevron, pinned to the row's right side.
              Text {
                id: cascadeChevron

                objectName: "contextMenuChevron"
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                visible: entryRow.hasChildren
                text: entryRow.cascadeOpensLeft ? "‹" : "›"
                color: Ui.solid("foreground_0")
                opacity: 0.6
                font.pixelSize: Ui.fontM
                font.family: Ui.fontFamily
              }

              // Shortcut text, right-pinned beside the chevron (or at the
              // row's right edge when there is none): the canvas file menu's
              // muted secondary face. Its implicit width is part of
              // trailingWidth above only while the text is non-empty, so a
              // menu without shortcuts measures exactly as before.
              Text {
                id: entryShortcut

                objectName: "contextMenuRowShortcut"
                anchors.right: entryRow.hasChildren ? cascadeChevron.left : parent.right
                anchors.rightMargin: entryRow.hasChildren ? leadingContent.spacing : 0
                anchors.verticalCenter: parent.verticalCenter
                visible: entryRow.shortcut !== ""
                width: Math.min(implicitWidth, Math.max(0, parent.width))
                text: entryRow.shortcut
                color: Ui.tint("foreground_1", 0.55)
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontXs
                elide: Text.ElideRight
              }
            }

            MouseArea {
              id: rowMa

              anchors.fill: parent
              hoverEnabled: true
              // Menu rows use the regular arrow cursor; only a dimmed row
              // switches to the blocked cursor to explain why it cannot act.
              cursorShape: entryRow.rowEnabled ? Qt.ArrowCursor : Qt.ForbiddenCursor
              onEntered: root._onRowEntered(entryRow)
              onExited: root._onRowExited(entryRow)
              onClicked: root.activate(entryRow.modelData)
            }

            // A refusal that gives no reason reads as a bug. The reason is a
            // tooltip, not a line inside the row, so explaining it never
            // changes the menu's layout or moves the pointer's neighbours.
            ToolTip {
              anchorItem: entryRow
              text: String(entryRow.modelData.disabledTip ?? "")
              open: !entryRow.rowEnabled && text !== "" && rowMa.containsMouse
              side: "right"
              maxWidth: 260
            }
          }
        }
      }
    }
  }

  Loader {
    id: cascadeLoader

    active: root._cascadeOpen && root._cascadeEntries.length > 0
    source: "ContextMenu.qml"
    z: 1000

    onLoaded: {
      const menu = cascadeLoader.item
      menu.open = true
      menu.autoClose = false
      menu.entries = Qt.binding(function() { return root._cascadeEntries })
      menu.maxHeight = Qt.binding(function() { return root.maxHeight })
      menu.minWidth = Qt.binding(function() { return root.minWidth })

      menu.padding = Qt.binding(function() { return root.padding })
      menu.rowHeight = Qt.binding(function() { return root.rowHeight })
      menu.rowGap = Qt.binding(function() { return root.rowGap })
      menu.rowPadding = Qt.binding(function() { return root.rowPadding })
      menu.separatorHeight = Qt.binding(function() { return root.separatorHeight })
      menu.separatorInset = Qt.binding(function() { return root.separatorInset })

      menu.placement = "point"
      menu.boundWidth = Qt.binding(function() { return root.boundWidth })
      menu.boundHeight = Qt.binding(function() { return root.boundHeight })
      menu.edge = Qt.binding(function() { return root.edge })
      menu.gap = Qt.binding(function() { return root.gap })
      menu.cascadeHoverMs = Qt.binding(function() { return root.cascadeHoverMs })
      menu._placeOverride = Qt.binding(function() { return root._cascadeLocalPlace })
      menu._boundsOrigin = Qt.binding(function() {
        return Qt.point(root._cascadeRenderedPlace.x, root._cascadeRenderedPlace.y)
      })
      menu._ancestorBounds = Qt.binding(function() { return root._cascadeRenderedPlace.occupied })
      menu.width = Qt.binding(function() { return root._cascadeRenderedPlace.width })
      menu.height = Qt.binding(function() { return root._cascadeRenderedPlace.height })

      menu.activated.connect(function(entry) { root._cascadeActivated(entry) })
      menu.pointerInsideChanged.connect(function() {
        root._onCascadePointerInside(menu.pointerInside)
      })
    }
  }

  Timer {
    id: _cascadeOpenTimer

    interval: Math.max(0, root.cascadeHoverMs)
    repeat: false
    onTriggered: {
      const row = root._cascadePendingRow
      root._cascadePendingRow = null
      root._openCascade(row)
    }
  }

  Timer {
    id: _cascadeCloseTimer

    interval: 120
    repeat: false
    onTriggered: {
      if (root._hoveredRow === root._cascadeOwner) return
      if (root._cascadeChildPointerInside()) return
      root._closeCascade()
    }
  }
}
