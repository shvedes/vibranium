pragma ComponentBehavior: Bound

// qmllint disable signal-handler-parameters
import QtQuick
import qs.common
import "MixerModel.js" as Model
import "MixerTabs.js" as Tabs
import "../../../common/math/Range.js" as Range
import "../../../common/ui/ScrollMath.js" as ScrollMath

// The mixer window: a regular toplevel.
//
// Every overlay this shell draws (Pass, Menu, ScreenshotPicker) is a
// `WlrLayershell` surface, and a layershell surface is not a window: Hyprland
// files it under `hyprctl layers` and never under `hyprctl clients`, so it has
// no title, no entry in the compositor's window list and nothing a taskbar or a
// window switcher can reach. wiremix and pavucontrol are both ordinary windows
// and this app is the user's replacement for both, so it is one too - which is
// why the window below is a QtQuick `Window`.
//
// Quickshell 0.3.1 has no window type of its own that is not layer-shell.
// `PanelWindow` maps a `wlr_layer_shell_v1` surface whether or not it carries a
// `WlrLayershell` block, which the type description cannot settle: measured with
// the mixer open, this surface was `Layer level 2 (top)`, 900x560, `namespace:
// quickshell`, and absent from `hyprctl clients`. `PopupWindow` is an xdg_popup
// and needs a parent toplevel it would have to be. A QtQuick `Window` is an
// xdg_toplevel, and an xdg_toplevel is what `hyprctl clients` lists.
//
// Six tabs, in the order a user arrives with, on a rail down the left edge: APPS
// first, because that is what somebody opens a mixer for. Then the DEVICES they
// pick once and forget, the streams RECORDING (the capture half of the same
// kind of row as Apps, split out because a machine that is playing and a
// machine that is recording are two different questions), the EQUALIZER, whose
// fixed 32-band ladder is a control surface over the values the facade loads at
// shell start, CONFIGURATION, which is the part wiremix and pavucontrol offer
// and this app could not do: card profiles, the disable profile, and
// per-channel levels; and GRAPH, which answers what the other five cannot - not
// "what is playing" but "what is playing through what" - and is the one place
// this app writes to the link topology. The Equalizer and Graph tab bodies are
// SIBLINGS of the body Flickable rather than columns inside it: vertical faders
// and a pan-and-zoom canvas are each a gesture that a scroll owner would fight
// for, and one owner is the answer in both cases.
//
// The rail is structural too: it is `railW` wide at rest and shows the glyphs
// alone; the pointer on it opens it to `railOpenW` OVER the body, so the
// content is laid out for the resting width and a hover never reflows the tab
// on screen. Its foot carries a lock that keeps it shut, so a pointer can cross
// the rail to change tabs by icon without the labels covering the body. The
// open state is one width tween, and the labels are clipped and faded by that
// same width rather than by a second clock.
//
// The window has no `title` of its own and no Reload and no Close button. The
// compositor names a real window, and it closes through the same `app close`
// path the bar and the settings menu already use - so the one verb is the
// facade's, and there is no button here that can disagree with it about whether
// the mixer is open. The routing map is refreshed on the open, after every
// move, and on a 5s timer that runs only while the window is up, so nothing is
// lost by dropping the button either.
//
// The window is a child of the controller and goes with it, so a closed mixer
// leaves no mapped surface behind.

// The root object is a holder, not the window. Qt builds a `Window` that is
// created inside a QQuickItem as a rendered surface inside that item, not a
// native platform window, so it never reaches the compositor's window list.
// `Loader` is a QQuickItem - `QQuickLoader` derives from
// `QQuickImplicitSizeItem` in QtQuick's own type description - and
// `AudioSettingsController.qml` builds this file through
// `Loader { sourceComponent: Component { AudioSettingsWindow { ... } } }`. Measured
// on this machine, a `Window` root loaded that way never mapped at all:
// `visible: true` left `visibility` at 0 and `hyprctl clients` stayed empty,
// while the same window held by a non-Item object mapped normally. Declaring
// the window as a property of a plain object is what puts a non-Item between it
// and the Loader, which is the whole job this root object does.
//
// The holder is also where the window's state lives, which is not a
// convenience. qmllint's unqualified-access rule flags every read of a member
// of an enclosing element that is not the component root, so each of the 91
// `win.x` reads this file makes is a warning from the shape alone and none of
// them are about the code. Moving the state up here and reading it as
// `mixer.x` - the root, which the rule exempts - makes the same structure lint
// clean without silencing anything. Every read below the holder is qualified,
// and the reason is written here rather than in a lint pragma.
//
// SPLIT MAP (one owner each, no behavior change): tabs + window chrome
// stay here and MixerSection (the lists this window draws: playback,
// devices, recording, configuration rows + dropdown + status line) owns
// its region below. The Graph tab body is a sibling of the body
// Flickable, not a column inside it.
QtObject {
  id: mixer

  // The controller that built this window. Required rather than defaulted: a
  // mixer window with no controller has no graph to read, and one that
  // silently rendered an empty shell would look like "no devices" instead of
  // "wired to nothing".
  required property var controller

  // --- tab state ---
  // The facade's pending tab is published on the controller before this
  // holder is built, so an IPC openTab survives a cold window map: the first
  // read of `tab` is the requested one, not a default that is then written
  // over. Once mapped, the rail's rows own the property as before.
  property string tab: mixer.controller.initialTab !== ""
    && Tabs.isValid(mixer.controller.initialTab)
    ? mixer.controller.initialTab : "apps"
  // Device keys whose stream list is unfolded. A set rather than a single
  // key so folding one row does not have to fold every other one.
  property var expandedDevices: []
  // The incoming page's presentation clock, 1 at rest. `onTabChanged` restarts
  // it from 0; every page layer reads this one value, so the body, the graph,
  // the equalizer and the empty page cannot fade on separate clocks.
  property real tabFade: 1

  // The tab set, in order, and the one place the order is written: Apps first
  // because it is what the window is opened for. Each tab carries the icon
  // its rail row draws ahead of the label - the tab's empty-state glyph, so a
  // tab reads the same with rows and without. Recording lists audio capture
  // streams, so both its row and its empty state use the microphone; the
  // empty one is the muted glyph, with the same red slash as every other mute.
  readonly property var tabs: Tabs.tabs

  // The arrow keys walk the set rather than naming two tabs, so the keyboard
  // and the rail rows cannot disagree about what the neighbours are. The keys
  // are projected off the same list the rows are drawn from, so the set has
  // exactly one definition.
  readonly property var tabKeys: mixer._tabKeys()

  function _tabKeys() {
    const keys = []
    for (let i = 0; i < mixer.tabs.length; i++) keys.push(mixer.tabs[i].key)
    return keys
  }

  // --- the output this window opens on ---
  //
  // `Window.screen` is a QtQuick Screen, while the shell's screen registry
  // publishes Quickshell's own screen objects, so the two cannot be assigned
  // across: binding `Ui.primaryScreen` straight into `screen` logs
  // "Unable to assign QuickshellScreenInfo to QQuickScreenInfo" and leaves the
  // window on whichever output Qt picked. `WindowScreen` is the name-matching
  // bridge between the two, shared with the media player, and returns null when
  // the names do not meet - which leaves the window on the primary output
  // rather than on none.
  readonly property var _targetScreen: WindowScreen.forScreen(Ui.primaryScreen)

  // --- geometry ---
  //
  // 1336x560 is the size at which the four LIST tabs read at a glance and the
  // equalizer's 32 one-line labels fit under their bars. The rail owns 56px of
  // the left edge, so both sizes carry that width on top of the content they
  // measured before: the body sees the same numbers it used to and the rail
  // never eats into the EQ ladder. The list tabs do not need the extra width,
  // but they share one window and a wider row is not a worse one. The Graph tab
  // has its own reason to want the room - a canvas is mostly empty and the pan
  // is what fills it. Clamped to the screen with the spacing token as the
  // margin, so a small panel gets a smaller mixer rather than one that runs off
  // it.
  readonly property int baseW: 1336
  readonly property int baseH: 560
  // The floor is the width at which 32 one-line labels and the EQ header still
  // fit without overlapping or clipping a control. At 1240 of body the plot
  // leaves 36.6px per label, and the longest ISO print ("12.5KHz") is about
  // 36px with the label's slight negative tracking; `railW` is added on top of
  // that. A device row is nine slots plus a label, and the EQ header carries
  // the output chip, the preset picker and Save, the Hz/Q, limiter and preamp
  // fields, Flat and power, with a faint rule between the preset and curve
  // actions. The height floor leaves the plot and its single label row room
  // below the window's own top inset.
  readonly property int minW: 1296
  readonly property int minH: 360
  readonly property int margin: Ui.xl

  // --- the tab rail ---
  //
  // `railW` is the resting width and the body's left inset in one number: the
  // collapsed rail shows the glyphs alone and never covers a control, and the
  // body keeps its geometry while the panel opens over it. The glyph column is
  // placed in the RAIL's frame rather than in a row's, so the icons stand still
  // while the labels are uncovered, and `railLabelX` starts one spacing token
  // past the glyph. The labels are laid out at the open width and clipped by the
  // rail's moving edge, so the reveal does not reflow their text; `openness`
  // keeps the resting panel to icons alone.
  readonly property int railW: 56
  readonly property int railOpenW: 196
  readonly property int railIconSize: 18
  readonly property int railIconX: Math.round((mixer.railW - mixer.railIconSize) / 2)
  readonly property int railLabelX: mixer.railIconX + mixer.railIconSize + Ui.m
  // One row's box and the air between rows. The selection surface steps by
  // their sum, so the row and the surface that marks it cannot disagree about
  // where a tab starts.
  readonly property int navRowH: 36
  readonly property int navRowGap: 2
  // Whether the rail is held shut. While set, `railHover` is ignored: the rail
  // stays at `railW`, the labels stay clipped, and every tab is an icon target.
  // The lock row at the rail's foot is the only writer; it persists through
  // ShellState ("audioSettings".railLocked) so the choice survives a relaunch.
  readonly property bool railLocked:
    ShellState.section("audioSettings")?.railLocked === true

  // --- empty states ---
  //
  // The five tab placeholders are proportional to the body rather than to the
  // dense-list type a menu uses: the glyph is the tab's own mark at rest and
  // has to hold the body on its own, so it grows with the shorter side of the
  // area it is centred in. The floor keeps the mark readable in a small
  // window; the ceiling stops it from becoming a second control in a tall one.
  // Text, gap and wrap width follow the glyph rather than each carrying a
  // formula of its own.
  readonly property real emptyScale: mixer.win === null ? mixer.baseH
    : Math.max(240, Math.min(mixer.win.width - mixer.railW, mixer.win.height))
  readonly property real emptyIconSize: Math.round(
    Range.clamp(mixer.emptyScale * 0.12, 40, 96))
  readonly property real emptyTextSize: Math.round(
    Range.clamp(mixer.emptyIconSize * 0.26, 13, 24))
  readonly property int emptyGap: Math.round(
    Range.clamp(mixer.emptyIconSize * 0.22, Ui.s, Ui.xl))
  readonly property int emptyTextW: Math.round(
    Range.clamp(mixer.emptyIconSize * 7, 260, 560))


  // Whether the compositor has given this window the keyboard. A toplevel is
  // mapped unfocused and whether it gets the keyboard is not a client
  // decision: `requestActivate()` asks for it on the map and this is the
  // answer. Read through the holder because it is a window's property and the
  // handler that needs it belongs to the content item, two levels down.
  readonly property bool active: mixer.win !== null && mixer.win.active === true

  function requestClose() { AudioSettings.close() }

  function setEqualizerGain(index, gain) {
    return AudioSettings.setEqualizerGain(index, gain)
  }
  function toggleEqualizerFavorite(name) {
    return AudioSettings.toggleEqualizerFavorite(name)
  }

  function setEqualizerLimiter(value) {
    return AudioSettings.setEqualizerLimiter(value)
  }

  function setEqualizerPreamp(value) {
    return AudioSettings.setEqualizerPreamp(value)
  }
  function flatEqualizer() { return AudioSettings.flatEqualizer() }
  function setEqualizerFrequency(index, hz) {
    return AudioSettings.setEqualizerFrequency(index, hz)
  }
  function setEqualizerQuality(index, q) {
    return AudioSettings.setEqualizerQuality(index, q)
  }
  function selectEqualizerPreset(name) {
    return AudioSettings.selectEqualizerPreset(name)
  }
  function saveEqualizerPreset(name) {
    return AudioSettings.saveEqualizerPreset(name)
  }
  function deleteEqualizerPreset(name) {
    return AudioSettings.deleteEqualizerPreset(name)
  }
  function refreshEqualizerPresets() {
    return AudioSettings.refreshEqualizerPresets()
  }

  // --- the lists this window draws ---
  //
  // Read as a projection over what the controller publishes, so a stream that
  // appears or a device that leaves is one re-evaluation rather than a model
  // edit at every call site. `recordingStreams` is the controller's alias of
  // the capture list and is used as such: two arrays for one set of rows would
  // be two things that can drift.
  readonly property var outputDevices: mixer.controller.outputDevices
  readonly property var inputDevices: mixer.controller.inputDevices
  // The cards the graph has no node for. Kept as their own pair rather than
  // merged into the two lists above: the Configuration tab draws them with their
  // own Repeaters, one model per kind of entry. See the Repeater pair under
  // OUTPUT DEVICES for why mixing the two in one model is not an option.
  readonly property var disabledOutputDevices: mixer.controller.disabledOutputDevices
  readonly property var disabledInputDevices: mixer.controller.disabledInputDevices
  readonly property var playbackStreams: mixer.controller.playbackStreams
  readonly property var recordingStreams: mixer.controller.recordingStreams
  // The Graph tab's two lists, handed over rather than reached for inside the
  // tab: the canvas gets the controller itself, and it reads these through it.
  readonly property var graphNodes: mixer.controller.graphNodes
  readonly property var graphLinks: mixer.controller.graphLinks
  // The equalizer band gains, read off the resident facade: the ladder is
  // loaded with the shell and written back there, so the tab opens on the
  // stored curve rather than on a fresh flat one.
  readonly property var equalizerGains: AudioSettings.equalizerBands
  readonly property real equalizerLimiter: AudioSettings.equalizerLimiter
  readonly property real equalizerPreamp: AudioSettings.equalizerPreamp
  readonly property var equalizerFavorites: AudioSettings.equalizerFavorites
  readonly property var equalizerFrequencies: AudioSettings.equalizerFrequencies
  readonly property var equalizerQualities: AudioSettings.equalizerQualities
  readonly property var equalizerPresets: AudioSettings.equalizerPresets
  readonly property string equalizerPreset: AudioSettings.equalizerPreset
  readonly property bool equalizerPresetDirty: AudioSettings.equalizerPresetDirty
  readonly property string equalizerPresetError: AudioSettings.equalizerPresetError
  readonly property string equalizerOutput: AudioSettings.equalizerOutput
  readonly property string equalizerOutputLabel: AudioSettings.equalizerOutputLabel
  readonly property bool equalizerLive: AudioSettings.equalizerLive
  readonly property bool equalizerStarting: AudioSettings.equalizerStarting
  readonly property bool equalizerEnabled: AudioSettings.equalizerEnabled

  // Which tab has nothing to list. The placeholder and the tab's section
  // titles read the same flags, so a heading cannot survive over a body that
  // says it has no rows. Each set is the one its tab actually draws: the
  // configuration tab includes the disabled cards, which are rows there,
  // while the devices tab draws only the node lists.
  readonly property bool emptyPlaybackTab: mixer.playbackStreams.length === 0
  readonly property bool emptyRecordingTab: mixer.recordingStreams.length === 0
  readonly property bool emptyDevicesTab: mixer.outputDevices.length === 0
    && mixer.inputDevices.length === 0
  readonly property bool emptyConfigurationTab: mixer.outputDevices.length === 0
    && mixer.inputDevices.length === 0
    && mixer.disabledOutputDevices.length === 0
    && mixer.disabledInputDevices.length === 0
  readonly property bool emptyGraphTab: mixer.graphNodes.length === 0

  // The one empty page on screen, or null when the active tab has rows. The
  // placeholder and the ghost skeleton both read this, so the five emptiness
  // tests and their copy have one owner instead of two lists that can drift.
  readonly property var emptyPage: {
    if (mixer.tab === "apps" && mixer.emptyPlaybackTab) {
      return { icon: "music", text: "Nothing is playing", accent: "" }
    }
    if (mixer.tab === "devices" && mixer.emptyDevicesTab) {
      return { icon: "speaker", text: "No audio devices on this graph", accent: "" }
    }
    if (mixer.tab === "recording" && mixer.emptyRecordingTab) {
      return { icon: "mic-off", text: "Nothing is recording", accent: "red" }
    }
    if (mixer.tab === "configuration" && mixer.emptyConfigurationTab) {
      return { icon: "settings-general", text: "No devices to configure", accent: "" }
    }
    if (mixer.tab === "graph" && mixer.emptyGraphTab) {
      return { icon: "link", text: "No audio nodes on this graph", accent: "" }
    }
    return null
  }

  // The weight of a page drawn under an empty-state message: dark enough to
  // recede, present enough to read as the page that is not there. The skeleton
  // and the graph canvas both use it, so the two empty pages recede together.
  readonly property real ghostOpacity: 0.6

  // The outputs an app row may be routed to. The chain is not one: a stream
  // sent straight at the tap would bypass the routing the EQ tab owns, and the
  // hardware behind it is already in the list. A virtual node is not one
  // either - it is graph plumbing, not a speaker the user chose.
  readonly property var routableOutputs: {
    const list = mixer.outputDevices
    const out = []
    for (let i = 0; i < list.length; i++) {
      const node = list[i]
      if (Model.isVirtualFilterNode(node)) continue
      if (Model.nodeName(node) === AudioSettings.equalizerChainSink) continue
      out.push(node)
    }
    return out
  }

  // The physical sinks the EQ can be pointed at. A filter sink is excluded even
  // though it looks like a sink: a chain whose playback leg targeted another
  // chain would feed one filter into the next, and the list already contains
  // the hardware device that leg should end on. Hardware evidence is required
  // as well as the absence of a virtual marker, so a null sink or a monitor
  // published as a sink cannot be mistaken for speakers.
  readonly property var physicalOutputs: {
    const list = mixer.controller.outputDevices
    const out = []
    for (let i = 0; i < list.length; i++) {
      const node = list[i]
      if (!Model.isHardwareDevice(node)) continue
      if (Model.isVirtualFilterNode(node)) continue
      if (Model.nodeName(node) === AudioSettings.equalizerChainSink) continue
      out.push(node)
    }
    return out
  }

  // The selector's entries, built once per list or selection change rather than
  // per gesture, in the shape the window's one popover consumes.
  readonly property var equalizerChoices: {
    const list = mixer.physicalOutputs
    const out = []
    for (let i = 0; i < list.length; i++) {
      const name = Model.nodeName(list[i])
      if (name === "") continue
      const description = Model.propText(list[i], "node.description")
      out.push({
        key: name,
        text: description !== "" ? description : name,
        // The device already being processed is not a choice while the filter
        // is resident: selecting it could only reapply the same target. A
        // saved device whose chain is starting, or has died, stays selectable
        // - that row is how the user retries it without cycling the power.
        // With one physical output the row is the forced selection, so it stays
        // enabled: the selector has nothing else to offer and must not be a
        // dead control.
        enabled: list.length <= 1
          || !(name === AudioSettings.equalizerOutput && AudioSettings.equalizerLive),
        active: name === AudioSettings.equalizerOutput,
        index: i,
        value: list[i]
      })
    }
    return out
  }

  // The physical node the EQ is tapping over, for the one place the Apps tab
  // would otherwise name the chain: a stream routed into the tap is heard on
  // this device, so the row names the device rather than the graph plumbing.
  readonly property var equalizerPhysicalNode: {
    if (AudioSettings.equalizerOutput === "") return null
    const list = mixer.controller.allDevices
    for (let i = 0; i < list.length; i++) {
      if (Model.nodeName(list[i]) === AudioSettings.equalizerOutput) return list[i]
    }
    return null
  }

  function chooseEqualizerOutput(name, label) {
    return AudioSettings.selectEqualizerOutput(name, label)
  }

  function toggleEqualizer() {
    return AudioSettings.toggleEqualizer()
  }

  // One row's identity: the node's PipeWire id, or the card key a card with no
  // node carries. The row reads it the same way (see DeviceRow.nodeKey), so the
  // disclosure and the profile list of a disabled card are its own.
  function deviceKey(node) {
    return node !== null && node !== undefined && node.mixerKey !== undefined
      ? String(node.mixerKey) : Model.nodeKey(node)
  }

  // The device a stream currently plays through or records into, as a node, or
  // null when no device reports a link to it. A filter leg is linked to no
  // device and a stream the user has just moved has not settled yet; both are
  // null rather than a guessed device, which is what the row's chip prints as
  // "choose device".
  //
  // A stream routed through the equalizer is named by the chain's id in the
  // routing map, so the lookup resolves that chain to the physical device it
  // taps. The row names what the user hears, not the node WirePlumber inserted
  // between them.
  function deviceOf(node) {
    const key = mixer.controller.streamTargets[Model.nodeKey(node)]
    return Model.targetDevice(mixer.controller.allDevices, key,
      AudioSettings.equalizerChainSink, mixer.equalizerPhysicalNode,
      AudioSettings.equalizerNodeId)
  }

  function toggleDevice(key) {
    const at = mixer.expandedDevices.indexOf(key)
    mixer.expandedDevices = at === -1
      ? mixer.expandedDevices.concat([key])
      : mixer.expandedDevices.filter(k => k !== key)
  }

  function isExpanded(key) { return mixer.expandedDevices.indexOf(key) !== -1 }

  // --- the one dropdown ---
  //
  // Which trigger's list is unfolded, "" for none, keyed per row. ONE string
  // on the holder rather than a flag on each row, for the reason the row
  // flags could not hold: a row-owned flag cannot see the other rows, so two
  // lists could be open at once, and a click on a third trigger had nothing to
  // say about either of them. Here, opening a trigger RETIRES the previous
  // one, so "which list is open" is a question with one answer.
  property string popKey: ""
  // The unfolded list, as { key, text, enabled, active, index, value } per
  // entry, built by the row that owns the trigger and rebuilt only when that
  // row's candidates change. It is a model built once per open, never a
  // projection of the last mouse position.
  property var popItems: []
  property Item popAnchorItem: null
  // The highlighted entry: the pointer's or the keyboard's. Hovering an entry
  // names it and a key walks it; the wheel is a scroll and writes nothing here,
  // so this integer only moves for a deliberate act on one entry.
  property int popIndex: -1

  // The one commit path. Both routes here - a click in the list, Enter, Space -
  // land on this signal, so a row's own write is written once and in one place.
  //
  // The trigger key and the entry travel as two arguments because they answer
  // two different questions: the key says WHICH row is being told to act, the
  // entry says what it picked. Carrying one field for both left every row
  // comparing the identity of a picked candidate against the key of the trigger
  // that offered it, which no candidate carries, so every commit was dropped.
  signal popCommit(string key, var entry)

  function isPopOpen(key) { return key !== "" && mixer.popKey === key }

  // --- the reason a control cannot act ---
  //
  // One tooltip for the window, on the same terms as the one dropdown: the
  // trigger and the sentence travel to the holder rather than being drawn by the
  // control, because the control that most needs to say something is the one
  // whose MouseArea is disabled and therefore cannot own a hover of its own.
  property var tipAnchor: null
  property string tipText: ""
  // Separate from the content so hiding can fade the current bubble out
  // before its anchor and text are retired.
  property bool tipOpen: false

  function showTip(item, text) {
    if (item === null || item === undefined || item.enabled === false
      || text === "") return
    mixer.tipAnchor = item
    mixer.tipText = text
    mixer.tipOpen = true
  }

  // Only the served control may take the bubble down: a row losing its hover
  // must not empty a bubble another row is still pointing at. The content is
  // kept until the fade-out finishes, so the bubble does not jump or resize on
  // its way out.
  function hideTip(item) {
    if (mixer.tipAnchor !== item) return
    mixer.tipOpen = false
  }

  // The unconditional clear, for the one path where the served control stops
  // existing without anything else saying so: a tab change. A bubble left
  // anchored to a destroyed item measures against nothing, which is a position
  // warning on every frame the window stays open.
  function clearTip() {
    mixer.tipOpen = false
    mixer.tipText = ""
    mixer.tipAnchor = null
  }

  // An anchored control can become disabled without its hover handing back the
  // bubble. Drop the request at that edge rather than leaving a stale hint
  // attached to a control that can no longer act. The window has no default
  // property to hold a child, so the watch is an explicit object property.
  property Connections tipEnabledWatch: Connections {
    target: mixer.tipAnchor

    function onEnabledChanged() {
      if (mixer.tipAnchor === null || mixer.tipAnchor === undefined) return
      if (mixer.tipAnchor.enabled === false) mixer.hideTip(mixer.tipAnchor)
    }
  }

  // Where this selector currently points, as an index into its own list, or -1
  // when nothing in it is the current value.
  function activeIndex(list) {
    if (list === null || list === undefined) return -1
    for (let i = 0; i < list.length; i++) {
      if (list[i].active === true) return i
    }
    return -1
  }

  // The entry `delta` steps onto, skipping the ones this selector refuses, or
  // -1 at either end. It stops at the end rather than wrapping: a scroll past
  // the last entry that jumps to the first is a different control's behavior
  // and reads as a skip rather than a step. Bounded by the list length, so an
  // all-refused list costs one pass and stops.
  function stepIndex(list, at, delta) {
    if (list === null || list === undefined || list.length === 0) return -1
    let i = at
    for (let n = 0; n < list.length; n++) {
      i += delta
      if (i < 0 || i >= list.length) return -1
      if (list[i].enabled === true) return i
    }
    return -1
  }

  function openPop(key, entries, anchor) {
    if (key === "" || entries === null || entries === undefined) return
    mixer.popItems = entries
    mixer.popAnchorItem = anchor
    mixer.popIndex = mixer.activeIndex(entries)
    mixer.popKey = key
  }

  // The single place the dropdown state empties, so a tab change, a focus loss,
  // Escape, a commit and a window close all leave the same nothing behind.
  function closePop() {
    mixer.popKey = ""
    mixer.popItems = []
    mixer.popAnchorItem = null
    mixer.popIndex = -1
  }

  function togglePop(key, entries, anchor) {
    if (mixer.isPopOpen(key)) mixer.closePop()
    else mixer.openPop(key, entries, anchor)
  }

  // The one commit, and a commit always closes: an entry has been chosen, so the
  // list has said what it had to say. Whether a list stayed up was a question
  // only a scrolling walk had to answer - where its own selection was going to
  // be shown - and there is no walk left to answer it.
  function commitPop(key, entry) {
    if (entry === null || entry === undefined) return
    if (entry.enabled !== true) return
    mixer.closePop()
    mixer.popCommit(key, entry)
  }

  // One step of the walk over an OPEN list: the highlight moves and nothing
  // else, so an arrow stops here and Enter is the keyboard's commit.
  function stepOpen(delta) {
    const at = mixer.stepIndex(mixer.popItems, mixer.popIndex, delta)
    if (at < 0) return
    mixer.popIndex = at
  }

  // The pointer's highlight, written through the holder rather than assigned on
  // the popover's own copy of it. An assignment there breaks the binding that
  // carries `popIndex`, and a broken binding is invisible until it matters: after
  // one hover the keyboard would walk the highlight with nothing on screen
  // moving with it, and Enter would commit an entry nobody can see marked.
  function pointOpen(index) { mixer.popIndex = index }

  // The open list is fed from this holder, so a row that rebuilds its entries
  // hands them over while its list is up. Without that a commit landing with the
  // list still open - which is what Enter does, and what a click would if it did
  // not close - would leave the "you are here" mark on the entry just left.
  // The highlight follows the entry's key across the rebuild: an index alone
  // points at whatever moved into that slot, so Enter would commit a device
  // the user never highlighted. If that entry is gone, seat the highlight on
  // the current selection instead of on an unrelated row.
  function refreshPop(key, entries) {
    if (key === "" || entries === null || entries === undefined) return
    if (!mixer.isPopOpen(key)) return
    const current = mixer.popItems[mixer.popIndex]
    const currentKey = current !== null && current !== undefined
      && current.key !== undefined ? String(current.key) : ""
    mixer.popItems = entries
    if (currentKey !== "") {
      for (let i = 0; i < entries.length; i++) {
        if (entries[i] !== null && entries[i] !== undefined
          && entries[i].key !== undefined
          && String(entries[i].key) === currentKey) {
          mixer.popIndex = i
          return
        }
      }
    }
    mixer.popIndex = mixer.activeIndex(entries)
  }

  // Home and End: the same refusal-skipping walk, aimed at one end rather than
  // one step, so an end that is itself refused lands on the entry before it.
  function seatOpen(at) {
    const list = mixer.popItems
    if (list === null || list === undefined || list.length === 0) return
    const step = at < mixer.popIndex ? -1 : 1
    let i = mixer.popIndex
    for (let n = 0; n < list.length; n++) {
      i += step
      if (i < 0 || i >= list.length) return
      if (list[i].enabled === true) {
        mixer.popIndex = i
        return
      }
    }
  }

  // A tab change and a focus loss both retire the open list: the first because
  // the rows that owned it are about to be destroyed, the second because a
  // list nobody can reach is a list nobody can dismiss. The tooltip goes with
  // them on the tab change for the same first reason - its anchor is one of
  // those rows - and on the focus loss because a bubble anchored to a row the
  // pointer has left is a bubble nobody can dismiss.
  onTabChanged: {
    mixer.closePop()
    mixer.clearTip()
    // The window can be constructed with a tab already selected, before this
    // tween exists. The first paint then stays at full weight rather than
    // being held at zero.
    if (tabFadeIn === null || tabFadeIn === undefined) return
    if (!MotionPolicy.enabled) {
      mixer.tabFade = 1
      return
    }
    mixer.tabFade = 0
    tabFadeIn.restart()
  }

  // One incoming-page tween. The tab state is committed first, so the old page
  // is retired and its models stop; this only fades the new page in. A
  // crossfade would need either the outgoing tree kept live (the inactive-tab
  // gate) or a snapshot texture; both are more than this switch needs.
  property NumberAnimation tabFadeIn: NumberAnimation {
    target: mixer
    property: "tabFade"
    from: 0
    to: 1
    duration: MotionPolicy.duration(Ui.fastMs)
    easing.type: Easing.OutCubic
  }
  onActiveChanged: {
    if (!mixer.active) {
      mixer.closePop()
      mixer.clearTip()
    }
  }

  // The keyboard handoff, both edges. The popover is the only thing on screen
  // that answers a key while it is open, so it takes the window's focus on the
  // open; the rail takes it back on the close, which is the same handoff the
  // window makes when the compositor grants it focus. `Qt.callLater` because
  // the focus move has to happen after the open's bindings have settled.
  //
  // The hand-back is gated on the window still being the active one: an unmapped
  // window has no keyboard to put focus into, and asking an item inside one
  // that is going away is a request against a tree that is already closing.
  // APP-2: the guards are re-checked INSIDE the deferred lambda, and each
  // handoff captures a monotonic generation. A newer popKey - including an ABA
  // reopen of the same key - retires the older claim (invariant 5), and a close
  // before the lambda runs leaves neither with a live target. The single-open
  // path still claims focus exactly once. One writer: this handler.
  property int _popFocusSeq: 0

  onPopKeyChanged: {
    const seq = ++mixer._popFocusSeq
    const claimed = mixer.popKey
    if (claimed !== "") {
      Qt.callLater(function() {
        if (mixer._popFocusSeq === seq && mixer.popKey === claimed) pop.forceActiveFocus()
      })
      return
    }
    if (!mixer.active) return
    Qt.callLater(function() {
      if (mixer._popFocusSeq === seq && mixer.popKey === "" && mixer.active)
        navList.forceActiveFocus()
    })
  }

  // --- the one status line ---
  //
  // Two reads, one line: the routing map and the card map are both `pactl`
  // children, and a mixer that is up is running both. Each failure takes away
  // one kind of control - the stream pickers or the profile pickers - and
  // nothing else, so it is a hint over the body rather than a dialog.
  //
  // A read that is RUNNING says nothing. "Reading profiles" is the shell
  // telling the user it is working, and a line that appears and vanishes in the
  // corner of a window is read as a fault - it flashes on every open, and every
  // refresh after a profile write, and a user watching for a real problem learns
  // to ignore the line that reports them. `configError` is cleared when the read
  // starts and set only when it fails, so silence for the duration of a read is
  // already what this file says; `configBusy` was the only thing printing over
  // it. The routing side reads its error field alone for the same reason, and
  // `routingBusy` has never been a line.
  readonly property string routingNote: {
    const err = String(mixer.controller.routingError || "")
    if (err === "") return ""
    return err === "timeout" ? "routing map timed out" : "routing map unavailable"
  }
  readonly property string configNote: {
    return String(mixer.controller.configError || "") === ""
      ? "" : "profile list unavailable"
  }
  readonly property string statusNote: mixer.routingNote !== ""
    ? mixer.routingNote : mixer.configNote

  // The one dropdown list, drawn as an item of THIS window rather than as a
  // surface of its own. See the layer it is declared in for why that matters.
  //
  // One instance, fed by the holder's `popKey`: a second trigger's open
  // replaces the key, so the first list is gone before the second is drawn and
  // there is no state in which two of them are open.
  component SelectorPopover: Rectangle {
    id: pop

    // The entry list, as { key, text, enabled, active, index, value }.
    required property var items

    // The layer this popover is drawn in, and the trigger it hangs off, both
    // handed in rather than read off `parent`: the anchor is a mapToItem into
    // the layer's coordinate space, and `parent` is the one identifier a
    // linted file may not read unqualified.
    property Item host: null
    property Item anchorItem: null
    property int highlight: -1

    signal activated(var entry)
    // Escape: the highlight is dropped and nothing is written.
    signal reverted()
    // An arrow moves the highlight and stops there.
    signal stepped(int delta)
    // Home/End aim the same walk at one end.
    signal seated(int at)
    // The wheel had nothing to scroll here, so it belongs to the page under the
    // window. The popover is not an ancestor of that Flickable - a wheel event
    // only ever walks up the parent chain, never sideways into a sibling - so
    // the gesture is handed on rather than left to propagate into nothing.
    signal paged(real notches)
    // The pointer names an entry, -1 when it has left the list. The holder
    // owns the highlight, so a hover and a key cannot end up on two entries.
    signal pointed(int index)

    // An entry is exactly as tall as the button that opened it, so the list
    // reads as the same control unfolded rather than a denser menu that
    // happens to hang under it. The fallback is only for a popover built with
    // no anchor (the construction suite does that).
    readonly property int rowH: pop.anchorItem === null
      ? 26 : Math.max(20, Math.round(pop.anchorItem.height))
    // The frame's own padding, the same on every side. The entries sit inside
    // the border by one spacing token all round; a hairline top and bottom
    // against a token at the sides made the highlight touch the frame on two
    // edges and float off it on the other two. The panel is taller than one
    // entry by twice this inset, which is the frame a dropdown should have: the
    // first and last rows must not run into the border.
    readonly property int pad: Ui.s
    // The internal scrollbar is drawn INSIDE the right padding rather than
    // added to it. The entries keep the same inset on both sides whether or not
    // the list scrolls, and the bar's 3px width sits in the 8px padding with
    // air on both sides.
    //
    // The border plus that one padding token, on every side.
    readonly property int inset: 1 + pop.pad
    // The window's breathing room, kept on every edge the list can reach. A
    // list clamped flush to the edge it was clamped against reads as part of the
    // window's frame rather than as something drawn over the window, and a
    // trigger near the right margin is the case that shows it. One token, so it
    // is the shell's spacing rather than a number this file invented.
    readonly property real edge: Ui.m

    // The widest entry label, measured off the one face below. The trigger's
    // width is the list's FLOOR, not its width any more: a device name the
    // button had to elide is printed in full in the list, which is what opening
    // the list is for. The window edge is still the cap.
    property real widestLabel: 0
    // What those labels need around them: the entry's start inset and the clear
    // space before the frame inside, the frame's sides and border outside, and
    // the two pixels that absorb an advance width's fraction. One number, so the
    // measurement and the geometry cannot disagree about what "fits" means.
    readonly property real labelChrome: 2 * Ui.s + 2 * pop.inset + 2
    readonly property real listW: pop.anchorItem === null || pop.host === null
      ? 220 : Math.min(Math.max(pop.anchorItem.width,
          Math.ceil(pop.widestLabel) + pop.labelChrome), pop.host.width - 2 * pop.edge)
    // What an entry has to draw its label in: the list's width less the frame's
    // equal insets. The scrollbar is drawn in the right inset, not taken out of
    // the entry.
    readonly property real contentW: Math.max(0, pop.listW - 2 * pop.inset)
    // The widest a label may be here. One spacing unit at each end: the entry's
    // start inset and the clear space before the frame.
    readonly property real maxLabelW: Math.max(20, pop.contentW - 2 * Ui.s)

    // One measuring face for every entry, rather than one invisible Text per
    // row: the label level is Ui.fontS and the active entry is bold, so bold is
    // what is measured - sizing the list for the regular face would make the
    // current entry the one that elides.
    TextMetrics {
      id: entryMetrics

      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontS
      font.bold: true
    }

    // Re-measured when the fed list changes, never per frame: `advanceWidth`
    // answers for one string, so the widest is a loop over the entries and the
    // result is published in `widestLabel`, which is what the width binds to.
    function measureEntries() {
      // A feed during construction can land before this child exists; the
      // completion handler measures again once the tree is whole.
      if (entryMetrics === null) return
      let widest = 0
      const entries = pop.items || []
      for (let i = 0; i < entries.length; i++) {
        entryMetrics.text = String(entries[i].text ?? "")
        if (entryMetrics.advanceWidth > widest) widest = entryMetrics.advanceWidth
      }
      pop.widestLabel = widest
    }

    onItemsChanged: pop.measureEntries()
    Component.onCompleted: pop.measureEntries()

    radius: RoundingPolicy.radius
    // One step off the window's own plate, not two. `background_2` put the list
    // two steps above `background_0`, which made an overlay that is meant to sit
    // ON the window read as a separate panel in front of it - bright enough that
    // the eye went to the list instead of the chip that opened it. `background_1`
    // is +15 per channel on this palette: enough to lift the list off the rows
    // beneath it, little enough that the list belongs to the window. The border
    // is what separates an overlay from its ground, and it is already here.
    color: Ui.solid("background_1")
    border.width: 1
    border.color: Ui.tint("accent", 0.45)
    // The list is the keyboard's while it is open: nothing else on screen
    // answers a key, so this is where the focus has to be for the arrows, the
    // commit and the revert to reach anything.
    focus: true

    // --- geometry ---
    //
    // The width starts at the TRIGGER's and grows to the widest entry needs: the
    // button and the list share one edge, and a name the button had to elide is
    // printed whole in the list instead of inheriting the elide. The window is
    // the cap, and only a label wider than that still elides.
    readonly property real contentH: listCol.implicitHeight

    // The trigger's top-left in the layer's coordinates, its height and its
    // width. The list hangs off the chip's bottom edge and slides along the
    // chip's left edge; the width it takes is the chip's own, read by `listW`.
    // The trigger is fully laid out by the time a list opens (it is the item
    // the pointer just clicked), so this is a settled measurement rather than
    // one taken mid-layout.
    //
    // `mapToItem` is a method call rather than a property read, so a binding
    // over it tracks the anchor ITEM and not the anchor's geometry. That is
    // enough here and deliberately so: the body is frozen for as long as a list
    // is open, so the chip cannot move after the popover opens and there is
    // nothing for a binding to re-read.
    readonly property point origin: pop.anchorItem === null || pop.host === null
      ? Qt.point(0, 0)
      : pop.anchorItem.mapToItem(pop.host, 0, 0)
    readonly property real anchorH: pop.anchorItem === null
      ? 0 : pop.anchorItem.height

    readonly property real gap: Ui.listTopGap
    // The room each SIDE can actually hold, gap included: not where the list's
    // edge would land but how much of the window is left to put it in. (The
    // first version of this used the edge coordinates, which made the cap and
    // the direction read off the same number in opposite senses - the cap
    // became larger the lower the chip sat, and `openDown` compared the room
    // under the trigger against a cap that was never larger than it, so the
    // flip branch was unreachable. Measured: a trigger at y=804 of an 864px
    // window reported 838 "of room below" with 26px actually below it.)
    readonly property real roomBelow: pop.host === null ? 0
      : Math.max(0, pop.host.height - pop.edge - (pop.origin.y + pop.anchorH + pop.gap))
    readonly property real roomAbove: Math.max(0, pop.origin.y - pop.edge - pop.gap)
    // The taller side is the cap, so the list is never taller than the space a
    // flip could reach and the popover can never grow past the window.
    readonly property real room: Math.max(pop.rowH, Math.max(pop.roomBelow, pop.roomAbove))
    // The frame's padding is part of the popover's height, so the room the
    // window offers is what the LIST may take, not what the whole panel may.
    readonly property real listH: Math.min(pop.contentH,
      Math.max(pop.rowH, pop.room - 2 * pop.inset))
    readonly property bool overflows: pop.contentH > pop.listH + 0.5

    // Downward when the room under the trigger holds the whole list, upward
    // when it does not and the room above it does - the browser's own rule,
    // and the one that keeps the list against the chip it belongs to.
    readonly property bool openDown: pop.roomBelow >= pop.listH + 2 * pop.inset
      || pop.roomBelow >= pop.roomAbove

    width: pop.listW
    height: pop.listH + 2 * pop.inset
    // Slid along the trigger's left edge and stopped one spacing token short of
    // the window's right edge, so a list opened from a chip in the right margin
    // opens leftwards rather than hanging outside - and leaves a margin rather
    // than sitting flush against the frame it was clamped to.
    x: pop.host === null ? 0
      : Range.clamp(pop.origin.x, 0, Math.max(0, pop.host.width - pop.edge - pop.width))
    // The same token on the bottom edge, which is the one an unflipped list runs
    // into on a full window; the top is already clear by the gap plus the edge,
    // because the list hangs from a control that is always below the window's
    // top inset.
    y: pop.host === null ? 0
      : Range.clamp(pop.openDown
        ? pop.origin.y + pop.anchorH + pop.gap
        : pop.origin.y - pop.gap - pop.height,
        pop.edge, Math.max(pop.edge, pop.host.height - pop.edge - pop.height))

    Flickable {
      id: list

      anchors.left: parent.left
      anchors.right: parent.right
      anchors.top: parent.top
      anchors.bottom: parent.bottom
      anchors.leftMargin: pop.inset
      anchors.rightMargin: pop.inset
      anchors.topMargin: pop.inset
      anchors.bottomMargin: pop.inset
      contentWidth: pop.contentW
      contentHeight: listCol.implicitHeight
      boundsBehavior: Flickable.StopAtBounds
      clip: true
      // The gesture is taken by the WheelHandler below, which is the only
      // place that knows whether this list has anything to scroll, so the
      // Flickable never takes one itself.
      interactive: false

      Column {
        id: listCol

        Repeater {
          model: pop.items

          // Every entry is drawn and clicked across the SAME width: the list's
          // content width. A background sized to its own text is a list whose
          // hover is a ragged ladder and whose click target is as wide as the word
          // under the pointer.
          delegate: Item {
            id: opt

            required property var modelData
            required property int index

            readonly property bool usable: opt.modelData.enabled === true
            readonly property bool marked: opt.index === pop.highlight

            width: pop.contentW
            height: pop.rowH
            opacity: opt.usable ? 1 : Ui.disabledOpacity

            Rectangle {

              width: pop.contentW
              height: parent.height

              color: opt.marked ? Ui.tint("foreground_1", 0.08) : "transparent"

              // No Behavior on color here: the highlight is the pointer's own
              // position report, and a tween on it lags behind a moving cursor
              // so the entry under the pointer never looks fully marked until
              // the pointer stops. The highlight must track the hover exactly.
            }

            Row {

              anchors.left: parent.left
              anchors.leftMargin: Ui.s
              anchors.verticalCenter: parent.verticalCenter
              spacing: Ui.s

              // The active entry is the accent NAME, not a dot beside a normal
              // one: the row already has a highlight for hover, and a second
              // mark competing with it made a hovered active row read twice.
              Title {
                id: optLabel

                anchors.verticalCenter: parent.verticalCenter
                width: Math.min(implicitWidth, pop.maxLabelW)
                level: 3
                text: opt.modelData.text
                elide: Text.ElideRight
                color: opt.modelData.active === true
                  ? Theme.color("accent") : Ui.solid("foreground_1")
                font.bold: opt.modelData.active === true
              }
            }

            MouseArea {
              // The whole row band, not the label's own width. The Column
              // stacks these vertically, so one entry's band never overlaps its
              // neighbours' and the wider hit area cannot steal a click from the
              // row below it.
              //
              // This target is enabled for EVERY entry, choosable or not, and it
              // is the row's hover reporter. A refused row used to switch the
              // target off, which took the row out of the hit-test chain: no
              // hover was reported for it, so the highlight stayed on the last
              // choosable row while the pointer sat on a dimmed one. Handing that
              // report to a passive handler instead fails the other way - an
              // enabled mouse target accepts the hover before anything passive
              // behind it sees the pointer, so the same switch-off that silences
              // a refused row would then silence every row that has a working
              // target, which is most of the list.
              //
              // So the target answers the pointer for every row and the CLICK is
              // what distinguishes them. Hover only moves the highlight: nothing
              // is written until the pointer clicks or Enter commits. A selector
              // that routed on hover would fire a `pactl` move every time the
              // pointer crossed a row - and on a refused row it would fire the
              // move that row exists to prevent.
              width: pop.contentW
              height: parent.height
              hoverEnabled: true
              cursorShape: opt.usable ? Qt.PointingHandCursor : Qt.ArrowCursor
              onEntered: pop.pointed(opt.index)
              // The refusal is not repeated here: `commitPop` rejects any entry
              // whose `enabled` is not true before it closes the list, so a click
              // on a refused row closes nothing and commits nothing.
              onClicked: pop.activated(opt.modelData)
            }

            Accessible.role: Accessible.MenuItem
            Accessible.name: opt.modelData.text
            Accessible.description: opt.usable ? "" : "this entry is unavailable"
          }
        }
      }
    }

    // Canonical placement: the bar belongs to the list and is drawn inside the
    // popover's right padding, clear of the entries on both sides of it.
    ScrollBar {
      flickable: list

      anchors.right: parent.right
      anchors.rightMargin: 3
      anchors.top: parent.top
      anchors.topMargin: pop.inset
      anchors.bottom: parent.bottom
      anchors.bottomMargin: pop.inset
      thickness: 3
      // Not auto-hiding: the popover is a transient surface and a thumb that
      // fades while it is open has to be woken to tell the list scrolls.
      autoHide: false
    }

    // The wheel over the open list, and the one place its two cases are
    // decided. `notches` is the wheel delta measured in rows, positive for a
    // wheel-up, so a discrete wheel reports whole ones and a trackpad reports
    // fractions of one.
    //
    // A list with something to scroll takes the gesture itself. A list that
    // fits has nothing to scroll, and the gesture is then the page's: the
    // selection here is the pointer's and the keyboard's, and a wheel that
    // moved it would turn every scroll of a short list into a `pactl` move the
    // user did not ask for. Nothing here can close the list either - a scroll
    // that is not a choice is not a dismissal.
    //
    // A wheel-up carries a positive delta and scrolls the list up, which is a
    // contentY DECREASE, hence the subtraction: adding it here scrolled the
    // list down under a wheel-up, the touch-style "natural" direction.
    function wheelBy(notches) {
      if (pop.overflows) {
        list.contentY = ScrollMath.wheelOffset(
          list.contentY, list.contentHeight, list.height, notches, pop.rowH)
        return
      }
      pop.paged(notches)
    }

    // The wheel, taken here rather than by the Flickable because the gesture
    // has two owners and only the popover knows which one applies. `target`
    // defaults to the popover, which is not a Flickable, so the handler
    // delivers the gesture here and moves nothing by itself.
    WheelHandler {
      acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
      onWheel: function(event) {
        const d = event.angleDelta.y
        if (d === 0) return
        pop.wheelBy(d / 120)
      }
    }

    // Leaving the list drops the highlight. A highlight on an entry the
    // pointer is not over is a stale selection, and Enter would then commit an
    // entry the user cannot see marked.
    HoverHandler {
      onHoveredChanged: {
        if (!hovered) pop.pointed(-1)
      }
    }

    Keys.onPressed: function(event) {
      if (event.key === Qt.Key_Down || event.key === Qt.Key_Up) {
        event.accepted = true
        pop.stepped(event.key === Qt.Key_Down ? 1 : -1)
        return
      }
      if (event.key === Qt.Key_Home || event.key === Qt.Key_End) {
        event.accepted = true
        pop.seated(event.key === Qt.Key_Home ? 0 : pop.items.length - 1)
        return
      }
      if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter
        || event.key === Qt.Key_Space) {
        event.accepted = true
        if (pop.highlight >= 0 && pop.highlight < pop.items.length) {
          pop.activated(pop.items[pop.highlight])
        }
        return
      }
      if (event.key === Qt.Key_Escape) {
        // Accepted here so the window's own Escape - which closes the mixer -
        // does not answer a key aimed at the list. The highlight is dropped
        // rather than committed: Escape on a combo box is a cancel, not a choice.
        event.accepted = true
        pop.reverted()
      }
    }

    // The list is the container assistive tech is told about, and the role is
    // `List` rather than `ListView` or `Menu`: `Accessible.ListView` is the QML
    // LIST ATTACHED PROPERTY and shadows the enum member, so naming it here is
    // an incompatible-type error rather than an announcement, and `Menu` is not
    // in the namespace this Qt's type description publishes at all. The
    // entries under it already carry MenuItem, which is what a reader walks.
    Accessible.role: Accessible.List
    Accessible.name: "Selection"
  }

  // The window, held rather than declared as this file's root object. See the
  // note above the root object for why the holder is not decoration.
  property Window win: Window {
    // A `Window` is unmapped until `visible` goes true, so this binding is the
    // whole of the map/unmap lifecycle: it shows the mixer when the facade
    // claims it and hides it when the facade releases the claim.
    visible: AudioSettings.visible
    screen: mixer._targetScreen
    // Not "transparent": this surface IS the window, so its own color is the
    // ground the rows are drawn on, and a transparent toplevel is a hole with a
    // title bar over it. The window sets no `title`: a real toplevel is named
    // by the compositor, and an app that sets one is asking for a title bar it
    // cannot have.
    color: Ui.solid("background_0")

    // The output's own rectangle, in the desktop coordinates a compositor
    // reports positions in, so an output that does not start at the desktop
    // origin is measured against itself rather than against 0,0. Empty until
    // `screen` resolves, which is what the size fallbacks below are for. It
    // lives on the window rather than on the holder because it reads the
    // window's own `screen`, and the holder's copy of the output is the
    // Quickshell screen, not this one.
    //
    // Three tests and not one: a `Window` has no screen at all until the
    // platform hands it one, and the property reads `undefined` in that window
    // rather than `null`. Testing only for null let the first evaluation throw
    // on `screen.width`, which left `geo` itself undefined and took the width,
    // the height and the position bindings down with it.
    //
    // `virtualX`/`virtualY`, not `x`/`y`: a `QQuickScreenInfo` publishes the
    // output's desktop position under those two names and publishes no `x` or
    // `y` at all, so reading the short ones here measured every output against
    // the desktop origin whatever its real one was.
    readonly property rect geo: {
      const target = screen
      if (target === null || target === undefined || !(target.width > 0)) {
        return Qt.rect(0, 0, 0, 0)
      }
      return Qt.rect(target.virtualX, target.virtualY, target.width, target.height)
    }

    // width/height, not the implicit pair: a `Window` has no implicit content to
    // measure, so an `implicitWidth` here leaves the surface at Qt's own default
    // size and the clamp would size nothing. The screen's width/height are
    // logical pixels, the same unit as the base size.
    //
    // The layout's floor is a floor for a normal output, not a promise to run
    // off a smaller one: on a panel narrower than the floor, the screen less
    // its margin wins and the labels elide. `minimumWidth` reads the same
    // number, so a compositor that honors the hint cannot trap the window
    // larger than the output either.
    readonly property int floorW: geo.width <= 0
      ? mixer.minW : Math.min(mixer.minW, Math.max(320, geo.width - 2 * mixer.margin))
    readonly property int floorH: geo.height <= 0
      ? mixer.minH : Math.min(mixer.minH, Math.max(240, geo.height - 2 * mixer.margin))
    width: geo.width <= 0 ? mixer.baseW
      : Range.clamp(geo.width - 2 * mixer.margin, floorW, mixer.baseW)
    height: geo.height <= 0 ? mixer.baseH
      : Range.clamp(geo.height - 2 * mixer.margin, floorH, mixer.baseH)
    // The clamp above is only the initial size: a toplevel can be resized by
    // the compositor or the pointer after the map, and without these hints
    // the EQ header and the labels are the first things a user can shrink
    // into each other. A Wayland client states the floor; a tiling compositor
    // is still free to ignore the hint, which is why the layout above also
    // elides and truncates rather than assuming the floor is honored.
    minimumWidth: floorW
    minimumHeight: floorH

    // Where the window asks to be: the centre of the output. Unlike the
    // layer-shell placement block, x/y are real settable properties on a
    // `Window`, so this is a stated position rather than a decoration. See the
    // placement note for why the compositor is free to answer with something
    // else.
    x: geo.width <= 0 ? 0 : geo.x + Math.round((geo.width - width) / 2)
    y: geo.height <= 0 ? 0 : geo.y + Math.round((geo.height - height) / 2)

    // Placement, and what the compositor owes it. A toplevel is not a layer
    // surface: it goes into a layout, so the size and the position bound above
    // are requests against a tiling policy rather than instructions. Measured on
    // this machine, a `Window` asking for 500x300 at (100, 80) mapped as a
    // 946x1036 tile at (966, 36), and `flags: Qt.Dialog` did not float it
    // either. A Wayland client cannot ask for a floating surface - the protocol
    // has no request for it - so whether this window floats is a Hyprland
    // windowrule on class `org.quickshell`, which is the compositor's decision
    // to make and not something this file can express. The clamp above is
    // therefore the floor of what the app controls.

    // Keyboard focus is the compositor's to give and this file's to use. A
    // toplevel is mapped unfocused and whether it gets the keyboard is not a
    // client decision: requestActivate() asks for it on the map, `active` is the
    // answer, and the focus handoff below runs off that answer rather than off
    // the surface appearing.
    // APP-2: the deferred claims re-check the live surface state when they run,
    // the same pattern LyricsFullscreenOverlay uses. A close between the signal
    // and the lambda leaves `visible`/`mixer.active` false, so a claim scheduled
    // for a window that is going away does not fire on the tree that replaces it.
    onVisibleChanged: {
      if (!visible) return
      Qt.callLater(function() { if (visible) requestActivate() })
    }
    onActiveChanged: {
      if (!mixer.active) return
      // Focus goes to the tab rail rather than staying on the root item: the
      // rail is the only thing on the window that does something with a key, and
      // a focused item nobody can see the focus in is a keyboard that appears
      // dead.
      // Qt.callLater because the compositor grants keyboard focus a beat after the
      // map, and a forceActiveFocus before that is a request recorded against a
      // surface that does not hold focus yet. The live re-check above it is what
      // retires a claim whose window was torn down in that beat.
      Qt.callLater(function() {
        if (mixer.active && visible) navList.forceActiveFocus()
      })
    }
    // A toplevel is closeable from outside this file - a keybinding, a
    // windowrule, a switcher - and a layer-shell surface never was. Routing the
    // compositor's close back through the facade is what keeps
    // `AudioSettings.visible` from staying true over a window that is gone, and it
    // is the same close the Escape handler and the `app close` IPC verb perform.
    onClosing: function(close) { mixer.requestClose() }

    Item {
      id: root

      anchors.fill: parent
      // The window's content item is this Item, so `focus: true` makes it the
      // holder of the keyboard focus the compositor granted the window, and the
      // Keys handlers below are the place that answers keys. The handoff of that
      // focus to the rail is on the window's `onActiveChanged`, because that
      // is where the compositor's answer arrives.
      focus: true

      // The one tab switch. Pointer, arrows and Alt+N all land here, so the
      // state write and the focus it leaves behind cannot name two different
      // tabs. `fromKeyboard` is presentation only: a click keeps the keyboard
      // on the rail without raising its focus ring, a key raises it.
      function activateTab(key, fromKeyboard) {
        if (mixer.tabKeys.indexOf(key) === -1) return
        equalizerTab.releaseInputFocus()
        root.focusRail(fromKeyboard)
        mixer.tab = key
      }

      // Move the keyboard to the rail. The ring is presentation: a pointer or a
      // focus grant leaves it off, a key raises it. Shared by tab switches and
      // the rail's non-tab clicks so none of them can leave focus elsewhere.
      function focusRail(fromKeyboard) {
        rail.keyboardFocus = fromKeyboard
        navList.forceActiveFocus()
      }

      // The arrow walk, in the order `MixerTabs` defines. The ends stop rather
      // than wrapping, and an unknown current key starts from the first tab.
      function stepTab(delta) {
        const keys = mixer.tabKeys
        if (keys.length === 0) return
        let at = keys.indexOf(mixer.tab)
        if (at === -1) at = 0
        root.activateTab(keys[Range.clamp(at + delta, 0, keys.length - 1)], true)
      }

      // Select a tab by its 1-based place in the rail. Two focus states answer
      // Alt+N and both call this one adapter, so they cannot disagree about the
      // mapping: the root answers while a tab body or a field owns the keyboard,
      // and the rail answers once a shortcut has handed focus back to the rail.
      function selectTabShortcut(event) {
        if ((event.modifiers & Qt.AltModifier) === 0) return
        const index = event.key - Qt.Key_1
        if (index < 0 || index >= mixer.tabs.length) return
        event.accepted = true
        root.activateTab(mixer.tabs[index].key, true)
      }

      Keys.onPressed: function(event) {
        root.selectTabShortcut(event)
      }

      Keys.onEscapePressed: function(event) {
        // Escape closes the window. It is on the root item and not on each
        // section, so there is one place that answers it; a row that owns a key
        // (the sliders own arrows, Home and End) consumes it first. Gated on the
        // window being active: a toplevel the compositor is holding unfocused is
        // one whose keys go somewhere else, and a close wired to a keypress aimed
        // elsewhere is not this window's to answer.
        if (!mixer.active) return
        event.accepted = true
        mixer.requestClose()
      }
    }

    // --- the tab body ---
    //
    // One Flickable rather than a ListView: a mixer is a bounded list (the
    // device set plus whatever the daemon is publishing), and a plain Column
    // takes variable-height rows - a device row whose stream list is unfolded,
    // a configuration row whose profile list is open - without a row-identity
    // problem. The cost is that every row is live, so every meter row holds a
    // peak handle; PipeWireState's peak bound is the documented answer to that,
    // and a row that cannot get one draws a dead track rather than the mixer
    // refusing to list it.
    // The Graph and Equalizer bodies are the two that are not this Flickable.
    //
    // The other four tabs are a bounded list, which is what that Flickable is
    // for. The Graph tab is a canvas the user pans and zooms, and a Flickable
    // nested inside one is two scroll owners over one viewport: Qt decides
    // which of them gets a drag, not this file. The Equalizer tab has the same
    // conflict in the other axis - a vertical drag on a band and a vertical
    // scroll of the body are one gesture - so its faders are a sibling too.
    // Both bodies are siblings of the Flickable, and this Flickable is
    // collapsed while either is up - collapsed rather than detached, because
    // its four tab columns are gated on their own key and would contribute
    // nothing anyway.
    Flickable {
      id: body

      anchors.left: parent.left
      anchors.leftMargin: mixer.railW
      anchors.right: parent.right
      anchors.top: parent.top
      anchors.topMargin: Ui.m
      anchors.bottom: parent.bottom
      contentWidth: width
      contentHeight: columns.implicitHeight
      boundsBehavior: Flickable.StopAtBounds
      visible: mixer.tab !== "graph" && mixer.tab !== "equalizer"
      opacity: mixer.tabFade
      // Frozen while a popover is open. Its anchor is a rect in the layer's
      // coordinates, and a body that scrolls under an open list moves that
      // rect: the list would hang where the chip used to be, which is the one
      // way an in-window popover reads as an escaping one. The scrollbar keeps
      // working - it writes contentY directly - so a user can still scroll the
      // body out from under a list they did not want.
      interactive: mixer.popKey === ""

      Column {
        id: columns

        x: Ui.outerPad
        y: Ui.m
        width: body.width - 2 * Ui.outerPad - 4
        spacing: Ui.s

        // --- Apps tab ---
        //
        // The tab is gated TWICE and both halves are load-bearing. `visible`
        // collapses the column so an inactive tab contributes no spacing, and the
        // MODELS are emptied so its delegates do not exist: every row holds a
        // peak handle and reads two volume properties, and a mixer that built
        // these four tabs' rows at once would hold four times the handles it draws
        // and read four times the graph. A Repeater over an empty model
        // instantiates nothing.
        Column {
          width: parent.width
          spacing: Ui.s / 2
          visible: mixer.tab === "apps"

          Title {
            level: 2
            text: "PLAYBACK"
            visible: !mixer.emptyPlaybackTab
          }

          Repeater {
            model: mixer.tab === "apps" ? mixer.playbackStreams : []

            delegate: StreamRow {
              required property var modelData

              // The key is spelled out at each use rather than hoisted into a
              // property on the delegate: a readonly property whose name the
              // base type already uses is a property-override warning, and the
              // expression is short enough not to need the name.
              width: columns.width
              node: modelData
              capture: false
              candidates: mixer.routableOutputs
              target: mixer.deviceOf(modelData)
              pulse: mixer.controller.pulse
              controller: mixer.controller
              mixerWindow: mixer
              onRouteRequested: function(n, device, capture) {
                mixer.controller.routeStream(n, device, capture)
              }
            }
          }
        }

        // --- Devices tab ---
        //
        // Unchanged behavior: two headed lists over the two device sets, each
        // row disclosing the streams the graph says are linked to it.
        Column {
          width: parent.width
          spacing: Ui.s / 2
          visible: mixer.tab === "devices"

          Title {
            level: 2
            text: "OUTPUT DEVICES"
            visible: !mixer.emptyDevicesTab
          }

          Repeater {
            model: mixer.tab === "devices" ? mixer.outputDevices : []

            delegate: DeviceTabRow {
              width: columns.width
              mixerRef: mixer
            }
          }

          Item {
            width: 1
            height: Ui.s
          }

          Title {
            level: 2
            text: "INPUT DEVICES"
            visible: !mixer.emptyDevicesTab
          }

          Repeater {
            model: mixer.tab === "devices" ? mixer.inputDevices : []

            delegate: DeviceTabRow {
              width: columns.width
              mixerRef: mixer
            }
          }
        }

        // --- Recording tab ---
        //
        // The capture half of the stream rows, and the tab that keeps the
        // shell's own peak taps out of the list: they are `Stream/Input/Audio`
        // nodes named after this process, and listing them gave each one a
        // peak handle, which created another tap. The controller's list
        // carries no such node, so this tab is what breaks that loop.
        Column {
          width: parent.width
          spacing: Ui.s / 2
          visible: mixer.tab === "recording"

          Title {
            level: 2
            text: "RECORDING"
            visible: !mixer.emptyRecordingTab
          }

          Repeater {
            model: mixer.tab === "recording" ? mixer.recordingStreams : []

            delegate: StreamRow {
              required property var modelData

              width: columns.width
              node: modelData
              capture: true
              candidates: mixer.inputDevices
              target: mixer.deviceOf(modelData)
              pulse: mixer.controller.pulse
              controller: mixer.controller
              mixerWindow: mixer
              onRouteRequested: function(n, device, capture) {
                mixer.controller.routeStream(n, device, capture)
              }
            }
          }
        }

        // --- Configuration tab ---
        //
        // What wiremix and pavucontrol offer and this app could not do: the
        // card's profile - including index 0, the profile that DISABLES the
        // device - and the device's per-channel levels. Two headed lists over
        // the two device sets rather than one concatenated model, so no
        // projection can rebuild every row when one set changes.
        Column {
          width: parent.width
          spacing: Ui.s / 2
          visible: mixer.tab === "configuration"

          Title {
            level: 2
            text: "OUTPUT DEVICES"
            visible: !mixer.emptyConfigurationTab
          }

          Repeater {
            model: mixer.tab === "configuration" ? mixer.outputDevices : []

            delegate: DeviceConfigRow {
              width: columns.width
              mixerRef: mixer
            }
          }

          // The cards the graph has no node for, in a Repeater of their own
          // rather than merged into the list above. A device switched off is a
          // CARD with no sink and no source, so it is on this tab and nowhere
          // else - the profile picker that turns it back on lives on the row
          // that lists it, and a list built by classifying nodes would drop
          // exactly that row.
          //
          // Two models, one heading, rather than one model of both: a node row
          // carries a PwNode (a QObject the backend owns) and a card row carries
          // a plain JS object this shell built. Merging the two into one model
          // crashed the shell on the disable action - QQuickRepeater::regenerate
          // -> incubation -> a fault inside QtQmlModels, with the model holding
          // both kinds. Kept apart, each Repeater regenerates over one kind of
          // entry, and the heading reads the same because a column draws one
          // Repeater after the other.
          Repeater {
            model: mixer.tab === "configuration" ? mixer.disabledOutputDevices : []

            delegate: DeviceConfigRow {
              width: columns.width
              mixerRef: mixer
            }
          }

          Item {
            width: 1
            height: Ui.s
          }

          Title {
            level: 2
            text: "INPUT DEVICES"
            visible: !mixer.emptyConfigurationTab
          }

          Repeater {
            model: mixer.tab === "configuration" ? mixer.inputDevices : []

            delegate: DeviceConfigRow {
              width: columns.width
              mixerRef: mixer
            }
          }

          // The switched-off input cards, for the reason written above the
          // OUTPUT DEVICES pair: one model per kind of entry, never one of both.
          Repeater {
            model: mixer.tab === "configuration" ? mixer.disabledInputDevices : []

            delegate: DeviceConfigRow {
              width: columns.width
              mixerRef: mixer
            }
          }
        }
      }

      // Canonical placement: inside the viewport edge, and the rows end at
      // Ui.outerPad + 4 so nothing runs underneath it.
      ScrollBar {
        flickable: body
        anchors.right: parent.right
        anchors.rightMargin: 1
        anchors.top: parent.top
        anchors.topMargin: Ui.s
        anchors.bottom: parent.bottom
        anchors.bottomMargin: Ui.s
        thickness: 3
      }
    }

    // --- the Graph tab body ---
    //
    // A sibling of the body, not a column inside it: see the note on `body`.
    // The canvas pans and zooms itself and claims the wheel, so the shared
    // Flickable above is collapsed whenever this is the tab on screen.
    //
    // `active` rather than `visible` alone, because a collapsed canvas whose
    // Repeater still had a model would build every card, take every peak hold
    // and hold a selection for a tab nobody is looking at.
    GraphTab {

      anchors.left: parent.left
      anchors.leftMargin: mixer.railW
      anchors.right: parent.right
      anchors.top: parent.top
      anchors.bottom: parent.bottom
      visible: mixer.tab === "graph"
      // The graph's own chrome is part of the page, so it dims with the ghost
      // when there is no graph to show; the placeholder is a sibling above it
      // and is not dimmed with the ghost.
      opacity: (mixer.emptyGraphTab ? mixer.ghostOpacity : 1) * mixer.tabFade
      controller: mixer.controller
      active: mixer.tab === "graph"
    }

    // --- the Equalizer tab body ---
    //
    // A sibling of the body Flickable, for the reason written on that item. The
    // ladder itself is the facade's: this file only hands it the current gains,
    // the physical outputs, and the writes back, so a closed mixer never holds
    // a curve of its own and two windows could not disagree about one. The
    // holder is passed for the selector for the same reason a device row gets
    // it: one popover owns what is open, not one per trigger.
    EqualizerTab {
      id: equalizerTab

      anchors.left: parent.left
      anchors.leftMargin: mixer.railW
      anchors.right: parent.right
      anchors.top: parent.top
      anchors.bottom: parent.bottom
      visible: mixer.tab === "equalizer"
      active: mixer.tab === "equalizer"
      opacity: mixer.tabFade
      windowActive: mixer.active
      gains: mixer.equalizerGains
      limiter: mixer.equalizerLimiter
      preamp: mixer.equalizerPreamp
      frequencies: mixer.equalizerFrequencies
      qualities: mixer.equalizerQualities
      presets: mixer.equalizerPresets
      favorites: mixer.equalizerFavorites
      preset: mixer.equalizerPreset
      presetDirty: mixer.equalizerPresetDirty
      presetError: mixer.equalizerPresetError
      choices: mixer.equalizerChoices
      output: mixer.equalizerOutput
      outputLabel: mixer.equalizerOutputLabel
      live: mixer.equalizerLive
      starting: mixer.equalizerStarting
      powered: mixer.equalizerEnabled
      mixerRef: mixer
      onGainMoved: function(index, gain) { mixer.setEqualizerGain(index, gain) }
      onLimiterEdited: function(value) { mixer.setEqualizerLimiter(value) }
      onPresetFavoriteToggled: function(name) { mixer.toggleEqualizerFavorite(name) }
      onPreampEdited: function(value) { mixer.setEqualizerPreamp(value) }
      onFlatRequested: mixer.flatEqualizer()
      onOutputPicked: function(name, label) { mixer.chooseEqualizerOutput(name, label) }
      onFrequencyEdited: function(index, hz) { mixer.setEqualizerFrequency(index, hz) }
      onQualityEdited: function(index, q) { mixer.setEqualizerQuality(index, q) }
      onPresetSelected: function(name) { mixer.selectEqualizerPreset(name) }
      onPresetSaved: function(name) { mixer.saveEqualizerPreset(name) }
      onPresetReverted: function(name) { mixer.selectEqualizerPreset(name) }
      onPresetDeleted: function(name) { mixer.deleteEqualizerPreset(name) }
      onPresetListOpened: mixer.refreshEqualizerPresets()
      onPowerToggled: mixer.toggleEqualizer()
    }

    // --- the empty-state skeletons ---
    //
    // The ghost page behind each placeholder. One instance, because only one
    // tab is on screen and only one placeholder can be up; `mode` names the
    // page and `visible` is the same emptiness test the placeholder uses.
    // Painted under the placeholders and dimmed as a whole, so the one crisp
    // thing in an empty body is the icon and its line. No Behavior: a skeleton
    // is a still picture of a page, not a loading state.
    EmptySkeleton {
      anchors.left: parent.left
      anchors.leftMargin: mixer.railW
      anchors.right: parent.right
      anchors.top: parent.top
      anchors.bottom: parent.bottom
      mode: mixer.tab
      ghostOpacity: mixer.ghostOpacity
      fade: mixer.tabFade
      visible: mixer.emptyPage !== null
    }

    // --- the empty state ---
    //
    // Outside the Flickable and over the body area, so a tab with no rows
    // centres its glyph in the body area rather than at the top of a column. It
    // is laid out over the body but paints nothing and accepts no input when the
    // tab has rows, so a click reaches the rows underneath.
    //
    // One instance: `emptyPage` is the one derivation of which tab is empty, and
    // the shared qs.common.EmptyState carries this app's look through the
    // overrides below: a dimmed background glyph, a non-italic line in the
    // section tint, and centred content inside the stretched body area. Glyph,
    // type, gap and wrap width come from the scale properties above, so the mark
    // holds the body at any window size instead of staying at the dense-list
    // size it would have as a fixed hint.
    EmptyState {
      anchors.left: parent.left
      anchors.leftMargin: mixer.railW
      anchors.right: parent.right
      anchors.top: parent.top
      anchors.topMargin: Ui.m
      anchors.bottom: parent.bottom
      visible: mixer.emptyPage !== null
      opacity: mixer.tabFade
      iconName: mixer.emptyPage === null ? "" : mixer.emptyPage.icon
      // The recording glyph's slash is the asset's class="indicator" sub-shape,
      // so it is the one part that turns red - the same muted microphone the bar
      // and the device rows draw. Every other page has no accent.
      iconAccentKey: mixer.emptyPage === null ? "" : mixer.emptyPage.accent
      text: mixer.emptyPage === null ? "" : mixer.emptyPage.text
      spacing: mixer.emptyGap
      iconSize: mixer.emptyIconSize
      textSize: mixer.emptyTextSize
      iconOpacity: 0.22
      italic: false
      textColor: Ui.tint("foreground_1", 0.45)
      centerContent: true
      maxTextWidth: Math.max(0, Math.min(mixer.emptyTextW, width - 2 * Ui.xl))
    }

    // --- the tab rail ---
    //
    // A vertical rail down the left edge: the six destinations read as a list,
    // and the full window height belongs to the tab body. At rest the rail is
    // `railW` wide and shows the glyphs alone; the pointer on it opens it to
    // `railOpenW` from the same left edge, OVER the body rather than pushing
    // it, so the open tab does not reflow under a hover and the content keeps
    // the geometry it had while the panel was shut. The lock row at the foot
    // holds it shut: while that is on, the pointer no longer opens the panel
    // and the tabs stay icon-only.
    //
    // One tween drives the panel: the width. Everything else about the open
    // state reads it - the labels' opacity is the expansion itself and their
    // text is clipped by the moving edge - so the fade cannot finish a frame
    // before the panel or after it. OutCubic is the shell's motion language,
    // and the Behavior is gated so reduced motion gets the two widths with no
    // motion between them.
    //
    // Declared after the four bodies: the rail paints over the content it
    // covers. The popover layer comes after it, so a list opened from a row
    // still paints over the rail.
    SoftShadow {
      host: rail
      blur: 14
      spread: 0
      radius: 0
      // Faint: a full-height surface at the shell's default halo strength read
      // as a dark band down the window instead of an elevation.
      color: "#33000000"
    }

    Item {
      id: rail

      anchors.left: parent.left
      anchors.top: parent.top
      anchors.bottom: parent.bottom
      clip: true
      // Open while the pointer is on the panel and the lock is off, shut when
      // it leaves or the lock is on. One input and one output; the Behavior
      // below is the whole animation.
      width: railHover.hovered && !mixer.railLocked ? mixer.railOpenW : mixer.railW
      Behavior on width {
        enabled: MotionPolicy.enabled
        NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
      }

      // How far the panel is open, 0 at rest and 1 fully out. The labels bind
      // their opacity to this rather than to a second tween.
      readonly property real openness: Math.max(0, Math.min(1,
        (rail.width - mixer.railW) / (mixer.railOpenW - mixer.railW)))

      // The row the current tab occupies, -1 when no key matches. The moving
      // selection surface and the keyboard ring read this one answer.
      readonly property int selectedIndex: {
        const list = mixer.tabs
        for (let i = 0; i < list.length; i++) {
          if (list[i].key === mixer.tab) return i
        }
        return -1
      }
      // The nav column's top inset. The selection surface is a sibling of the
      // column, so it reads this instead of the column's own `y`: a forward
      // geometry read during construction would animate the first layout into
      // place.
      readonly property int navTop: Ui.m
      // The focus ring is raised only after a keyboard action. A pointer click
      // also focuses the list so Up/Down keep working, but a ring left on the
      // selected row after every click read as a second selected state.
      property bool keyboardFocus: false

      // The panel's own surface, a step off the window plate. A mix rather than
      // a tint keeps it opaque over the rows it covers.
      Rectangle {
        anchors.fill: parent
        color: Ui.mix("background_0", "background_1", 0.55)
      }

      // The faint edge between the panel and the body. A hairline rather than
      // the rectangle's own border, which would also paint a line against the
      // window's frame where there is nothing to separate.
      Rectangle {
        anchors.right: parent.right
        anchors.top: parent.top
        anchors.bottom: parent.bottom
        width: 1
        color: Ui.tint("foreground_1", 0.12)
      }

      HoverHandler {
        id: railHover
        acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
      }

      // Empty rail space takes the keyboard back from the EQ's fields, so a
      // click on the panel never leaves a caret live in a field the pointer has
      // left. The nav rows draw above this and answer their own clicks.
      MouseArea {
        anchors.fill: parent
        acceptedButtons: Qt.AllButtons
        onPressed: {
          equalizerTab.releaseInputFocus()
          root.focusRail(false)
        }
      }

      // One selection surface for the whole rail rather than a fill on each
      // row: the pill and its accent mark travel to the chosen row, so a tab
      // change reads as a move instead of a blink. `y` is the only animated
      // value; a jump across several rows takes the same OutCubic path and the
      // same duration, passing over the rows between rather than cutting to
      // the destination. The row boxes paint above it and their hover fill is
      // transparent on the selected row, so the accent fill is not dimmed by
      // the pointer resting on the tab it already marks.
      Item {
        id: navSelection

        x: Ui.s / 2
        y: rail.navTop + Math.max(0, rail.selectedIndex)
          * (mixer.navRowH + mixer.navRowGap)
        width: Math.max(0, rail.width - Ui.s)
        height: mixer.navRowH
        visible: rail.selectedIndex >= 0
        Behavior on y {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
        }

        Rectangle {
          anchors.fill: parent
          radius: RoundingPolicy.radius
          color: Ui.tint("accent", 0.12)
          // The keyboard's ring rides with the fill, so the two can never point
          // at different rows. A pointer does not raise it.
          border.width: rail.keyboardFocus ? 1 : 0
          border.color: Ui.tint("accent", 0.45)
        }

        // The accent mark, on the pill's moving left edge. Two fixed pixels, so
        // the eye lands on the tab even while the labels are still clipped in.
        Rectangle {
          anchors.left: parent.left
          anchors.verticalCenter: parent.verticalCenter
          width: 2
          height: 16
          radius: 1
          color: Ui.solid("accent")
        }
      }

      Column {
        id: navList

        anchors.left: parent.left
        anchors.top: parent.top
        anchors.topMargin: rail.navTop
        width: rail.width
        spacing: mixer.navRowGap
        focus: true
        // A Tab stop in its own right: the list holds the window's initial
        // focus, and without this a keyboard that moved into the content had no
        // way back to switch tabs.
        activeFocusOnTab: true
        onActiveFocusChanged: if (!activeFocus) rail.keyboardFocus = false

        // The rail holds the keyboard after the first shortcut or a tab click,
        // so it answers Alt+N here as well as at the window root. This generic
        // handler accepts only an Alt+digit; the specific arrow handlers below
        // still see their keys.
        Keys.onPressed: function(event) {
          root.selectTabShortcut(event)
        }

        // Up/Down walk the tabs, so the whole window is reachable from the rail
        // alone: no tab control in this tree is a focus scope, which is why the
        // keys are owned one level up. Left/Right stay as aliases - the set is
        // the same, and a keyboard that learned the old horizontal pair should
        // not lose it to a layout change. The first arrow is also the moment
        // the focus ring appears.
        Keys.onDownPressed: function(event) {
          event.accepted = true
          root.stepTab(1)
        }
        Keys.onUpPressed: function(event) {
          event.accepted = true
          root.stepTab(-1)
        }
        Keys.onRightPressed: function(event) {
          event.accepted = true
          root.stepTab(1)
        }
        Keys.onLeftPressed: function(event) {
          event.accepted = true
          root.stepTab(-1)
        }

        Repeater {
          model: mixer.tabs

          delegate: Item {
            id: navRow

            required property var modelData
            required property int index

            readonly property bool selected: rail.selectedIndex === navRow.index
            readonly property bool hovered: navRowHover.hovered

            width: navList.width
            height: mixer.navRowH

            // Hover only. The selected row's fill is the one glider above,
            // so the row under the pointer cannot paint over a surface that
            // has already arrived there.
            Rectangle {
              anchors.fill: parent
              anchors.leftMargin: Ui.s / 2
              anchors.rightMargin: Ui.s / 2
              radius: RoundingPolicy.radius
              color: navRow.hovered && !navRow.selected
                ? Ui.tint("foreground_1", 0.06) : "transparent"
              Behavior on color { ColorAnim {} }
            }

            Icon {
              x: mixer.railIconX
              anchors.verticalCenter: parent.verticalCenter
              name: navRow.modelData.icon
              size: mixer.railIconSize
              // The glyph follows the label's own state color, so the icon
              // reads as part of the tab rather than as a separate mark beside
              // an accent one.
              colorKey: navRow.selected ? "accent" : "foreground_1"
            }

            Title {
              x: mixer.railLabelX
              anchors.verticalCenter: parent.verticalCenter
              // Laid out at the open width rather than the live one: the rail's
              // clip is what reveals the text, so a 180ms expansion does not
              // re-elide six labels on every frame.
              width: Math.max(0, mixer.railOpenW - x - Ui.m)
              level: 3
              text: navRow.modelData.label
              font.bold: navRow.selected
              color: navRow.selected
                ? Ui.solid("foreground_0") : Ui.tint("foreground_1", 0.75)
              elide: Text.ElideRight
              opacity: rail.openness
            }

            HoverHandler { id: navRowHover }

            MouseArea {
              anchors.fill: parent
              cursorShape: Qt.PointingHandCursor
              // A pointer tab change still leaves the keyboard on the rail, so
              // Up/Down keep working without a second click; the action keeps
              // the focus ring off because the pointer did not ask for it.
              onClicked: root.activateTab(navRow.modelData.key, false)
            }
          }
        }
      }

      // The rail's one non-tab row: a push toggle at the panel's foot. While it
      // is on, the rail is locked shut and the pointer no longer opens it, so
      // every tab is reachable by its icon without the label panel covering the
      // body. The glyph is accent-colored while the lock is on, and the title
      // states which state the next click leaves behind.
      Item {
        id: railLock

        anchors.left: parent.left
        anchors.right: parent.right
        anchors.bottom: parent.bottom
        anchors.bottomMargin: Ui.m
        height: mixer.navRowH

        Rectangle {
          anchors.fill: parent
          anchors.leftMargin: Ui.s / 2
          anchors.rightMargin: Ui.s / 2
          radius: RoundingPolicy.radius
          // The lock is a state on the glyph, not a selected surface: no accent
          // fill while it is on. The row takes the same neutral hover fill as
          // the tab rows and paints nothing at rest.
          color: lockHover.hovered
            ? Ui.tint("foreground_1", 0.06) : "transparent"
          Behavior on color { ColorAnim {} }
        }

        Icon {
          x: mixer.railIconX
          anchors.verticalCenter: parent.verticalCenter
          name: mixer.railLocked ? "lock" : "lock-keyhole-open"
          size: mixer.railIconSize
          colorKey: mixer.railLocked ? "accent" : "foreground_1"
        }

        Title {
          x: mixer.railLabelX
          anchors.verticalCenter: parent.verticalCenter
          // The same open-width layout as the tab labels: the rail's clip
          // reveals it, and its opacity keeps it out of the resting rail.
          width: Math.max(0, mixer.railOpenW - x - Ui.m)
          level: 3
          text: mixer.railLocked ? "Locked" : "Unlocked"
          color: Ui.tint("foreground_1", 0.75)
          elide: Text.ElideRight
          opacity: rail.openness
        }

        // The one sentence this row can say, and the one place that decides
        // when it appears. The lock's click calls the same function after the
        // toggle, because the label it replaces is clipped in the same click.
        function refreshTip() {
          if (mixer.railLocked) {
            mixer.showTip(railLock, "Sidebar locked; click to unlock")
          } else {
            mixer.hideTip(railLock)
          }
        }

        HoverHandler {
          id: lockHover
          cursorShape: Qt.PointingHandCursor
          // With the rail locked, the title beside the glyph is clipped away:
          // the glyph and the accent are the state, and this bubble is the one
          // place the word is still readable. Unlocked keeps the label on
          // screen whenever the rail is open, so it needs no bubble.
          onHoveredChanged: {
            if (hovered) railLock.refreshTip()
            else mixer.hideTip(railLock)
          }
        }

        MouseArea {
          anchors.fill: parent
          cursorShape: Qt.PointingHandCursor
          onClicked: {
            equalizerTab.releaseInputFocus()
            root.focusRail(false)
            ShellState.updateSection("audioSettings",
              { railLocked: !mixer.railLocked })
            // The label disappears with the collapse in the same click, so the
            // state is said once more where the click landed.
            railLock.refreshTip()
          }
        }

        Accessible.role: Accessible.CheckBox
        Accessible.name: "Lock the sidebar"
        Accessible.description: mixer.railLocked
          ? "The sidebar stays closed; click to let it open on hover."
          : "The sidebar opens on hover; click to keep it closed."
        Accessible.checked: mixer.railLocked
      }

      // The status line lives above the lock rather than over the body: a
      // routing or profile failure describes a control in the content, and a
      // floating line over a row covers the thing it is explaining. At rest the
      // rail keeps a dot, so the failure is still visible with the labels shut,
      // and the sentence is one hover away.
      Item {
        id: railStatus

        anchors.left: parent.left
        anchors.right: parent.right
        anchors.bottom: railLock.top
        anchors.leftMargin: Ui.s
        anchors.rightMargin: Ui.s
        anchors.bottomMargin: Ui.s
        visible: mixer.statusNote !== ""
        height: Math.max(railDot.height, railStatusText.implicitHeight)

        Rectangle {
          id: railDot

          x: mixer.railIconX + Math.round((mixer.railIconSize - railDot.width) / 2) - Ui.s
          anchors.verticalCenter: parent.verticalCenter
          width: 6
          height: 6
          radius: 3
          color: Ui.solid("yellow")
        }

        Title {
          id: railStatusText

          x: mixer.railLabelX - Ui.s
          anchors.verticalCenter: parent.verticalCenter
          // The open panel's text column, held while the panel is shut: a
          // wrapped line laid out at the live width would report a height for
          // every word and drag the dot off the foot. The rail's clip is what
          // hides it at rest, and `openness` is what fades it in.
          width: Math.max(0, mixer.railOpenW - mixer.railLabelX - Ui.s)
          level: 4
          text: mixer.statusNote
          color: Ui.solid("yellow")
          wrapMode: Text.WordWrap
          elide: Text.ElideNone
          opacity: rail.openness
        }
      }
    }

    // --- the popover layer ---
    //
    // The LAST child of the window's content item, so a popover paints over
    // the rows instead of under them, and `clip: true`, so a popover that
    // reaches a window edge stops at it.
    //
    // That pair is the whole answer to a dropdown that paints over the bar.
    // A list that opened as a surface of its own - a `PopupWindow`, a
    // `WlrLayershell` block - is not clipped by this window, is not a child of
    // anything in it, and is placed by the compositor rather than bounded by
    // the rectangle it is supposed to belong to. So a long list drawn that way
    // can reach past the window and land on the shell's bar, and scrolling it
    // is exactly when that happens. Drawn here it is an item of this window:
    // the window's own edges bound it, and the bar is never involved.
    //
    // Not a raised window and not an exclusive zone either. The mixer stays an
    // ordinary toplevel, which is the whole reason it appears in
    // `hyprctl clients` at all.
    Item {
      id: popLayer

      anchors.fill: parent
      clip: true

      // Click-away, under the popover and over everything else, so a click that
      // is not on the list dismisses it rather than reaching the row beneath.
      // A popover whose only dismissal is its own trigger is a popover a user
      // has to hunt for. The area is enabled only while something is open, so
      // a closed mixer routes every click exactly as it did before.
      MouseArea {
        anchors.fill: parent
        enabled: mixer.popKey !== ""
        acceptedButtons: Qt.LeftButton
        onClicked: {
          equalizerTab.releaseInputFocus()
          mixer.closePop()
        }
      }

      // The reason a control could not act, anchored to that control.
      //
      // Drawn here for the same reason the list is: this layer is the window's
      // last child and it is clipped, so a bubble paints over the rows and stops
      // at the window's edge. It is a plain Rectangle, which takes no pointer
      // input at all, so a bubble under the cursor is still a click on whatever
      // is beneath it - a tooltip that swallowed the click would be the one
      // control on this window that takes a gesture and gives nothing back.
      // The shadow is a sibling declared first: the bubble is a plain
      // Rectangle that takes no input, and the halo must not dim its text.
      SoftShadow {
        host: tipBox
        blur: 8
        opacity: tipBox.opacity
      }

      Rectangle {
        id: tipBox

        readonly property bool requested: mixer.tipOpen
          && mixer.tipAnchor !== null && mixer.tipAnchor !== undefined
          && mixer.tipAnchor.enabled !== false

        // Content survives the closing fade; only the opacity follows the
        // request, and a fully faded-out bubble retires its snapshot.
        opacity: requested ? 1 : 0
        visible: opacity > 0
        color: Ui.solid("background_1")
        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs }
        }
        onOpacityChanged: {
          if (opacity > 0 || mixer.tipOpen) return
          mixer.tipText = ""
          mixer.tipAnchor = null
        }
        // Corners follow RoundingPolicy (hypr.decoration.rounding).
        radius: RoundingPolicy.radius
        border.width: 1
        border.color: Ui.tint("foreground_1", 0.4)
        // `mapToItem` is a method call, so this tracks the anchor ITEM and not
        // its geometry: the bubble follows the control that owns the reason, and
        // the row that goes away takes its bubble with it rather than leaving one
        // over the row that took its place.
        readonly property point origin: mixer.tipAnchor === null
          || mixer.tipAnchor === undefined
          ? Qt.point(0, 0)
          : mixer.tipAnchor.mapToItem(popLayer, 0, 0)
        readonly property real anchorH: mixer.tipAnchor === null
          || mixer.tipAnchor === undefined ? 0 : mixer.tipAnchor.height

        width: Range.clamp(tipLabel.implicitWidth + 2 * Ui.m,
          0, Math.max(0, popLayer.width - 2 * Ui.m))
        height: tipLabel.implicitHeight + 2 * Ui.s
        x: Range.clamp(origin.x, Ui.m, Math.max(Ui.m, popLayer.width - Ui.m - width))
        // Under the control when there is room for it, over it when there is not:
        // the chip a window's last row sits on has nothing below it, and a bubble
        // clamped to the bottom edge reads as a second row of the list rather
        // than as an aside to the control.
        y: origin.y + tipBox.anchorH + Ui.s / 2 + height > popLayer.height - Ui.m
          ? Math.max(Ui.m, origin.y - height - Ui.s / 2)
          : origin.y + tipBox.anchorH + Ui.s / 2

        Title {
          id: tipLabel

          anchors.centerIn: parent
          width: Range.clamp(implicitWidth, 0, Math.max(0, tipBox.width - 2 * Ui.m))
          level: 5
          text: mixer.tipText
          color: Ui.solid("foreground_0")
        }
      }

      SelectorPopover {
        id: pop

        visible: mixer.popKey !== "" && mixer.popItems.length > 0
        items: mixer.popItems
        host: popLayer
        anchorItem: mixer.popAnchorItem
        highlight: mixer.popIndex
        // The key is the one that is open, which is the row being told to act:
        // the entry alone cannot name it, and a commit without one is dropped by
        // every row that checks for its own.
        onActivated: function(entry) { mixer.commitPop(mixer.popKey, entry) }
        onReverted: mixer.closePop()
        onStepped: function(delta) { mixer.stepOpen(delta) }
        onSeated: function(at) { mixer.seatOpen(at) }
        onPointed: function(index) { mixer.pointOpen(index) }
        // A wheel over a list that fits: the body is the page, and a scroll
        // belongs to whatever is under the pointer, so the gesture is applied to
        // it in the same rows the list scrolls itself by. The body stays
        // non-interactive - its scroll offset is what the open list's anchor is
        // measured against - so this is the one door a scroll comes through
        // while a list is up, and the scrollbar is the other.
        onPaged: function(notches) {
          body.contentY = ScrollMath.wheelOffset(
            body.contentY, body.contentHeight, body.height, notches, pop.rowH)
        }
      }
    }
  }

  // The devices tab and the configuration tab list the same two device sets;
  // a row differs only in whether it offers the profile and level controls.
  // One inline component each keeps the four Repeaters to a model and a width.
  component DeviceTabRow: DeviceRow {
    required property var modelData
    required property var mixerRef

    node: modelData
    linkHandle: mixerRef.controller.deviceLinks[mixerRef.deviceKey(modelData)]
    expanded: mixerRef.isExpanded(mixerRef.deviceKey(modelData))
    controller: mixerRef.controller
    mixerWindow: mixerRef
    onToggleExpanded: mixerRef.toggleDevice(mixerRef.deviceKey(modelData))
  }

  component DeviceConfigRow: DeviceTabRow {
    configuration: true
  }

  // --- the empty-state skeleton pieces ---
  //
  // A skeleton is a still picture of the page that is not there: the same rows,
  // controls and columns, painted in the foreground's ink at a low weight. It
  // exists only under an empty-state placeholder and is dimmed as a whole, so
  // the placeholder stays the one crisp thing in the body. No animation: these
  // are not loading states and nothing here is waiting for a frame.
  //
  // Inline rather than a file beside this one: it is this window's picture of
  // its own tabs, and every .qml beside a qmldir must be declared in that
  // qmldir - a module member for one window's decoration is a wider surface
  // than the picture needs.
  component SkeletonBar: Rectangle {
    property real barW: 80
    property real barH: 8
    width: barW
    height: barH
    radius: Math.min(2, height / 2)
    color: Ui.tint("foreground_1", 0.20)
  }

  component SkeletonChip: Rectangle {
    property real chipW: 26
    property real chipH: 22
    width: chipW
    height: chipH
    radius: RoundingPolicy.radius
    color: Ui.tint("foreground_1", 0.05)
    border.width: 1
    border.color: Ui.tint("foreground_1", 0.14)
  }

  component SkeletonSection: Item {
    width: parent ? parent.width : 0
    height: 16

    SkeletonBar {
      x: 0
      y: 5
      barW: 92
      barH: 7
      color: Ui.tint("foreground_1", 0.18)
    }
  }

  // One ghost row. The three modes are the three row shapes the window draws:
  // a stream (icon, name, fader, level glyph, readout, device chip), a device
  // (disclosure, boost, monitor on an input, icon, name, fader, level glyph,
  // readout, default button) and a configuration row (disclosure, icon, name,
  // profile chip). The name bar does not fill the row: a real name is a
  // sentence, not a ruler, and the space beside it is what the page looks like.
  component SkeletonRow: Item {
    id: skelRow
    required property string kind
    property bool monitor: false

    width: parent ? parent.width : 0
    height: 30

    readonly property bool stream: skelRow.kind === "stream"
    readonly property bool config: skelRow.kind === "config"
    readonly property int chipW: Model.profileChipWidth(skelRow.width)
    // Fixed slots before and after the name, so the right-hand controls land
    // where the real row's do instead of at a second, invented partition.
    readonly property int lead: skelRow.stream ? 32
      : skelRow.config ? 58 : (skelRow.monitor ? 134 : 96)
    readonly property int tail: skelRow.stream ? 508
      : skelRow.config ? skelRow.chipW + 12 : 392
    readonly property int nameW: Math.max(40,
      skelRow.width - skelRow.lead - skelRow.tail)

    SkeletonBar {
      visible: !skelRow.stream
      x: 0
      y: 13
      barW: 6
      barH: 6
      radius: 1
      rotation: 45
      color: Ui.tint("foreground_1", 0.10)
    }

    SkeletonChip {
      visible: skelRow.kind === "device"
      x: 28
      y: 4
      chipW: 26
      chipH: 22
    }

    SkeletonChip {
      visible: skelRow.kind === "device" && skelRow.monitor
      x: 66
      y: 4
      chipW: 26
      chipH: 22
    }

    Rectangle {
      x: skelRow.stream ? 0 : skelRow.config ? 28
        : (skelRow.monitor ? 104 : 66)
      y: 6
      width: skelRow.stream ? 20 : 18
      height: width
      radius: 4
      color: Ui.tint("foreground_1", 0.12)
    }

    SkeletonBar {
      x: skelRow.lead
      y: 7
      barW: Math.min(skelRow.nameW, skelRow.config ? 260 : 230)
      barH: 7
    }

    SkeletonBar {
      x: skelRow.lead
      y: 19
      barW: Math.min(skelRow.nameW, skelRow.config ? 170 : 110)
      barH: 5
      color: Ui.tint("foreground_1", 0.12)
    }

    Rectangle {
      visible: !skelRow.config
      x: skelRow.width - (skelRow.stream ? 496 : 380)
      y: 13
      width: 200
      height: 3
      radius: 1.5
      color: Ui.tint("foreground_1", 0.10)
    }

    Rectangle {
      visible: !skelRow.config
      x: skelRow.width - (skelRow.stream ? 496 : 380) + 124
      y: 10
      width: 9
      height: 9
      radius: 4.5
      color: Ui.tint("foreground_1", 0.18)
    }

    Rectangle {
      visible: !skelRow.config
      x: skelRow.width - (skelRow.stream ? 284 : 168)
      y: 7
      width: 16
      height: 16
      radius: 4
      color: Ui.tint("foreground_1", 0.12)
    }

    SkeletonBar {
      visible: !skelRow.config
      x: skelRow.width - (skelRow.stream ? 256 : 140)
      y: 12
      barW: 30
      barH: 6
      color: Ui.tint("foreground_1", 0.12)
    }

    SkeletonChip {
      visible: skelRow.stream
      x: skelRow.width - 200
      y: 3
      chipW: 200
      chipH: 24
    }

    SkeletonChip {
      visible: skelRow.kind === "device"
      x: skelRow.width - 84
      y: 4
      chipW: 84
      chipH: 22
    }

    SkeletonChip {
      visible: skelRow.config
      x: skelRow.width - skelRow.chipW
      y: 3
      chipW: skelRow.chipW
      chipH: 24
    }
  }

  // The ghost page. Only the branch for `mode` paints; the others are still
  // children, which is cheaper than a Loader and keeps every page's picture in
  // one place. The list pages start at the same inset as the real columns; the
  // graph page is a canvas and uses its own frame.
  component EmptySkeleton: Item {
    id: emptySkeleton

    property string mode: ""
    // Owned by the window, because the Graph tab's canvas dims by the same
    // weight when it has no nodes; a second literal here would let the two
    // empty pages recede by different amounts.
    required property real ghostOpacity
    // The incoming-page clock, owned by the window: the ghost draws under the
    // same tab switch as the live page it stands in for.
    required property real fade
    // The list pages share one column geometry, so the ghost rows cannot drift
    // from each other at a different width.
    readonly property real listW: Math.max(0,
      emptySkeleton.width - 2 * Ui.outerPad - 4)

    // The whole picture, dimmed. The placeholder above it is a sibling at full
    // weight; this one property is what "the page is dimmed but the empty state
    // is not" means. The tab's fade multiplies in so the ghost, the live page
    // and the placeholder all arrive together.
    opacity: emptySkeleton.ghostOpacity * emptySkeleton.fade

    Column {
      visible: emptySkeleton.mode === "apps"
        || emptySkeleton.mode === "recording"

      x: Ui.outerPad
      y: 2 * Ui.m
      width: emptySkeleton.listW
      spacing: Ui.s / 2

      SkeletonSection {}
      SkeletonRow { kind: "stream" }
      SkeletonRow { kind: "stream" }
      SkeletonRow { kind: "stream" }
      SkeletonRow { kind: "stream" }
    }

    Column {
      visible: emptySkeleton.mode === "devices"

      x: Ui.outerPad
      y: 2 * Ui.m
      width: emptySkeleton.listW
      spacing: Ui.s / 2

      SkeletonSection {}
      SkeletonRow { kind: "device" }
      SkeletonRow { kind: "device" }
      SkeletonRow { kind: "device" }

      Item {
        width: 1
        height: Ui.s
      }

      SkeletonSection {}
      SkeletonRow {
        kind: "device"
        monitor: true
      }
      SkeletonRow {
        kind: "device"
        monitor: true
      }
    }

    Column {
      visible: emptySkeleton.mode === "configuration"

      x: Ui.outerPad
      y: 2 * Ui.m
      width: emptySkeleton.listW
      spacing: Ui.s / 2

      SkeletonSection {}
      SkeletonRow { kind: "config" }
      SkeletonRow { kind: "config" }
      SkeletonRow { kind: "config" }
      SkeletonRow { kind: "config" }

      Item {
        width: 1
        height: Ui.s
      }

      SkeletonSection {}
      SkeletonRow { kind: "config" }
    }

    // The graph page: three ghost cards and the two wires that join them. The
    // cards sit above and below the centre so the placeholder has a clear band,
    // and the wires run between edges rather than across the empty state.
    Item {
      id: graphGhost

      visible: emptySkeleton.mode === "graph"
      anchors.fill: parent

      // The card anchors, shared by the repeater and the two wires. The wires
      // used to repeat these fractions, so moving a card left one of them
      // pointing at where it used to be.
      readonly property var cards: [
        { fx: 0.06, fy: 0.22 },
        { fx: 0.44, fy: 0.22 },
        { fx: 0.44, fy: 0.58 }
      ]
      readonly property real cardW: Math.max(150,
        Math.min(graphGhost.width * 0.18, 210))
      readonly property real cardH: 76
      readonly property real c1x: graphGhost.width * graphGhost.cards[0].fx
      readonly property real c1y: graphGhost.height * graphGhost.cards[0].fy
      readonly property real c2x: graphGhost.width * graphGhost.cards[1].fx
      readonly property real c2y: graphGhost.height * graphGhost.cards[1].fy
      readonly property real c3y: graphGhost.height * graphGhost.cards[2].fy

      Rectangle {
        x: graphGhost.c1x + graphGhost.cardW
        y: graphGhost.c1y + graphGhost.cardH / 2
        width: Math.max(0,
          graphGhost.c2x - (graphGhost.c1x + graphGhost.cardW))
        height: 2
        color: Ui.tint("foreground_1", 0.16)
      }

      Rectangle {
        x: graphGhost.c2x + graphGhost.cardW / 2
        y: graphGhost.c2y + graphGhost.cardH
        width: 2
        height: Math.max(0,
          graphGhost.c3y - (graphGhost.c2y + graphGhost.cardH))
        color: Ui.tint("foreground_1", 0.16)
      }

      Repeater {
        model: graphGhost.cards

        delegate: Rectangle {
          required property var modelData

          x: graphGhost.width * modelData.fx
          y: graphGhost.height * modelData.fy
          width: graphGhost.cardW
          height: graphGhost.cardH
          radius: RoundingPolicy.radius
          color: Ui.tint("foreground_1", 0.035)
          border.width: 1
          border.color: Ui.tint("foreground_1", 0.10)

          Rectangle {
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: parent.top
            height: 3
            color: Ui.tint("foreground_1", 0.16)
          }

          SkeletonBar {
            x: 10
            y: 14
            barW: 70
            barH: 7
          }
          SkeletonBar {
            x: 10
            y: 28
            barW: 46
            barH: 5
            color: Ui.tint("foreground_1", 0.12)
          }
          SkeletonBar {
            x: 10
            y: 46
            barW: 92
            barH: 5
            color: Ui.tint("foreground_1", 0.10)
          }

          Rectangle {
            x: -4
            y: parent.height / 2 - 4
            width: 8
            height: 8
            radius: 4
            color: Ui.tint("foreground_1", 0.18)
          }
          Rectangle {
            x: parent.width - 4
            y: parent.height / 2 - 4
            width: 8
            height: 8
            radius: 4
            color: Ui.tint("foreground_1", 0.18)
          }
        }
      }
    }
  }
}
