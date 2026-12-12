pragma ComponentBehavior: Bound

// qmllint disable signal-handler-parameters
import QtQuick
// Aliased: this component is itself called InputField and exports that name
// from qs.common, so an unaliased import would let a bare `TextField` resolve
// back to the wrapper instead of to the Qt control.
import QtQuick.Controls as Ctl
import qs.common
import "../text/EditUtils.js" as EditUtils
import "../motion/Marquee.js" as Marquee
import "../motion/CapsJitter.js" as CapsJitter

// Single-line text field: bordered box, placeholder, built-in clear
// affordance, an opt-in password reveal eye plus optional launcher-style
// chrome (prefix chip + counter).
// Consumers compose it freely (e.g. in a Row with a Button); behavior is
// wired through signals. The extra chrome is opt-in so the menu and
// launcher cards share one search-bar implementation.
//
// Tuning knobs for embedding contexts (chat replies, themed surfaces):
// focusColor recolors the engaged border, invalid paints the whole border
// with invalidColor for a rejected value, clearable drops the clear
// affordance, ghostWhileFocused hides the placeholder once the field
// owns focus, fontSize scales the type. Defaults match the menu look.
// Prefix/chip/counter props enable the launcher's mode-chip architecture
// directly on this shared field.
//
// The box and its chrome are the shell's; the editing inside it is the
// native control's. The control owns selection, the cursor, placeholder
// state, the context menu and input-method delivery; this wrapper owns the
// readline keys, the mode chip, the clear/reveal affordances, the insets
// they imply, and the signal vocabulary every consumer binds to.
Rectangle {
  id: root

  property string placeholder: ""
  // Ink for the rendered text and its caps echo. Defaults to the shell's
  // normal field text; a consumer showing a provisional value can mute it
  // without changing the field's chrome or its border state.
  property color textColor: Theme.color("foreground_0")
  // Box colour. Consumers on a dimmer strip can sink the field below the
  // surface around it without cloning the field's chrome.
  property color fieldColor: Theme.color("background_1")
  // Rendered text; alias to the inner input for full control.
  property alias text: fieldInput.text
  // Guarded bridge from the owner that holds the canonical string (the power
  // menu's query, say) into the control. The owner binds `value` to its source
  // and writes back in edited(); a source write updates the control without
  // emitting edited(), so the field can never drift from its source the way a
  // second imperative store did.
  property string value: ""
  onValueChanged: {
    // The public alias and the control share one object; root.input keeps
    // the write explicit at the component boundary.
    if (root.input.text === value) return
    root.input.text = value
  }
  readonly property alias input: fieldInput
  readonly property bool focused: fieldInput.activeFocus
  // Public pointer state for consumers that gate wheel or hover-only
  // affordances without reaching into the internal HoverHandler.
  readonly property bool hovered: fieldHover.hovered
  // Numeric fields: an opt-in wheel step. The wheel adjusts the value whenever
  // the pointer is over the field, focused or not. The field consumes the
  // event, so a containing flickable does not scroll underneath it. The
  // consumer keeps its own range, step size and validation; this only reports
  // the direction. One control owns the gesture instead of every numeric
  // consumer repeating a focus-gated WheelHandler.
  property bool wheelAdjustable: false
  signal wheelStepped(int direction)
  // Border hue while the field owns focus.
  property color focusColor: Theme.color("accent")
  // A host that draws the outline around the field and its popup owns the
  // edge; the input itself then paints fill only.
  property bool showBorder: true
  // A value the consumer has rejected as unusable (bad syntax, unknown
  // protocol) paints the whole outline with invalidColor until it is fixed.
  property bool invalid: false
  property color invalidColor: Theme.color("red")
  // Force the focus-colored border without taking the keyboard. A consumer
  // that drives the query while another item keeps focus (the theme deck's
  // type-to-filter) sets this so the field still reads as active.
  property bool engaged: false
  // Presentation input from a host that owns one shared progress value (the
  // menu's result handoff). 0 is the shipped default: every other consumer
  // leaves it untouched and keeps the border and ghost timing it has today.
  // The menu binds this once from its single handoff value; nothing here
  // writes it. Positive values blend the lit border toward the idle colour
  // and hold the ghost back until the handoff has crossed its midpoint.
  property real handoff: 0
  // Typed so the handoff blend can read .r/.g/.b/.a. Theme.color() returns a
  // STRING; reading channels off it yields undefined and a transparent border.
  readonly property color idleBorderColor: Theme.color("background_3")
  // Plain Up/Down and Tab/Backtab are consumed ahead of editing and emitted
  // as navigationRequested, for a consumer whose field owns the caret but a
  // deck around it still owns those keys. Left/Right keep their text-caret
  // meaning, as do Ctrl/Alt/Meta/Shift combinations.
  property bool forwardNavigation: false
  // Clear affordance on the right; embedders with tight space turn it
  // off and regain symmetric text insets.
  property bool clearable: true
  // Space the text keeps from the clear affordance. The affordance itself
  // sits Ui.s from the box edge, so the default lands its glyph flush on the
  // text; a caller that wants the xmark breathing on both sides widens this
  // (the downloader's URL field passes 2 * Ui.s, which leaves the glyph the
  // same distance from the link and from the border).
  property real clearGap: Ui.s
  // A value that does not fit scrolls back and forth while the field is
  // unfocused and under the pointer - the marquee the island titles use.
  // Focusing the field puts the view back at the start of the text, where the
  // caret lives; leaving it stops the slide.
  property bool scrollWhenIdle: false
  // The glyph the clear affordance wears. Empty (default) keeps the
  // crossed bars this primitive has always drawn; a name paints the
  // shipped icon instead - the color picker's code field wears an
  // xmark, the same shape the eye affordance next to it is built from.
  // Either way the affordance sits in the same reserved right slot.
  property string clearGlyph: ""
  // Keep the ghost hint visible while focused - it describes the field,
  // not the editing state. Chat-style fields hide it instead.
  property bool ghostWhileFocused: true
  // Time the sweeping hint takes to travel between its texts. Hosts whose
  // hint changes on its own beat (the network drive examples) ask for a
  // calmer slide; the beat itself stays the owner timer's interval, so the
  // stationary time between transitions is unchanged.
  property int ghostSwapDuration: Ui.fastMs
  property int fontSize: Ui.fontM
  // Password masking - "Normal" (plain text) is the default; pass
  // "Password" to mask the echo (e.g. the wifi passphrase dropdown).
  // The mask glyph comes from the shared Ui.passwordEcho token; override
  // per-instance only for a deliberate one-off.
  property int echoMode: TextInput.Normal
  property string passwordCharacter: Ui.passwordEcho
  // Masked secret entry (passwords, tokens): forces the password echo
  // plus a sensitive input method on top of echoMode. Same field, no
  // separate component - consumers flip one bool.
  property bool sensitive: false
  // Password reveal affordance: an eye button in the right chrome slot
  // that flips the echo to plain text while revealed (and swaps its glyph
  // to eye-closed). Meant for masked fields (echoMode Password or
  // sensitive); with plain fields it is a harmless no-op.
  property bool revealable: false
  // Live reveal state. The eye button flips it; consumers may drive it
  // themselves (a policy reset on submit/cancel is theirs to own).
  property bool revealed: false
  // CapsLock state for a password-capable field, handed in by the consumer.
  // While caps is on and motion is enabled, the echo paints as per-glyph
  // cells that jump on their own rhythm - the same effect PasswordBox draws -
  // so the field itself reports the locked key instead of needing a chip.
  property bool capsActive: false

  // Whether this field can mask at all; a plain search field is left alone.
  readonly property bool _capsField: root.sensitive || root.echoMode === TextInput.Password
  // The native control's glyphs are hidden while the caps echo paints, so
  // the two never double-draw. Focus, editing, selection and the caret stay
  // with the control; only its paint yields.
  readonly property bool _capsPaint: root.capsActive && MotionPolicy.enabled
    && fieldInput.text.length > 0 && root._capsField
  // PasswordBox's 44px box and 24px echo are the reference motion; a field
  // with less type or height gets proportionally smaller travel and a slower
  // cadence, and a roomier one gets the reverse.
  readonly property real _capsScale: CapsJitter.poseScale(root.fontSize, root.height)

  // Emacs readline keys (Ctrl-W erase word, Alt-F/B word
  // jump). On by default - the menu and launcher rely on them.
  property bool emacsKeys: true
  // Destructive row keys: with this on, Delete and Ctrl-D are consumed ahead
  // of the native control's text editing and surface through
  // deleteRequested(). Consumers that own a removable row enable it only while
  // that row is under the cursor, so ordinary editing keeps Delete.
  property bool deleteKeys: false

  // Launcher-style extensions (opt-in). When `prefixes` is non-empty the
  // field watches the first characters for a mode switch and surfaces the
  // active mode as a chip inside the field.
  property var prefixes: []
  // The active mode's own prefix ("" when none). With an empty field,
  // repeating it (held-key auto-repeat during a heavy mode entry) must
  // not become a query - it would filter the fresh listing down to
  // nothing. Opt-in so consumers without modes (menu, clipboard) keep
  // literal typing untouched.
  property string activePrefix: ""
  property bool chipActive: false
  property string chipText: ""
  // Optional themed icon for the chip (name in assets/icons); replaces or
  // accompanies chipText (e.g. the web-search mode's webapp glyph instead
  // of "Web:"). chipColorKey is the palette key to recolor it with.
  property string chipIcon: ""
  property string chipColorKey: "foreground_1"
  // Pill chrome toggle for the chip; unboxed renders bare inline content.
  property bool chipBoxed: true
  property bool counterVisible: false
  property int counterMatched: 0
  property int counterTotal: 0
  property string inputRole: "none"
  property bool searchIconAlways: true
  property bool filterIconAlways: false
  readonly property string roleIcon: root.inputRole === "search" ? "search"
    : root.inputRole === "filter" ? "filter" : ""
  readonly property bool roleActive: root.roleIcon !== ""
    && (root.inputRole === "search" ? root.searchIconAlways || root.focused
      : root.filterIconAlways || root.focused)
  readonly property bool roleOwnsChip: root.roleIcon !== "" && root.chipIcon === "" && root.chipText === ""
  readonly property bool effectiveChipActive: root.chipActive || root.roleActive
  readonly property string effectiveChipIcon: root.chipIcon !== "" ? root.chipIcon : root.roleIcon
  // Base horizontal padding when chip is hidden; menu uses Ui.s (8),
  // launcher historically used Ui.l (16).
  property int basePadding: Ui.s
  // Extra space a consumer reserves inside either edge for chrome it paints
  // itself, such as UnitField's stepper and suffix. 0 leaves every current
  // field unchanged.
  property real leadingInset: 0
  property real trailingInset: 0
  // A glyph inside the box, before the text. Empty keeps the field unchanged;
  // a path or search field uses it to name what the box holds.
  property string leadingIcon: ""
  property string leadingIconColorKey: "foreground_1"
  readonly property real leadingIconSlot: root.leadingIcon !== "" ? 16 + Ui.s : 0

  // The ghost show rule replicates the native placeholder item exactly
  // (empty text, no composition, plus the ghostWhileFocused
  // contract); the native item itself stays blank because Qt owns it
  // and it can only snap - the library SlideSwap in ghostBox below
  // does the painting.
  readonly property bool _ghostShown: fieldInput.text === "" && fieldInput.preeditText === ""
    && (root.ghostWhileFocused || !fieldInput.activeFocus)

  // Accepted is emitted OUTSIDE the key event that produced it. Consumers
  // routinely commit by tearing down whatever owns this field (a dropdown, a
  // dialog, a whole page); closing it during delivery makes Qt re-fire the
  // same Return on whichever item takes focus next - a second commit, or an
  // activation of the row underneath. Deferring once here is a property of
  // the control, so every consumer gets it without having to remember.
  signal accepted(string text)
  signal edited(string text)
  // CapsLock pressed. Wayland key events carry no absolute lock state, so a
  // consumer that binds capsActive to Keyboard.capsOn reports the press back
  // through Keyboard.toggleCaps(); without this the state never moves.
  signal capsToggled()
  signal navigationRequested(int key, int modifiers)
  // Escape is consumed here and handed to the consumer as a signal so
  // focus position never decides who handles it. Like accepted(), it fires
  // on the next turn: an Esc that closes this field must not re-fire on the
  // item revealed underneath it.
  signal escaped()
  signal prefixEntered(string prefix, string payload)
  signal backspaceEmpty()
  // The clear affordance was pressed. Distinct from edited(""): a consumer
  // that owns more than the text - a card reset, say - listens here, while
  // ordinary erasing keeps its plain meaning.
  signal cleared()
  // Delete/Ctrl-D while `deleteKeys` is on, taken ahead of text editing.
  signal deleteRequested()
  // Path fields use Ctrl-W for one path segment, not one readline word. A
  // path has no spaces to define a word boundary, so the native readline
  // helper otherwise erases the whole line.
  property bool pathSegmentKeys: false

  function clear() {
    fieldInput.text = ""
    root.edited("")
  }

  // Flip the echo between masked and plain characters (eye click, Ctrl+H).
  function toggleReveal() {
    root.revealed = !root.revealed
  }

  function grabFocus() {
    // A disabled field can never hold focus, and attempting the grab
    // anyway risks dislodging the focus the surface already holds -
    // leaving it deaf to keys. Refuse up front; every grab path
    // funnels through here.
    if (!root.enabled) return
    fieldInput.forceActiveFocus()
  }

  function releaseFocus() {
    fieldInput.focus = false
  }

  // Text the newest clipboard entry offers this field. Only the real text
  // flavors are pasted - an image, a file list or a secret holds no query
  // text - and newlines fold to spaces because the query is one line.
  function pastableText(history) {
    if (!Array.isArray(history) || history.length === 0) return ""
    const entry = history[0]
    if (!entry) return ""
    const kind = String(entry.type ?? "")
    if (kind !== "text" && kind !== "url" && kind !== "network") return ""
    return String(entry.raw ?? "").replace(/[\r\n]+/g, " ").trim()
  }

  // Paste into the query from a clipboard history (newest first). A panel
  // routes the key here while the caret is NOT live - in list mode the deck
  // holds the keyboard - so the text lands at the end, and the caller grabs
  // the filter afterwards, which is what makes the next keystroke extend the
  // query instead of replacing it. The text commits through type(), so the
  // panel filters it on the same edited() path every keystroke uses. Returns
  // false when the clipboard holds nothing pastable, leaving the text alone.
  function pasteText(history) {
    const clip = root.pastableText(history)
    if (clip === "") return false
    const focused = fieldInput.activeFocus
    const caret = focused ? fieldInput.cursorPosition : fieldInput.text.length
    const text = fieldInput.text
    root.type(text.slice(0, caret) + clip + text.slice(caret))
    fieldInput.cursorPosition = focused
      ? Math.min(caret + clip.length, fieldInput.text.length) : fieldInput.text.length
    return true
  }

  // Unified text pipeline. When chip prefixes are configured, leading
  // prefix characters never become text - they flip into chip mode via
  // prefixEntered(); pasted batches like "> query" are stripped the same
  // way so a launcher mode switch survives wholesale text assignment.
  function type(text) {
    if (!root.chipActive && root.prefixes.length > 0) {
      const pref = root.prefixes
      for (let i = 0; i < pref.length; i++) {
        if (text.startsWith(pref[i])) {
          const rest = text.substring(pref[i].length)
          if (fieldInput.text !== rest) fieldInput.text = rest
          root.prefixEntered(pref[i], rest)
          return
        }
      }
    }
    // Idempotent assign: onTextEdited already holds the new text, so a
    // redundant write would only risk a second emission path. One call,
    // one edited() signal.
    if (fieldInput.text !== text) fieldInput.text = text
    root.edited(text)
  }

  // Readline helpers live inside the field so panels don't duplicate
  // Ctrl-W / Alt-F / Alt-B. Panels simply listen to edited().
  function eraseWord() {
    const res = EditUtils.eraseWord(fieldInput.text, fieldInput.cursorPosition)
    if (res.pos === fieldInput.cursorPosition) return false
    fieldInput.text = res.text
    fieldInput.cursorPosition = res.pos
    root.edited(fieldInput.text)
    return true
  }

  function erasePathSegment() {
    const value = fieldInput.text
    const pos = Math.max(0, Math.min(fieldInput.cursorPosition, value.length))
    if (value === "" || pos === 0) return false
    const afterSlash = value.charAt(pos - 1) === "/"
    let end = afterSlash ? pos - 1 : pos
    if (!afterSlash) {
      const nextSlash = value.indexOf("/", pos)
      end = nextSlash < 0 ? value.length : nextSlash
    }
    const slash = value.lastIndexOf("/", end - 1)
    const start = slash < 0 ? 0 : slash
    let next = String(value.slice(0, start) + value.slice(end))
    if (next === "" && value.startsWith("/")) next = "/"
    else if (end === value.length && start > 0 && !next.endsWith("/")) next += "/"
    if (next === value) return false
    fieldInput.text = next
    fieldInput.cursorPosition = Math.min(String(next).length, start)
    root.edited(next)
    return true
  }

  function wordForward() {
    fieldInput.cursorPosition = EditUtils.boundaryForward(fieldInput.text, fieldInput.cursorPosition)
  }

  function wordBackward() {
    fieldInput.cursorPosition = EditUtils.boundaryBackward(fieldInput.text, fieldInput.cursorPosition)
  }

  // The caps echo hides the control's glyphs by making its text color
  // transparent, and the default caret is painted in that color, so the
  // caret would vanish with the glyphs. This delegate keeps a visible caret
  // for exactly as long as the echo is up; the control still positions it.
  Component {
    id: capsCaret

    Rectangle {
      width: 1
      height: Math.max(1, fieldInput.cursorRectangle.height)
      visible: fieldInput.cursorVisible
      color: root.textColor
    }
  }

  implicitWidth: 200
  implicitHeight: Ui.inputHeight
  // The idle marquee slides the text control past the field's own left edge;
  // without clipping here the glyph run paints across the card behind it.
  clip: true
  radius: RoundingPolicy.radius
  color: root.fieldColor
  border.width: root.showBorder ? 1 : 0
  // The blend is a function of the host's handoff, not a second tween: the
  // ColorAnim below still owns the colour's motion, exactly as it does for a
  // focus flip in every other consumer. At handoff 0 this is byte-for-byte
  // the old expression.
  border.color: {
    if (root.invalid) return root.invalidColor
    const lit = fieldInput.activeFocus || root.engaged
      ? root.focusColor : root.idleBorderColor
    const k = Math.min(Math.max(root.handoff * 2, 0), 1)
    if (k <= 0) return lit
    const idle = root.idleBorderColor
    return Qt.rgba(lit.r + (idle.r - lit.r) * k,
      lit.g + (idle.g - lit.g) * k,
      lit.b + (idle.b - lit.b) * k,
      lit.a + (idle.a - lit.a) * k)
  }

  Behavior on border.color {
    ColorAnim {}
  }

  // The two insets the text yields to, and the chrome that decides them.
  // Both are layout passes the field runs on every keystroke a chip or a
  // counter turns on and off, and a caret that jumps is a wrong value here
  // rather than a mystery at the call site. The TEXT is never a field: this
  // primitive is the wifi passphrase field as well as the menu search, and
  // one line of geometry is all the two have in common.

  // The reveal eye. A masked field that shows its content is a security
  // fact, and which of the two gates opened it - the eye, or the consumer
  // driving `revealed` itself - is the difference between the two.

  TapHandler {
    onTapped: root.grabFocus()
  }

  // The idle slide is pointer-driven, not ambient: a long URL stays put until
  // the pointer is actually over the field.
  HoverHandler {
    id: fieldHover
    cursorShape: Qt.IBeamCursor
  }

  // The hovered field owns the wheel whether or not it holds focus; an
  // accepted event never reaches the enclosing scroll view.
  WheelHandler {
    acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
    enabled: root.wheelAdjustable && root.enabled
    onWheel: (wheel) => {
      const delta = wheel.angleDelta.y
      if (delta === 0) return
      root.wheelStepped(delta > 0 ? 1 : -1)
      wheel.accepted = true
    }
  }

  // Insets the text yields to the chip (left) and counter/clear/eye (right).
  // Chip and text Glide together so the caret never overlaps the traveling chip.
  readonly property real leadInset: root.effectiveChipActive
    ? Ui.s + chip.width + Ui.s
    : (root.leadingInset > 0 ? root.leadingInset : root.basePadding) + root.leadingIconSlot
  // Right chrome slot widths: the reveal eye reserves its slot whenever the
  // field is revealable - with or without text, so the caret never shifts
  // as typing starts; the clear affordance only while there is something
  // to clear. A visible counter takes the right slot instead, and the eye
  // slot stays reserved beside it.
  readonly property real eyeSlot: root.revealable ? eyeButton.width + Ui.s : 0
  readonly property real clearSlot: root.clearable && !root.counterVisible && fieldInput.text !== ""
    ? clearButton.width + root.clearGap : 0
  readonly property real rightInset: root.counterVisible ? counterRow.width + Ui.s + eyeSlot
    : Math.max(root.basePadding, root.trailingInset, root.clearSlot + eyeSlot)

  // The text's full width at the field's own type size, independent of the
  // control's current width: the idle scroll needs to know how much is cut
  // off without asking the item it is moving.
  TextMetrics {
    id: idleMetrics

    font.pixelSize: root.fontSize
    font.family: Ui.fontFamily
    text: fieldInput.text
  }

  // How far the idle marquee has slid the text. The control's x and width
  // move together, so its right edge stays put and the clipped tail never
  // runs under the clear affordance.
  property real _idleScroll: 0
  readonly property real idleOverflow: {
    if (!root.scrollWhenIdle || fieldInput.activeFocus || !fieldHover.hovered) return 0
    const avail = root.width - root.leadInset - root.rightInset
    return Math.max(0, idleMetrics.width - avail)
  }

  onActiveFocusChanged: root._idleScroll = 0
  onIdleOverflowChanged: root._idleScroll = 0

  SequentialAnimation {
    id: idleScroll

    // The field's idle scroll is how a URL longer than the box is read at
    // all; like the title marquees it follows overflow, not the motion theme.
    running: root.idleOverflow > 0
    loops: Animation.Infinite
    NumberAnimation {
      target: root
      property: "_idleScroll"
      from: 0
      to: root.idleOverflow
      duration: Marquee.legMs(root.idleOverflow)
      easing.type: Easing.InOutSine
    }
    PauseAnimation { duration: 400 }
    // Back the way it came: the tail is on screen at the end of the outward
    // leg, so the return leg starts where that leg ended. Starting from
    // -overflow instead slid the head past the left inset and left a blank
    // band, which read as the text jumping across the field.
    NumberAnimation {
      target: root
      property: "_idleScroll"
      from: root.idleOverflow
      to: 0
      duration: Marquee.legMs(root.idleOverflow)
      easing.type: Easing.InOutSine
    }
    PauseAnimation { duration: 400 }
    onStopped: root._idleScroll = 0
  }

  Icon {
    anchors.left: parent.left
    anchors.leftMargin: root.basePadding
    anchors.verticalCenter: parent.verticalCenter
    visible: root.leadingIcon !== "" && !root.effectiveChipActive
    size: 16
    name: root.leadingIcon
    colorKey: root.leadingIconColorKey
  }

  // Mode chip - launcher-style, rendered by the shared ui/Chip component.
  Chip {
    id: chip
    text: root.chipText
    iconName: root.effectiveChipIcon
    iconColorKey: root.chipColorKey
    boxed: root.roleOwnsChip ? false : root.chipBoxed
    // The chip is never selected, so the selected state is pinned off.
    selected: false
    width: implicitWidth
    anchors.verticalCenter: parent.verticalCenter
    x: root.effectiveChipActive ? Ui.s : Math.max(Ui.s, (parent.width - width) / 2)
    opacity: root.effectiveChipActive ? 1 : 0
    visible: opacity > 0.01
    Behavior on x { Glide {} }
    Behavior on opacity { NumberAnimation { duration: Ui.fastMs } }

    // The chip traveling into and out of the field, per frame. The caret
    // yields to it, so a chip that slides at a different speed from the text
    // it displaces is visible here.
  }

  // Ghost overlay: the placeholder paint, riding the same insets as the
  // text (and gliding with them) so the hint sits exactly where typing
  // will land. The swap itself is the library SlideSwap - a
  // bottom-to-top cross-slidefade over Ui.fastMs OutCubic. Show/hide
  // (focus moves, first keystroke) rides the box opacity on the same
  // duration. MotionPolicy gates every tween, like the rest.
  Item {
    id: ghostBox
    // probe hook: ghost -> read by textinput.qml and MenuPanel.qml for
    // overlay lookup; inert in production
    objectName: "ghost"
    x: root.leadInset
    width: parent.width - root.leadInset - root.rightInset
    height: parent.height
    clip: true
    visible: opacity > 0.01
    // The host's handoff gates the ghost without owning its fade: the
    // Behavior below still animates this opacity with Ui.fastMs, as it has
    // for every focus flip. Handoff 0 keeps the shipped show rule; a handoff
    // in flight holds the hint back until the page switch at the midpoint.
    opacity: root._ghostShown
      && (root.handoff === 0 || root.handoff >= 0.5) ? 1 : 0

    // probe hook: shown -> read by textinput.qml for
    // ghost show rule; inert in production
    readonly property bool shown: root._ghostShown
    // probe hook: text -> read by textinput.qml for ghost text; inert in production
    readonly property string text: swap.currentText
    // probe hook: slides -> read by textinput.qml for ghost layers; inert in production
    readonly property var slides: swap.slides

    Behavior on x { Glide {} }
    Behavior on width { Glide {} }
    Behavior on opacity {
      enabled: MotionPolicy.enabled
      NumberAnimation { duration: Ui.fastMs }
    }

    SlideSwap {
      id: swap
      anchors.fill: parent
      duration: root.ghostSwapDuration
      text: root.placeholder
      color: Ui.tint("foreground_1", 0.4)
      fontSize: root.fontSize
      fontFamily: Ui.fontFamily
      // The hint has to sit exactly where the value will land. A centered
      // numeric field with a left-aligned dash put the hint beside the
      // leading chevrons instead of under the number it replaces.
      horizontalAlignment: fieldInput.horizontalAlignment
    }
  }

  // The text is its own clipped viewport. The native control scrolls its text
  // to the caret whenever the value overflows and holds that offset, so a
  // marquee that moved the control moved nothing: the head stayed cut and the
  // slide never reached the paint. Inside this viewport the control is either
  // laid out at the full text width (idle, sliding) or at the viewport width
  // (focused, where its own caret scrolling belongs).
  Item {
    id: textViewport
    // probe hook: textViewport -> read by textinput.qml for
    // viewportOf lookup; inert in production
    objectName: "textViewport"

    x: root.leadInset
    width: Math.max(0, parent.width - root.leadInset - root.rightInset)
    height: parent.height
    clip: true

    Ctl.TextField {
      id: fieldInput

      // The idle marquee lays the control out at the text's own width and slides
      // it inside the viewport, so the only offset in play is ours: an
      // overflowing control would scroll its own text to the caret and cancel
      // the slide. Focus hands the geometry back to the control, which then
      // keeps the caret in view itself while the value is being edited.
      readonly property bool marqueeLay: root.scrollWhenIdle && !fieldInput.activeFocus
      x: fieldInput.marqueeLay ? -root._idleScroll : 0
      width: fieldInput.marqueeLay
        ? Math.max(textViewport.width, Math.ceil(fieldInput.contentWidth))
        : textViewport.width
      // The box above is the chrome: the style's own background and its
      // padding would draw a second field inside this one. The control keeps
      // everything that is not paint.
      background: null
      padding: 0
      leftPadding: 0
      rightPadding: 0
      topPadding: 0
      bottomPadding: 0
      // Revealed unmasks whatever masked mode the field carries; while
      // masked, the ligature freeze below keeps the echo glyphs stable.
      echoMode: root.revealed && root.revealable ? TextInput.Normal
        : (root.sensitive ? TextInput.Password : root.echoMode)
      passwordCharacter: root.passwordCharacter
      inputMethodHints: root.sensitive ? Qt.ImhSensitiveData : Qt.ImhNone
      // The ghost is shell-painted (ghostBox above owns the placeholder
      // paint): Qt's own placeholder item can only snap, so it stays
      // blank and the overlay cross-slidefades placeholder flips on the
      // shell's terms. The empty-text / no-preedit / ghostWhileFocused
      // show rule lives in root._ghostShown; the hint color below is a shell
      // token, because the native placeholder item never paints.
      placeholderText: ""
      // Masked echo must never shape: the shell follows the system font,
      // often a programming face whose `calt` substitutes asterisk runs
      // (the middle star of `***` jumps to a raised alternate and back as
      // the run grows). Masked text has no legitimate ligatures, so freeze
      // the echo glyphs exactly as designed. Search fields keep defaults.
      font.features: fieldInput.echoMode === TextInput.Password
        ? ({ "calt": 0, "liga": 0, "clig": 0, "dlig": 0, "hlig": 0 }) : ({})
      height: parent.height
      verticalAlignment: TextInput.AlignVCenter
      clip: true
      color: root._capsPaint ? "transparent" : root.textColor
      cursorDelegate: root._capsPaint ? capsCaret : null
      selectionColor: Theme.color("accent")
      selectedTextColor: Theme.color("background_0")
      font.pixelSize: root.fontSize
      font.family: Ui.fontFamily

      // The insets glide as chips and counters come and go; the idle marquee
      // moves the control every frame and must not be eased twice.
      Behavior on x {
        enabled: MotionPolicy.enabled && root._idleScroll === 0
        Glide {}
      }
      Behavior on width {
        enabled: MotionPolicy.enabled && root._idleScroll === 0
        Glide {}
      }

      // The text field riding its own insets, per frame. Both edges move on the
      // same curve so the caret never overlaps the traveling chip, and this is
      // where that claim is checkable.

      Keys.onEscapePressed: event => {
        event.accepted = true
        Qt.callLater(() => root.escaped())
      }

      // BeforeItem: the native control accepts Delete/Ctrl-D as editing keys and
      // would keep the destructive-key branch from ever seeing them.
      Keys.priority: Keys.BeforeItem
      Keys.onPressed: event => {
        if (root.forwardNavigation) {
          const plain = (event.modifiers & (Qt.ControlModifier | Qt.AltModifier
            | Qt.MetaModifier | Qt.ShiftModifier)) === 0
          if (event.key === Qt.Key_Backtab
              || (plain && (event.key === Qt.Key_Tab
                || event.key === Qt.Key_Up || event.key === Qt.Key_Down))) {
            event.accepted = true
            root.navigationRequested(event.key, event.modifiers)
            return
          }
        }
        if (event.key === Qt.Key_CapsLock && !event.isAutoRepeat) {
          root.capsToggled()
          return
        }
        if (event.matches(StandardKey.SelectAll)) {
          fieldInput.selectAll()
          event.accepted = true
          return
        }
        const ctrl = event.modifiers & Qt.ControlModifier
        const alt = event.modifiers & Qt.AltModifier
        if (root.deleteKeys && ((event.key === Qt.Key_D && ctrl) || event.key === Qt.Key_Delete)) {
          event.accepted = true
          root.deleteRequested()
          return
        }
        if (event.key === Qt.Key_W && ctrl && root.pathSegmentKeys) {
          if (root.erasePathSegment()) event.accepted = true
          return
        }
        if (event.key === Qt.Key_W && ctrl && root.emacsKeys) {
          if (root.eraseWord()) event.accepted = true
          return
        }
        if (event.key === Qt.Key_H && ctrl && root.revealable) {
          root.toggleReveal()
          event.accepted = true
          return
        }
        if (event.key === Qt.Key_F && alt && root.emacsKeys) {
          root.wordForward()
          event.accepted = true
          return
        }
        if (event.key === Qt.Key_B && alt && root.emacsKeys) {
          root.wordBackward()
          event.accepted = true
          return
        }
        if (!root.chipActive && root.prefixes.length > 0 && event.text.length === 1) {
          const pref = root.prefixes
          for (let i = 0; i < pref.length; i++) {
            if (event.text === pref[i]) {
              event.accepted = true
              root.prefixEntered(pref[i], text)
              return
            }
          }
        }
        // In-mode echo guard (see activePrefix): swallow the repeat.
        if (root.chipActive && root.activePrefix !== "" && text === ""
          && event.text.length === 1 && event.text === root.activePrefix) {
          event.accepted = true
          return
        }
        if (event.key === Qt.Key_Backspace && text === "") {
          event.accepted = true
          root.backspaceEmpty()
        }
      }

      // Ctl.TextField.accepted() carries no payload, so the text must be read
      // from the control itself before the deferred emission.
      onAccepted: {
        const value = fieldInput.text
        Qt.callLater(() => root.accepted(value))
      }
      onTextEdited: root.type(fieldInput.text)
    }

    // Caps echo: one cell per character, mirroring the control's left-aligned
    // text at the same type size. Each cell carries its own transform pose, so
    // the row's measure never sees the motion, and the mask/plain faces
    // crossfade on reveal instead of switching in one frame.
    Item {
      id: capsEcho

      anchors.fill: parent
      visible: root._capsPaint
      clip: true

      property int tick: 0

      function jitterX(i) {
        return root.capsActive ? CapsJitter.offsetX(i, capsEcho.tick, root._capsScale) : 0
      }

      function jitterY(i) {
        return root.capsActive ? CapsJitter.offsetY(i, capsEcho.tick, root._capsScale) : 0
      }

      function syncModel() {
        const len = fieldInput.text.length
        while (capsModel.count > len) capsModel.remove(capsModel.count - 1)
        while (capsModel.count < len) capsModel.append({})
      }

      Component.onCompleted: syncModel()

      ListModel {
        id: capsModel
      }

      Connections {
        target: fieldInput

        function onTextChanged() {
          capsEcho.syncModel()
        }
      }

      Timer {
        id: capsJitter

        repeat: true
        running: capsEcho.visible
        interval: CapsJitter.nextInterval(root._capsScale)
        onTriggered: {
          capsEcho.tick += 1
          interval = CapsJitter.nextInterval(root._capsScale)
        }
      }

      // probe hook: jitterTimer -> read by textinput.qml for
      // tick sampling; inert in production
      readonly property alias jitterTimer: capsJitter

      Row {
        id: capsRow

        x: 0
        anchors.verticalCenter: parent.verticalCenter
        spacing: 0

        Repeater {
          model: capsModel

          Item {
            id: capsCell

            required property int index

            readonly property bool masked: fieldInput.echoMode === TextInput.Password
            // charAt always returns a string; direct indexing of a QML text
            // value can yield undefined during a model/text update and log a
            // QString assignment warning.
            readonly property string plainText: {
              const value = String(fieldInput.text ?? "")
              const at = capsCell.index
              return at >= 0 && at < value.length ? value.charAt(at) : ""
            }
            readonly property string glyphChar: capsCell.masked
              ? root.passwordCharacter : capsCell.plainText

            width: capsCell.masked ? capsMask.implicitWidth : capsPlain.implicitWidth
            height: Math.max(capsMask.implicitHeight, capsPlain.implicitHeight)

            Behavior on width {
              enabled: MotionPolicy.enabled
              NumberAnimation {
                duration: Ui.fastMs
                easing.type: Easing.OutCubic
              }
            }

            // The tick is the only source of the pose. The one shared leg
            // smooths between two poses and deliberately outlives a tick, so
            // consecutive poses blend - the original look.
            property real jx: capsEcho.jitterX(capsCell.index)
            property real jy: capsEcho.jitterY(capsCell.index)

            Behavior on jx {
              enabled: MotionPolicy.enabled
              NumberAnimation {
                id: capsJxAnim
                duration: MotionPolicy.duration(CapsJitter.poseMs())
                easing.type: Easing.OutCubic
              }
            }
            Behavior on jy {
              enabled: MotionPolicy.enabled
              NumberAnimation {
                id: capsJyAnim
                duration: MotionPolicy.duration(CapsJitter.poseMs())
                easing.type: Easing.OutCubic
              }
            }
            // probe hook: poseDuration -> read by textinput.qml for
            // capsPose.behaviorMs; inert in production
            readonly property int poseDuration: capsJxAnim.duration
            // probe hook: poseDurationY -> read by textinput.qml for
            // capsPose.behaviorYMs; inert in production
            readonly property int poseDurationY: capsJyAnim.duration

            transform: Translate {
              x: capsCell.jx
              y: capsCell.jy
            }

            Text {
              id: capsMask

              anchors.centerIn: parent
              text: root.passwordCharacter
              opacity: capsCell.masked ? 1 : 0
              color: root.textColor
              font.pixelSize: root.fontSize
              font.family: Ui.fontFamily

              Behavior on opacity {
                enabled: MotionPolicy.enabled
                NumberAnimation {
                  duration: Ui.fastMs
                  easing.type: Easing.OutCubic
                }
              }
            }

            Text {
              id: capsPlain

              anchors.centerIn: parent
              text: capsCell.plainText
              opacity: capsCell.masked ? 0 : 1
              color: root.textColor
              font.pixelSize: root.fontSize
              font.family: Ui.fontFamily

              Behavior on opacity {
                enabled: MotionPolicy.enabled
                NumberAnimation {
                  duration: Ui.fastMs
                  easing.type: Easing.OutCubic
                }
              }
            }
          }
        }
      }
    }
  }

  // Matched/total counter - bare text ahead of the clear affordance slot.
  Row {
    id: counterRow
    anchors.right: parent.right
    // Slides ahead of the reveal eye (shared Ui.s gap) when it shows.
    anchors.rightMargin: root.revealable ? Ui.s + eyeButton.width + Ui.s : Ui.s
    anchors.verticalCenter: parent.verticalCenter
    visible: root.counterVisible
    spacing: 0
    Text {
      text: String(root.counterMatched)
      color: root.counterMatched === root.counterTotal
        ? Ui.tint("foreground_1", 0.5) : Ui.tint("accent", 1)
      font.pixelSize: Ui.fontS
      font.family: Ui.fontFamily
      textFormat: Text.PlainText
    }
    Text {
      text: "/" + root.counterTotal
      color: Ui.tint("foreground_1", 0.5)
      font.pixelSize: Ui.fontS
      font.family: Ui.fontFamily
      textFormat: Text.PlainText
    }
  }

  // Clear affordance: crossed bars, shown only when there is something to
  // clear and the counter is not occupying the right slot.
  Item {
    id: clearButton

    anchors.right: parent.right
    // Slide ahead of the reveal eye (shared Ui.s gap) when both show.
    anchors.rightMargin: root.revealable ? Ui.s + eyeButton.width + Ui.s : Ui.s
    anchors.verticalCenter: parent.verticalCenter
    width: 16
    height: 16
    visible: root.clearable && !root.counterVisible && fieldInput.text !== ""

    opacity: area.containsPress ? 1 : 0.5

    MouseArea {
      id: area

      anchors.fill: parent
      onClicked: {
        fieldInput.text = ""
        root.edited("")
        root.cleared()
        root.grabFocus()
      }
    }

    // The glyph: the shipped icon when one is named, the crossed bars
    // otherwise.
    Icon {
      anchors.centerIn: parent
      visible: root.clearGlyph !== ""
      name: root.clearGlyph
      colorKey: "foreground_1"
      size: 12
    }

    Rectangle {
      anchors.centerIn: parent
      visible: root.clearGlyph === ""
      width: 9
      height: 1.5
      rotation: 45
      color: Theme.color("foreground_1")
    }

    Rectangle {
      anchors.centerIn: parent
      visible: root.clearGlyph === ""
      width: 9
      height: 1.5
      rotation: -45
      color: Theme.color("foreground_1")
    }
  }

  // Reveal affordance (masked fields): the eye sits in the right chrome
  // slot and flips echo to plain text while revealed (eye-closed glyph).
  // Clear slides ahead of it when both show; the rightInset above reserves
  // the slot so typed text and the ghost never run under either.
  Item {
    id: eyeButton

    anchors.right: parent.right
    anchors.rightMargin: Ui.s
    anchors.verticalCenter: parent.verticalCenter
    width: 16
    height: 16
    visible: root.revealable

    // Same idle tone as the clear affordance; hovering or an actively
    // revealed echo lifts it, pressing lights it fully.
    opacity: eyeArea.containsPress ? 1
      : (eyeArea.containsMouse || root.revealed) ? 0.85 : 0.5

    MouseArea {
      id: eyeArea

      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.PointingHandCursor
      onClicked: {
        root.toggleReveal()
        root.grabFocus()
      }
    }

    Icon {
      anchors.centerIn: parent
      name: root.revealed ? "eye-closed" : "eye"
      colorKey: "foreground_1"
      size: 14
    }
  }
}
