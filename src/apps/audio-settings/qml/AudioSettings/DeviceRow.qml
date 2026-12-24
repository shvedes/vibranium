pragma ComponentBehavior: Bound

// qmllint disable signal-handler-parameters
import QtQuick
import QtQuick.Layouts
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Io 1.0
import "MixerModel.js" as Model
import "lib/LevelBand.js" as LevelBand
import "../Vibranium/Common/Ui/PickerChipKeys.js" as PickerChipKeys

// One device row, in two modes against one header:
//
// live a disclosure, the device icon, its label, the level with its
// meter stacked under the fader as one control, the shell's
// level affordances, the boost toggle, the monitor on an
// input row, "set default", and the expandable list of linked
// streams.
// configuration the same disclosure, icon and label, then the card's PROFILE
// picker and the device's per-channel levels.
//
// One row for both because they are one device: the two tabs are two views of
// the same node, and a second component for the second view would be two
// places to learn the same label, the same icon and the same disclosure.
//
// The profile picker is the shell's ONE dropdown: the window holds the open
// key, the entries and the highlight, and this row says only which trigger it
// is, what the card offers, and where its chip is. That is what keeps two
// lists from being open at once, and it is why the list is an overlay in the
// window at the trigger's own width rather than an in-flow block under the chip.
//
// Everything on the live half is read live off the node rather than
// snapshotted: `node.audio.volume` and `node.audio.muted` are the device's own
// state, and the graph changes them from the hardware side too - a headset's
// own volume ring moves the value and a mixer that cached it would show the
// old level until something else touched the row. They are valid reads because
// the controller holds the one `AudioNodes.observeSet` over the whole node set;
// without it every value here reads 0 and nothing is raised.
//
// "Set default" is the one write this app does not own end to end: the
// default device is PipeWire's own preference, and the sink write goes through
// Audio so an active equalizer retargets the filter in the same action. Whether
// this row IS the default is read from the same resolved answer, so a default
// the daemon changed by itself - an unplugged device, a profile switch - is
// reflected here without this file writing anything.
Item {
  id: row

  required property var node
  // The AudioNodes handle for this device, or null. Read for its link
  // projection; the row neither takes nor releases it, because the controller
  // owns one handle per device for as long as the device is in the set.
  property var linkHandle: null
  property bool expanded: false
  // The disclosure body's one-way lifetime latch. The first expansion builds
  // the stream delegates and their icon loads; collapsing keeps them so the
  // closing animation still has a body to slide. The latch breaks the
  // dependency between the body's lifetime and the current open state on
  // purpose, is set only by the first expansion, and clears only when this row
  // object is rebuilt.
  property bool _streamsBuilt: false
  readonly property bool streamsBuilt: row.expanded || row._streamsBuilt
  onExpandedChanged: {
    if (row.expanded) row._streamsBuilt = true
  }
  // The controller, for the configuration half only. Null leaves that half
  // reporting what it cannot do rather than drawing controls with nothing
  // behind them.
  property var controller: null
  // The window's holder, which owns the ONE dropdown state. A row does not own
  // a flag of its own: a row-owned flag cannot see the other rows, so two
  // lists could be open at once and a click on a third trigger had nothing to
  // say about either of them. Null on a live-mode row, which opens no list.
  property var mixerWindow: null
  // The Configuration tab's view of this device: the card profile and the
  // per-channel levels, instead of the volume half.
  property bool configuration: false

  signal toggleExpanded()

  // This row's trigger key, unique per device and distinct from any stream
  // row's: the holder compares it against the key that is open and against the
  // entry a commit carries, so both "which list is open" and "which row
  // committed" are answerable from one string.
  readonly property string popKey: "profile/" + row.nodeKey
  readonly property bool open: row.mixerWindow !== null
    && row.mixerWindow.isPopOpen(row.popKey)

  // Repeater hands the delegate a copy of its model node, so the copy's
  // fields never change. Resolve the shared live projection in AudioNodes
  // by PipeWire id and listen to `rev` for audio updates.
  readonly property var liveNode: {
    const rev = AudioNodes.rev
    return AudioNodes.live(row.node)
  }
  readonly property var nodeRef: row.liveNode !== null ? row.liveNode : row.node
  readonly property var audio: {
    const rev = AudioNodes.rev
    return Model.nodeAudio(row.nodeRef)
  }
  readonly property real volume: {
    const rev = AudioNodes.rev
    return Model.nodeVolume(row.nodeRef)
  }
  readonly property bool muted: {
    const rev = AudioNodes.rev
    return Model.nodeMuted(row.nodeRef)
  }
  // Nothing audible: the explicit mute or a level at zero. The level glyph
  // reads this; the toggle and the "Muted" readout keep `muted`.
  readonly property bool silent: row.audio !== null
    && CoreAudio.silentFor(row.volume, row.muted)
  // The row's identity: the node's PipeWire id, or the card key a card with no
  // node of its own carries (MixerModel.disabledDeviceNodes). Such a card has
  // no graph id to be keyed by, and "" for every one of them would make them
  // one row so far as the disclosure and the popover are concerned.
  readonly property string nodeKey: row.node !== null && row.node !== undefined
    && row.node.mixerKey !== undefined
    ? String(row.node.mixerKey) : Model.nodeKey(row.node)

  // Two defaults (a sink and a source) and two writes, so the row asks the
  // state owner which side it is on rather than inferring it from the icon.
  // The sink goes through Audio's resolved answer: if a legacy tap is the raw
  // default, the hardware it filters is the device the user hears and the row
  // that should wear "default".
  readonly property bool input: Model.classify(row.node) === "inputDevice"
  readonly property bool isDefault: row.input
    ? Model.nodeKey(CoreAudio.source) === row.nodeKey
    : Model.nodeKey(CoreAudio.sink) === row.nodeKey

  // A node the graph made rather than one backed by hardware: filters,
  // loopbacks and the EQ tap. A virtual output is drawn with the link glyph
  // instead of a speaker, and the hover text says what that means: a list of
  // sinks otherwise leaves the user to answer "is this real hardware" from
  // names alone.
  readonly property bool virtualNode: Model.isVirtualFilterNode(row.node)
  readonly property bool virtualSink: row.virtualNode && !row.input
  readonly property bool virtualInput: row.virtualNode && row.input
  readonly property string virtualLabel: row.virtualInput ? "virtual input" : "virtual output"

  // The cap the slider range matches, read from the same place the bar's
  // volume island reads it: a boosted device offers the same range in the
  // mixer and in the bar, and neither invents its own 200%.
  readonly property real maximum: row.input ? CoreAudio.maxSourceVolume : CoreAudio.maxVolume

  // --- the monitor ---
  //
  // "Hear my voice" on an input device: this device's audio routed to the output
  // so the user can hear the microphone. The route belongs to the controller and
  // the row only says which device is asking, because the route has to OUTLIVE
  // this row - the device list is rebuilt whole whenever any node arrives, so a
  // row-owned flag would be recreated as "off" on every rebuild and would take
  // the user's route with it.
  //
  // Drawn on an input row in the live half only, beside the boost. Not in the
  // configuration half: that mode is the card's profile and the per-channel
  // levels, and a route is not a property of a card.
  readonly property bool monitorable: row.input && !row.configuration
    && row.controller !== null
  readonly property bool monitoring: row.monitorable
    && row.controller.monitorOn(row.nodeKey)

  // The refusal, and the two things that have to travel with it. `monitorNote`
  // is the controller's and is about whichever device last asked, so it is read
  // only when `monitorNoteKey` is THIS row's key - four microphones and one
  // refusal is one line on one row, not the same complaint under four
  // controls. `monitorBlock` is which of the two refusals it is, and without it
  // "this microphone exposes no capture ports" reads exactly like "the shell
  // was busy" - one is the hardware, the other is worth trying again.
  readonly property string monitorNote: row.controller === null
    ? "" : String(row.controller.monitorNote || "")
  readonly property string monitorBlock: row.controller === null
    ? "" : String(row.controller.monitorBlocked || "")
  readonly property bool noteMine: row.monitorNote !== ""
    && String(row.controller.monitorNoteKey || "") === row.nodeKey

  // What the row PAINTS, and it is the same one-line treatment the refused
  // profile write already has under the header: a `Title` at level 5 beside the
  // icon, where the click was, rather than a bubble that only exists while the
  // pointer is resting on a control. A control that cannot act has to say so
  // where the user is already looking, with no gesture of their own required -
  // a screen-reader string and nothing painted is why a tapped toggle that
  // decided it could not do it read as a dead button.
  //
  // The two lead-ins, and the distinction is the whole point: a fact about the
  // graph is not a failure of the click, and printing "monitor not started"
  // over a device that has no capture port would tell the user to do something
  // that cannot help them.
  readonly property string monitorNoteText: {
    if (!row.noteMine) return ""
    if (row.monitorBlock === Model.MONITOR_UNAVAILABLE) {
      return "cannot be monitored: " + row.monitorNote
    }
    return "monitor not started: " + row.monitorNote
  }

  // The whole sentence, for the bubble on the control and for
  // `Accessible.description`, in the profile chip's own split: the short line is
  // what is painted, and this is what says which of the two it is in words.
  readonly property string monitorTip: {
    if (!row.noteMine) return ""
    if (row.monitorBlock === Model.MONITOR_UNAVAILABLE) {
      return "This input cannot be heard on the output: " + row.monitorNote
    }
    return "The monitor did not start: " + row.monitorNote
  }

  // A virtual input is made by the audio graph, not by a microphone: there is
  // nothing to hear from it. The control is disabled up front with this reason
  // on hover, so a click cannot spawn a refusal line under the row.
  readonly property string monitorVirtualTip: row.virtualInput
    ? "Virtual input devices are made by the audio graph and cannot be monitored"
    : ""
  readonly property string monitorHoverTip: row.virtualInput
    ? row.monitorVirtualTip : row.monitorTip

  // A refusal taken down while the pointer is resting on the toggle: the bubble
  // is still describing a click the user has already moved past, and a pointer
  // that has not moved would leave it there indefinitely. The same handoff the
  // profile chip makes when its own state turns ready.
  onNoteMineChanged: {
    if (!row.noteMine && row.mixerWindow !== null) {
      row.mixerWindow.hideTip(monitorToggle)
    }
  }

  // The sink the live route points at, which is the one published when the route
  // was made rather than the one the resolver would pick now - what the toggle
  // describes is what it is doing, not what the graph would choose next.
  readonly property string monitorSink: row.controller === null
    ? "" : String(row.controller.monitorSinkName || "")

  // The tab this row is drawn under, read off the window rather than handed in:
  // the rule the monitor's lifetime follows is "while the control is on screen",
  // and the window is the only thing that knows which tab that is. Null on a
  // row built without a window, which is the live-mode output row the Devices
  // tab passes none to - and an output row offers no monitor either way.
  readonly property string tab: row.mixerWindow === null
    ? "" : String(row.mixerWindow.tab || "")

  function toggleMonitor() {
    if (row.controller === null || row.virtualInput) return
    row.controller.toggleMonitor(row.node)
  }

  // Hand the route back. The row never writes a link itself: the argv, the
  // queue and the three teardown paths are the controller's, and a row with its
  // own would be a second set of rules for a write to the user's audio.
  function releaseMonitor() {
    if (row.controller === null) return
    row.controller.clearMonitor()
  }

  // A tab change retires the route, because the control that offers it is no
  // longer on screen. Nothing else about this row's destruction may: the list is
  // rebuilt behind fresh wrappers whenever a node arrives, and a teardown on that
  // would silence the microphone every few seconds on a busy graph.
  onTabChanged: {
    if (row.monitoring && row.tab !== "devices") row.releaseMonitor()
  }

  // The boost setting this row's side of the graph is governed by. Two keys,
  // one per side, the same two the bar's volume island toggles: boost is shell
  // policy rather than a property of one device, so every device row on this
  // side shows the same state and every one of them writes the same key.
  readonly property string boostOption: row.input
    ? "shell.volume.micAllowAboveHundred" : "shell.volume.allowAboveHundred"

  // The streams the graph routes through this device, in its own order. The
  // projection is the authority rather than a second the backend snapshot: it is the
  // graph's own link list projected once for the whole device set, and it
  // answers "what is routed through here" in the same tick the answer changes.
  readonly property var attached: Model.attachedStreams(
    row.linkHandle === null || row.linkHandle === undefined
      ? [] : row.linkHandle.links, row.nodeKey)

  // The icon URL for one stream in the disclosure. The same two-step lookup
  // the stream rows use, so an app listed under a device wears the same glyph
  // it wears in Apps; a node with no application identity gets the shell's
  // generic music mark rather than the checker an unresolved theme name paints.
  function appIconSource(node) {
    const name = Model.appIconName(node)
    if (name === "") return Icons.url("music", "foreground_1")
    return AppIcons.url(name, "audio-x-generic")
  }

  // The disclosure's two sentences: a definition of the list, and the state of
  // it when the list is empty. "Currently routed through" is what the
  // projection answers and all it answers - the links the graph holds on this
  // device now, not streams the user once associated with it and not every
  // stream that exists somewhere in the graph.
  //
  // The empty half names what empty means FOR THIS DEVICE, which is all the row
  // knows to say: the side, and the fact that nothing is routed through it. A
  // microphone with no stream routed through it is the ordinary state of a
  // machine nothing is recording from, so the sentence is the state and not a
  // warning.
  readonly property string linkedCaption: row.input
    ? "Streams currently routed through this input"
    : "Streams currently routed through this output"
  readonly property string linkedEmpty: row.input
    ? "No stream is routed through this input"
    : "No stream is routed through this output"

  // --- the configuration half ---
  //
  // `deviceProfiles` is the card's own answer: the profile list is CARD data
  // (the backend's card enumeration), and a node reaches its card through the properties on
  // the node rather than through index order. `readable: false` is not an empty
  // picker, it is the absence of one - an index of 0 against a list nobody has
  // read is not the disable profile - so the chip is disabled, and a control
  // that cannot act has to say which of the three states it is in: see
  // `profileBlockedLabel` and `profileBlockedTip`.
  readonly property var profiles: {
    const at = row.controller === null ? 0 : row.controller.configAt
    return row.configuration && row.controller !== null
      ? row.controller.deviceProfiles(row.node) : null
  }
  readonly property bool profilesReadable: row.profiles !== null
    && row.profiles.readable === true
  readonly property var profileList: row.profilesReadable ? row.profiles.profiles : []

  // Which of the three states the picker is in, as one word: it has a list,
  // the device has no card to have a list from, or the list has not been read.
  // The model classifies rather than the row because the two reasons arrive as
  // the same `readable: false` and only the read's own reason string separates
  // them; the words themselves are this row's, beside the rest of its text.
  readonly property string profileState: Model.profileReadState(row.profiles)

  // Where the card currently sits, as an index into its OWN list, or -1 when
  // the active profile is not one the list carries. -1 rather than a guess: a
  // dot on an index the daemon did not name would mark a mode the card is not
  // in.
  readonly property int currentProfile: row._indexOfCurrent()

  function _indexOfCurrent() {
    if (row.profiles === null || row.profilesReadable !== true) return -1
    const cur = String(row.profiles.current === undefined ? "" : row.profiles.current)
    if (cur === "") return -1
    const list = row.profiles.profiles
    for (let i = 0; i < list.length; i++) {
      if (list[i].name === cur) return i
    }
    return -1
  }

  // The one failure line, and it is a refused WRITE and nothing else: the
  // controller's error belongs to the row that asked for it, and `profileError`
  // is one property on the controller rather than one per device, so printing
  // it on every configuration row would repeat the same complaint beside four
  // devices when one of them refused a profile - which reads as four broken
  // devices instead of one refused click.
  //
  // What a device has NO profiles for is not on this line at all, and neither
  // is a read that has not landed. Both are the chip's own state: the virtual
  // sink the equalizer's input presents is the case that made the point - it has
  // no ALSA card behind it, so the read answers `readable: false` with "no card
  // on this device", and that string belongs on the chip rather than under it,
  // where it would stand as a paragraph in the middle of the window for a
  // device that is working exactly as it should. It is also in-progress state
  // rather than a fault - the same
  // read answers "not read yet" while a refresh is in flight - so a line that
  // carried it would flash rather than persist, which is what a line in this
  // window must never do. The chip says both, on the chip, where it is the
  // control's own business.
  readonly property string profileNote: {
    const err = row.controller === null ? "" : String(row.controller.profileError || "")
    if (err !== "" && row._attempted >= 0) return "profile not changed: " + err
    return ""
  }

  // What the chip says when it has no list to open: the reason, in the two or
  // three words that fit beside the caret, and the whole sentence for the hover
  // and for a screen reader.
  //
  // "no card" and "not read yet" are deliberately different words. They were
  // both drawn as one dimmed chip with no words at all, which left a device
  // with no ALSA card behind it looking exactly like a card list that had not
  // been read - the first is what a graph full of filters is made of and the
  // second is a fault, and a user cannot tell which one they are looking at
  // from a control that says nothing.
  readonly property string profileBlockedLabel: row._blockedLabel()
  readonly property string profileBlockedTip: row._blockedTip()

  // Both are empty for a working chip rather than a fallback sentence: a reason
  // belongs to a control that has one, and a property that reported a "reason"
  // nobody asked about would be read by the next caller as one.
  function _blockedLabel() {
    if (row.profileState === "ready") return ""
    if (row.profiles === null || row.profiles === undefined) return "not read yet"
    if (row.profileState === "no-card") {
      return row.virtualNode ? row.virtualLabel : "no card"
    }
    return String(row.profiles.error) === Model.PROFILE_UNREAD
      ? "not read yet" : "read failed"
  }

  function _blockedTip() {
    if (row.profileState === "ready") return ""
    if (row.profiles === null || row.profiles === undefined) {
      return "Nothing has read this device's card, so there are no profiles to pick"
    }
    if (row.profileState === "no-card") {
      // A virtual node is a node the graph made: no ALSA card sits behind it,
      // so the daemon publishes no profiles for it. That is a fact about the
      // graph rather than a fault, and an equalizer tap or a loopback in the
      // graph is the ordinary case rather than the exceptional one.
      if (row.virtualNode) {
        return "A virtual node in the audio graph with no card of its own,"
          + " so it has no profiles to pick"
      }
      return "No card on this device, so there are no profiles to pick"
    }
    if (String(row.profiles.error) === Model.PROFILE_UNREAD) {
      return "The card profile list has not been read yet"
    }
    return "Reading the card profile list failed: " + String(row.profiles.error)
  }

  // A read that lands while the pointer rests on a chip turns that chip from a
  // reason into a selector, and the bubble it is still serving is now about
  // nothing. The hover itself has not changed, so nothing else would take it
  // down.
  onProfileStateChanged: {
    if (row.profileState === "ready" && row.mixerWindow !== null) {
      row.mixerWindow.hideTip(profileChip)
    }
  }

  // The profile index this row last asked for, or -1 for never. The only thing
  // that decides whether the controller's write error belongs on this row.
  property int _attempted: -1

  // The profile list in the popover's own entry shape, built once per list
  // change rather than once per gesture: the chip's label, the keyboard's step,
  // the accessible actions and the open list all read this one array, so a
  // handler that rebuilt it per keypress would allocate on every step.
  property var entries: []

  // The channel map. `known: false` means the API has not settled which channels
  // this node has, and a channel row drawn from an unsettled map is wrong
  // rather than approximate - so it draws nothing at all.
  readonly property var channels: {
    const rev = AudioNodes.rev
    return row.configuration && row.controller !== null
      ? row.controller.channelInfo(row.nodeRef) : null
  }
  readonly property bool channelRows: row.channels !== null
    && row.channels.known === true && row.channels.channelCount > 0

  function applyProfile(index) {
    if (row.controller === null) return
    row._attempted = index
    // The list is not closed here: the holder closed it before raising the
    // commit, and a close this row performed would be a second copy of state
    // that could disagree with the one list that is actually open.
    row.controller.setDeviceProfile(row.node, index)
  }

  function _buildEntries() {
    const list = row.profileList
    const out = []
    for (let i = 0; i < list.length; i++) {
      out.push({
        key: row.popKey + "/" + String(list[i].name),
        text: row.profileText(list[i]),
        enabled: list[i].available === true,
        active: i === row.currentProfile,
        index: list[i].index,
        value: list[i]
      })
    }
    return out
  }

  function _rebuild() {
    row.entries = row._buildEntries()
    // The window draws the open list out of its own copy of these, so a rebuild
    // has to hand the new ones over while the list is up: a commit that lands
    // with the list still open - which is what Enter does - would otherwise
    // leave the entry that is now the active profile printing the old one's mark.
    if (row.mixerWindow === null) return
    row.mixerWindow.refreshPop(row.popKey, row.entries)
  }

  onProfileListChanged: row._rebuild()
  onCurrentProfileChanged: row._rebuild()

  // The selector, four verbs and no writes: each hands the window's holder this
  // row's entries and its chip, and the holder decides what opens, what is
  // highlighted and what commits. That is what makes "one list at a time" a
  // property of the window rather than a promise each row makes about itself.
  function togglePicker() {
    if (!row.profilesReadable || row.mixerWindow === null) return
    row.mixerWindow.togglePop(row.popKey, row.entries, profileChip)
  }

  function openPicker() {
    if (!row.profilesReadable || row.mixerWindow === null) return
    row.mixerWindow.openPop(row.popKey, row.entries, profileChip)
  }

  function stepPicker(delta) {
    if (!row.profilesReadable || row.mixerWindow === null) return
    row.mixerWindow.stepOpen(delta)
  }

  // A screen reader's increase and decrease: the same open-then-step the arrow
  // keys do, and the only way the selection moves with no pointer on an entry.
  // The chip claims no wheel, so this is the whole of "change this value" for
  // anyone not driving a mouse over the list.
  function nudgePicker(delta) {
    if (!row.profilesReadable || row.mixerWindow === null) return
    if (!row.open) row.openPicker()
    row.stepPicker(delta)
  }

  // The one commit, wherever it came from: a click in the list, Enter, Space,
  // or the wheel settling. The key check is this row's own trigger, so a commit
  // raised for another row's list is not acted on here.
  Connections {
    target: row.mixerWindow

    // The key is checked, not the entry: it names the trigger the holder raised
    // this for, and a commit raised for another row's list is not acted on here.
    function onPopCommit(key, entry) {
      if (key !== row.popKey) return
      if (entry === null || entry === undefined) return
      row.applyProfile(entry.index)
    }
  }

  function setChannelVolume(channel, v) {
    Model.applyChannelVolume(row.controller, row.nodeRef, channel, v)
  }

  // What one profile entry prints. The description first, because that is what
  // the daemon calls the mode, then the availability, then the sink/source
  // counts the parser published - which is the whole reason the list is read
  // rather than guessed. The counts are left off the disable profile: 0 sinks
  // and 0 sources is what "disabled" means, and the description already says
  // it.
  function profileText(entry) {
    if (entry === null || entry === undefined) return ""
    let out = String(entry.description !== "" ? entry.description : entry.name)
    if (entry.available !== true) out += " (unavailable)"
    if (Number(entry.sinks) > 0 || Number(entry.sources) > 0) {
      out += " - " + entry.sinks + " sink" + (entry.sinks === 1 ? "" : "s")
        + ", " + entry.sources + " source" + (entry.sources === 1 ? "" : "s")
    }
    return out
  }

  // The peak handle, taken by the row and given back by it. The shell's
  // monitor owner is refcounted per node, so a hold per meter row is what
  // makes "one monitor per node, any number of meters" true here.
  //
  // The hold waits on the node's channel map, and is re-taken when it lands:
  // Quickshell's peak monitor matches its capture stream's channels against the
  // node's and refuses - through a backend error, once per process callback -
  // when they do not line up, and a node whose channels are still
  // `PwAudioChannel.Unknown` is exactly that case. Until they arrive the meter
  // draws the dead track it draws for a null handle.
  property var peak: null
  // The node the hold was taken on. Recorded beside the handle rather than read
  // back off it, because a delegate that is handed a DIFFERENT node has to give
  // the old hold back before it can take one, and a handle carries no
  // recollection of what it was taken on.
  property var _peakNode: null

  // The configuration card's inset: the content sits this far inside the card
  // on every side, and the row is that much taller than its content.
  readonly property int cardPadH: Ui.m
  readonly property int cardPadV: Ui.s + 2

  // The disclosure's clip stays visible while it is shut on a configuration
  // card, so the column keeps its spacing above it instead of dropping that
  // spacing the frame the closing height reaches zero. The card's bottom inset
  // gives the same spacing back in proportion to how far the clip has closed,
  // which leaves a shut card the height it had and takes the spacing away
  // gradually over the close instead of in one frame at its end.
  readonly property real disclosureClosed: expansionBody.implicitHeight > 0
    ? Math.max(0, Math.min(1, 1 - expansion.height / expansionBody.implicitHeight)) : 1
  readonly property real cardPadBottom: row.configuration
    ? row.cardPadV - col.spacing * row.disclosureClosed : 0

  implicitHeight: col.implicitHeight + (row.configuration ? row.cardPadV + row.cardPadBottom : 0)
  height: implicitHeight

  // The card behind one configuration device: header, profile picker and the
  // per-channel levels read as one group instead of loose rows on the page.
  // A muted device is drawn a step dimmer, so the state is visible on the
  // whole card and not only in the readouts.
  Rectangle {
    anchors.fill: parent
    visible: row.configuration
    radius: RoundingPolicy.radius
    color: Ui.tint("background_2", row.muted ? 0.22 : 0.45)
    border.width: 1
    border.color: Ui.tint("background_3", row.muted ? 0.45 : 0.7)
  }

  function setVolume(v) {
    if (row.controller !== null && row.controller.setNodeVolume(row.nodeRef, v, row.maximum)) return
    Model.applyVolume(row.audio, v, row.maximum)
  }

  function toggleMute() {
    if (row.audio === null) return
    if (row.controller !== null) {
      // With a controller the backend is the one writer: a refused write must
      // leave the row showing the device's actual state, not a local flip.
      row.controller.setNodeMuted(row.nodeRef, !row.audio.muted)
      return
    }
    row.audio.muted = !row.audio.muted
  }

  function setDefault() {
    if (row.node === null || row.node === undefined) return
    // Through the controller when it has a live backend reference for this
    // device, so the equalizer follows a mixer default exactly as it follows
    // the bar island's. The shared-service write is the fallback for a row
    // with no controller behind it.
    if (row.controller !== null && row.controller.setDefaultDevice(row.node, !row.input)) return
    if (row.input) PipeWireState.setDefaultSource(row.node)
    else CoreAudio.setDefaultSink(row.node)
  }

  Component.onCompleted: {
    // A row can be rebuilt for a device whose disclosure was already open.
    // The one-way latch must start built in that case, or the first collapse
    // would tear the body out from under its own animation.
    if (row.expanded) row._streamsBuilt = true
    row._rebuild()
    row._syncPeak()
  }

  // Three things go, and they are not the same kind of thing. The peak hold is
  // this row's own subscription and must not outlive it. The bubble this row
  // served is anchored to a chip inside it, so it goes before the chip rather
  // than after. The monitor route is NOT the row's: it belongs to the
  // controller and is dropped only when this row stops being the control that
  // offers it, which is a tab move - read off the WINDOW rather than off
  // `row.tab`, because a tab change that empties this row's model can destroy
  // the row before its own binding to the window's tab has caught up, and the
  // read that cannot be missed is the one that does not go through this row at
  // all.
  Component.onDestruction: {
    row._releasePeak()
    // Both bubbles this row serves, and the bubble goes before the control it
    // is anchored to: the monitor's anchor is the toggle above, which is a
    // child of this row's header.
    if (row.mixerWindow !== null) row.mixerWindow.hideTip(profileChip)
    if (row.mixerWindow !== null) row.mixerWindow.hideTip(monitorToggle)
    if (row.mixerWindow !== null && String(row.mixerWindow.tab) === "devices") return
    if (row.monitoring) row.releaseMonitor()
  }

  // Two ways the hold can become stale, and both are answered by the same pair:
  // the node itself changing under a delegate that is reused, and the node's
  // own channel map arriving after the first attempt.
  onNodeChanged: row._syncPeak()
  // A delegate that is rebuilt in the other mode has the same question to ask:
  // configuration rows take no hold at all, so a row retargeted at that mode
  // gives back the one it had.
  onConfigurationChanged: row._syncPeak()

  Connections {
    target: row.audio
    function onChannelsChanged() { row._syncPeak() }
  }

  // The hold, moved onto whatever node this row is showing now. `Repeater` does
  // not key its delegates, so a set that keeps its length but changes its
  // members re-points an existing row at a different node: a hold latched at
  // construction would then meter the node that left and refuse to take one for
  // the node that arrived, because the old handle is not null. Giving the old
  // hold back first is also what stops a rebound row from pinning a monitor on
  // a device it no longer draws.
  //
  // The channel map is read off `row.node` rather than off the `audio` binding,
  // because this runs from `onNodeChanged` and a change handler can land before
  // the dependent binding has re-evaluated. Reading the property chain here
  // makes the answer a function of the node alone and not of handler order.
  function _syncPeak() {
    // A configuration row never draws the level stack, the mute toggle or the
    // readout - all three are `!row.configuration` - so there is no meter for a
    // hold to feed and it must not take one. A hold is not free: it is a capture
    // stream on the daemon, taken and given back for every visible row on the
    // tab. A row that draws no meter pays none of that.
    if (row.configuration === true) {
      row._releasePeak()
      return
    }
    if (row._peakNode !== row.node) row._releasePeak()
    if (row.peak !== null) return
    const node = row.node
    const audio = Model.nodeAudio(node)
    if (audio === null || !Model.channelsKnown(audio.channels)) return
    const handle = PipeWireState.acquirePeaks("audioSettings/device", node)
    if (handle === null) return
    row.peak = handle
    row._peakNode = node
  }

  function _releasePeak() {
    row._peakNode = null
    if (row.peak === null) return
    PipeWireState.releasePeaks(row.peak)
    row.peak = null
  }

  // Fixed slot widths, published so the layout can read them. Nothing here is a
  // sum against the row's own width, which is what made the bar run past the
  // window edge; the row is a partition of its width, written once below.
  readonly property int caretW: 16
  readonly property int boostW: 26
  readonly property int monitorW: 26
  readonly property int iconW: 18
  readonly property int levelW: 16
  readonly property int pctW: 44
  readonly property int defaultW: 84
  // What the level column is given: the usable row width less a fixed
  // allowance. Preferred and minimum are the SAME number, so the layout has no
  // slack to hand this column and none to take away from it - `RowLayout`
  // divides slack in proportion to (preferred - minimum), and a slot allowed to
  // differ between the two is a slot whose width depends on what the rest of the
  // row asks for, which is what moved a fader and the meter under it whenever a
  // device name changed length.
  //
  // The allowance is every fixed slot, the gaps between them (eight children in
  // this mode, seven gaps, and a ninth beside the boost on an input row, which
  // is where the monitor sits) and a reserve for the name. No chip allowance:
  // the profile chip belongs to the other mode, which draws no fader and no meter.
  //
  // The name keeps `Layout.fillWidth` here, and it measures the same on every
  // device row all the same. The fader beside it is `VolumeSlider.implicitWidth`
  // - the same hardcoded length the stream row reads - so a wider window buys a
  // longer device name rather than a longer bar.
  readonly property int textReserve: 240

  // The profile chip's slot. The configuration rows have no fader to spend a
  // wide window on, so the chip takes a share of the row rather than staying a
  // fixed 200px control at the far edge with the empty middle growing beside
  // it. The row's own width is what changes while the window is resized, which
  // is why the share is measured from it; a window's height does not make a
  // dropdown wider. `Model.CHIP_W` is the floor, so a narrow window keeps the
  // shared slot the Apps tab's picker uses, and the cap stops an ultrawide one
  // from handing the picker most of the row. The derivation lives in
  // `Model.profileChipWidth`, because the empty state's ghost configuration
  // rows draw this same slot.
  //
  // Preferred and minimum carry one number, in the same two steps the stream
  // row uses: a chip that could shrink would let a label decide its width, and
  // a chip that could grow as a filler would take the row. The label elides
  // inside the slot; the list the chip opens grows to the label's own width, so
  // a profile name too long for the chip is printed in full there.
  //
  // No `Layout.fillWidth` here either: a filler claims slack in proportion to
  // (preferred - minimum), and these two are equal. Nothing here decides the
  // level column's width either - this chip is in the configuration mode, which
  // draws no fader and no meter at all.
  readonly property int profileShare: Model.profileChipWidth(row.width)
  readonly property int profileChrome: 2 * Ui.s + 12 + 2

  // The bar volume island's 200% boost toggle, lifted rather than reinvented.
  // The frame turns red while boosting and the volume-max glyph is always red,
  // which is the whole of its message: it is one bit of shell policy with a
  // visible consequence, and it lives next to the slider that bit widens.
  component BoostToggle: Rectangle {
    id: toggle

    required property string optionKey
    readonly property bool boosting: Settings.value(toggle.optionKey) === true
    readonly property bool hov: toggleHover.hovered
    readonly property bool press: toggleTap.pressed

    width: row.boostW
    height: 22
    radius: RoundingPolicy.radius
    color: toggle.boosting
      ? (toggle.press ? Ui.tint("red", 0.3)
        : toggle.hov ? Ui.tint("red", 0.18) : Ui.tint("red", 0.08))
      : (toggle.press ? Ui.tint("foreground_1", 0.2)
        : toggle.hov ? Ui.tint("foreground_1", 0.12) : Ui.tint("foreground_1", 0.05))
    border.width: 1
    border.color: toggle.boosting
      ? (toggle.hov ? Ui.solid("red") : Ui.tint("red", 0.55))
      : (toggle.hov ? Ui.tint("foreground_1", 0.5) : Ui.tint("foreground_1", 0.25))

    Behavior on color { ColorAnim {} }
    Behavior on border.color { ColorAnim {} }

    Icon {
      anchors.centerIn: parent
      name: "volume-max"
      colorKey: "red"
      size: 14
    }

    HoverHandler {
      id: toggleHover

      cursorShape: Qt.ArrowCursor
    }

    TapHandler {
      id: toggleTap

      onTapped: Settings.toggleOption(toggle.optionKey)
    }

    Accessible.role: Accessible.CheckBox
    Accessible.name: "Allow above 100%"
    Accessible.checked: toggle.boosting
  }

  // The monitor, on an input row, beside the boost. Same frame and same pressed
  // and hover ramp as the boost beside it - two controls side by side that do
  // not agree about how they look are two controls the eye has to learn - with
  // the accent instead of red, because this one is a route rather than a policy
  // bit about how far the slider may travel.
  //
  // The glyph is `link`, the shell's own glyph for a link leg (it is what
  // MixerModel.iconForMediaClass hands a `Sink/Input/Audio` or
  // `Source/Output/Audio` node), because the action IS a graph link and not a
  // level. A speaker glyph here would sit next to this row's own speaker glyph
  // and read as a second control over the same question.
  component MonitorToggle: Rectangle {
    id: monitor

    // Read from the controller, never latched here: the route outlives this row,
    // so a row's own copy of it is a second answer that a rebuilt row gets wrong.
    readonly property bool active: row.monitoring
    readonly property bool usable: row.controller !== null
      && row.controller.portsReady === true && !row.virtualInput
    readonly property bool hov: monitorHover.hovered
    readonly property bool press: monitorTap.pressed

    width: row.monitorW
    height: 22
    radius: RoundingPolicy.radius
    // Dimmed rather than absent while the ports are not read, and at FULL
    // strength while the device merely cannot be monitored: dimming on the
    // refusal would take away the only thing that can say why, and this control
    // is not removed when it cannot act, it explains itself. "Ports not read" is
    // in-progress state; "this device has no capture ports" is a verdict.
    opacity: monitor.usable ? 1 : Ui.disabledOpacity
    color: monitor.active
      ? (monitor.press ? Ui.tint("accent", 0.3)
        : monitor.hov ? Ui.tint("accent", 0.18) : Ui.tint("accent", 0.08))
      : (monitor.press ? Ui.tint("foreground_1", 0.2)
        : monitor.hov ? Ui.tint("foreground_1", 0.12) : Ui.tint("foreground_1", 0.05))
    border.width: 1
    border.color: monitor.active
      ? (monitor.hov ? Ui.solid("accent") : Ui.tint("accent", 0.55))
      : (monitor.hov ? Ui.tint("foreground_1", 0.5) : Ui.tint("foreground_1", 0.25))

    Behavior on color { ColorAnim {} }
    Behavior on border.color { ColorAnim {} }

    Icon {
      anchors.centerIn: parent
      name: "link"
      colorKey: monitor.active ? "accent" : "foreground_1"
      size: 14
    }

    HoverHandler {
      id: monitorHover

      // Enabled for the whole monitorable row rather than only while the ports
      // are read, because the ports being unread is one of the refusals this
      // control has to explain. `cursorShape` is the part that is conditional:
      // the pointer says "this does nothing" whenever the toggle is inert, and
      // the frame still brightens under the pointer because the reason is why
      // the user is there.
      enabled: row.monitorable
      cursorShape: Qt.ArrowCursor

      onHoveredChanged: {
        if (row.mixerWindow === null) return
        if (hovered) row.mixerWindow.showTip(monitor, row.monitorHoverTip)
        else row.mixerWindow.hideTip(monitor)
      }
    }

    TapHandler {
      id: monitorTap

      enabled: monitor.usable
      onTapped: row.toggleMonitor()
    }

    Accessible.role: Accessible.CheckBox
    Accessible.name: "Hear this input on the output"
    Accessible.checked: monitor.active
    // The whole sentence, the same one the row paints above and the bubble
    // serves on hover - kept, and not as a substitute for either. A screen
    // reader is told the reason for a control that cannot act whichever way it
    // asks; the painted line is what reaches everyone else, and this string is
    // what reaches the readers of both.
    Accessible.description: row.virtualInput ? row.monitorVirtualTip
      : (row.noteMine ? row.monitorTip
        : (row.monitoring ? "routes to " + row.monitorSink : ""))
  }

  Column {
    id: col

    x: row.configuration ? row.cardPadH : 0
    y: row.configuration ? row.cardPadV : 0
    width: parent.width - (row.configuration ? 2 * row.cardPadH : 0)
    spacing: row.configuration ? Ui.s : Ui.s / 2

    // One layout for both modes, with the label column the only child that
    // fills. The half that does not apply to the current mode is not hidden but
    // absent, so a configuration row cannot draw a volume control the mode does
    // not answer for.
    RowLayout {
      id: header

      width: parent.width
      spacing: Ui.s

      // The disclosure, leading the row the way it leads a tree: a device
      // with nothing linked to it still shows the control, greyed by the
      // caret's own color rather than by hiding it, so the row's shape does
      // not change when a stream starts and stops.
      Item {
        id: caret

        Layout.preferredWidth: row.caretW
        Layout.preferredHeight: 16
        Layout.alignment: Qt.AlignVCenter

        Chevron {
          anchors.centerIn: parent
          direction: row.expanded ? "up" : "down"
          color: row.attached.length === 0
            ? Ui.tint("foreground_1", 0.25) : Ui.tint("foreground_1", 0.6)
        }

        MouseArea {
          anchors.fill: parent
          cursorShape: Qt.ArrowCursor
          onClicked: row.toggleExpanded()
        }

        Accessible.role: Accessible.Button
        Accessible.name: row.expanded
          ? "Hide streams routed through this device"
          : "Show streams routed through this device"
      }

      BoostToggle {
        Layout.alignment: Qt.AlignVCenter
        optionKey: row.boostOption
        visible: !row.configuration
      }

      // Beside the boost, and only where the row can offer it: the slot is
      // collapsed on an output row and in the configuration half rather than
      // drawn dead, which is the mode switch's own discipline - a RowLayout
      // here ignores an invisible child, verified on this Qt.
      MonitorToggle {
        id: monitorToggle

        Layout.alignment: Qt.AlignVCenter
        visible: row.monitorable
      }

      Item {
        id: typeIcon

        Layout.preferredWidth: row.iconW
        Layout.preferredHeight: row.iconW
        Layout.alignment: Qt.AlignVCenter

        Icon {
          anchors.centerIn: parent
          // A virtual node is a route in the graph, not a speaker or a
          // microphone; the link glyph is the same one the Graph and the
          // monitor control use. It replaces the type glyph rather than
          // riding on top of it, so the icon answers one question: what kind
          // of node is this?
          name: row.virtualNode ? "link"
            : (row.input ? (row.muted ? "mic-off" : "mic-on") : "speaker")
          // Normal ink, not the accent: the old badge used the accent to call
          // itself out, and a whole link glyph in that color would read as a
          // live action rather than a node type. A muted virtual output keeps
          // the normal ink too; its mute is already on the level glyph and the
          // readout beside it.
          colorKey: row.virtualNode ? "foreground_1"
            : (row.input || !row.muted ? "foreground_1" : "red")
          // Muted output: only the X goes red, the speaker keeps the
          // foreground - the X paths carry class="indicator".
          accentKey: row.virtualNode ? "" : (!row.input && row.muted ? "red" : "")
          size: row.iconW
          // In the configuration half a virtual node has no card and no
          // profiles; dim the link glyph there and let hover say why.
          opacity: row.configuration && row.virtualNode ? Ui.disabledOpacity : 1

          // Not clickable, and that is the consolidation: this glyph answers
          // "which kind of device is this", and the level glyph below answers
          // "how loud, and is it muted". A row whose two glyphs both toggle the
          // mute has two answers to one question.
        }

        // The explanation lives on the icon itself, so the glyph is not a
        // symbol the user has to decode from the rest of the row. The window
        // owns the one bubble; this only names the node and the sentence.
        HoverHandler {
          id: virtualHover

          enabled: row.virtualNode
          cursorShape: Qt.ArrowCursor

          onHoveredChanged: {
            if (row.mixerWindow === null) return
            if (!hovered) {
              row.mixerWindow.hideTip(typeIcon)
            } else if (row.configuration) {
              row.mixerWindow.showTip(typeIcon, row.profileBlockedTip)
            } else {
              row.mixerWindow.showTip(typeIcon,
                row.virtualInput ? "Virtual input route" : "Virtual output route")
            }
          }
        }
      }

      Column {
        id: nameCol

        Layout.fillWidth: true
        Layout.minimumWidth: 60
        spacing: 1

        Title {
          level: 3
          width: parent.width
          text: Model.label(row.node)
          elide: Text.ElideRight
          color: row.muted ? Ui.tint("foreground_1", 0.5) : Ui.solid("foreground_0")
        }

        Title {
          level: 4
          width: parent.width
          visible: row.isDefault && !row.configuration
          text: "default"
          elide: Text.ElideRight
        }
      }

      // A muted device says so in words beside its name: the dimmed card and
      // the greyed sliders alone leave the reason to be guessed.
      Chip {
        Layout.alignment: Qt.AlignVCenter
        visible: row.configuration && row.muted && row.audio !== null
        text: "Muted"
        iconName: row.input ? "mic-off" : "volume-off"
        iconColorKey: "red"
        colorKey: "red"
        fontSize: Ui.fontS
      }

      // The live half: the level with its meter stacked under the fader as one
      // control, the shell's level affordances, and the verb.
      Item {

        // The same number twice, on purpose: a layout slot that may differ
        // between its minimum and its preferred is a slot the layout may resize.
        Layout.preferredWidth: track.implicitWidth
        Layout.minimumWidth: track.implicitWidth
        Layout.preferredHeight: levelCol.implicitHeight
        Layout.alignment: Qt.AlignVCenter
        visible: !row.configuration

        Column {
          id: levelCol

          width: parent.width
          // The island's own gap between a row and its slider.
          spacing: Ui.s / 2

          VolumeSlider {
            id: track

            width: parent.width
            maximum: row.maximum
            value: row.volume
            muted: row.muted
            wheelStep: CoreAudio.step
            interactive: row.audio !== null
            onMoved: function(v) { row.setVolume(v) }
          }

          // The meter is the TRACK's width, read off the track rather than off
          // the column: "exactly as wide as the fader above it" is then one
          // statement in one place.
          LiveMeter {
            width: track.width
            height: 4
            // The row's own peak hold, handed in rather than acquired here: one
            // subscription per node whatever draws it, and a stacked meter costs
            // no second one.
            peakHandle: row.peak
            // Peak taps are pre-volume, so the meter is scaled by the row's own
            // volume: a 20% device must never paint full scale.
            gain: row.volume
            muted: row.muted
          }
        }
      }

      // The mute affordance, and the island's: the glyph carries the level, the
      // tiered paths carry the color of it, and the click is the toggle. One
      // control rather than a glyph plus a switch side by side, because a row
      // with two mute buttons has no mute button.
      Item {

        Layout.preferredWidth: row.levelW
        Layout.preferredHeight: row.levelW
        Layout.alignment: Qt.AlignVCenter
        visible: !row.configuration

        Icon {
          anchors.centerIn: parent
          name: row.audio === null ? "volume-off"
            : CoreAudio.volumeIconFor(row.volume, row.muted)
          colorKey: row.silent ? "red" : "foreground_1"
          accentKey: row.silent ? "red" : ""
          dimTiers: row.audio === null ? 0
            : CoreAudio.volumeDimTiersFor(row.volume, row.muted)
          size: row.levelW
        }

        MouseArea {
          anchors.fill: parent
          enabled: row.audio !== null
          cursorShape: Qt.ArrowCursor
          onClicked: row.toggleMute()
        }

        Accessible.role: Accessible.CheckBox
        Accessible.name: "Mute"
        Accessible.checked: row.muted
      }

      // The readout: `Muted` and no percentage, because a percentage beside a
      // mute would be rating a level that is not being heard. The bands are the
      // island's: yellow from 101% up, red only past 150%, which is three
      // quarters of what even a boosted device track shows as headroom. The
      // bands read the same rounded percentage the text prints, so the color
      // and the digits cannot disagree.
      Title {
        Layout.preferredWidth: row.pctW
        Layout.alignment: Qt.AlignVCenter
        visible: !row.configuration
        horizontalAlignment: Text.AlignRight
        text: row.muted ? "Muted" : Model.volumeText(row.volume, false)
        color: {
          if (row.muted) return Ui.tint("foreground_1", 0.6)
          const band = LevelBand.band(row.volume, 101, 151)
          if (band === "red") return Ui.solid("red")
          if (band === "yellow") return Ui.solid("yellow")
          return Ui.tint("foreground_1", 0.6)
        }
        font.bold: true
      }

      // The set-default verb, as a DropdownButton rather than a bare icon:
      // it is a one-shot action on a row, and the shell's own control for a
      // row action of that kind is this one.
      DropdownButton {
        Layout.preferredWidth: row.defaultW
        Layout.alignment: Qt.AlignVCenter
        visible: !row.configuration
        text: row.isDefault ? "DEFAULT" : "SET DEFAULT"
        accent: Ui.solid("accent")
        enabled: !row.isDefault && row.node !== null
        onClicked: row.setDefault()
      }

      // The profile picker, the configuration mode's one verb. A selector with
      // a value rather than an action, so a chip rather than a DropdownButton,
      // hand-built for the reason StreamRow's picker is: a profile description
      // is arbitrary length and a pill that centres its label would run the
      // text under its own caret.
      //
      // The width is the label's own plus the chrome, capped at the shared slot.
      // The list it opens is an overlay in the window sized to its widest entry,
      // so this chip reserves neither a slot for the list nor a fixed column for
      // the description.
      Rectangle {
        id: profileChip

        Layout.minimumWidth: row.profileShare
        Layout.preferredWidth: Math.min(profileLabel.implicitWidth + row.profileChrome,
          row.profileShare)
        Layout.preferredHeight: 24
        Layout.alignment: Qt.AlignVCenter
        visible: row.configuration && !row.virtualNode
        radius: RoundingPolicy.radius
        clip: true
        opacity: row.profilesReadable ? 1 : Ui.disabledOpacity
        color: profileMouse.containsMouse && row.profilesReadable
          ? Ui.tint("foreground_1", 0.10) : Ui.tint("foreground_1", 0.05)
        border.width: 1
        border.color: row.profilesReadable
          ? Ui.tint(row.open ? "accent" : "background_3", 0.45)
          : Ui.tint("background_3", 0.7)

        Behavior on color { ColorAnim {} }
        Behavior on border.color { ColorAnim {} }

        // The chip's slot is one width for every row, so a profile longer than
        // it scrolls rather than ending in an ellipsis: the same marquee the
        // bar's Now Playing island and the clipboard rows use. The elide the
        // label falls back to is the component's, for motion-off.
        ScrollLabel {
          id: profileLabel

          anchors.left: parent.left
          anchors.leftMargin: Ui.s
          anchors.right: profileCaret.left
          anchors.rightMargin: Ui.s / 2
          anchors.verticalCenter: parent.verticalCenter
          level: 5
          // A chip: optically centred against its caret/icon neighbours,
          // as this label was under ScrollLabel's former default.
          opticalCenter: true
          text: row.profileChipText
          // The marquee runs under the pointer only: a chip at rest is a
          // label, and a name scrolling where nothing is pointing at it is
          // motion on every row at once.
          scrolling: profileMouse.containsMouse
          color: row.open ? Ui.solid("accent") : Ui.solid("foreground_1")
        }

        Item {
          id: profileCaret

          anchors.right: parent.right
          anchors.rightMargin: Ui.s / 2
          anchors.verticalCenter: parent.verticalCenter
          width: 12
          height: 12
          visible: row.profilesReadable

          Chevron {
            anchors.centerIn: parent
            // The caret names the direction the list will open, which is the
            // browser's own tell: down when there is room below it, up when the
            // list has to flip.
            direction: row.open ? "up" : "down"
            color: row.open ? Ui.solid("accent") : Ui.tint("foreground_1", 0.5)
          }
        }

        MouseArea {
          id: profileMouse

          anchors.fill: parent
          enabled: row.profilesReadable
          hoverEnabled: row.profilesReadable
          cursorShape: Qt.ArrowCursor
          onClicked: row.togglePicker()
        }

        // The reason, on the control that carries it. A HoverHandler rather than
        // `profileMouse`: that area is disabled in both blocked states, and a
        // disabled mouse target is out of the hit-test chain entirely - it
        // reports no `containsMouse`, so a bubble hung off it would appear for
        // exactly the controls that cannot show one. A passive pointer handler
        // sees the same pointer whether or not a MouseArea below it is enabled.
        //
        // Gated on the blocked states rather than drawn for the whole chip: a
        // control that CAN act does not owe an explanation, and the sentence
        // under a working chip is one more line of chrome over the fader row.
        HoverHandler {
          enabled: row.profileState !== "ready" && row.mixerWindow !== null

          onHoveredChanged: {
            if (hovered) row.mixerWindow.showTip(profileChip, row.profileBlockedTip)
            else row.mixerWindow.hideTip(profileChip)
          }
        }

        // Keyboard on the closed chip: Up/Down open the list and step the
        // highlight, Enter and Space open it. Escape is deliberately NOT
        // accepted here, so it falls through to the window's own handler and
        // still closes the mixer.
        //
        // There is NO WheelHandler on the chip. A wheel over it is not a claim
        // on the gesture, it is a scroll of the body the chip is a child, and
        // an item that catches a wheel to walk its candidates is a control that
        // writes a the backend profile change per notch of a fling.
        activeFocusOnTab: row.profilesReadable
        Keys.onPressed: function(event) {
          if (!row.profilesReadable) return
          PickerChipKeys.handle(event, Qt,
            function() { row.openPicker() },
            function(delta) { row.stepPicker(delta) })
        }

        Accessible.role: Accessible.ComboBox
        Accessible.name: "Device profile"
        // The refused write on a working chip, the reason on a dead one: the
        // description is read either way, so this is the one place a screen
        // reader learns why the control does nothing.
        Accessible.description: row.profilesReadable
          ? row.profileNote : row.profileBlockedTip
        // The same open-then-step the arrow keys run, so the control is
        // complete for a screen reader as well as for a keyboard.
        Accessible.onIncreaseAction: row.nudgePicker(1)
        Accessible.onDecreaseAction: row.nudgePicker(-1)
      }
    }

    // The profile list is NOT here. It is an overlay in the window's own tree,
    // anchored to the chip above and clipped to the window, so this row
    // reserves no slot for it: an in-flow list made the whole column taller
    // while it was open and gave a list of twelve modes nowhere to go on a
    // window with three devices in it.

    // The refused write, and only that. It is on the row rather than in
    // the header because it is this device's answer: a the backend the daemon turned
    // down belongs beside the chip that asked for it, and a click that appears
    // to have done nothing needs saying so where the click was.
    Title {
      level: 5
      width: col.width
      x: row.caretW + row.boostW + row.iconW + 3 * Ui.s
      visible: row.configuration && row.profileNote !== ""
      text: row.profileNote
    }

    // The monitor's refusal, in the same place and the same treatment: a `Title`
    // at level 5 on the row, indented past the controls that were clicked, and
    // it stays until the next toggle decides otherwise. Not a bubble and not a
    // tooltip, because the tap that produced it is over by the time anyone could
    // read one - the pointer has to find a 26px control again to see what
    // happened, and a refusal nobody has to look for is the only version of
    // this that a tapped control can deliver.
    //
    // The x is the profile line's plus the monitor slot, because this only ever
    // draws on a monitorable row - an input row in the live half, where that
    // slot is in the layout and the four gaps are the real ones.
    Title {
      level: 5
      width: col.width
      x: row.caretW + row.boostW + row.monitorW + row.iconW + 4 * Ui.s
      visible: row.monitorNoteText !== ""
      text: row.monitorNoteText
    }

    // --- the configuration levels ---
    //
    // The master fader and the per-channel faders sit in one compact panel
    // under the device name, with the same label / slider / readout columns
    // so the rows line up. There is NO per-channel mute here, and that is an
    // API limit rather than an omission: `PwNodeAudio` publishes `muted` for
    // the node as a whole and `volumes` for the channels, and nothing else.
    Column {
      id: configLevels

      visible: row.configuration && row.audio !== null
      width: col.width
      spacing: Ui.s

      Divider {
        width: parent.width
        opacity: 0.6
      }

      ColumnLayout {
        id: levelsCol

        width: parent.width
        spacing: Ui.s / 2

        RowLayout {
          Layout.fillWidth: true
          spacing: Ui.m

          Title {
            Layout.preferredWidth: 96
            level: 4
            text: "Volume"
            color: Ui.tint("foreground_0", row.muted ? 0.5 : 0.85)
            font.bold: true
            elide: Text.ElideRight
          }

          VolumeSlider {
            Layout.fillWidth: true
            Layout.minimumWidth: 80
            Layout.preferredHeight: 8
            maximum: row.maximum
            value: row.volume
            muted: row.muted
            wheelStep: CoreAudio.step
            onMoved: function(v) { row.setVolume(v) }
          }

          // The level glyph sits in front of the readout and follows the same
          // tier rule as the row's mute glyph, so the waves thin out as the
          // level drops and a muted or silent device shows volume-off.
          RowLayout {
            spacing: Ui.s / 2

            Icon {
              Layout.alignment: Qt.AlignVCenter
              name: row.audio === null ? "volume-off"
                : CoreAudio.volumeIconFor(row.volume, row.muted)
              dimTiers: row.audio === null ? 0
                : CoreAudio.volumeDimTiersFor(row.volume, row.muted)
              colorKey: "foreground_1"
              size: Ui.fontM + 2
              opacity: row.muted ? 0.45 : 0.7
            }

            Title {
              Layout.preferredWidth: row.pctW
              level: 4
              horizontalAlignment: Text.AlignRight
              text: Model.volumeText(row.volume, row.muted)
              color: Ui.tint("foreground_1", row.muted ? 0.45 : 0.7)
              font.bold: true
            }
          }
        }

        Repeater {
          model: row.channelRows ? row.channels.names : []

          delegate: RowLayout {
            id: channelRow

            required property var modelData
            required property int index
            readonly property real currentLevel: channelRow.index < row.channels.volumes.length
              ? Number(row.channels.volumes[channelRow.index]) : 0

            Layout.fillWidth: true
            spacing: Ui.m

            Title {
              Layout.preferredWidth: 96
              level: 4
              // The API's own channel names, formatted for a human: "FrontLeft"
              // reads as "Front Left" and the four LFE spellings all read as
              // "LFE". A channel this build does not describe is numbered
              // rather than named wrong.
              text: Model.channelLabel(channelRow.modelData) !== ""
                ? Model.channelLabel(channelRow.modelData) : "Channel " + (channelRow.index + 1)
              elide: Text.ElideRight
            }

            VolumeSlider {
              Layout.fillWidth: true
              Layout.minimumWidth: 80
              Layout.preferredHeight: 8
              maximum: row.maximum
              value: channelRow.currentLevel
              muted: row.muted
              wheelStep: CoreAudio.step
              onMoved: function(v) { row.setChannelVolume(channelRow.index, v) }
            }

            RowLayout {
              spacing: Ui.s / 2

              Icon {
                Layout.alignment: Qt.AlignVCenter
                name: CoreAudio.volumeIconFor(channelRow.currentLevel, row.muted)
                dimTiers: CoreAudio.volumeDimTiersFor(channelRow.currentLevel, row.muted)
                colorKey: "foreground_1"
                size: Ui.fontM + 2
                opacity: row.muted ? 0.45 : 0.7
              }

              Title {
                Layout.preferredWidth: row.pctW
                level: 4
                horizontalAlignment: Text.AlignRight
                text: Model.volumeText(channelRow.currentLevel, row.muted)
                color: Ui.tint("foreground_1", row.muted ? 0.45 : 0.7)
                font.bold: true
              }
            }
          }
        }
      }
    }

    // The disclosure's body, on its own clip so it can slide: the height goes
    // to the content's measure and back to nothing, and the body rides above
    // the top edge on the way out. A body that only turned invisible would
    // pop - the list is there one frame and gone the next. The rows are built
    // on the first expansion and kept after it, so a closed row carries no
    // stream delegates or icon loads while a collapse still has a body to
    // animate.
    Item {
      id: expansion

      width: col.width
      // A shut configuration clip keeps a sliver of height: a Column leaves out
      // a child whose height is 0 just as it leaves out an invisible one, and
      // dropping this clip would drop the spacing above it in one frame.
      height: row.expanded ? expansionBody.implicitHeight : (row.configuration ? 0.01 : 0)
      visible: row.configuration || height > 0
      clip: true

      Behavior on height {
        enabled: MotionPolicy.enabled
        NumberAnimation {
          duration: Ui.expandMs
          easing.type: Easing.OutCubic
        }
      }

      Column {
        id: expansionBody

        width: parent.width
        spacing: Ui.s / 2
        // Slid out the way it came in: up and behind the row's header, so the
        // rows leave together instead of being uncovered by a shrinking window.
        y: row.expanded ? 0 : -height

        Behavior on y {
          enabled: MotionPolicy.enabled
          NumberAnimation {
            duration: Ui.expandMs
            easing.type: Easing.OutCubic
          }
        }

        // What the list is, named on the row rather than only implied by the
        // caret: a disclosure holding rows of streams with no heading is a list
        // nobody can work out what it is a list OF, which is the whole question
        // the disclosure raises. One line rather than a tooltip, because the
        // answer has to be there when the list is not empty as well.
        Title {
          level: 5
          width: col.width - typeIcon.x
          x: typeIcon.x
          font.bold: true
          text: row.linkedCaption
        }

        // What the disclosure holds is a READING of the device, not a second
        // mixer: an icon and a name per stream, with no fader, meter, route chip
        // or press target. The full rows belong to Apps, where a gesture has one
        // meaning; here the list answers "what is routed through this?" and takes
        // nothing. Aligned to the device's type icon so the two read as one
        // column rather than a block introduced by a heading.
        Repeater {
          model: row.streamsBuilt ? row.attached : 0

          delegate: RowLayout {
            id: appRow

            required property var modelData

            x: typeIcon.x
            width: col.width - typeIcon.x
            spacing: Ui.s
            // Not a control: the list is read-only, so it must not claim hover.
            enabled: false

            Image {
              Layout.preferredWidth: 16
              Layout.preferredHeight: 16
              Layout.alignment: Qt.AlignVCenter
              source: row.appIconSource(appRow.modelData)
              asynchronous: true
            }

            Title {
              Layout.fillWidth: true
              level: 4
              text: Model.appName(appRow.modelData)
              elide: Text.ElideRight
              color: Ui.tint("foreground_1", 0.75)
            }
          }
        }

        Title {
          level: 5
          width: col.width - typeIcon.x
          x: typeIcon.x
          visible: row.attached.length === 0
          text: row.linkedEmpty
        }
      }
    }
  }

  // What the profile chip says: the mode the card is in, or - when there is no
  // list to choose from - the reason there is none. The disable profile is
  // spelled out in the list rather than here - the daemon's own word for it is
  // the single word "Off", which does not tell a user they are about to take the
  // device out of the graph, so the parser expands it and the row prints that.
  //
  // The blocked half names the reason rather than the conclusion: "no
  // profiles" is the conclusion two unrelated causes have in common - a device
  // with no card behind it and a card list that has not been read - so the chip
  // says which of the two a user is looking at - see `profileBlockedLabel`.
  readonly property string profileChipText: !row.profilesReadable
    ? row.profileBlockedLabel
    : (row.currentProfile >= 0 ? row.profileText(row.profileList[row.currentProfile])
      : String(row.profiles.current === undefined ? "" : row.profiles.current))
}
