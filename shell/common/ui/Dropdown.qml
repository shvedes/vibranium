pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Effects
import qs.common
import "DropdownPlace.js" as Place
import "ScrollMath.js" as ScrollMath

// A list of choices that unfolds from the control that owns it.
//
// Together with `DropdownField` this is the shell's dropdown: the field is the
// visible trigger, this type is the list, and one list can serve every field on
// a surface. Both are library types with no application knowledge: a host
// declares the entries, the current selection and the accessible name, opens
// the list against a trigger, and handles `activated(entry)`.
//
// PUBLIC INTERFACE
//   entries       Array of entry records, see below. May be replaced while
//                 open; the cursor is re-synced by selection id, never by a
//                 stale index.
//   currentId     The entry in effect. Marked in the list and the row the
//                 cursor starts on. Stable identity: an entry is matched by
//                 `id`, not by position.
//   title         Accessible name for the list, not a painted heading.
//   anchorItem    The control the panel hangs off. Set by `show()`.
//   open          Whether the panel is showing or animating away.
//   show(anchor), close(), toggle(anchor)
//   activated(entry), closed()
//
// LIST CONFIGURATION
//   rowHeight, rowSpacing, padding      the list rhythm (shared defaults)
//   minWidth, maxWidth, maxHeight       panel size bounds
//   fitAnchor                           panel takes the anchor's exact
//                                       width (opt-in; content may clip)
//   edge, gap                           surface inset, distance from trigger
//   listObjectName                      probe/accessibility hook for the list
//   isSelectable                        sovereign landing predicate (opt-in)
//   hoverDisabled, wheelFallthrough     opt-in modes, see LANDING below
//   externalCursor, externalIndex       holder-owned cursor, see LANDING
//   accentMarking                       accent-bold current marking, see LANDING
//
// ENTRY RECORD (all optional except a label)
//   { id: "...", label: "...", detail: "...", icon: "printer",
//     disabled: false, disabledTip: "...", default: false }
// `detail` is secondary text on the label's own line; `icon` names a themed
// glyph; `default` accents that glyph and the label; `disabled` dims the row
// and always refuses activation. Whether a disabled row may still be landed
// on (pointer hover and keyboard) is the `hoverDisabled` mode below.
// `disabledTip` says why a disabled row is refused and is shown while it is
// hovered in that mode. Separator records are skipped as well.
//
// LANDING vs ACTIVATION, AND THE WHEEL (opt-in modes; the defaults preserve
// the original behavior exactly)
//   Two predicates govern a row. ACTIVATION (`_entryEnabled`): the entry
//   exists, is not a separator and `disabled !== true`; `_activate` refuses
//   anything else in every mode - a click or Return on a landed disabled row
//   emits nothing and closes nothing. LANDING (`_landable`): the entry exists,
//   is not a separator, `isSelectable(index)` accepts it, and the row is not
//   disabled unless `hoverDisabled` is set. `isSelectable` (default: accept
//   every index) is sovereign for landing: `hoverDisabled` lifts only the
//   `disabled` refusal, never an `isSelectable` refusal, for the pointer, for
//   `_move`, and for the cursor's first seat in `_syncCurrent`. With
//   `hoverDisabled` a disabled row may hold the cursor, keeps its dimming,
//   wears the ArrowCursor, and may show its `disabledTip` while hovered.
//
//   `wheelFallthrough`: the list's Flickable stops taking the wheel (it goes
//   non-interactive, drag included) and a handler on the panel drives it
//   instead. While the list can scroll in the gesture's direction it
//   consumes the gesture; when the content fits the viewport, or the list
//   is already at the edge for that direction, `wheelAtEdge(notches)` fires
//   instead (positive = wheel-up, in rows, fractions for trackpads) and
//   the holder applies it to its page. The event is consumed, not
//   propagated: these panels overlay siblings of the page rather than
//   descending from its Flickable, so propagation would die at the outside
//   net. Over the net the same signal fires only when the content fits. A
//   gesture that reaches the edge mid-flight is consumed whole - no
//   partial signal.
//
//   `externalCursor`: the holder owns the cursor. `externalIndex` is the
//   holder's write (bind it from the holder's own index); this type never
//   writes it. Hovering a landable row emits `pointed(index)` and leaving
//   the panel emits `pointed(-1)`, Up/Down emit `cursorStep(±1)` and
//   Home/End emit `cursorHome()`/`cursorEnd()` - three keyboard signals,
//   not one delta with sentinels, because Home/End are aims rather than
//   steps and a sentinel would make every holder decode a magic number to
//   learn which. `_syncCurrent` and `_move` never decide a seat in this
//   mode: they only mirror `externalIndex` into the list, the holder
//   computes the landed index (stop-at-end, clear-on-leave and
//   key-following rebuild stay its rules to keep) and writes it back, and
//   this type highlights that row and positions the view on it. Activation
//   reads the mirrored cursor, so Return commits the holder's row and a
//   click commits its own row, both through `_entryEnabled` as always.
//   `_landable` still gates what may be pointed at or highlighted, so a
//   holder that wants disabled rows pointed at sets `hoverDisabled`. The
//   selection itself stays the holder's by `currentId`, exactly as in the
//   internal mode; only the cursor is external.
//
//   `accentMarking`: the current entry (`currentId`) is marked by accent
//   bold label text instead of the check glyph, and the check slot is not
//   reserved in the width measure (the delegate's implicitWidth drops it
//   in this mode), so marking neither widens the panel nor reserves a
//   blank column. With it off, marking is exactly the check as before.
//
//   Both default off, and every internal cursor write above is suppressed
//   only under `externalCursor`, so existing consumers are unaffected.
//
// PLACEMENT
//   Placement is one decision for every instance, owned by DropdownPlace.js:
//   below the trigger while the surface has room for the whole panel, above only
//   when the lower side cannot hold it, and otherwise the roomier side. The
//   panel's height is capped to the chosen side's room, so it scrolls instead
//   of spilling over its own trigger. Cross-axis placement clamps inside the
//   surface. The panel is painted by the surface that declares this type, so it
//   stops at that surface's edge: a plain application window clips its own
//   content, and the shell's popup surfaces cannot attach to one, which is the
//   documented platform restriction. A host that can paint outside its window
//   only has to fill its overlay item to that geometry.
//
// LIFECYCLE
//   The panel is placed on the frame it opens, grows from the trigger's own
//   edge, and fades with the shared motion policy. `open` reports the
//   destination from the first frame, so an interrupted open or close reverses
//   from its live value. Closing always emits `closed()`, including the close
//   that follows an activation. The `id` of an activated entry is handed back
//   untouched; the list does not write the host's selection, so a rejected
//   activation cannot leave a list and its trigger disagreeing.
//
// ACTIVATION CONTRACT (identical in ContextMenu and Dropdown)
//   Activation emits `activated(entry)` first, while the surface is still
//   open, and closes only afterwards. The trailing close is guarded: the
//   opener captures its open-generation and anchor before the emit, and
//   closes after it only if the generation is unchanged, the surface is
//   still open, and the anchor is the same. A handler may therefore close
//   the surface itself, or synchronously re-open/re-anchor it (close then
//   open, or an explicit openAt/openFor/show), without a trailing close
//   killing the new presentation; doing nothing closes as before. Merely
//   reassigning the same anchor while already open is not a re-open: close
//   first, or re-anchor, to keep the surface up. On the auto-close path
//   `closed()` therefore always follows `activated()`.
//
// INPUT
//   Up/Down/Home/End move, Return/Space/Enter commits, Escape/Tab dismisses,
//   and a click anywhere outside the panel dismisses without reaching the
//   surface underneath. Disabled rows refuse activation always; by default
//   they also refuse the pointer and the keyboard landing (`hoverDisabled`
//   lifts that landing refusal only, never activation).
//   The list owns focus while open and returns it to the control that opened it
//   when the panel closes, unless the host has already moved focus elsewhere.
Item {
  id: root

  property bool open: false
  // The control the panel hangs off. It may live anywhere in the same window.
  property Item anchorItem: null
  property var entries: []
  property string currentId: ""
  property string title: ""
  property int rowHeight: 34
  property int rowSpacing: 1
  property int padding: Ui.s
  property string listObjectName: "dropdownList"
  property real minWidth: 240
  // Opt-in exact-anchor sizing: the panel is precisely as wide as its
  // trigger, even when the widest entry wants more (entries clip). For
  // compact fields whose trigger already fits the longest label.
  property bool fitAnchor: false
  property real maxWidth: 640
  property real maxHeight: 360
  property int edge: Ui.m
  property int gap: Ui.s
  // Sovereign landing predicate: indices it refuses may never hold the
  // cursor, by pointer or by keyboard, in any mode. It does not gate
  // activation (see `_entryEnabled`). Default accepts every index.
  property var isSelectable: index => true
  // Opt-in: disabled rows may be landed on (dimming retained, activation
  // still refused). See LANDING in the header.
  property bool hoverDisabled: false
  // Opt-in: the wheel drives the list only while it can scroll in the
  // gesture's direction, then reports `wheelAtEdge`. See LANDING above.
  property bool wheelFallthrough: false
  // Opt-in: the holder owns the cursor. It binds/writes `externalIndex`
  // and receives `pointed`/`cursorStep`/`cursorHome`/`cursorEnd` instead
  // of this type moving the cursor itself. See LANDING above.
  property bool externalCursor: false
  property int externalIndex: -1
  // Opt-in: mark `currentId` by accent bold text, no check slot reserved
  // in the width measure. See LANDING above.
  property bool accentMarking: false

  signal activated(var entry)
  signal closed()
  // The wheel had nowhere to scroll in the list (it fits, or is at the edge
  // for that direction): `notches` rows of travel for the holder's page.
  signal wheelAtEdge(real notches)
  // External-cursor reports, emitted only when `externalCursor` is set: the
  // pointer entered a landable row, or -1 when it left the panel. The
  // holder writes the index back through `externalIndex`.
  signal pointed(int index)
  // An arrow asked for one step; the holder decides the landed index.
  signal cursorStep(int delta)
  signal cursorHome()
  signal cursorEnd()

  readonly property int entryCount: root.entries !== null && root.entries !== undefined
    ? root.entries.length : 0

  // The anchor's box in this item's coordinates.
  //
  // Every ancestor on the way to this item is read as well, not just the
  // trigger: mapToItem walks the parent chain internally, and a binding that
  // only reads the trigger does not see a resize that moves the trigger's
  // container without touching the trigger's own x/y. That is how an open
  // panel kept its old place while the window (and the control it belongs to)
  // moved underneath it.
  readonly property var anchorRect: {
    const item = root.anchorItem
    if (item === null || item === undefined) {
      void root.entries
      return ({ x: root.edge, y: root.edge, width: 0, height: 0 })
    }
    for (let node = item; node !== null && node !== undefined; node = node.parent)
      void (node.x + node.y + node.width + node.height)
    const point = item.mapToItem(root, 0, 0)
    return ({
      x: point.x,
      y: point.y,
      width: item.width,
      height: item.height
    })
  }

  readonly property real _desiredHeight: Math.min(
    root.entryCount * root.rowHeight
      + Math.max(0, root.entryCount - 1) * root.rowSpacing
      + 2 * root.padding, root.maxHeight)
  readonly property real _contentHeight: root.entryCount * root.rowHeight
    + Math.max(0, root.entryCount - 1) * root.rowSpacing + 2 * root.padding
  // A scrolling list paints its scrollbar over the rows' right margin,
  // so a list that will scroll reserves that strip in its width instead
  // of covering the selection mark.
  readonly property real _scrollReserve: root._contentHeight > root.maxHeight ? 12 : 0
  // The widest row's natural width, read off the live delegates the same
  // way ContextMenu measures its rows: each delegate's implicitWidth is
  // computed from its own glyphs and text metrics, never from the laid
  // out row width the panel itself is sizing.
  readonly property real _contentWidth: {
    let widest = 0
    for (const row of rowColumn.children)
      widest = Math.max(widest, row.implicitWidth || 0)
    return Math.ceil(widest)
  }
  readonly property real _desiredWidth: {
    const fit = Math.max(0, root.width - 2 * root.edge)
    const need = root.fitAnchor
      ? root.anchorRect.width
      : Math.max(root.anchorRect.width, root.minWidth,
          root._contentWidth + 2 * root.padding + root._scrollReserve)
    return Math.min(need, Math.min(root.maxWidth, fit))
  }
  readonly property var _place: Place.place({
    anchor: root.anchorRect,
    bounds: { width: root.width, height: root.height },
    size: { width: root._desiredWidth, height: root._desiredHeight },
    gap: root.gap,
    edge: root.edge,
    minHeight: root.rowHeight + 2 * root.padding
  })
  readonly property real _panelWidth: root._place.width
  readonly property real _panelHeight: root._place.height
  readonly property bool _preferAbove: String(root._place.side) === "top"

  // Scale origin follows the trigger: the left edge when the panel starts at
  // the trigger's left, the right edge when it was pushed in from the window
  // edge. Vertically it is the side the panel unfolds away from.
  readonly property bool _originLeft: Math.abs(root._place.x - root.anchorRect.x)
    <= Math.abs((root._place.x + root._panelWidth)
      - (root.anchorRect.x + root.anchorRect.width))

  // The reveal is its own number so the panel can fade and grow while `open`
  // already reports the destination. Motion off lands the value in the same
  // tick and leaves no half-open frame.
  property real _reveal: root.open ? 1 : 0
  Behavior on _reveal {
    enabled: MotionPolicy.enabled
    NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
  }

  visible: root.open || root._reveal > 0.001

  // The focus owner at the moment the list opened. Restoration is conditional:
  // a host that opens another surface on activation has already moved focus and
  // keeps it.
  property Item _focusReturn: null

  function _window() {
    return root.Window.window
  }

  function _ownsFocus() {
    const window = root._window()
    if (window === null || window === undefined) return true
    const item = window.activeFocusItem
    if (item === null || item === undefined) return true
    for (let node = item; node !== null && node !== undefined; node = node.parent) {
      if (node === root) return true
    }
    return false
  }

  function _restoreFocus() {
    const back = root._focusReturn
    root._focusReturn = null
    if (back === null || back === undefined || !root._ownsFocus()) return
    back.forceActiveFocus()
  }

  function _indexOfCurrent() {
    if (root.currentId === "") return -1
    for (let i = 0; i < root.entryCount; i++) {
      if (String(root.entries[i]?.id ?? "") === root.currentId) return i
    }
    return -1
  }

  // Activation predicate: what `_activate` will emit. `hoverDisabled` and
  // `isSelectable` never widen it.
  function _entryEnabled(index) {
    const entry = root.entries[index]
    return entry !== undefined && entry !== null
      && entry.separator !== true && entry.disabled !== true
  }

  // Landing predicate: what may hold the cursor, by pointer or by keyboard.
  // `isSelectable` is sovereign; `hoverDisabled` lifts only the `disabled`
  // refusal. With both defaults this is exactly `_entryEnabled`.
  function _landable(index) {
    const entry = root.entries[index]
    if (entry === undefined || entry === null || entry.separator === true)
      return false
    if (root.isSelectable && !root.isSelectable(index)) return false
    return root.hoverDisabled || entry.disabled !== true
  }

  function _firstLandable(from) {
    for (let step = 0; step < root.entryCount; step++) {
      const index = (from + step + root.entryCount) % root.entryCount
      if (root._landable(index)) return index
    }
    return -1
  }

  function _syncCurrent() {
    // External cursor: never seat by currentId or by first landable - the
    // holder owns the seat, this only mirrors it into the list so the
    // highlight, activation and focus positioning read one cursor.
    if (root.externalCursor) {
      list.currentIndex = root.externalIndex
      return
    }
    if (root.entryCount === 0) {
      list.currentIndex = -1
      return
    }
    const found = root._indexOfCurrent()
    if (found >= 0 && root._landable(found)) {
      list.currentIndex = found
      return
    }
    list.currentIndex = root._firstLandable(found >= 0 ? found + 1 : 0)
  }

  // Bumped on every transition to open and on every explicit `show()` while
  // already open. The activation guard compares it across the `activated`
  // emit (see the header contract): a handler that re-opened or re-anchored
  // moved it, so the trailing close must not fire.
  property int _openGeneration: 0

  function _closeIfUnchanged(generation, anchor) {
    if (!root.open || generation !== root._openGeneration) return
    if (root.anchorItem !== anchor) return
    root.close()
  }

  function _focusList() {
    if (!root.open) return
    list.forceActiveFocus()
    if (list.currentIndex >= 0)
      list.positionViewAtIndex(list.currentIndex, ListView.Contain)
  }

  // Open the list against `anchor`. The model, selection and heading are the
  // declarative properties, so a host that keeps them bound gets live updates
  // while the list is open. An empty model never opens and closes a list that
  // an earlier model had opened.
  function show(anchor) {
    if (anchor === null || anchor === undefined) return false
    if (root.entryCount === 0) {
      root.close()
      return false
    }
    root.anchorItem = anchor
    if (root.open) {
      // An explicit re-show while open is a re-anchor: it must count
      // against a trailing activation close (see the header contract).
      root._openGeneration++
      root._syncCurrent()
      Qt.callLater(root._focusList)
      return true
    }
    const window = root._window()
    root._focusReturn = window !== null && window !== undefined
      ? window.activeFocusItem : null
    root.open = true
    return true
  }

  function close() {
    if (!root.open) return
    root.open = false
  }

  function toggle(anchor) {
    if (root.open) root.close()
    else root.show(anchor)
  }

  function _move(delta) {
    // External cursor: an arrow is a request, never a move - the holder
    // computes the landed index and writes it through `externalIndex`.
    if (root.externalCursor) {
      root.cursorStep(delta)
      return
    }
    if (root.entryCount === 0) return
    let index = list.currentIndex >= 0 ? list.currentIndex : root._indexOfCurrent()
    if (index < 0) index = delta > 0 ? -1 : 0
    for (let step = 0; step < root.entryCount; step++) {
      index = (index + delta + root.entryCount) % root.entryCount
      if (root._landable(index)) {
        list.currentIndex = index
        list.positionViewAtIndex(index, ListView.Contain)
        return
      }
    }
  }

  // Emit first, then close under the header's generation guard. A landed
  // disabled row reaches here and is refused by `_entryEnabled` exactly as
  // an unlanded one was: no emit, no close.
  function _activate(index) {
    const entry = root.entries[index]
    if (entry === undefined || entry === null || !root._entryEnabled(index)) return
    const generation = root._openGeneration
    const anchor = root.anchorItem
    root.activated(entry)
    root._closeIfUnchanged(generation, anchor)
  }

  // One wheel gesture in fallthrough mode: scroll while the list can move
  // in its direction (the clamped offset changes), otherwise hand the
  // gesture to the holder's page. A fitting list never moves, so it always
  // hands over; a gesture reaching the edge mid-flight is consumed whole.
  function _wheel(notches) {
    if (!root.open || notches === 0) return
    const next = ScrollMath.wheelOffset(list.contentY, list.contentHeight,
      list.height, notches, root.rowHeight + root.rowSpacing)
    if (next !== list.contentY) {
      list.contentY = next
      return
    }
    root.wheelAtEdge(notches)
  }

  onOpenChanged: {
    if (root.open) {
      root._openGeneration++
      root._syncCurrent()
      Qt.callLater(root._focusList)
    } else {
      root.closed()
      Qt.callLater(root._restoreFocus)
    }
  }
  onCurrentIdChanged: if (root.open) root._syncCurrent()
  // The holder moved the cursor: mirror it and keep its row in view.
  // While closed the mirror is left alone instead: `_syncCurrent`
  // re-seats it from `externalIndex` on the next open (before the focus
  // positioning reads it), and leaving it keeps the closing fade's
  // highlight until the fade ends.
  onExternalIndexChanged: {
    if (!root.externalCursor || !root.open) return
    list.currentIndex = root.externalIndex
    list.positionViewAtIndex(root.externalIndex, ListView.Contain)
  }
  onEntriesChanged: {
    if (!root.open) return
    if (root.entryCount === 0) root.close()
    else root._syncCurrent()
  }

  // The outside-click net sits below the panel and above the surface it
  // covers, so a press anywhere else dismisses without also reaching the
  // control underneath. Wheel events stop here too: scrolling the list must
  // not scroll the configuration pane behind it. In fallthrough mode a
  // fitting list has nothing to scroll, so the wheel over the net belongs
  // to the holder's page (`wheelAtEdge`); a scrollable list still owns the
  // surface outside its panel, whose wheel no gesture over the net could
  // turn into list travel anyway.
  MouseArea {
    anchors.fill: parent
    enabled: root.open
    acceptedButtons: Qt.AllButtons
    onClicked: root.close()
    onWheel: wheel => {
      if (root.wheelFallthrough && list.contentHeight <= list.height) {
        const d = wheel.angleDelta.y
        if (d !== 0) root.wheelAtEdge(d / 120)
      }
      wheel.accepted = true
    }
  }

  RectangularShadow {
    anchors.fill: panel
    visible: panel.visible
    opacity: panel.opacity
    scale: panel.scale
    transformOrigin: panel.transformOrigin
    radius: RoundingPolicy.radius
    color: "#66000000"
    blur: 10
    spread: 1
    offset: ({ x: 0, y: 2 })
  }

  Rectangle {
    id: panel

    objectName: "dropdownPanel"
    x: root._place.x
    y: root._place.y
    width: root._panelWidth
    height: root._panelHeight
    radius: RoundingPolicy.radius
    color: Ui.solid("background_0")
    border.width: 1
    border.color: Ui.tint("foreground_1", 0.2)
    clip: true
    // The fade-out is paint-only: a closing panel must not accept a click on
    // its way out while the surface underneath is already interactive again.
    enabled: root.open
    opacity: root._reveal
    scale: 0.97 + 0.03 * root._reveal
    transformOrigin: root._preferAbove
      ? (root._originLeft ? Item.BottomLeft : Item.BottomRight)
      : (root._originLeft ? Item.TopLeft : Item.TopRight)
    visible: root.visible

    Flickable {
      id: list

      objectName: root.listObjectName
      property int currentIndex: -1
      anchors.fill: parent
      anchors.margins: root.padding
      clip: true
      contentWidth: width
      contentHeight: rowColumn.height
      boundsBehavior: Flickable.StopAtBounds
      // Fallthrough mode: the panel's WheelHandler below is the wheel's only
      // owner, so the Flickable must not take a gesture itself - drag
      // included. Default mode keeps the native interactive Flickable
      // exactly as before.
      interactive: !root.wheelFallthrough
      focus: root.open
      activeFocusOnTab: false

      // A dropdown's row set is bounded by a capability list or a printer
      // list, so every row is built with the panel. A virtualized list can
      // hold the last row back until the viewport grows, leaving a choice
      // missing on the frame it opens.
      function positionViewAtIndex(index) {
        if (index < 0 || index >= root.entryCount) return
        const top = index * (root.rowHeight + root.rowSpacing)
        if (top < contentY) contentY = top
        else if (top + root.rowHeight > contentY + height)
          contentY = Math.max(0, top + root.rowHeight - height)
        contentY = Math.max(0, Math.min(contentY,
          Math.max(0, contentHeight - height)))
      }

      Accessible.role: Accessible.List
      Accessible.name: root.title

      Keys.onPressed: event => {
        if (event.key === Qt.Key_Down) {
          event.accepted = true
          root._move(1)
        } else if (event.key === Qt.Key_Up) {
          event.accepted = true
          root._move(-1)
        } else if (event.key === Qt.Key_Home) {
          event.accepted = true
          if (root.externalCursor) root.cursorHome()
          else {
            list.currentIndex = -1
            root._move(1)
          }
        } else if (event.key === Qt.Key_End) {
          event.accepted = true
          if (root.externalCursor) root.cursorEnd()
          else {
            list.currentIndex = 0
            root._move(-1)
          }
        } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter
            || event.key === Qt.Key_Space) {
          event.accepted = true
          root._activate(list.currentIndex)
        } else if (event.key === Qt.Key_Escape || event.key === Qt.Key_Tab) {
          event.accepted = true
          root.close()
        }
      }

      Column {
        id: rowColumn

        width: list.width
        spacing: root.rowSpacing

        Repeater {
          model: root.entries

          delegate: Item {
            id: row

            required property var modelData
            required property int index

            readonly property bool disabled: row.modelData.disabled === true
            // The cursor's row wears the highlight. Landable, not merely
            // enabled: in hoverDisabled mode a disabled row holding the
            // cursor must still read as held (the border is row chrome,
            // the dimming is the row's opacity, so both can show at once).
            readonly property bool current: list.currentIndex === row.index
              && root._landable(row.index)
            // The selection's row, by id. The non-empty guard is what keeps
            // accent marking from bolding every id-less row when no entry
            // is current; the check glyph below keeps its older reading.
            readonly property bool isCurrent: root.currentId !== ""
              && String(row.modelData.id ?? "") === root.currentId
            readonly property string iconName: String(row.modelData.icon ?? "")
            readonly property string detail: String(row.modelData.detail ?? "")

            width: rowColumn.width
            height: root.rowHeight
            opacity: row.disabled ? 0.42 : 1
            // Natural row width for the panel measure: leading margin and
            // glyph, the label at full strength, the detail on the same
            // line, and the trailing selection-mark slot (reserved on
            // every row so marking a row never widens the panel). In
            // accent-marking mode there is no check glyph to reserve -
            // the label itself carries the mark - so only the right
            // margin the laid-out row actually keeps is measured.
            implicitWidth: (row.iconName !== "" ? Ui.m + 16 + Ui.s : Ui.m)
              + entryLabel.implicitWidth
              + (row.detail !== "" ? Ui.s + entryDetail.implicitWidth : 0)
              + (root.accentMarking ? Ui.m : Ui.s + 14 + Ui.m)

            Rectangle {
              anchors.fill: parent
              radius: RoundingPolicy.radius
              color: Ui.tint("foreground_0", 0.07)
              border.width: 1
              border.color: Ui.solid("background_3")
              visible: row.current || rowHover.containsMouse
            }

            Icon {
              id: entryIcon

              objectName: row.iconName !== "" ? "dropdownEntryIcon" : ""
              visible: row.iconName !== ""
              anchors.left: parent.left
              anchors.leftMargin: Ui.m
              anchors.verticalCenter: parent.verticalCenter
              name: row.iconName
              size: 16
              colorKey: row.modelData.default === true ? "accent" : "foreground_1"
            }

            Icon {
              id: selectedMark

              visible: !root.accentMarking
                && String(row.modelData.id ?? "") === root.currentId
              anchors.right: parent.right
              anchors.rightMargin: Ui.m
              anchors.verticalCenter: parent.verticalCenter
              name: "check"
              size: 14
              colorKey: "accent"
            }

            Text {
              id: entryLabel

              objectName: "dropdownEntryLabel"
              anchors.left: entryIcon.visible ? entryIcon.right : parent.left
              anchors.leftMargin: entryIcon.visible ? Ui.s : Ui.m
              anchors.verticalCenter: parent.verticalCenter
              // A detail shares the line, so the name keeps a little over
              // half of the row and hands the rest to the status text.
              width: entryDetail.visible
                ? Math.min(implicitWidth, Math.max(0, parent.width * 0.56))
                : Math.max(0, (selectedMark.visible ? selectedMark.left : parent.width)
                  - anchors.leftMargin - (selectedMark.visible ? Ui.s : Ui.m))
              text: String(row.modelData.label ?? "")
              // Accent marking puts the selection on this label itself
              // (accent ink, bold); without the mode the color is exactly
              // the default-entry accent it was before.
              color: ((root.accentMarking && row.isCurrent)
                || row.modelData.default === true)
                ? Ui.solid("accent") : Ui.solid("foreground_0")
              font.family: Ui.fontFamily
              font.bold: root.accentMarking && row.isCurrent
              font.pixelSize: Ui.fontS
              elide: Text.ElideRight
              textFormat: Text.PlainText
            }

            Text {
              id: entryDetail

              anchors.left: entryLabel.right
              anchors.leftMargin: visible ? Ui.s : 0
              anchors.right: selectedMark.visible ? selectedMark.left : parent.right
              anchors.rightMargin: selectedMark.visible ? Ui.s : Ui.m
              anchors.verticalCenter: parent.verticalCenter
              visible: row.detail !== ""
              text: row.detail
              color: Ui.tint("foreground_1", 0.5)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontXs
              elide: Text.ElideRight
              textFormat: Text.PlainText
            }

            MouseArea {
              id: rowHover

              anchors.fill: parent
              hoverEnabled: true
              // HoverDisabled: a disabled row answers the pointer so the
              // cursor can land on it (and its tip can show); the click
              // still reaches `_activate`, which refuses it - no emit, no
              // close. Default mode is the original refusal, untouched.
              acceptedButtons: row.disabled && !root.hoverDisabled
                ? Qt.NoButton : Qt.LeftButton
              cursorShape: row.disabled
                ? (root.hoverDisabled ? Qt.ArrowCursor : Qt.ForbiddenCursor)
                : Qt.PointingHandCursor
              onEntered: {
                if (!root._landable(row.index)) return
                // External cursor: report the row, never seat it here -
                // the holder writes the index back through externalIndex.
                if (root.externalCursor) root.pointed(row.index)
                else list.currentIndex = row.index
              }
              onClicked: root._activate(row.index)
            }

            // Why the row is refused, shown only in the mode that lets the
            // pointer land on it: a refusal with a reason is a rule, and
            // the tip costs no layout (it reparents to the window surface).
            ToolTip {
              anchorItem: row
              text: String(row.modelData.disabledTip ?? "")
              open: root.hoverDisabled && row.disabled && text !== ""
                && rowHover.containsMouse
              side: "right"
              maxWidth: 260
            }
          }
        }
      }
    }

    ScrollBar {
      anchors.top: parent.top
      anchors.bottom: parent.bottom
      anchors.right: parent.right
      anchors.topMargin: root.padding
      anchors.bottomMargin: root.padding
      flickable: list
      visible: list.contentHeight > list.height
    }

    // The wheel's fallthrough owner, inert unless the mode is on: disabled
    // handlers receive nothing, so the default native Flickable wheel is
    // untouched. Enabled, it receives every gesture the non-interactive
    // list declines.
    WheelHandler {
      enabled: root.wheelFallthrough
      acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
      onWheel: wheel => root._wheel(wheel.angleDelta.y / 120)
    }

    // External cursor only: leaving the panel clears the holder's
    // highlight, so no stale row is left marked under a pointer that has
    // gone (and Enter cannot commit a row nobody can see marked). The
    // handler covers the whole panel - padding and scrollbar included -
    // so moving from a row onto padding keeps the highlight, as a
    // whole-panel hover reported it before this mode existed.
    HoverHandler {
      enabled: root.externalCursor
      onHoveredChanged: if (!hovered && root.open) root.pointed(-1)
    }
  }
}
