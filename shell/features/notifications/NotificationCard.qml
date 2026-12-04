pragma ComponentBehavior: Bound

import QtQml
import QtQuick
import QtQuick.Shapes
import Quickshell.Services.Notifications
import qs.common
import qs.features.notifications
import "NotificationsLib.js" as NotificationsLib
import "../../common/text/StringUtils.js" as SU
import "../../common/text/Format.js" as Format

// One notification, as a card. Everything drawn here is read off the entry's
// plain-value snapshot rather than off the Notification itself, and that is not
// a style choice: the Notification is destroyed the moment `closed` returns,
// while this card is still on screen for its exit fade. Reading the object
// directly would mean reading freed memory for the length of a fade.
//
// The entry is the row, because a row is a notification and the pile's array
// holds nothing else. The entry is also what the card names rather than
// dereferences: an action button calls `entry.invokeAction(identifier)`,
// which the entry resolves against its own live pointer.
//
// Layout, from the requirement:
//
//   | appicon > app <spacing> <time> |
//   | <title>                        |
//   | <preview> or <body>  <provided_icon> |
//   | <volume / progress lane>       |
//   +--------------------------------+
//   | action 1 | action 2            |  <- the action bar, edge to edge
//   +--------------------------------+
//
// The artwork shares the body's row and centers against it. It is taller
// than a one-line body, so on a short body the artwork is what decides the
// row's height - but it never pulls the text off its own line, which is the
// mac-style read: the sentence sits where it would with no image at all.
Rectangle {
  id: root

  // The row, as the Repeater hands it over. `modelData` rather than the role's
  // own name: naming the field `entry` and declaring it `required` does NOT
  // receive a ListModel role inserted as a live object on this build
  // (measured - "Required property entry was not initialized", no delegate),
  // while `modelData` does. `entry` is the derived name for it.
  required property var modelData

  readonly property var entry: root.modelData
  // A delegate can briefly outlive its entry when a dismissal and a dock flip
  // land in the same turn: Qt hands over an empty JS object for the dead role.
  // Nothing may paint from that object - not even a border on an empty card.
  readonly property bool hasEntry: !!root.entry && Number(root.entry.notifId) > 0
  visible: root.hasEntry

  // A complete empty snapshot, so every read below is a read of a field that
  // exists. A half-built `{}` makes each of those bindings evaluate to
  // `undefined` for the frames before `modelData` resolves, and an
  // `undefined` on a typed property is a warning per property rather than one
  // about the real cause.
  readonly property var _emptyShot: ({
    id: 0,
    summary: "",
    body: "",
    appName: "",
    appIcon: "",
    desktopEntry: "",
    image: "",
    preview: "",
    clock: "",
    progress: -1,
    vol: -1,
    volMuted: false,
    hideMeta: false,
    iconColor: "",
    urgency: -1,
    actions: []
  })
  readonly property var shot: (root.entry ? root.entry.snapshot : null) || root._emptyShot

  // The link under the pointer, "" when the pointer is on none of them.
  //
  // The body text's handler fills this in as the pointer moves: it knows
  // where the pointer is, and the text knows which anchor a position falls
  // in. A plain item is not sent hover events in Qt 6 - `Item.hoverEnabled`
  // is gone from the QML API - so the text's own `hoveredLink` never moves
  // and cannot be the answer.
  property string hoveredLink: ""

  // The body as it is drawn: the sender's markup with the shell's link
  // treatment on it - the anchors in the theme's accent color and without
  // an underline of their own, and the one under the pointer underlined.
  readonly property string bodyMarkup: SU.linkMarkup(
    String(root.shot.body), root.linkColor, root.hoveredLink)

  // The color the body's links are painted in.
  //
  // The theme's accent rather than the palette's link color: the shell is
  // themed, and a link a theme switch does not reach is a link that keeps
  // the wrong color across one. The accent is also what says "this does
  // something" everywhere else in the shell, and with the underline gone
  // until the pointer arrives, the color is what says it is a link at all.
  readonly property string linkColor: String(Ui.solid("accent"))

  // Urgency, read off the snapshot rather than off the live Notification.
  //
  // The card is still on screen for its exit fade after the Notification is
  // destroyed, and a live read answers "not urgent" for the length of that
  // fade - so the card would lose its urgent face exactly as it left. The
  // snapshot is a plain value, and it outlives the object it was copied from.
  readonly property bool urgent: root.shot.urgency === NotificationUrgency.Critical

  // The card's own surface. An urgent card is the theme's background shifted
  // toward the theme's red - five percent of it - so the urgency is on the
  // card's face and not only on its border, and the shift is the theme's own
  // red rather than a color chosen here.
  //
  // Five percent, and not more, because this is the card's SURFACE: the text
  // on it has to stay readable and the card has to stay a card. At a third
  // the surface stopped being the theme's background tinted by a red and
  // became a red panel, which is a louder thing than a notification should
  // be. The crisp signal is the border, which is already the theme's red;
  // this is the warmth under it.
  readonly property real urgentMix: 0.05
  readonly property color fill: root.urgent
    ? Ui.mix("background_0", "red", root.urgentMix)
    : Ui.solid("background_0")

  // Padding, one step below the panel's Ui.m: a card is read at a glance and
  // re-read often, so the air that suits a panel costs a notification a whole
  // line of body. 10 rather than Ui.s because Ui.s (8) put the body flush
  // against the border on a 2px edge.
  readonly property int padV: 10
  readonly property int padH: 10
  readonly property int iconSize: 20
  // The thumbnail a sender provides (`shot.image`), painted on the right of
  // the body in the macOS-style layout. Larger than the app icon above, since
  // it is artwork rather than identity.
  readonly property int providedIconSize: 40
  // The gap between the card's own blocks (title, meta line, body). One
  // property so the card tightens as a whole: at Ui.s the gaps were 32px of the
  // card's height for content that is one line each.
  readonly property int gap: 6

  // --- the action bar ----------------------------------------------------
  //
  // A sender's actions are drawn as one full-width band along the card's foot,
  // split into equal cells, rather than as standalone buttons in the content.
  // The old flow sized every button to its own label: two short actions left a
  // ragged gap in the middle of the card, a long one wrapped onto a second row,
  // and the spacing then said more about the labels than about the card. Equal
  // cells say what the list means - these actions are peers - and they end at
  // the card's own frame instead of floating a button's width inside it.
  readonly property var actions: {
    const list = root.shot.actions
    if (!list) return []
    const kept = []
    for (let i = 0; i < list.length; i++) {
      // An action with no label has nothing to draw and no cell to claim: the
      // old flow hid it, and a blank segment is the worse answer.
      if (String(list[i].text) !== "") kept.push(list[i])
    }
    return kept
  }
  readonly property bool hasActions: root.actions.length > 0
  // The sender's default activation: a lone action, labelled or not.
  //
  // Deliberately not `actions`: that is the list the bar DRAWS, and an action
  // with no label gets no cell. A lone hidden action is still the sender's
  // default, and the body click is then the only way to reach it. This is the
  // one place the card reads the raw list.
  readonly property var defaultAction: {
    const list = root.shot.actions
    return list && list.length === 1 ? list[0] : null
  }
  // Tall enough for a label plus the air the card's own padding gives text.
  readonly property int actionBarHeight: 34
  // The band's rules. A hairline rather than the card's 2px frame: the frame
  // is the heavier line, and it is the one that closes the bottom of the band -
  // which is why the band draws no rule of its own there. A firm tint rather
  // than a whisper: at 0.16 the rule read as a seam in the background instead
  // of as a line, and a separator nobody can see is not a separator.
  readonly property color ruleColor: Ui.tint("foreground_1", 0.4)

  // The bar's own model, a mirror of `actions`. A Repeater over the array
  // itself would rebuild every cell on each snapshot replacement - a media
  // player refreshes its notification once a second - which drops the hover
  // and the press on a button under the pointer for content that did not
  // move. The pile has a model for the same reason (see NotificationsView).
  ListModel {
    id: actionRows
  }

  onActionsChanged: root._syncActionRows()

  // Mirror `actions` into the bar's model, row-wise, and write only the rows
  // that actually changed: a content update that leaves the action list alone
  // must not touch the delegates at all.
  function _syncActionRows() {
    const next = root.actions
    let i = 0
    for (; i < next.length && i < actionRows.count; i++) {
      const row = actionRows.get(i)
      if (row.identifier === next[i].identifier && row.text === next[i].text) continue
      actionRows.setProperty(i, "identifier", next[i].identifier)
      actionRows.setProperty(i, "text", next[i].text)
    }
    // Rows past the new end go, missing ones come in at the tail: a sender
    // gives its actions in order and nothing here rearranges them.
    while (actionRows.count > next.length) actionRows.remove(actionRows.count - 1)
    for (; i < next.length; i++) {
      actionRows.append({ identifier: next[i].identifier, text: next[i].text })
    }
  }

  // The one door for "run this action": the bar's cells, and the body click
  // when a single action is the card's default activation. Two pointers, one
  // intent, so they resolve through the same call and cannot disagree about
  // what an action is.
  function _invokeAction(identifier) {
    if (!root.entry) return false
    return root.entry.invokeAction(String(identifier))
  }

  // Manual handling is not history. The service suppresses the record and
  // removes its row; this card only needs to name the notification it was
  // clicked for, including on the synchronous close an action can cause.
  function _markHandled() {
    Notifications.markHandled(root.entry ? root.entry.notifId : -1)
  }

  color: root.fill
  border.width: 2
  border.color: root.urgent ? Theme.color("red") : Theme.color("accent")
  // Corners follow RoundingPolicy (hypr.decoration.rounding): the card
  // inherits the shell's own decoration rounding, so it never disagrees
  // with it. The pile is a stack of rectangles and the corners are where
  // two adjacent cards read as separate.
  radius: RoundingPolicy.radius
  clip: true
  width: parent.width
  // The height is the content's, and it is set rather than left implicit
  // because nothing lays this card out any more: a Column would, and the
  // Column is what cannot carry the slide (see _place). Notifications.yOf
  // reads cardHeight back off the entry to place the cards below. The
  // six-line body cap is what stops a corner pile growing to screen height.
  //
  // The frame is what the content is inset by: `border.width` at the top (the
  // countdown is drawn ON that border, not in a band of its own) and at the
  // bottom (where the action bar stops above it). Reserving exactly what the
  // content column is offset by keeps the countdown's one-pixel overdraw from
  // growing the card.
  implicitHeight: body.implicitHeight + 2 * root.padV + root.border.width
    + (root.hasActions ? actionBar.height + root.border.width : 0)
  height: root.implicitHeight

  readonly property int expiryDuration: root.hasEntry ? root.entry.deadlineMs : 0
  readonly property real expiryAt: root.expiryDuration > 0
    ? root.entry.armedAt + root.expiryDuration : 0
  readonly property bool expiryPaused: Notifications._hoverActive
  readonly property bool expiryMotion: Notifications.animationsEnabled
  property real expiryFraction: 0

  function _syncExpiryLine() {
    expiryTween.stop()
    const remaining = root._sampleExpiryLine()
    if (remaining > 0 && root.expiryMotion && !root.expiryPaused) {
      expiryTween.duration = remaining
      expiryTween.start()
    }
  }

  function _sampleExpiryLine() {
    if (root.expiryAt <= 0 || root.departing) {
      root.expiryFraction = 0
      return 0
    }
    const remaining = Math.max(0, root.expiryAt - Notifications._now())
    root.expiryFraction = Math.min(1, remaining / root.expiryDuration)
    return remaining
  }

  onExpiryAtChanged: Qt.callLater(root._syncExpiryLine)
  onExpiryDurationChanged: Qt.callLater(root._syncExpiryLine)
  onExpiryPausedChanged: Qt.callLater(root._syncExpiryLine)
  onExpiryMotionChanged: Qt.callLater(root._syncExpiryLine)
  onDepartingChanged: Qt.callLater(root._syncExpiryLine)

  // The countdown, flush with the card's top border: it starts at the top-left
  // border start and drains to the right.
  //
  // One QtQuick.Shapes element on the card's own border band - no overlay, no
  // mask. `strokeWidth` is exactly `border.width`, the same band the card's
  // border occupies, so the line never overdraws onto the notification body
  // and never changes the card's height; `root.border.color` is the same
  // color the border uses. The recolored segment sits on the border centerline
  // inset by `border.width / 2`, so its width matches the border's. `_endBlend`
  // fades the countdown color into the border color over a few pixels at both
  // ends (`strokeGradient`), meeting the continuing border without a hard seam.
  Shape {
    id: expiryLine

    anchors.fill: parent
    visible: root.expiryAt > 0 && !root.departing && root.expiryFraction > 0

    readonly property real _borderWidth: root.border.width
    readonly property real _inset: root.border.width / 2
    readonly property real _cornerRadius: Math.max(0, root.radius - root.border.width / 2)
    // Seamless end blending only on rounded cards; square borders keep harsh joints.
    readonly property bool _fadeEnds: root.radius > 0
    // Rounded cards recolor the straight top segment plus the corner arc;
    // square cards recolor the whole inside top bar with harsh joints.
    readonly property real _lineLength: root.radius > 0
      ? (width - 2 * root.radius) * root.expiryFraction
      : (width - 2 * expiryLine._inset) * root.expiryFraction
    readonly property color _lineColor: Ui.solid(root.urgent ? "accent" : "red")

    ShapePath {
      id: expiryPath

      strokeColor: expiryLine._lineColor
      strokeWidth: expiryLine._borderWidth
      fillColor: "transparent"
      capStyle: ShapePath.FlatCap
      joinStyle: ShapePath.RoundJoin

      // Follow the border's curve at the left start, then run straight along
      // the top border; `_endBlend` fades at both ends, and the recolored arc
      // meets the continuing border at the corner.
      PathMove { x: expiryLine._inset; y: expiryLine._inset + expiryLine._cornerRadius }
      PathArc {
        x: expiryLine._inset + expiryLine._cornerRadius
        y: expiryLine._inset
        radiusX: expiryLine._cornerRadius
        radiusY: expiryLine._cornerRadius
      }
      PathLine {
        x: expiryLine._inset + expiryLine._cornerRadius + expiryLine._lineLength
        y: expiryLine._inset
      }

      // Seamless joints: blend countdown color into border color at both ends.
      strokeGradient: LinearGradient {
        x1: expiryLine._inset
        y1: expiryLine._inset + expiryLine._cornerRadius
        x2: expiryLine._inset + expiryLine._cornerRadius + expiryLine._lineLength
        y2: expiryLine._inset

        GradientStop { position: 0; color: expiryLine._fadeEnds ? root.border.color : expiryLine._lineColor }
        GradientStop { position: expiryPath._endBlend; color: expiryLine._lineColor }
        GradientStop { position: 1 - expiryPath._endBlend; color: expiryLine._lineColor }
        GradientStop { position: 1; color: expiryLine._fadeEnds ? root.border.color : expiryLine._lineColor }
      }

      // Blend width in position units; a short line blends over its half.
      readonly property real _endBlend: expiryPath._endBlendPx > 0 && expiryLine._fadeEnds
        && (expiryLine._cornerRadius + expiryLine._lineLength) > 0
        ? Math.min(0.5, expiryPath._endBlendPx / (expiryLine._cornerRadius + expiryLine._lineLength)) : 0
      readonly property real _endBlendPx: 2 * Ui.s
    }
  }

  NumberAnimation {
    id: expiryTween

    target: root
    property: "expiryFraction"
    to: 0
    easing.type: Easing.Linear
  }

  Timer {
    interval: 250
    repeat: true
    running: expiryLine.visible && !root.expiryMotion && !root.expiryPaused
    onTriggered: root._sampleExpiryLine()
  }

  // The slide. Two measured facts about this build (Quickshell 0.3.1 / Qt
  // 6.11.2) decide its shape, and both are the reason it is not written the
  // obvious way:
  //
  //   - a Column assigns its children's y itself, and a Behavior never sees
  //     that assignment. A Column whose middle child collapsed moved the cards
  //     below from y=48 to y=24 in one frame, while the same property driven
  //     by a binding tweened 24 -> 33.8 -> 40.8 -> 44.0 over the same
  //     interval. So this card is not laid out by a Column; Notifications.yOf
  //     gives the target and the card's y is a binding, which the Behavior can
  //     see. See NotificationsView for why the pile is an Item.
  //
  //   - a Repeater over a plain JS array recreates every delegate whenever the
  //     array changes, and a recreated delegate starts AT its bound value,
  //     which is a slide with no distance. The pile is therefore repeated over
  //     a row-wise model (NotificationsView.rows), whose surviving rows keep
  //     their delegates - measured, an array-backed Repeater went from
  //     serials 32,33,34,35,31 to 43,44,45,42 across one dismissal while a
  //     ListModel-backed one kept 11,15,13,12.
  //
  // `Notifications.yOf` sums the card heights above this one, which is why
  // this card publishes its own below: a card's height is its content - the
  // six-line body cap, the buttons - and nothing else knows it.
  //
  // `yOf` is the whole answer at either dock. At the top the box's y is the
  // constant `topInset` and the pile grows downward from it. At the bottom the
  // box is anchored by its bottom edge and grows upward, so a card placed at
  // its final `yOf` starts below the bar while the box catches up - that is
  // the vertical half of its entrance, and it is off screen horizontally for
  // that window so it reads as arriving from the corner.
  //
  // The old correction against the box's shortfall is gone on purpose: it read
  // the pile total the frame a new card reported its measured height, and a
  // slide distance derived from that same first-frame height jumped with it.
  // Together they parked the card a slot out of place at deeper stacks.
  y: Notifications.yOf(root.entry)

  // The push when the pile grows or shrinks glides here. The dock change is the
  // one exception: the order reverses there, so the cards take their new slots
  // on one frame instead of passing through each other.
  Behavior on y {
    enabled: !Notifications.snapReflow && Notifications.animationsEnabled
    NumberAnimation { duration: Notifications.motionMs; easing.type: Notifications.motionEasing }
  }

  // The card animates itself on both ends of its life: it slides in from just
  // off the right screen edge and fades up, and on release it slides straight
  // back out to the right and fades down - no vertical leg on the way out.
  // The offset lives in a transform, not in x/y, so the reflow layout above
  // stays the single owner of the card's geometry.
  //
  // Every card enters on the diagonal: it starts a slot off its own y on the
  // bar's side - a top bar brings it down out of the top-right corner, a bottom
  // bar brings it up out of the bottom-right corner - so it appears to come
  // from the corner its pile is docked against, whether it opens the pile or
  // joins one already up. Departure drops that leg entirely: every card leaves
  // on the same horizontal line, whatever path it arrived on.
  //
  // `entered` is false for the frame the delegate is built and flipped on the
  // next turn, giving the start offset a frame to land before the Behavior
  // carries it home. With motion off there is no offset and no fade: the card
  // snaps straight to its place, and snaps out on release.
  property bool entered: false
  readonly property bool departing: root.entry ? root.entry.leaving : false
  readonly property real _dirY: Notifications.atTop ? -Notifications.entrySlideY : 0
  // One card plus the pile margin (win.margin is Ui.s) puts the card's near
  // edge at the screen edge, just outside the visible area. The sign follows
  // the chosen side: a right-docked pile slides in from the right, a left-
  // docked one from the left. Exit is the same offset in reverse.
  readonly property real _slideX: (Notifications.atRight ? 1 : -1) * (parent.width + Ui.s)

  property real slideX: !Notifications.animationsEnabled ? 0
    : (!root.entered || root.departing) ? root._slideX : 0
  // Only admission has a vertical leg. A departing card holds its y at rest so
  // it leaves along one horizontal line whatever its entrance looked like.
  property real slideY: (!Notifications.animationsEnabled || root.departing || root.entered) ? 0
    : root._dirY

  // All notification motion shares one clock and one curve. Each Behavior is
  // gated on animationsEnabled, so a direct NumberAnimation loses no policy.
  Behavior on slideX { enabled: Notifications.animationsEnabled; NumberAnimation { duration: Notifications.motionMs; easing.type: Notifications.motionEasing } }
  Behavior on slideY { enabled: Notifications.animationsEnabled; NumberAnimation { duration: Notifications.motionMs; easing.type: Notifications.motionEasing } }

  transform: Translate {
    x: root.slideX
    y: root.slideY
  }

  Component.onCompleted: {
    root._syncActionRows()
    Qt.callLater(root._syncExpiryLine)
    Qt.callLater(() => { root.entered = true })
  }

  // The height this card publishes to the pile. A freshly constructed delegate
  // measures a few pixels short for one frame - the body has not wrapped - and
  // the pile corrects that by a few pixels over the next one, through the same
  // slide every other reflow uses.
  onHeightChanged: {
    // -> Single write-back so the pile geometry cache stays in step.
    if (root.entry) Notifications.noteCardHeight(root.entry, root.height)
  }


  // Fade with the slide: up on admission, down on release. The controller
  // keeps a released entry in the pile until this has landed, so the slide has
  // a gap to move into and the window stays mapped until the last card goes.
  // `entered` gates the fade-in to the same turn the slide starts, so a card
  // is never solid before it begins moving.
  opacity: {
    if (!root.hasEntry || root.departing) return 0
    if (!Notifications.animationsEnabled) return 1
    return root.entered ? 1 : 0
  }

  Behavior on opacity {
    enabled: Notifications.animationsEnabled
    // -> The shared notification clock and curve, so the fade lands with the slide.
    NumberAnimation { duration: Notifications.motionMs; easing.type: Notifications.motionEasing }
  }

  // The exit publishes two edges off the card's own live opacity rather than
  // off fractions of the tween's duration, because the card is the only thing
  // that knows how visible it is:
  //
  //   - half gone: the card gives its slot up, so the cards after it start
  //     gliding into the gap while it finishes fading instead of waiting for
  //     the last frame. Invisible to the user as a step; it is what makes the
  //     pile close the gap when the exiting card is still half there.
  //   - gone: the controller drops the entry.
  //
  // With motion off the opacity binding is already 0, so both land at once and
  // the card leaves without waiting on a clock.
  onOpacityChanged: {
    if (!root.departing) return
    if (root.opacity <= 0.5) Notifications.noteExitHalfway(root.entry)
    if (root.opacity <= 0.02) Notifications.noteExitDone(root.entry)
  }

  // The card's own click surface, stacked under the action bar: a click on a
  // cell lands on that cell's MouseArea first, and only a click anywhere else
  // on the card reaches this one.
  MouseArea {
    anchors.fill: parent
    acceptedButtons: Qt.LeftButton | Qt.RightButton
    onClicked: mouse => {
      // Left first: activateSender's own contract is that it is called BEFORE
      // anything else for this notification, because a sender that answers by
      // mapping a new window takes focus itself and a request that landed
      // afterwards would pull focus back off it.
      if (mouse.button === Qt.RightButton) {
        Notifications.dismiss(root.entry ? root.entry.notifId : -1)
        return
      }
      // A lone action is the sender's default activation, so the body click
      // reaches it as well as its own cell in the action bar. Both pointers go
      // through `_invokeAction`; the list behind them differs on purpose (see
      // `defaultAction`). Falls back to focusing the sender when the entry is
      // already gone.
      if (root.defaultAction && root._invokeAction(root.defaultAction.identifier)) {
        root._markHandled()
        return
      }
      // The snapshot carries appName, appIcon and desktopEntry, which is the
      // whole of what the matcher reads - so the card never has to hold the
      // live notification to identify its sender.
      WindowFocus.activateSender(root.shot)
      root._markHandled()
    }
  }

  // The volume lane's percent reserve: a full three digits, so the lane
  // beside it does not move as the level goes 9% -> 10% -> 100%. The
  // island's own percentColumn, same text, same font. Lives here rather
  // than in the body Column because a positioner would spend a spacing gap
  // on even a zero-size child.
  TextMetrics {
    id: volReserve

    font.family: Ui.fontFamily
    font.pixelSize: Ui.fontXs
    text: "100%"
  }

  Column {
    id: body

    anchors.left: parent.left
    anchors.right: parent.right
    anchors.top: parent.top
    anchors.leftMargin: root.padH
    anchors.rightMargin: root.padH
    anchors.topMargin: root.padV + root.border.width
    spacing: root.gap

    // --- header: app icon, app name, time ---
    //
    // macOS-style top line: the sending app's identity on the left, the
    // arrival time on the right. The app icon is the app's own (never the
    // sender's artwork, which lives on the right of the body below), so a
    // notification carrying an image still names its sender up here.
    Row {
      width: parent.width
      spacing: root.gap
      // One fact: the sender asked for no meta line, so the line goes whole -
      // icon, name and clock - rather than only losing its clock and leaving
      // the sender's name floating over the title.
      visible: !root.shot.hideMeta && (appIcon.visible || appName.visible || time.visible)

      Image {
        id: appIcon

        anchors.verticalCenter: parent.verticalCenter
        source: root.appIconUrl
        asynchronous: true
        retainWhileLoading: true
        cache: true
        width: root.appIconUrl === "" ? 0 : root.iconSize
        height: width
        visible: width > 0
        fillMode: Image.PreserveAspectFit
        sourceSize.width: root.iconSize * 2
        sourceSize.height: root.iconSize * 2
      }

      Text {
        id: appName

        anchors.verticalCenter: parent.verticalCenter
        width: Math.max(0, parent.width
          - (appIcon.visible ? appIcon.width + parent.spacing : 0)
          - (time.visible ? time.implicitWidth + parent.spacing : 0))
        text: String(root.shot.appName)
        color: Ui.tint("foreground_1", 0.7)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontM
        font.bold: true
        elide: Text.ElideRight
        textFormat: Text.PlainText
        visible: text !== ""
      }

      Text {
        id: time

        anchors.verticalCenter: parent.verticalCenter
        visible: String(root.shot.clock) !== ""
        text: String(root.shot.clock)
        color: Ui.tint("foreground_1", 0.5)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontM
        textFormat: Text.PlainText
        elide: Text.ElideRight
      }
    }

    // --- title ---
    Text {
      id: title

      width: parent.width
      text: String(root.shot.summary)
      color: Ui.solid("foreground_0")
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontCardTitle
      font.bold: true
      elide: Text.ElideRight
      textFormat: Text.PlainText
      visible: text !== ""
    }

    // --- the preview: the captured frame itself ---
    //
    // A hint (`x-vb-preview`, see NotificationsLib.previewOf) rather than the
    // D-Bus `image-path`, which stays the small artwork beside the body: this
    // is the thing the notification is ABOUT - a screenshot's own frame - and
    // it takes the body's place instead of sitting next to it, because the
    // sender's caption for a screenshot is worth less than the shot.
    Image {
      id: preview

      width: parent.width
      // The height follows the image's own aspect up to a cap: a tall phone
      // screenshot must not turn one notification into a full-height card.
      // The 16:9 fallback is the first frames, before the source has loaded
      // and its implicit size says anything.
      readonly property real aspect: implicitWidth > 0 && implicitHeight > 0
        ? implicitHeight / implicitWidth : 9 / 16
      height: Math.round(Math.min(root.previewMaxHeight, width * aspect))
      visible: root.hasPreview
      source: root.previewUrl
      asynchronous: true
      retainWhileLoading: true
      cache: true
      fillMode: Image.PreserveAspectFit
      // Decoded at twice the drawn HEIGHT, not the drawn width: the height is
      // the dimension the cap bounds, so a portrait capture decodes at the
      // size it is drawn instead of at a 330-wide box it can never fill. Qt
      // keeps the aspect when only one side is set, so a wide capture gets the
      // same 2x on its height as a tall one.
      sourceSize.height: Math.max(1, Math.round(preview.height * 2))
    }

    // --- body: text on the left, provided icon on the right, no gap ---
    Row {
      id: bodyRow

      width: parent.width
      spacing: 0
      visible: bodyText.visible || root.hasProvidedIcon

      Text {
        id: bodyText

        width: root.hasProvidedIcon
          ? Math.max(0, parent.width - providedIcon.width) : parent.width
        // A preview replaces the body rather than joining it: the card has
        // one thing to show, and two would only shrink both.
        visible: String(root.shot.body) !== "" && !root.hasPreview
        text: root.bodyMarkup
        textFormat: Text.RichText
        color: Ui.solid("foreground_1")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontM
        wrapMode: Text.WordWrap
        maximumLineCount: 6
        elide: Text.ElideRight
        onLinkActivated: link => {
          root._markHandled()
          Qt.openUrlExternally(link)
        }

        // The pointer over a link, and the link that says so.
        //
        // The handler, not the text's own `hoveredLink`: that property is
        // fed by hover events, and a plain item does not get them in Qt 6 -
        // `Item.hoverEnabled` is gone from the QML API, and a handler is
        // what receives the pointer now. The handler knows where the
        // pointer is, and the text knows which anchor a position falls in.
        HoverHandler {

          // The pointer shape is the LINK's, not the body's: the shape
          // follows the link under the pointer, so the rest of the body
          // keeps the arrow it deserves.
          cursorShape: root.hoveredLink !== ""
            ? Qt.PointingHandCursor : Qt.ArrowCursor

          // The link under the pointer. The text is asked rather than told,
          // because Qt underlines every anchor by itself and its CSS has no
          // way to underline one anchor only - so the shell names the anchor
          // under the pointer and underlines that one itself.
          onPointChanged: {
            if (!hovered) return
            root.hoveredLink = bodyText.linkAt(point.position.x, point.position.y)
          }

          // Off the text, there is no link under the pointer.
          onHoveredChanged: {
            if (!hovered) root.hoveredLink = ""
          }
        }
      }

      Image {
        id: providedIcon

        // A preview supersedes it: one sender showing the same picture twice,
        // once as the card's body and once as a stamp under it, is a card
        // arguing with itself.
        visible: root.hasProvidedIcon
        source: root.providedImageUrl
        asynchronous: true
        retainWhileLoading: true
        cache: true
        width: root.hasProvidedIcon ? root.providedIconSize : 0
        height: width
        fillMode: Image.PreserveAspectFit
        sourceSize.width: root.providedIconSize * 2
        sourceSize.height: root.providedIconSize * 2
      }
    }

    // --- the volume lane ---
    Row {
      width: parent.width
      spacing: root.gap
      visible: root.hasVolumeLane

      Icon {
        id: volIcon

        anchors.verticalCenter: parent.verticalCenter
        name: NotificationsLib.volIconFor(root.shot.vol / 100, root.shot.volMuted)
        colorKey: "foreground_1"
        accentKey: (root.shot.volMuted || root.shot.vol / 100 <= 0.01) ? "red" : ""
        dimTiers: NotificationsLib.volDimTiersFor(root.shot.vol / 100, root.shot.volMuted)
        size: root.iconSize
      }

      ProgressBar {
        anchors.verticalCenter: parent.verticalCenter
        width: Math.max(0, parent.width - volIcon.width - volPercent.width - 2 * parent.spacing)
        height: 6
        value: Math.max(0, root.shot.vol)
        dimWhenEmpty: false
        glideMs: Ui.fastMs
        animationsEnabled: Notifications.animationsEnabled
      }

      Text {
        id: volPercent

        anchors.verticalCenter: parent.verticalCenter
        width: Math.ceil(volReserve.advanceWidth)
        horizontalAlignment: Text.AlignRight
        text: Math.round(Math.max(0, root.shot.vol)) + "%"
        color: Ui.tint("foreground_1", 0.55)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontXs
        textFormat: Text.PlainText
        elide: Text.ElideRight
      }
    }

    // --- the generic progress bar ---
    Row {
      width: parent.width
      spacing: root.gap
      visible: root.shot.progress >= 0 && !root.hasVolumeLane

      ProgressBar {
        id: bar

        anchors.verticalCenter: parent.verticalCenter
        width: Math.max(0, parent.width - progressLabel.width - parent.spacing)
        height: 6
        value: Math.max(0, root.shot.progress) * 100
        dimWhenEmpty: false
        glideMs: Ui.fastMs
        animationsEnabled: Notifications.animationsEnabled
      }

      Text {
        id: progressLabel

        anchors.verticalCenter: parent.verticalCenter
        text: Format.percent(Math.max(0, root.shot.progress))
        color: Ui.tint("foreground_1", 0.5)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontXs
        textFormat: Text.PlainText
      }
    }

  }

  // --- the action bar ---
  //
  // Anchored to the card's foot rather than carried by the content column: the
  // band is the card's, so its fills and its rules reach the frame instead of
  // stopping at the text's padding. It stops at the frame on all three sides -
  // the two side borders and the bottom one - which is both what keeps the
  // frame a closed line around it and what leaves that bottom border as the
  // line closing the band.
  Item {
    id: actionBar

    anchors.left: parent.left
    anchors.right: parent.right
    anchors.bottom: parent.bottom
    anchors.leftMargin: root.border.width
    anchors.rightMargin: root.border.width
    anchors.bottomMargin: root.border.width
    height: root.actionBarHeight
    visible: root.hasActions

    // The rule over the band, full width: one that stopped short of the frame
    // would read as an underline on the body rather than as a section's edge.
    Rectangle {
      id: actionBarRule

      width: parent.width
      height: 1
      color: root.ruleColor
    }

    Row {
      anchors.top: actionBarRule.bottom
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.bottom: parent.bottom
      spacing: 0

      Repeater {
        // The mirror, not `root.actions`: the array is a fresh object on every
        // snapshot replacement and would take every cell with it.
        model: actionRows

        delegate: Item {
          id: actionCell

          // An action arrives as a pair of strings, which is all the card
          // draws; the object it came from dies with the notification.
          required property string identifier
          required property string text
          required property int index

          // Divided by the rows the bar actually repeats over, not by the
          // sender's raw list: the cells tile the model they are built from,
          // and this is the window `_syncActionRows` keeps that model equal to.
          width: actionBar.width / Math.max(1, actionRows.count)
          height: parent.height

          // Hover is a handler and the click is a plain MouseArea: the pile
          // freezes every deadline while the pointer is anywhere in it, and
          // that is a HoverHandler on the pile - so the cell must not be an
          // item that accepts the hover and takes it off the way down.
          Rectangle {
            anchors.fill: parent
            color: cellMouse.pressed ? Ui.tint("accent", 0.14)
              : cellHover.hovered ? Ui.tint("accent", 0.08) : "transparent"

            Behavior on color {
              enabled: Notifications.animationsEnabled
              ColorAnim {}
            }
          }

          // The wall between two cells, on the leading edge of every cell but
          // the first: N actions draw N-1 lines, and the band's ends have the
          // card's own side borders instead.
          Rectangle {
            width: actionCell.index === 0 ? 0 : 1
            height: parent.height
            color: root.ruleColor
          }

          Text {
            anchors.fill: parent
            anchors.leftMargin: root.padH
            anchors.rightMargin: root.padH
            verticalAlignment: Text.AlignVCenter
            horizontalAlignment: Text.AlignHCenter
            text: actionCell.text
            color: Ui.solid("foreground_0")
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontM
            elide: Text.ElideRight
            textFormat: Text.PlainText
          }

          MouseArea {
            id: cellMouse

            anchors.fill: parent
            onClicked: {
              if (root._invokeAction(actionCell.identifier)) root._markHandled()
            }
          }

          HoverHandler {
            id: cellHover

            cursorShape: Qt.PointingHandCursor
          }
        }
      }
    }
  }

  // The app's own identity icon (never the sender's artwork, which is shown on
  // the right of the body). "" when nothing resolves.
  readonly property string appIconUrl: {
    const name = String(root.shot.appIcon)
    const tone = String(root.shot.iconColor ?? "")
    if (name !== "") return AppIcons.url(name, String(root.shot.appName), tone)
    return AppIcons.url(String(root.shot.appName), "", tone)
  }

  // A path from a hint, as a URL an Image can load. Hints carry paths
  // (`notify-send -h string:...:/tmp/shot.png`) and never a scheme of their
  // own, whereas a sender is free to send a real URL instead.
  function _urlOf(path) {
    const p = String(path ?? "")
    if (p === "") return ""
    return p.indexOf(":") > 0 ? p : "file://" + p
  }

  // The artwork a sender provides (`shot.image`), shown on the right of the
  // body. "" when the sender sent none.
  readonly property string providedImageUrl: root._urlOf(root.shot.image)
  // Whether that artwork shares the body's row: the sender provided one and a
  // preview is not standing in for the body. The icon's visibility and width,
  // the text's width and the row's visibility all read this one fact, so a
  // preview cannot leave the text reserving a column for an icon it hides.
  readonly property bool hasProvidedIcon: root.providedImageUrl !== "" && !root.hasPreview

  // The image the sender asked the card to draw AS its body, "" when none.
  // The screenshots toast is the caller: a 40px thumbnail beside a line of
  // text is the wrong size for the thing the notification announces.
  readonly property string previewUrl: root._urlOf(root.shot.preview)
  readonly property bool hasPreview: root.previewUrl !== ""
  // Whether the volume lane is the notification's lane. The generic progress
  // bar takes the row only when the volume lane declines it, so both lanes read
  // this property instead of each spelling the priority rule out again.
  readonly property bool hasVolumeLane: root.shot.vol >= 0
  // The tallest a preview may draw: wide enough to recognise a capture,
  // short enough that one notification cannot fill the pile.
  readonly property int previewMaxHeight: 180

  // `shot.iconColor` paints the appIcon leg only, and within that leg only the
  // glyph the shell ships itself: AppIcons threads the tone into Icons.url and
  // nowhere else, and a shipped asset is one Icons.recolor rewrites to a single
  // hex, so it has no color of its own to keep. `shot.image` is the sender's own
  // artwork and is never recolored, because repainting somebody else's icon in a
  // tone they did not choose is a different change from choosing a tone for ours.
}
