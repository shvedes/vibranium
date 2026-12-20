pragma ComponentBehavior: Bound

import QtQuick
import "ToolTip.js" as Place
import Vibranium.Common.Ui 1.0

// THE shell tooltip. One type owns every hint's content, chrome, fade,
// placement, hover delay and lifecycle; a consumer says what it contains,
// where it is anchored, and any intentional deviation.
//
// RENDERING IS DETACHED FROM THE ANCHOR. The bubble reparents itself onto the
// window's content item (or an explicit `host`) on completion, so an anchor's
// press scale, hover push, opacity tween or clip never reaches it. Placement
// reads the anchor's untransformed box - its parent's origin plus its x/y - for
// the same reason: a button that scales on press must not drag its hint with
// it. Nothing here animates x/y, so a flip at a window edge is a correction,
// not a slide.
//
// ENVIRONMENT. Placement is the pure engine in ToolTip.js: the preferred side
// is tried first, then the opposite side, then the perpendicular pair, and the
// result is clamped inside the bounds. A hint below a toolbar opens below
// until the window's bottom edge takes that room; then it opens above. Raising
// `maxWidth` or a longer label re-runs the same decision.
//
// CONTENT LIVES THROUGH THE FADE. `open` drives the target opacity, not
// `visible`; the last label and rows are snapshotted so a consumer that clears
// its text on the closing edge still has something to paint while the opacity
// falls. MotionPolicy gates the only Behavior on the type.
//
// The bubble takes no pointer input: a hint under the cursor is still a click
// on whatever is beneath it.
Item {
  id: root

  // ---------------------------------------------------------------- request

  property Item anchorItem: null
  // The control this bubble was last anchored to. A consumer may release its
  // anchor on the closing edge, but the bubble still has a fade to play: a null
  // anchor would snap it to the host's top-left corner for those few frames.
  property Item _placedOn: null
  onAnchorItemChanged: {
    if (root.anchorItem !== null) root._placedOn = root.anchorItem
    else if (root._shown) {
      revealTimer.stop()
      root._shown = false
    }
  }
  readonly property Item _placeItem: root.anchorItem !== null
    ? root.anchorItem : root._placedOn

  property string text: ""

  // Icon-led rows, when the hint needs more than one line. One
  // { icon, text } object per row, plus the optional fields the bar's bubbles
  // use: `colorKey` for the label, `dimTiers` for a tiered glyph, `accentKey`
  // for indicator elements, `markup` for a StyledText line, and the two-column
  // forms (`verb` for a name/verb table, `icon2`/`text2` for a metric row).
  property var lines: []
  property bool markup: false
  property int maxWidth: Ui.toolTipMaxWidth

  property bool open: false
  // An expanded popup owned by the anchor's control (a dropdown list, a
  // context menu) suppresses the hint until it is dismissed: the popup
  // and its trigger's bubble would otherwise paint over each other.
  // Suppression cancels a pending reveal outright; clearing it re-arms
  // the normal delay while the anchor is still hovered.
  property bool suppressed: false
  // False when a host positions this bubble itself (the bar's screen-aware
  // layer surface). The content and fade are still this type's.
  property bool autoPlace: true
  // Whether an external placement has settled. The bar host keeps its surface
  // off screen until the anchor has been mapped, and this is the latch it
  // raises at that point. In-window bubbles are placed in the same binding turn
  // that reveals them, so the default needs no latch.
  property bool placed: true

  // Preferred side. The placement engine flips it when the window edge leaves
  // no room, so this is a request rather than a promise.
  property string side: "bottom"
  // Cross-axis alignment: start, center or end.
  property string align: "center"

  property int gap: Ui.toolTipGap
  property int edge: Ui.toolTipEdge
  property int delay: Ui.toolTipDelay

  // Bounds and stacking surface. Null resolves to the window's content item.
  property Item host: null

  // ------------------------------------------------------------ stable layer

  property Item _declaredParent: null
  readonly property Item _windowContent: Window.window !== null
    ? Window.window.contentItem : null
  // Without a host or a window, an item that is its own anchor must still
  // escape that anchor: never choose the anchor itself as the visual parent.
  readonly property Item _surface: root.host !== null
    ? root.host
    : (root._windowContent !== null
      ? root._windowContent
      : (root._placeItem !== null && root._placeItem.parent !== null
        ? root._placeItem.parent : root._declaredParent))
  readonly property Item bounds: root.host !== null ? root.host : root._surface

  function _reparent() {
    if (!root.autoPlace) return
    const surface = root._surface
    if (surface !== null && root.parent !== surface) root.parent = surface
  }

  Component.onCompleted: {
    root._declaredParent = root.parent
    root._reparent()
  }
  onHostChanged: root._reparent()
  onAutoPlaceChanged: root._reparent()
  // The window can appear after this item completed (a delegate built just
  // before its surface is set), or the anchor can move into another window.
  // Follow the resolved surface instead of staying on the construction-time
  // fallback.
  on_SurfaceChanged: root._reparent()

  z: root.autoPlace ? 1000 : 100

  // ---------------------------------------------------------------- content

  // Snapshots outlive the request: `text` and `lines` may clear on the closing
  // edge while the fade is still painting them.
  property string _label: ""
  property var _lines: []
  property bool _markup: false
  readonly property bool _hasLines: root._lines !== null && root._lines.length > 0
  // Whether the snapshot still has something to paint. A surface-backed host
  // reads this to keep its window mapped through the closing fade.
  readonly property bool hasContent: root._hasLines || root._label !== ""

  // Dense by design: a hint is chrome for the control under the cursor, not a
  // card of its own. One spacing step across, half a step down.
  readonly property int padX: Ui.s
  readonly property int padY: Ui.s / 2

  Timer {
    id: revealTimer

    interval: root.delay
    onTriggered: root._reveal()
  }

  function _capture() {
    root._label = root.text
    // Snapshot, not alias: the caller may mutate its array or a row object
    // mid-fade (a live feed rebuilding rows in place), and the closing fade
    // must keep painting the rows as they were when the bubble was shown.
    // Rows are objects ({ icon, text,... }), so each is shallow-copied;
    // a non-object row passes through untouched.
    const src = root.lines
    root._lines = src === null || src === undefined ? []
      : (Array.isArray(src)
        ? src.map(r => (r !== null && typeof r === "object") ? Object.assign({}, r) : r)
        : src)
    root._markup = root.markup
  }

  // Fire-time re-check, defense in depth with _sync: _sync is the live
  // reader that arms and stops the timer as prerequisites change, but the
  // timer's fire is a deferred edge of its own - a suppression or a content
  // clear landing after the timer armed must not reveal a bubble whose
  // prerequisites are already gone. Both edges check, so neither the arming
  // turn nor the firing turn can show a stale hint.
  function _reveal() {
    if (!root.open || root.suppressed) return
    if (root.text === "" && (root.lines === null || root.lines === undefined
      || root.lines.length === 0)) return
    root._capture()
    root._shown = true
  }

  // The one reader of open + content: a pending delay is armed once, never
  // restarted by a live text feed, and an already-shown bubble follows the
  // changing content without re-delaying.
  function _sync() {
    const wanted = root.open && !root.suppressed && (root.text !== ""
      || (root.lines !== null && root.lines !== undefined && root.lines.length > 0))
    if (!wanted) {
      revealTimer.stop()
      root._shown = false
      return
    }
    if (root._shown) {
      root._capture()
      return
    }
    if (revealTimer.running) return
    if (root.delay > 0) revealTimer.restart()
    else root._reveal()
  }

  property bool _shown: false
  onOpenChanged: root._sync()
  onSuppressedChanged: root._sync()
  onTextChanged: root._sync()
  onLinesChanged: root._sync()
  onMarkupChanged: if (root._shown) root._capture()
  onDelayChanged: if (root.open && !root._shown) root._sync()

  opacity: root._shown && root.hasContent && root.placed ? 1 : 0
  visible: opacity > 0
  Behavior on opacity {
    enabled: MotionPolicy.enabled
    NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
  }
  onOpacityChanged: {
    if (opacity > 0) return
    root._label = ""
    root._lines = []
    root._placedOn = null
  }

  // ---------------------------------------------------------------- geometry

  // mapToItem reads ancestor geometry internally, which a binding does not
  // see. Reading each ancestor's position and size here makes a scroll, a
  // layout or a moving dock reposition the bubble even when the anchor's own
  // coordinates are unchanged.
  function _watchPosition(item, stop) {
    for (let ancestor = item; ancestor !== null && ancestor !== stop;
      ancestor = ancestor.parent) {
      const geometry = ancestor.x + ancestor.y + ancestor.width + ancestor.height
        + ancestor.scale + ancestor.rotation + ancestor.transformOrigin
      if (!Number.isFinite(geometry)) return false
    }
    return true
  }

  // QQuickItem.transform has no NOTIFY, so a binding cannot subscribe to a
  // sliding ancestor's Translate: reading it in _watchPosition only warned
  // on every evaluation (non-bindable dependency) and never re-ran the
  // placement when the transform moved. Watch each ancestor transform's
  // x/y imperatively instead, only while shown (the one state placement is
  // consumed in), and let a move bump _transformRev, which anchorPoint
  // reads to re-place; mapToItem already accounts for the transform.
  property int _transformRev: 0
  property var _transformWatchers: []
  Component {
    id: transformWatcher

    Connections {
      function onXChanged() { root._transformRev++ }
      function onYChanged() { root._transformRev++ }
    }
  }

  function _syncTransformWatch() {
    for (let i = 0; i < root._transformWatchers.length; i++)
      root._transformWatchers[i].destroy()
    root._transformWatchers = []
    if (!root._shown || !root.autoPlace) return
    const stop = root.bounds
    for (let item = root._placeItem; item !== null && item !== stop;
      item = item.parent) {
      const transforms = item.transform ?? []
      for (let i = 0; i < transforms.length; i++) {
        // Only Translate carries x/y; other transforms are covered by the
        // bindable geometry reads in _watchPosition.
        if (transforms[i].x === undefined) continue
        root._transformWatchers.push(
          transformWatcher.createObject(root, { target: transforms[i] }))
      }
    }
    // Re-place once on the show edge, so a bubble slid while hidden does
    // not paint at its creation-time position.
    root._transformRev++
  }
  on_PlaceItemChanged: root._syncTransformWatch()
  onBoundsChanged: root._syncTransformWatch()
  on_ShownChanged: root._syncTransformWatch()

  function _pointInBounds(item, x, y) {
    const bounds = root.bounds
    if (item === null || bounds === null) return Qt.point(0, 0)
    if (!root._watchPosition(item, bounds) || !root._watchPosition(bounds, item))
      return Qt.point(0, 0)
    return item.mapToItem(bounds, x, y)
  }

  // The anchor's parent origin plus its own x/y: the anchor's own scale and
  // rotation are deliberately excluded, so a press push is not a move.
  readonly property point anchorPoint: {
    void root._transformRev
    const item = root._placeItem
    if (item === null) return Qt.point(0, 0)
    if (item.parent !== null) return root._pointInBounds(item.parent, item.x, item.y)
    return root._pointInBounds(item, 0, 0)
  }

  readonly property real _naturalW: root._hasLines
    ? root._linesW + 2 * root.padX
    : labelText.implicitWidth + 2 * root.padX
  readonly property real _naturalH: root._hasLines
    ? root._linesH + 2 * root.padY
    : labelText.implicitHeight + 2 * root.padY

  // Available space is the bounds minus the border inset and this type's own
  // width cap. A bounds that has not been laid out yet (0 wide) contributes no
  // limit, so construction never sizes a bubble to nothing.
  readonly property real _availableW: {
    const b = root.bounds
    if (b === null || !(b.width > 0)) return root.maxWidth
    return Math.max(0, b.width - 2 * root.edge)
  }
  readonly property real _capW: root.maxWidth > 0
    ? Math.min(root._naturalW, root.maxWidth) : root._naturalW

  implicitWidth: root._availableW > 0
    ? Math.min(root._capW, root._availableW) : root._capW
  implicitHeight: root._naturalH
  width: implicitWidth
  height: implicitHeight

  readonly property var _placeResult: {
    // A host-owned bubble (!autoPlace, the bar's surface) never reads this:
    // x/y below substitute 0. Returning the inert shape here keeps every
    // ancestor-change from constructing the placement spec and bounds and
    // running Place.place for a result nobody consumes.
    if (!root.autoPlace) return ({ side: root.side, x: 0, y: 0 })
    const b = root.bounds
    const item = root._placeItem
    if (b === null || item === null || !(b.width > 0) || !(b.height > 0))
      return ({ side: root.side, x: 0, y: 0 })
    return Place.place({
      anchor: {
        x: root.anchorPoint.x,
        y: root.anchorPoint.y,
        width: item.width,
        height: item.height
      },
      bounds: { width: b.width, height: b.height },
      size: { width: root.width, height: root.height },
      preferred: root.side,
      align: root.align,
      gap: root.gap,
      edge: root.edge
    })
  }

  x: root.autoPlace ? root._placeResult.x : 0
  y: root.autoPlace ? root._placeResult.y : 0

  // ---------------------------------------------------------------- chrome

  // The shell's soft halo on the tighter tooltip profile. A child below the
  // card, so the corner radius agrees and the halo is part of the same fade.
  SoftShadow {
    host: card
    blur: 8
  }

  Rectangle {
    id: card

    anchors.fill: parent
    radius: RoundingPolicy.radius
    color: Ui.solid("background_0")
    border.width: 1
    border.color: Ui.solid("background_3")
  }

  Title {
    id: labelText

    level: 5
    visible: !root._hasLines
    anchors.left: parent.left
    anchors.right: parent.right
    anchors.leftMargin: root.padX
    anchors.rightMargin: root.padX
    anchors.verticalCenter: parent.verticalCenter
    text: root._label
    textFormat: root._markup ? Text.StyledText : Text.PlainText
    color: Ui.solid("foreground_0")
    wrapMode: Text.WordWrap
    elide: Text.ElideRight
  }

  // Icon-led rows: one small glyph plus its labeled line, left aligned. Row
  // width stretches to the column so overlong lines elide once the bubble caps
  // at maxWidth. implicitWidth is the natural content width the _linesW measure
  // reads - it never feeds layout, so the bubble/row sizing stays
  // one-directional.
  Column {
    id: linesCol

    visible: root._hasLines
    anchors.left: parent.left
    anchors.right: parent.right
    anchors.leftMargin: root.padX
    anchors.rightMargin: root.padX
    anchors.verticalCenter: parent.verticalCenter
    spacing: 3

    Repeater {
      id: linesRep

      model: root._lines
      onItemAdded: root._linesRev++
      onItemRemoved: root._linesRev++

      Item {
        id: lineRow

        required property var modelData

        // Optional second column: rows carrying `verb` render `name` + `verb`
        // with every verb starting on the widest name, so app verbs read as a
        // table. Rows without `verb` render one icon-led line.
        readonly property bool twoCol: lineRow.modelData.verb !== undefined
          && lineRow.modelData.verb !== null && String(lineRow.modelData.verb) !== ""
        // Two-icon metric row: one line carrying a download + upload value,
        // each pinned to its own statically sized column so a changing number
        // or unit never shifts the trailing column.
        readonly property bool metricRow: lineRow.modelData.icon2 !== undefined
          && lineRow.modelData.icon2 !== null && String(lineRow.modelData.icon2) !== ""
        readonly property real nameW: lineRow.twoCol ? nameText.implicitWidth : 0
        readonly property real verbW: lineRow.twoCol ? verbText.implicitWidth : 0
        readonly property real metric1W: lineRow.metricRow ? metricText1.implicitWidth : 0
        readonly property real metric2W: lineRow.metricRow ? metricText2.implicitWidth : 0
        width: linesCol.width
        implicitWidth: lineRow.metricRow
          ? metricRowItem.implicitWidth
          : (lineIcon.implicitWidth + root._lineGap
              + (lineRow.twoCol ? root._verbX + root._lineGap + verbText.implicitWidth
                : lineText.implicitWidth))
        height: Math.max(lineIcon.implicitHeight, lineRow.twoCol
          ? Math.max(nameText.implicitHeight, verbText.implicitHeight)
          : (lineRow.metricRow
              ? Math.max(metricText1.implicitHeight, metricText2.implicitHeight,
                root._lineIconSize)
              : lineText.implicitHeight))

        Icon {
          id: lineIcon

          visible: !lineRow.metricRow
          anchors.left: parent.left
          anchors.verticalCenter: parent.verticalCenter
          name: String(lineRow.modelData.icon ?? "")
          colorKey: String(lineRow.modelData.iconColor
            ?? (lineRow.modelData.colorKey ?? "foreground_0"))
          // Optional per-row accent for the glyph's indicator elements
          // (class="indicator" - the volume/mic muted marks): the row mirrors
          // its module icon, so a muted mark paints red here exactly as it does
          // in the bar.
          accentKey: String(lineRow.modelData.accentKey ?? "")
          size: root._lineIconSize
          dimTiers: Number(lineRow.modelData.dimTiers ?? 0)
        }

        Title {
          id: lineText

          level: 5
          visible: !lineRow.twoCol && !lineRow.metricRow
          anchors.left: lineIcon.right
          anchors.leftMargin: root._lineGap
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          text: String(lineRow.modelData.text ?? "")
          // StyledText, not RichText: elide is not available for RichText, so a
          // markup line in this capped bubble could not be truncated.
          textFormat: lineRow.modelData.markup === true ? Text.StyledText : Text.PlainText
          color: Ui.solid(String(lineRow.modelData.colorKey ?? "foreground_0"))
          elide: Text.ElideRight
        }

        Row {
          id: metricRowItem

          visible: lineRow.metricRow
          anchors.left: parent.left
          anchors.verticalCenter: parent.verticalCenter
          spacing: root._lineGap

          Icon {
            anchors.verticalCenter: parent.verticalCenter
            name: String(lineRow.modelData.icon ?? "")
            colorKey: String(lineRow.modelData.iconColor ?? "foreground_0")
            size: root._lineIconSize
            opacity: Number(lineRow.modelData.iconOpacity ?? 1)
          }
          Title {
            id: metricText1

            level: 5
            anchors.verticalCenter: parent.verticalCenter
            width: Math.max(48, root._metricCol1W, root._metricReservedW)
            horizontalAlignment: Text.AlignRight
            text: String(lineRow.modelData.text ?? "")
            color: Ui.solid(String(lineRow.modelData.colorKey ?? "foreground_0"))
            onTextChanged: root._linesRev++
          }
          Item { width: root._lineGap; height: 1 }
          Icon {
            anchors.verticalCenter: parent.verticalCenter
            name: String(lineRow.modelData.icon2 ?? "")
            colorKey: String(lineRow.modelData.iconColor2 ?? "foreground_0")
            size: root._lineIconSize
            opacity: Number(lineRow.modelData.iconOpacity2 ?? 1)
          }
          Title {
            id: metricText2

            level: 5
            anchors.verticalCenter: parent.verticalCenter
            width: Math.max(48, root._metricCol2W, root._metricReservedW)
            horizontalAlignment: Text.AlignRight
            text: String(lineRow.modelData.text2 ?? "")
            color: Ui.solid(String(lineRow.modelData.colorKey ?? "foreground_0"))
            onTextChanged: root._linesRev++
          }
        }

        // Lead column of a two-column row: fixed to the shared verb origin, so
        // shorter names leave trailing space and every verb starts aligned.
        // _nameColW is the shared natural width clamped to the capped bubble.
        Title {
          id: nameText

          level: 5
          visible: lineRow.twoCol
          anchors.left: lineIcon.right
          anchors.leftMargin: root._lineGap
          anchors.verticalCenter: parent.verticalCenter
          width: root._nameColW
          text: String(lineRow.modelData.name ?? "")
          textFormat: lineRow.modelData.markup === true ? Text.StyledText : Text.PlainText
          color: Ui.solid("foreground_0")
        }

        Title {
          id: verbText

          level: 5
          visible: lineRow.twoCol
          anchors.left: lineIcon.right
          anchors.leftMargin: root._lineGap + root._nameColW + root._lineGap
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          text: String(lineRow.modelData.verb ?? "")
          color: Ui.solid("foreground_0")
          elide: Text.ElideRight
        }
      }
    }
  }

  // ------------------------------------------------------------- measuring

  // Bumped on every row add/remove so the measures below re-run. They
  // intentionally do NOT read the column's implicit size: a positioner does not
  // refresh implicitWidth/Height for children a Repeater adds after creation
  // (stale 0 = an empty sliver). The walk reads the live delegates, whose own
  // metrics are always current.
  property int _linesRev: 0

  // Row geometry shared by the measure passes and the delegates: 14px glyph
  // plus the gap ahead of the text.
  readonly property real _lineIconSize: 14
  readonly property real _lineGap: 6

  // Widest `widthOf` over the live delegates, refreshed by _linesRev.
  function _maxRowWidth(widthOf) {
    void root._linesRev
    let w = 0
    const n = linesRep.count
    for (let i = 0; i < n; i++) {
      const it = linesRep.itemAt(i)
      if (it && widthOf(it) > w) w = widthOf(it)
    }
    return Math.ceil(w)
  }

  // Widest lead name across two-column rows, so their verbs align on it.
  readonly property real _verbX: root._maxRowWidth(it => it.nameW)

  // Widest verb across two-column rows: the name column has to leave room for
  // it inside the capped bubble.
  readonly property real _verbW: root._maxRowWidth(it => it.verbW)

  // Rendered name column, shared by every two-column row so verbs still align.
  // Natural widths feed _linesW; this clamps the laid-out column to what the
  // capped bubble can hold beside the widest verb, so an overlong app name
  // elides inside its column instead of painting past the bubble.
  readonly property real _nameColW: {
    void root._linesRev
    const cap = root.maxWidth
    if (cap <= 0) return root._verbX
    const avail = cap - 2 * root.padX - root._lineIconSize - 2 * root._lineGap
      - root._verbW
    return Math.max(0, Math.min(Math.floor(avail), root._verbX))
  }

  // Reserved space for the widest value the throughput form can produce, so the
  // bubble never widens as a counter moves between units.
  TextMetrics {
    id: metricWideProbe
    font.family: Ui.fontFamily
    font.pixelSize: Ui.fontS
    text: "9999.99 GB/s"
  }
  readonly property real _metricReservedW: metricWideProbe.width

  // Widest value in each column of a two-icon metric row: both value columns
  // stay at least this wide, so a changing number or unit never narrows the
  // next column's start.
  readonly property real _metricCol1W: root._maxRowWidth(it => it.metricRow ? it.metric1W : 0)
  readonly property real _metricCol2W: root._maxRowWidth(it => it.metricRow ? it.metric2W : 0)

  // Widest row (glyph + gap + natural text width). The bubble sizes from this,
  // never from the rows' laid-out widths: each row stretches to the column so
  // overlong lines elide, and sizing content from the bubble that sizes from it
  // settles at zero.
  readonly property real _linesW: root._maxRowWidth(it => it.implicitWidth)

  // Exact rendered height: row heights plus the column spacing.
  readonly property real _linesH: {
    void root._linesRev
    let h = 0
    const n = linesRep.count
    for (let i = 0; i < n; i++) {
      const it = linesRep.itemAt(i)
      if (it) h += it.height
    }
    return n > 0 ? h + (n - 1) * linesCol.spacing : 0
  }
}
