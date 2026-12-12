pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import qs.common
import "EqualizerModel.js" as Model
import "../../../common/ui/PickerChipKeys.js" as PickerChipKeys

// The Equalizer tab: the mixer's graphic equalizer, one vertical fader per
// ISO 1/3-octave centre from 16 Hz to 20 kHz. The ladder is fixed at 32 bands:
// the resolution is an implementation detail, not a setting, so there is one
// topology for the filter chain and one axis for the eye.
//
// The band values are neither this file's state nor the window's. They live on
// the resident facade (AudioSettings.qml, backed by the preset files in
// ~/.config/vibranium/equalizer), and that facade is constructed by the boot
// drain: the ladder is loaded when the shell loads, a closed mixer keeps every
// band, and a shell restart reopens on the same curve. This file draws the
// ladder, its per-band tuning, the output and the preset picker; it reports
// each gesture, and the facade owns every write and the PipeWire chain those
// values drive.
//
// The power switch is the whole filter's gate, not a visual bypass. The chain is
// a WirePlumber smart filter, so off unlinks it and returns the streams to the
// hardware instantly. The client stays resident and unlinked: stopping it
// removes its node, and players such as Spotify pause on the default-device
// churn that follows. On re-links the same client through the metadata
// WirePlumber already holds. The output selector is inert while off and refuses
// the device already being processed, so the two controls cannot disagree about
// what is applied. The curve and the selected device
// survive the app closing and the shell restarting: after the first setup the
// equalizer is simply there.
//
// The tab is a sibling of the window's body Flickable rather than a column
// inside it, for the same reason the Graph tab's canvas is: a vertical drag on
// a fader and a vertical scroll of the body are one gesture, and Qt would
// decide which owner gets it. Here there is only one owner.
Item {
  id: tab

  clip: true

  // The gains, in band order. Defaulted rather than required for the same
  // reason a band's gain is: no wiring draws a flat ladder, and the type builds
  // on its own.
  property var gains: []
  // The per-band centres and Q values, parallel to `gains`. Missing entries
  // fall back to the generated ladder and its spacing Q, so an older document
  // and an unsaved edit both still draw.
  property var frequencies: []
  property var qualities: []
  // The whole-chain trim, in decibels, applied after the band filters and
  // the limiter. It is independent of the ladder: a flat curve can still be
  // attenuated.
  property real preamp: 0
  // The peak ceiling, in decibels, applied after the band filters and before
  // the preamp. Full scale is 0 dB; a lower ceiling leaves headroom for the
  // trim that follows.
  property real limiter: 0
  // Whether this tab is the one on screen. The window empties the model as well
  // as collapsing this item, so an inactive tab builds no fader.
  property bool active: false
  // Whether the window still owns the keyboard. A preset menu left up after an
  // alt-tab is an overlay nobody can reach, so it follows the window the same
  // way the shared picker already does. The ladder itself may keep its bands:
  // losing focus is not leaving the tab.
  property bool windowActive: true
  // The physical outputs the EQ can be pointed at, in the popover's entry
  // shape. Built by the window: it already holds the device list and this tab
  // holds no controller.
  property var choices: []
  // The selected physical sink, its printed name, and the chain's progress.
  property string output: ""
  property string outputLabel: ""
  // The filter client is up and in the graph. It stays resident when the
  // switch is off, so this is not the power state; `powered` is.
  property bool live: false
  property bool starting: false
  // The smart filter is enabled; off is persisted by the facade.
  property bool powered: true
  // The window's selector holder. The tab asks it to open, and acts on the one
  // commit raised for its own key.
  property var mixerRef: null
  // The validated preset files and the one the working curve came from. An
  // empty `preset` is a working curve that has never been saved, not an error.
  property var presets: []
  // Favorites are ordered by the facade and stored in the session document.
  // This tab only asks whether a row is pinned; the list below turns that
  // answer into the row order.
  property var favorites: []
  property string preset: ""
  property bool presetDirty: false
  // The facade owns write/read failures; confirmations and name validation are
  // this surface's own feedback and must not break that binding.
  property string presetError: ""
  property string presetNotice: ""

  signal gainMoved(int index, real gain)
  signal limiterEdited(real value)
  signal preampEdited(real value)
  signal flatRequested()
  signal outputPicked(string name, string label)
  signal frequencyEdited(int index, real hz)
  signal qualityEdited(int index, real q)
  signal powerToggled()
  signal presetSelected(string name)
  signal presetFavoriteToggled(string name)
  signal presetSaved(string name)
  signal presetReverted(string name)
  signal presetDeleted(string name)
  signal presetListOpened()

  // The band whose values the header edits, -1 when the ladder is at rest.
  // Pointer hover previews it, and a click, drag, wheel or key move chooses it;
  // leaving the plot restores the chosen band so its fields stay editable.
  // The overline above a frequency marks a MODIFIED band, not this selection.
  property int activeIndex: -1
  // The band an explicit gesture last chose, -1 when nothing has been picked.
  // Hover is a preview and may point the header at another band while the
  // pointer travels the ladder; leaving the plot returns the readout to this
  // one, which is what lets a clicked or dragged band be edited from the
  // header's fields without the pointer's path stealing the selection.
  property int selectedIndex: -1
  // The band under the pointer, -1 when it is elsewhere. An exit only restores
  // when it is still the current one, so moving between two bars cannot let
  // the first exit clear the second's preview.
  property int hoveredIndex: -1

  // The ladder is the ISO 32-band one. The facade normalizes every stored
  // document to this count, so the tab, the bars and the filter graph all agree
  // on one topology without a control that can change it.
  readonly property int shownBands: Model.defaultCount
  readonly property var defaultFrequencies: Model.frequenciesFor(tab.shownBands)
  readonly property var defaultQualities: Model.autoQualities(tab.shownBands)
  readonly property int controlHeight: Ui.buttonHeight
  readonly property int labelFontSize: Ui.fontXs - 1
  readonly property real cellWidth: tab.shownBands > 0 ? plot.width / tab.shownBands : 0
  // "Flat" is the whole chain's factory state, not just zero gain: a widened
  // Q, a retuned centre or a chain trim is still a changed curve, and the
  // button must be available to put those back too. A named preset is also not
  // flat: Reset detaches it, so an already-factory preset still needs the
  // action available to clear its selection.
  readonly property bool flat: tab.preset === ""
    && Math.abs(tab.limiter) < 0.001
    && Math.abs(tab.preamp) < 0.001
    && Model.isDefaultLadder(tab.gains, tab.frequencies, tab.qualities)
  readonly property string limiterText: Model.limiterLabel(tab.limiter)
  readonly property string preampText: Model.preampLabel(tab.preamp)
  readonly property bool activeBand: tab.activeIndex >= 0 && tab.activeIndex < tab.shownBands
  // The fields are showing a hovered band rather than the chosen one. The
  // selected index survives a preview, so the two disagreeing is the whole
  // fact: those provisional numbers take the unit labels' muted ink.
  readonly property bool previewingBand: tab.activeBand
    && tab.activeIndex !== tab.selectedIndex
  // A field with the caret owns the band it is editing. Pointer movement over
  // the plot must not retarget a half-typed centre or Q underneath it.
  readonly property bool fieldEditing: (hzField !== null && hzField !== undefined
    && hzField.activeFocus) || (qField !== null && qField !== undefined
    && qField.activeFocus) || (gainField !== null && gainField !== undefined
    && gainField.activeFocus)
  readonly property real activeFrequency: tab.activeBand ? tab.frequencyAt(tab.activeIndex) : 16
  readonly property real activeQuality: tab.activeBand ? tab.qualityAt(tab.activeIndex) : 4.3
  readonly property real activeGain: tab.activeBand ? tab.gainAt(tab.activeIndex) : 0
  readonly property string activeFrequencyText: String(tab.activeFrequency)
  readonly property string activeQualityText: String(tab.activeQuality)
  readonly property string activeGainText: tab.activeBand
    ? Model.gainLabel(tab.activeGain) : ""
  // The frequency field may only move inside the gap its neighbours leave.
  // These are the same bounds the write clamps to, so the chevron that would
  // ask for an impossible move is disabled at the edge instead of silently
  // doing nothing.
  readonly property real activeFrequencyLowerBound: {
    if (!tab.activeBand || tab.activeIndex <= 0) return Model.lowFrequency
    return tab.frequencyAt(tab.activeIndex - 1) + 0.01
  }
  readonly property real activeFrequencyUpperBound: {
    if (!tab.activeBand || tab.activeIndex >= tab.shownBands - 1) return Model.highFrequency
    return tab.frequencyAt(tab.activeIndex + 1) - 0.01
  }
  // A selector with one candidate is a label, not a control: there is nothing
  // to choose. The trigger stays hit-testable so its hover can explain why it
  // will not open; the tap, focus and popover still follow this flag.
  readonly property bool outputSwitchable: tab.choices.length > 1
  // Why the chip is inert, in one line for its hover. The switch and the graph
  // can each take the choice away, so "disabled" is not a reason on its own.
  // No terminal stops: mixer tooltips are labels, not sentences.
  readonly property string outputInactiveReason: !tab.powered
    ? "Turn on the equalizer to choose an output"
    : (tab.choices.length === 0 ? "No output available"
      : (tab.choices.length === 1 ? "This is the only output" : ""))
  readonly property string outputText: tab.output === "" ? "Output"
    : (tab.outputLabel !== "" ? tab.outputLabel : tab.output)
  // The output list is an overlay, so the trigger stays under the pointer
  // while it is open. Hover is held off while open rather than leaving the
  // trigger lit underneath its own list.
  readonly property bool outputOpen: tab.mixerRef !== null
    && tab.mixerRef !== undefined
    && tab.mixerRef.isPopOpen("equalizer-output")
  readonly property string chainStatus: !tab.powered ? ""
    : (tab.output === "" ? "no output"
      : (tab.live ? "" : (tab.starting ? "applying..." : "not applied")))

  // --- preset picker ---
  //
  // The picker is a control in the header row, with its list and name field
  // drawn as an overlay of this tab. Keeping it inside the tab rather than
  // borrowing the window's device popover is deliberate: this list also needs a
  // name field and a replace/delete confirmation, and those are preset actions,
  // not another selector the window should know about.
  property bool presetMenuOpen: false
  property string presetSearch: ""
  property string presetSaveName: ""
  property bool presetSaveArmed: false
  property string presetRowDeleteName: ""

  readonly property string presetChipText: tab.preset === ""
    ? "No preset" : tab.preset + (tab.presetDirty ? " *" : "")
  readonly property string presetChipDescription: tab.preset === ""
    ? "No preset selected; save the working curve as a new preset"
    : tab.preset + (tab.presetDirty ? ", modified" : "")
  readonly property var presetResults: {
    const query = tab.presetSearch.trim().toLowerCase()
    const matched = query === "" ? tab.presets.slice() : tab.presets.filter(function(entry) {
      return String(entry.name).toLowerCase().indexOf(query) !== -1
    })
    // Favorites are the first group and alphabetical inside each group. The
    // stored list is already ordered, but the result can also be a filtered
    // subset; sorting the view keeps both paths on the same rule.
    matched.sort(function(a, b) {
      const af = tab.isFavorite(a.name)
      const bf = tab.isFavorite(b.name)
      if (af !== bf) return af ? -1 : 1
      return String(a.name).localeCompare(String(b.name))
    })
    return matched
  }
  readonly property string presetEmptyText: tab.presets.length === 0
    ? "No presets yet; save this curve below"
    : "No preset matches \"" + tab.presetSearch.trim() + "\""
  readonly property string presetSaveId: Model.presetId(tab.presetSaveName)
  readonly property var presetSaveTarget: tab.findPreset(tab.presetSaveId)
  readonly property bool presetSaveNameTaken: tab.presetSaveTarget !== null
  readonly property string presetSaveAction: tab.presetSaveNameTaken
    ? "Name taken" : "Save as"
  // Local feedback wins while it is live: a row press explains the next save,
  // and the facade's last write/read error returns as soon as that notice is
  // cleared. The menu only creates new files; overwriting the loaded preset
  // is the header Save button's two-press action.
  readonly property string presetMessage: tab.presetNotice !== ""
    ? tab.presetNotice : tab.presetError

  function findPreset(name) {
    const id = Model.presetId(name)
    if (id === "") return null
    for (let i = 0; i < tab.presets.length; i++) {
      if (tab.presets[i].name === id) return tab.presets[i]
    }
    return null
  }

  // Enter in the search field is the keyboard route to the first usable row.
  // It lands through `presetSelected`, the same signal a row click raises, so
  // loading, dirty state, persistence and the chain have one path.
  function activateFirstPreset() {
    for (let i = 0; i < tab.presetResults.length; i++) {
      const entry = tab.presetResults[i]
      if (entry.valid !== true) continue
      tab.presetSelected(entry.name)
      tab.closePresetMenu()
      return
    }
    tab.presetNotice = tab.presetResults.length === 0
      ? "No presets to load" : "No usable preset in this list"
  }

  function isFavorite(name) {
    return tab.favorites.indexOf(String(name ?? "")) !== -1
  }

  function openPresetMenu() {
    if (!tab.powered || tab.presetMenuOpen) return
    tab.presetSearch = ""
    tab.presetSaveName = ""
    tab.cancelPresetConfirmations()
    tab.presetNotice = ""
    tab.presetMenuOpen = true
    // The list is a view of the presets, not a position that outlives it.
    // Cancel any carried momentum before putting the viewport back at the top.
    presetList.cancelFlick()
    presetList.contentY = 0
    tab.presetListOpened()
  }

  function closePresetMenu() {
    if (!tab.presetMenuOpen) return
    tab.presetMenuOpen = false
    tab.cancelPresetConfirmations()
    tab.presetNotice = ""
    // The panel's fields are not the header fields, and hiding the panel does
    // not take the caret with it. Release them explicitly or the keyboard
    // stays inside an invisible editor.
    if (presetSearchField !== null && presetSearchField !== undefined)
      presetSearchField.releaseFocus()
    if (presetNameField !== null && presetNameField !== undefined)
      presetNameField.releaseFocus()
    // Do not hand focus back to the chip. The chip's accent border is its
    // focus ring, and restoring focus here left that border lit after the menu
    // had closed. Closing the menu must leave no focused control behind.
    presetControl.focus = false
    tab.releaseInputFocus()
  }

  function togglePresetMenu() {
    if (!tab.powered) return
    if (tab.presetMenuOpen) tab.closePresetMenu()
    else tab.openPresetMenu()
  }

  function commitPresetSave() {
    if (!tab.powered) return
    const id = tab.presetSaveId
    if (id === "") {
      tab.presetNotice = "Enter a preset name"
      return
    }
    // The menu is the new-file path. Overwriting a loaded preset is the
    // header Save's confirmation, so an existing name here is refused rather
    // than turned into a second overwrite control.
    if (tab.presetSaveTarget !== null) {
      tab.presetNotice = "A preset with that name already exists"
      return
    }
    tab.presetNotice = ""
    tab.presetSaved(id)
    // Saving is the end of the naming flow. A write failure still reaches the
    // header through presetError.
    tab.closePresetMenu()
  }

  // Save overwrites the loaded preset: the first press arms the filled
  // confirmation, and the second writes the working curve over that same file.
  // The menu only names new files. Right-click is the inverse of Save:
  // discard the edits and reload the loaded preset's bytes, leaving the
  // output and power state alone.
  function requestPresetRevert() {
    if (!tab.powered || tab.preset === "" || !tab.presetDirty) return
    tab.cancelPresetConfirmations()
    tab.presetReverted(tab.preset)
  }

  function requestPresetSave() {
    if (!tab.powered || tab.preset === "" || !tab.presetDirty) return
    tab.presetRowDeleteName = ""
    if (!tab.presetSaveArmed) {
      tab.presetSaveArmed = true
      presetConfirmTimer.restart()
      return
    }
    const id = tab.preset
    tab.presetSaveArmed = false
    presetConfirmTimer.stop()
    tab.presetSaved(id)
  }

  // Each row has its own delete action so any preset, not only the loaded one,
  // can be removed without leaving the menu. It arms on the first press and
  // removes the named file on the second.
  function requestPresetRowDelete(name) {
    if (!tab.powered || name === "") return
    tab.presetSaveArmed = false
    if (tab.presetRowDeleteName !== name) {
      tab.presetRowDeleteName = name
      presetConfirmTimer.restart()
      return
    }
    tab.presetRowDeleteName = ""
    presetConfirmTimer.stop()
    tab.presetDeleted(name)
  }

  // A pending confirmation is short-lived. The timer, Escape, a menu close,
  // another preset action, or a second press all end it the same way: the
  // armed button returns to its normal state without writing or deleting.
  function cancelPresetConfirmations() {
    tab.presetSaveArmed = false
    tab.presetRowDeleteName = ""
    presetConfirmTimer.stop()
  }

  // A moved preset selection drops both pending confirmations. An edit that
  // makes the curve clean drops the save confirmation, and a save world without
  // changes has no overwrite to confirm.
  onPresetChanged: {
    tab.cancelPresetConfirmations()
    tab.presetNotice = ""
  }
  onPresetDirtyChanged: {
    tab.refreshPresetTip()
    if (!tab.presetDirty) tab.presetSaveArmed = false
  }
  // A new query is a new list, so a pending row confirmation cannot survive
  // it and the viewport starts again at the first result.
  onPresetSearchChanged: {
    tab.cancelPresetConfirmations()
    tab.presetNotice = ""
    presetList.contentY = 0
  }
  // A scan can retire the row that was waiting for its second press. Drop the
  // confirmation with it so a later row cannot inherit the armed state.
  onPresetsChanged: {
    if (tab.presetRowDeleteName !== "" && tab.findPreset(tab.presetRowDeleteName) === null)
      tab.presetRowDeleteName = ""
  }
  onPresetMenuOpenChanged: {
    tab.refreshPresetTip()
    if (!tab.presetMenuOpen) return
    Qt.callLater(function() {
      if (!tab.presetMenuOpen) return
      if (presetSearchField !== null && presetSearchField !== undefined)
        presetSearchField.grabFocus()
    })
  }

  function frequencyAt(index) {
    if (index >= 0 && index < tab.frequencies.length) {
      const f = Number(tab.frequencies[index])
      if (isFinite(f) && f > 0) return f
    }
    const ladder = Model.frequenciesFor(tab.shownBands)
    return ladder[index] === undefined ? 16 : ladder[index]
  }

  // A centre the ladder already owns is an address, not a retune: typing it
  // chooses that band so the gain and Q fields travel with the number.
  function bandAtFrequency(hz) {
    for (let i = 0; i < tab.shownBands; i++) {
      if (Math.abs(tab.frequencyAt(i) - hz) < 0.001) return i
    }
    return -1
  }

  function qualityAt(index) {
    if (index >= 0 && index < tab.qualities.length) {
      const q = Number(tab.qualities[index])
      if (isFinite(q) && q > 0) return Model.clampQuality(q)
    }
    const ladder = Model.autoQualities(tab.shownBands)
    return ladder[index] === undefined ? Model.bandQ(tab.shownBands) : ladder[index]
  }

  function gainAt(index) {
    if (index >= 0 && index < tab.gains.length) {
      const g = Number(tab.gains[index])
      if (isFinite(g)) return Model.clampGain(g)
    }
    return 0
  }

  // The unit is painted inside the field, but the field itself holds the raw
  // Hz number so a keyboard can type it. The keyboard commits on Enter only: a
  // half-typed "1" is a 1 Hz filter and a chain write nobody asked for. Enter
  // also gives the keyboard back, because a field that stays focused after a
  // commit eats the next keyboard command.
  function commitFrequency(text) {
    if (!tab.activeBand) return
    const at = tab.activeIndex
    const current = tab.frequencyAt(at)
    const trimmed = String(text).trim().replace(",", ".")
    const parsed = trimmed === "" ? NaN : Number(trimmed)
    const next = Model.clampFrequency(isFinite(parsed) ? parsed : current)
    const match = tab.bandAtFrequency(next)
    if (match >= 0) {
      tab.selectBand(match)
      return
    }
    if (Math.abs(next - current) >= 0.001) tab.frequencyEdited(at, next)
  }

  function commitQuality(text) {
    if (!tab.activeBand) return
    const at = tab.activeIndex
    const current = tab.qualityAt(at)
    const trimmed = String(text).trim().replace(",", ".")
    const parsed = trimmed === "" ? NaN : Number(trimmed)
    const next = Model.clampQuality(isFinite(parsed) ? parsed : current)
    if (Math.abs(next - current) >= 0.001) tab.qualityEdited(at, next)
  }

  // The gain field is the same write the faders make, not a second one: it
  // commits through `gainMoved`, so the facade, the disk document and the
  // running chain all see one value. The display half is the binding on
  // `value`, which is why dragging a bar updates this field and typing here
  // moves that bar. `releaseInputFocus()` settles the editor back onto the
  // facade's value after a commit or a cancelled edit; none of these functions
  // writes the field's text themselves.
  function commitGain(text) {
    if (!tab.activeBand) return
    const at = tab.activeIndex
    const current = tab.gainAt(at)
    const trimmed = String(text).trim().replace(",", ".")
    const parsed = trimmed === "" ? NaN : Number(trimmed)
    const next = Model.clampGain(isFinite(parsed) ? parsed : current)
    if (Math.abs(next - current) >= 0.001) tab.gainMoved(at, next)
  }

  // Neither the limiter nor the preamp is a band, so neither has a
  // selected-index guard. An empty or unparseable entry is a cancelled edit
  // and keeps the facade's value.
  function commitLimiter(text) {
    if (!tab.powered) return
    const current = Model.clampLimiter(tab.limiter)
    const trimmed = String(text).trim().replace(",", ".")
    const parsed = trimmed === "" ? NaN : Number(trimmed)
    const next = Model.clampLimiter(isFinite(parsed) ? parsed : current)
    if (Math.abs(next - current) >= 0.001) tab.limiterEdited(next)
  }

  function commitPreamp(text) {
    if (!tab.powered) return
    const current = Model.clampPreamp(tab.preamp)
    const trimmed = String(text).trim().replace(",", ".")
    const parsed = trimmed === "" ? NaN : Number(trimmed)
    const next = Model.clampPreamp(isFinite(parsed) ? parsed : current)
    if (Math.abs(next - current) >= 0.001) tab.preampEdited(next)
  }

  // A wheel notch on a header field. The steps are the ones a hand would take:
  // half a decibel of gain, a twenty-fourth of an octave of centre - so a notch
  // feels the same at 16 Hz as at 20 kHz - and a tenth of Q. The pointer is the
  // target, so this needs no caret and works whether the field is focused or
  // not; every notch commits through the same write the keyboard uses, so the
  // ladder, the document and the chain see one value per notch.
  readonly property real qualityStep: 0.1

  function wheelGain(delta) {
    if (!tab.activeBand || delta === 0) return
    const at = tab.activeIndex
    const current = tab.gainAt(at)
    const next = Model.clampGain(current + delta * Model.step)
    if (Math.abs(next - current) >= 0.001) tab.gainMoved(at, next)
  }

  function wheelLimiter(delta) {
    if (!tab.powered || delta === 0) return
    const current = Model.clampLimiter(tab.limiter)
    const next = Model.clampLimiter(current + delta * Model.limiterStep)
    if (Math.abs(next - current) >= 0.001) tab.limiterEdited(next)
  }

  function wheelPreamp(delta) {
    if (!tab.powered || delta === 0) return
    const current = Model.clampPreamp(tab.preamp)
    const next = Model.clampPreamp(current + delta * Model.step)
    if (Math.abs(next - current) >= 0.001) tab.preampEdited(next)
  }

  function wheelFrequency(delta) {
    if (!tab.activeBand || delta === 0) return
    const at = tab.activeIndex
    const current = tab.frequencyAt(at)
    const next = Model.clampFrequency(current * Math.pow(2, delta / 24))
    if (Math.abs(next - current) >= 0.001) tab.frequencyEdited(at, next)
  }

  function wheelQuality(delta) {
    if (!tab.activeBand || delta === 0) return
    const at = tab.activeIndex
    const current = tab.qualityAt(at)
    const next = Model.clampQuality(current + delta * tab.qualityStep)
    if (Math.abs(next - current) >= 0.001) tab.qualityEdited(at, next)
  }

  // Pointer travel across the ladder previews a band. A preview is not a
  // choice: leaving the plot restores the band an explicit gesture selected,
  // which is what keeps the click's band in the fields. Editing holds the
  // target until the caret leaves the field.
  function hoverBand(index) {
    if (index < 0 || index >= tab.shownBands) return
    tab.hoveredIndex = index
    if (!tab.powered || tab.fieldEditing) return
    if (index === tab.activeIndex) return
    tab.activeIndex = index
  }

  function leaveBand(index) {
    if (tab.hoveredIndex !== index) return
    tab.hoveredIndex = -1
    tab.restoreSelection()
  }

  // An explicit choice: a press, a drag step, a wheel notch, a key move or a
  // middle-click reset. `activeIndex` is what the ladder draws now;
  // `selectedIndex` is what it goes back to when the pointer leaves.
  function selectBand(index) {
    const at = Math.round(index)
    if (!(at >= 0 && at < tab.shownBands)) return
    tab.selectedIndex = at
    tab.activeIndex = at
  }

  // Left/right are spatial moves along the ladder, not value steps. Right
  // past the last band wraps to the first so forward stepping never
  // dead-ends; left at the first stays put. The target band takes the keyboard
  // so the next arrow continues from there rather than from the old band.
  function focusBandRelative(from, delta) {
    if (!tab.powered || delta === 0) return
    const total = tab.shownBands
    if (total <= 0) return
    const at = Math.round(from)
    if (!(at >= 0 && at < total)) return
    let next = at + delta
    if (next >= total) next = 0
    if (next < 0) return
    if (next === at) return
    tab.selectBand(next)
    const target = bandRepeater.itemAt(next)
    if (target !== null && target !== undefined) target.forceActiveFocus()
  }

  // With no explicit choice there is nothing to restore: clear the preview
  // rather than leaving the last hovered band elevated after the pointer left.
  function restoreSelection() {
    if (!tab.powered) return
    const at = tab.selectedIndex
    tab.activeIndex = at >= 0 && at < tab.shownBands ? at : -1
  }

  // Drop every band pointer and the explicit choice together. Escape and a
  // right-click on the selected bar use this, as does the reset action: a
  // cleared selection must not leave a bar outlined, the header populated, or
  // a half-typed number in a field that is about to become read-only.
  function clearBandSelection() {
    tab.releaseInputFocus()
    tab.activeIndex = -1
    tab.selectedIndex = -1
    tab.hoveredIndex = -1
  }

  function toggleOutputs() {
    if (!tab.powered || !tab.outputSwitchable) return
    if (tab.mixerRef === null || tab.mixerRef === undefined) return
    tab.mixerRef.togglePop("equalizer-output", tab.choices, outputControl)
  }

  // The preset chip's hover bubble. The asterisk is one glyph and easy to miss;
  // a curve with unsaved edits says so in words. `presetDirty` is the facade's
  // fact, so this surface keeps no second copy of it. Every edge that can change
  // either the state or the pointer calls this one reader, so a bubble that is
  // already up follows an edit or a save without waiting for a second hover.
  function refreshPresetTip() {
    if (tab.mixerRef === null || tab.mixerRef === undefined) return
    if (presetControl === null || presetControl === undefined) return
    if (presetHover === null || presetHover === undefined) return
    if (!presetHover.hovered || !tab.powered || !tab.presetDirty
      || tab.presetMenuOpen) {
      tab.mixerRef.hideTip(presetControl)
      return
    }
    tab.mixerRef.showTip(presetControl, "Preset modified; not saved yet")
  }

  // The chip's hover bubble. Only an inert chip has something to explain; an
  // active one is already answered by its list.
  function showOutputTip(show) {
    if (tab.mixerRef === null || tab.mixerRef === undefined) return
    if (!show || tab.outputInactiveReason === "") {
      tab.mixerRef.hideTip(outputControl)
      return
    }
    tab.mixerRef.showTip(outputControl, tab.outputInactiveReason)
  }

  // The header fields are the tab's text surfaces; a band carries its own
  // keyboard focus for arrow steps. A click on the tab's ground, another
  // control, or a tab change takes the keyboard back; Escape does the same
  // from inside the field. The band stays selected, so the Hz/Q values survive
  // losing the caret; the modified overline belongs to the band, not to the
  // keyboard. Leaving a field also settles its editor back onto the facade's
  // value, so a cancelled or half-typed edit cannot outlive the focus that
  // made it editable.
  function releaseInputFocus() {
    // The handlers below can run while the component is still being built;
    // the fields are optional until their ids resolve.
    if (limiterField !== null && limiterField !== undefined) {
      limiterField.text = limiterField.value
      limiterField.releaseFocus()
    }
    if (preampField !== null && preampField !== undefined) {
      preampField.text = preampField.value
      preampField.releaseFocus()
    }
    if (gainField !== null && gainField !== undefined) {
      gainField.text = gainField.value
      gainField.releaseFocus()
    }
    if (hzField !== null && hzField !== undefined) {
      hzField.text = hzField.value
      hzField.releaseFocus()
    }
    if (qField !== null && qField !== undefined) {
      qField.text = qField.value
      qField.releaseFocus()
    }
  }

  onWindowActiveChanged: {
    if (!tab.windowActive) tab.closePresetMenu()
  }

  onActiveChanged: {
    if (tab.active) {
      tab.releaseInputFocus()
      Qt.callLater(tab._forceSingleOutput)
      return
    }
    tab.closePresetMenu()
    tab.clearBandSelection()
    // Both lists belong to this tab, so leaving the tab closes whichever is up
    // rather than leaving a picker or its reason bubble floating over another
    // panel.
    if (tab.mixerRef === null || tab.mixerRef === undefined) return
    if (outputControl !== null && outputControl !== undefined) {
      tab.mixerRef.hideTip(outputControl)
    }
    if (tab.mixerRef.isPopOpen("equalizer-output")) tab.mixerRef.closePop()
    tab.presetNotice = ""
  }

  onPoweredChanged: {
    tab.refreshPresetTip()
    if (outputHover !== null && outputHover !== undefined && outputHover.hovered) {
      tab.showOutputTip(true)
    }
    if (tab.powered) {
      Qt.callLater(tab._forceSingleOutput)
      return
    }
    // Off leaves the power switch as the only interactive control: an open
    // preset list and every armed confirmation belong to the surface it
    // disables, alongside the output list and the band selection already
    // cleared here.
    tab.closePresetMenu()
    tab.cancelPresetConfirmations()
    tab.clearBandSelection()
    if (tab.mixerRef !== null && tab.mixerRef !== undefined
      && tab.mixerRef.isPopOpen("equalizer-output")) {
      tab.mixerRef.closePop()
    }
  }

  onChoicesChanged: {
    if (outputHover !== null && outputHover !== undefined && outputHover.hovered) {
      tab.showOutputTip(true)
    }
    if (tab.mixerRef !== null && tab.mixerRef !== undefined
      && tab.mixerRef.isPopOpen("equalizer-output")) {
      // A list that loses its other candidates while it is up has nothing left
      // to choose: retire it rather than leaving a one-entry popover open over
      // a trigger that no longer opens one.
      if (tab.outputSwitchable) tab.mixerRef.refreshPop("equalizer-output", tab.choices)
      else tab.mixerRef.closePop()
    }
    Qt.callLater(tab._forceSingleOutput)
  }

  // A single physical output is not a choice, it is the only target. Select it
  // as soon as the tab has the list, or when the EQ is powered back on, so the
  // header does not sit on "no output" while its selector has nothing to switch
  // to. Emitting the same signal as a click keeps one write path for both.
  function _forceSingleOutput() {
    // Construction happens for every view of the window. A tab that is not on
    // screen must not start the filter or write the saved output as a side
    // effect of being built.
    if (!tab.active || !tab.powered || tab.choices.length !== 1) return
    const choice = tab.choices[0]
    if (choice === null || choice === undefined) return
    const key = String(choice.key ?? "")
    if (key === "" || key === tab.output) return
    tab.outputPicked(key, String(choice.text ?? key))
  }

  // Middle click on a band restores its gain, centre and Q together. The three
  // existing write signals are reused, so the facade still owns persistence
  // and the one live chain update; the 60ms apply timer coalesces them.
  function resetBand(index) {
    if (!tab.powered) return
    const at = Math.round(index)
    if (!(at >= 0 && at < tab.shownBands)) return
    tab.gainMoved(at, 0)
    const hz = tab.defaultFrequencies[at]
    if (hz !== undefined) tab.frequencyEdited(at, Number(hz))
    const q = tab.defaultQualities[at]
    if (q !== undefined) tab.qualityEdited(at, Number(q))
  }

  Component.onCompleted: Qt.callLater(tab._forceSingleOutput)

  // The one commit: a click in the list, Enter or Space on a highlighted
  // entry, or a wheel settling. The key check is this tab's own trigger, so a
  // commit raised for another row's list is not acted on here.
  Connections {
    target: tab.mixerRef

    function onPopCommit(key, entry) {
      if (!tab.powered || entry === null || entry === undefined) return
      if (key === "equalizer-output") {
        tab.outputPicked(String(entry.key), String(entry.text))
      }
    }
  }

  // The tab's ground, behind every control. Clicking it hands the keyboard
  // back to the tab without clearing the selected band; controls that own a
  // press call releaseInputFocus themselves.
  MouseArea {
    anchors.fill: parent
    acceptedButtons: Qt.AllButtons
    onPressed: tab.releaseInputFocus()
  }

  // One field with its unit painted inside. This is the number picker's rule:
  // the editable text holds only the number, and the unit is chrome beside it.
  // Select-all, copy, the caret and validation therefore never see "dB",
  // "Hz" or "Q", and rightPadding reserves the suffix's width inside the
  // centred value so the two do not collide.
  component UnitField: InputField {
    id: unitField

    property string unit: ""
    property bool previewing: false
    // The field's writable range. Infinite defaults leave a consumer that has
    // no numeric bound, such as a plain text unit, with both chevrons live.
    property real lowerBound: Number.NEGATIVE_INFINITY
    property real upperBound: Number.POSITIVE_INFINITY
    // The numeric fields are wheel-adjustable. These signals let the shared
    // leading chevrons make that affordance pointer-visible and clickable
    // without teaching this field which value or band it belongs to.
    signal stepUp()
    signal stepDown()

    readonly property color mutedTextColor: Ui.tint("foreground_1", 0.6)
    readonly property real numericValue: {
      const raw = String(unitField.value ?? "").trim()
      return raw === "" ? NaN : Number(raw)
    }
    readonly property bool atUpperBound: isFinite(unitField.numericValue)
      && unitField.numericValue >= unitField.upperBound
    readonly property bool atLowerBound: isFinite(unitField.numericValue)
      && unitField.numericValue <= unitField.lowerBound
    // Reserve the leading edge for the pair of chevrons below, including the
    // column's own 4px margin. The text starts after the whole hit area, so a
    // click on an arrow can never land inside the editable number.
    readonly property int stepSlot: 20

    leadingInset: unitField.stepSlot + 4
    // The suffix sits `Ui.s` from the right edge. Stop the editable text one
    // pixel before its left edge instead of stacking a second whole inset on
    // top, so the value and unit read as one pair rather than two columns.
    trailingInset: unitText.implicitWidth + Ui.s
    input.rightPadding: 1
    // Same ink as the unit signature, so a previewed value reads as one
    // provisional pair; the chosen band's own values keep the normal face.
    textColor: unitField.previewing ? unitField.mutedTextColor
      : Theme.color("foreground_0")
    Behavior on textColor {
      enabled: MotionPolicy.enabled
      ColorAnim {}
    }

    Text {
      id: unitText

      anchors.right: parent.right
      anchors.rightMargin: Ui.s
      anchors.verticalCenter: parent.verticalCenter
      text: unitField.unit
      color: unitField.mutedTextColor
      font.pixelSize: unitField.fontSize
      font.family: Ui.fontFamily
      textFormat: Text.PlainText
    }

    // The conventional pair of tiny arrows at a number field's leading edge:
    // stacked chevrons, one step per click, mirroring the wheel. Keeping them
    // here means every numeric field in the header gets the same affordance.
    Column {
      anchors.left: parent.left
      anchors.leftMargin: 4
      anchors.verticalCenter: parent.verticalCenter
      spacing: 0

      Item {
        id: stepUpArea

        readonly property bool blocked: !unitField.enabled || unitField.atUpperBound

        width: unitField.stepSlot
        height: 12
        // A direction that cannot move is still a hit target that does
        // nothing. Fading the whole pair edge makes the blocked direction
        // read as unavailable and leaves the other one live.
        opacity: stepUpArea.blocked ? 0.4 : 1

        Rectangle {
          anchors.fill: parent
          anchors.margins: 1
          radius: 3
          color: stepUpMouse.containsMouse ? Ui.tint("foreground_1", 0.12)
            : "transparent"
        }

        Chevron {
          anchors.centerIn: parent
          width: 9
          height: 9
          thickness: 1.2
          direction: "up"
          color: stepUpMouse.containsMouse
            ? Theme.color("foreground_0") : Ui.tint("foreground_1", 0.55)
        }

        MouseArea {
          id: stepUpMouse

          anchors.fill: parent
          hoverEnabled: true
          enabled: !stepUpArea.blocked
          cursorShape: stepUpArea.blocked ? Qt.ArrowCursor : Qt.PointingHandCursor
          Accessible.role: Accessible.Button
          Accessible.name: "Increase value"
          onClicked: unitField.stepUp()
        }
      }

      Item {
        id: stepDownArea

        readonly property bool blocked: !unitField.enabled || unitField.atLowerBound

        width: unitField.stepSlot
        height: 12
        opacity: stepDownArea.blocked ? 0.4 : 1

        Rectangle {
          anchors.fill: parent
          anchors.margins: 1
          radius: 3
          color: stepDownMouse.containsMouse ? Ui.tint("foreground_1", 0.12)
            : "transparent"
        }

        Chevron {
          anchors.centerIn: parent
          width: 9
          height: 9
          thickness: 1.2
          direction: "down"
          color: stepDownMouse.containsMouse
            ? Theme.color("foreground_0") : Ui.tint("foreground_1", 0.55)
        }

        MouseArea {
          id: stepDownMouse

          anchors.fill: parent
          hoverEnabled: true
          enabled: !stepDownArea.blocked
          cursorShape: stepDownArea.blocked ? Qt.ArrowCursor : Qt.PointingHandCursor
          Accessible.role: Accessible.Button
          Accessible.name: "Decrease value"
          onClicked: unitField.stepDown()
        }
      }
    }
  }

  // One row for every control, split into two groups: the manual signal
  // controls stay on the left, while the output selector, preset/file actions
  // and flat/power pair stay on the right. The flexible gap sits between those
  // groups, so extra width opens there instead of pushing the fields off the
  // left edge. The inputs, chips and buttons all take `controlHeight`;
  // leaving a 32px field beside a 21px chip and a 28px button is what made the
  // header read as three unrelated rows.
  RowLayout {
    id: header

    anchors.left: parent.left
    anchors.right: parent.right
    anchors.top: parent.top
    anchors.leftMargin: Ui.outerPad
    anchors.rightMargin: Ui.outerPad
    anchors.topMargin: Ui.m
    height: tab.controlHeight
    spacing: Ui.s

    // Only while it matters. A working chain says nothing; a chain that is
    // starting, or that died before its sink appeared, says so instead of
    // leaving apparently live faders over silence. Switched off is silent:
    // the switch itself is the state, not a second badge.
    Title {
      id: statusLabel

      visible: text !== ""
      level: 4
      text: tab.presetMessage !== "" ? tab.presetMessage : tab.chainStatus
      color: tab.presetMessage !== "" ? Ui.solid("yellow")
        : (tab.powered ? Ui.tint("foreground_1", 0.7) : Ui.tint("foreground_1", 0.45))
      elide: Text.ElideRight
      Layout.alignment: Qt.AlignVCenter
      Layout.maximumWidth: 160
    }

    // The gain, Hz and Q fields are disabled until a band is selected. Their
    // units are painted inside the field, not held in the editable text: a
    // select-all or a keystroke must never pick up "dB", and a unit appended to
    // the value would put the caret inside chrome. All three are inputs and
    // readouts at once: the value comes from the shared ladder, so a bar dragged
    // under the pointer updates its field, and a value typed here moves the bar
    // through the same write. There is no separate band-name label in the
    // header; a modified band is marked by the accent overline above its
    // frequency label under the plot.
    Item {
      Layout.preferredWidth: 88
      Layout.preferredHeight: tab.controlHeight
      Layout.alignment: Qt.AlignVCenter

      UnitField {
        id: gainField

        anchors.fill: parent
        unit: "dB"
        previewing: tab.previewingBand
        value: tab.activeBand ? tab.activeGainText : ""
        lowerBound: Model.minimum
        upperBound: Model.maximum
        placeholder: "—"
        enabled: tab.powered && tab.activeBand
        opacity: tab.powered && tab.activeBand ? 1 : 0.45
        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs }
        }
        fontSize: Ui.fontS
        clearable: false
        input.maximumLength: 6
        input.horizontalAlignment: TextInput.AlignHCenter
        Accessible.name: "Band gain"
        Accessible.description: "Boost or cut the selected band, in decibels"
        onStepUp: tab.wheelGain(1)
        onStepDown: tab.wheelGain(-1)
        onAccepted: {
          tab.commitGain(text)
          tab.releaseInputFocus()
        }
        onEscaped: tab.releaseInputFocus()

        WheelHandler {
          acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
          onWheel: function(event) {
            const d = event.angleDelta.y
            if (d !== 0) tab.wheelGain(d > 0 ? 1 : -1)
          }
        }
      }

      // The wrapper owns the hover so the field keeps its explanation while
      // it is enabled; the shared tooltip gate drops it while the field is
      // disabled (no band selected, or the equalizer is off).
      HoverHandler {
        onHoveredChanged: {
          if (tab.mixerRef === null || tab.mixerRef === undefined) return
          if (hovered) tab.mixerRef.showTip(gainField, "Boost or cut the selected band, in decibels")
          else tab.mixerRef.hideTip(gainField)
        }
      }
    }

    Item {
      Layout.preferredWidth: 88
      Layout.preferredHeight: tab.controlHeight
      Layout.alignment: Qt.AlignVCenter

      UnitField {
        id: hzField

        anchors.fill: parent
        unit: "Hz"
        previewing: tab.previewingBand
        value: tab.activeBand ? tab.activeFrequencyText : ""
        lowerBound: tab.activeFrequencyLowerBound
        upperBound: tab.activeFrequencyUpperBound
        placeholder: "—"
        enabled: tab.powered && tab.activeBand
        opacity: tab.powered && tab.activeBand ? 1 : 0.45
        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs }
        }
        fontSize: Ui.fontS
        clearable: false
        input.maximumLength: 8
        input.horizontalAlignment: TextInput.AlignHCenter
        Accessible.name: "Band frequency"
        Accessible.description: "Centre frequency of the selected band, in hertz"
        onStepUp: tab.wheelFrequency(1)
        onStepDown: tab.wheelFrequency(-1)
        onAccepted: {
          tab.commitFrequency(text)
          tab.releaseInputFocus()
        }
        onEscaped: tab.releaseInputFocus()

        WheelHandler {
          acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
          onWheel: function(event) {
            const d = event.angleDelta.y
            if (d !== 0) tab.wheelFrequency(d > 0 ? 1 : -1)
          }
        }
      }

      HoverHandler {
        onHoveredChanged: {
          if (tab.mixerRef === null || tab.mixerRef === undefined) return
          if (hovered) tab.mixerRef.showTip(hzField, "Selected band's frequency")
          else tab.mixerRef.hideTip(hzField)
        }
      }
    }

    Item {
      Layout.preferredWidth: 72
      Layout.preferredHeight: tab.controlHeight
      Layout.alignment: Qt.AlignVCenter

      UnitField {
        id: qField

        anchors.fill: parent
        unit: "Q"
        previewing: tab.previewingBand
        value: tab.activeBand ? tab.activeQualityText : ""
        lowerBound: Model.minQ
        upperBound: Model.maxQ
        placeholder: "—"
        enabled: tab.powered && tab.activeBand
        opacity: tab.powered && tab.activeBand ? 1 : 0.45
        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs }
        }
        fontSize: Ui.fontS
        clearable: false
        input.maximumLength: 5
        input.horizontalAlignment: TextInput.AlignHCenter
        Accessible.name: "Band width"
        Accessible.description: "Filter Q of the selected band"
        onStepUp: tab.wheelQuality(1)
        onStepDown: tab.wheelQuality(-1)
        onAccepted: {
          tab.commitQuality(text)
          tab.releaseInputFocus()
        }
        onEscaped: tab.releaseInputFocus()

        WheelHandler {
          acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
          onWheel: function(event) {
            const d = event.angleDelta.y
            if (d !== 0) tab.wheelQuality(d > 0 ? 1 : -1)
          }
        }
      }

      HoverHandler {
        onHoveredChanged: {
          if (tab.mixerRef === null || tab.mixerRef === undefined) return
          if (hovered) tab.mixerRef.showTip(qField, "Band width. Higher means narrower")
          else tab.mixerRef.hideTip(qField)
        }
      }
    }

    // The peak ceiling, immediately before the whole-chain trim it feeds. It
    // has no band to select and therefore stays live whenever the EQ is on,
    // unlike the three band fields.
    Item {
      Layout.preferredWidth: 88
      Layout.preferredHeight: tab.controlHeight
      Layout.alignment: Qt.AlignVCenter

      UnitField {
        id: limiterField

        anchors.fill: parent
        unit: "dB"
        value: tab.limiterText
        lowerBound: Model.limiterMinimum
        upperBound: Model.limiterMaximum
        placeholder: "—"
        enabled: tab.powered
        opacity: tab.powered ? 1 : 0.45
        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs }
        }
        fontSize: Ui.fontS
        clearable: false
        input.maximumLength: 5
        input.horizontalAlignment: TextInput.AlignHCenter
        Accessible.name: "Limiter"
        Accessible.description: "Peak ceiling in decibels"
        onStepUp: tab.wheelLimiter(1)
        onStepDown: tab.wheelLimiter(-1)
        onAccepted: {
          tab.commitLimiter(text)
          tab.releaseInputFocus()
        }
        onEscaped: tab.releaseInputFocus()

        WheelHandler {
          acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
          onWheel: function(event) {
            const d = event.angleDelta.y
            if (d !== 0) tab.wheelLimiter(d > 0 ? 1 : -1)
          }
        }
      }

      HoverHandler {
        onHoveredChanged: {
          if (tab.mixerRef === null || tab.mixerRef === undefined) return
          if (hovered) tab.mixerRef.showTip(limiterField, "Limiter")
          else tab.mixerRef.hideTip(limiterField)
        }
      }
    }

    // The whole-chain trim, immediately before the output it feeds. It has no
    // band to select and therefore stays live whenever the EQ is on, unlike the
    // three band fields. The unit is painted inside the box, so the editable
    // text remains the signed number the facade stores.
    Item {
      Layout.preferredWidth: 88
      Layout.preferredHeight: tab.controlHeight
      Layout.alignment: Qt.AlignVCenter

      UnitField {
        id: preampField

        anchors.fill: parent
        unit: "dB"
        value: tab.preampText
        lowerBound: Model.preampMinimum
        upperBound: Model.preampMaximum
        placeholder: "—"
        enabled: tab.powered
        opacity: tab.powered ? 1 : 0.45
        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs }
        }
        fontSize: Ui.fontS
        clearable: false
        input.maximumLength: 6
        input.horizontalAlignment: TextInput.AlignHCenter
        Accessible.name: "Preamp"
        Accessible.description: "Level in decibels"
        onStepUp: tab.wheelPreamp(1)
        onStepDown: tab.wheelPreamp(-1)
        onAccepted: {
          tab.commitPreamp(text)
          tab.releaseInputFocus()
        }
        onEscaped: tab.releaseInputFocus()

        WheelHandler {
          acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
          onWheel: function(event) {
            const d = event.angleDelta.y
            if (d !== 0) tab.wheelPreamp(d > 0 ? 1 : -1)
          }
        }
      }

      HoverHandler {
        onHoveredChanged: {
          if (tab.mixerRef === null || tab.mixerRef === undefined) return
          if (hovered) tab.mixerRef.showTip(preampField, "Preamp")
          else tab.mixerRef.hideTip(preampField)
        }
      }
    }

    // The split between the two groups. The manual controls are anchored to
    // the left edge; this spacer takes every spare pixel before the output
    // selector and the actions anchored to the right.
    Item {
      Layout.fillWidth: true
    }

    // Where the chain plays. The device description can be a sentence, so the
    // chip's slot is fixed and its label is the shared marquee: it scrolls
    // instead of pushing the power button off the window or ending in an
    // ellipsis the user cannot resolve. The list the chip opens still prints
    // every name in full.
    Rectangle {
      id: outputControl

      clip: true
      radius: RoundingPolicy.radius
      // The chip stays in the hit-test chain while off or while it has one
      // output: its hover bubble is where that refusal is explained. Keyboard
      // focus, the tap and the open itself still follow `tab.powered` and
      // `outputSwitchable` below, so nothing here changes the state.
      enabled: true
      // Hover is only the next background step, not an accent wash or border.
      // It drops while the list is open: the overlay takes the pointer, and a
      // trigger that stayed lit under its own list read as a second state
      // rather than the button that opened it.
      color: outputHover.hovered && tab.powered && tab.outputSwitchable
        && !tab.outputOpen
        ? Ui.solid("background_3") : Ui.solid("background_2")
      border.width: 1
      // The fill steps up on hover; the edge steps one shade above that
      // fill instead of staying at the now-identical background_3.
      border.color: outputControl.activeFocus
        && tab.powered && tab.outputSwitchable
        ? Theme.color("accent")
        : (outputHover.hovered && tab.powered && tab.outputSwitchable
          && !tab.outputOpen
          ? Qt.lighter(Ui.solid("background_3"), 1.18)
          : Ui.solid("background_3"))
      Behavior on color {
        enabled: MotionPolicy.enabled
        ColorAnim {}
      }
      Behavior on border.color {
        enabled: MotionPolicy.enabled
        ColorAnim {}
      }
      // Keyboard parity with the route and profile chips: Up/Down open the
      // output list, Return, Enter and Space do the same. Escape is left to the
      // window so it still closes the mixer.
      activeFocusOnTab: tab.powered && tab.outputSwitchable
      Keys.onPressed: function(event) {
        if (!tab.powered || !tab.outputSwitchable) return
        PickerChipKeys.handle(event, Qt, function() {
          tab.releaseInputFocus()
          tab.toggleOutputs()
        }, function(delta) {
          if (tab.mixerRef !== null && tab.mixerRef !== undefined) tab.mixerRef.stepOpen(delta)
        })
      }
      Accessible.role: Accessible.ComboBox
      Accessible.name: "Equalizer output"
      Accessible.description: tab.outputInactiveReason !== ""
        ? tab.outputInactiveReason : tab.outputText
      Accessible.onPressAction: if (tab.powered) tab.toggleOutputs()
      // A trigger that cannot open is muted, not merely unresponsive: at full
      // ink a one-output label read as a live button, which it is not.
      opacity: tab.powered && tab.outputSwitchable
        ? (tab.output === "" ? 0.7 : 1) : 0.45
      Behavior on opacity {
        enabled: MotionPolicy.enabled
        NumberAnimation { duration: Ui.fastMs }
      }
      Layout.preferredWidth: 220
      Layout.preferredHeight: tab.controlHeight
      Layout.alignment: Qt.AlignVCenter

      Icon {
        id: outputIcon

        anchors.left: parent.left
        anchors.leftMargin: Ui.s
        anchors.verticalCenter: parent.verticalCenter
        name: "speaker"
        colorKey: "foreground_1"
        size: 14
      }

      ScrollLabel {
        id: outputLabel

        anchors.left: outputIcon.right
        anchors.leftMargin: Ui.s
        anchors.right: parent.right
        anchors.rightMargin: Ui.s
        anchors.verticalCenter: parent.verticalCenter
        level: 5
        // A chip control: optically centred against its icon, as under
        // ScrollLabel's former default.
        opticalCenter: true
        text: tab.outputText
        // The marquee runs under the pointer only while the switch is on, and
        // in both output states: with more than one output the name travels
        // because a device name can outrun any fixed slot, and with exactly one
        // it is a label that a hover still lets the user read in full rather
        // than cut at the edge.
        scrolling: tab.powered && outputHover.hovered
        color: Ui.solid("foreground_1")
      }

      // Tap and hover handlers rather than a MouseArea: the shared hover state
      // drives the label's scroll and the reason bubble, and the click guard is
      // the refusal. The whole slot stays in the hit-test chain even when the
      // list cannot open.
      TapHandler {
        acceptedButtons: Qt.LeftButton
        onTapped: {
          tab.releaseInputFocus()
          if (tab.powered && tab.outputSwitchable) {
            outputControl.forceActiveFocus()
            tab.toggleOutputs()
          }
        }
      }

      HoverHandler {
        id: outputHover

        cursorShape: tab.powered && tab.outputSwitchable
          ? Qt.PointingHandCursor : Qt.ArrowCursor
        onHoveredChanged: tab.showOutputTip(hovered)
      }
    }

    // The preset picker. A chip rather than a menu button: its value is the
    // curve the current ladder came from, and the dirty mark is part of that
    // label. The list, name field and delete action are the overlay below the
    // row, so opening this never pushes the faders down.
    Rectangle {
      id: presetControl

      readonly property bool open: tab.presetMenuOpen

      clip: true
      radius: RoundingPolicy.radius
      // Off leaves only the power switch interactive on this tab.
      enabled: tab.powered
      opacity: tab.powered ? 1 : 0.45
      color: tab.powered && presetHover.hovered && !presetControl.open
        ? Ui.solid("background_3") : Ui.solid("background_2")
      border.width: 1
      // Match the hovered fill with an edge one shade above it, so opening
      // the background does not erase the border at the same time.
      border.color: presetControl.activeFocus || presetControl.open
        ? Theme.color("accent")
        : (tab.powered && presetHover.hovered && !presetControl.open
          ? Qt.lighter(Ui.solid("background_3"), 1.18)
          : Ui.solid("background_3"))
      Behavior on color {
        enabled: MotionPolicy.enabled
        ColorAnim {}
      }
      Behavior on border.color {
        enabled: MotionPolicy.enabled
        ColorAnim {}
      }
      activeFocusOnTab: tab.powered
      Keys.onPressed: function(event) {
        if (!tab.powered) return
        PickerChipKeys.handle(event, Qt, function() {
          tab.releaseInputFocus()
          tab.togglePresetMenu()
        }, null)
      }
      Accessible.role: Accessible.ComboBox
      Accessible.name: "Equalizer preset"
      Accessible.description: tab.powered ? tab.presetChipDescription
        : "Turn on the equalizer to choose a preset"
      Accessible.onPressAction: if (tab.powered) tab.togglePresetMenu()
      Layout.preferredWidth: 170
      Layout.preferredHeight: tab.controlHeight
      Layout.alignment: Qt.AlignVCenter

      Icon {
        id: presetIcon

        anchors.left: parent.left
        anchors.leftMargin: Ui.s
        anchors.verticalCenter: parent.verticalCenter
        name: "list"
        colorKey: "foreground_1"
        size: 14
      }

      ScrollLabel {
        id: presetLabel

        anchors.left: presetIcon.right
        anchors.leftMargin: Ui.s
        anchors.right: presetChevron.left
        anchors.rightMargin: Ui.s / 2
        anchors.verticalCenter: parent.verticalCenter
        level: 5
        // A chip control: optically centred against its icon, as under
        // ScrollLabel's former default.
        opticalCenter: true
        text: tab.presetChipText
        scrolling: presetHover.hovered
        color: tab.presetDirty ? Ui.solid("accent") : Ui.solid("foreground_1")
      }

      Item {
        id: presetChevron

        anchors.right: parent.right
        // Match the list glyph's inset on the other side of the chip.
        anchors.rightMargin: Ui.s
        anchors.verticalCenter: parent.verticalCenter
        width: 12
        height: 12

        Chevron {
          anchors.centerIn: parent
          direction: presetControl.open ? "up" : "down"
          color: presetControl.open ? Theme.color("accent") : Ui.tint("foreground_1", 0.5)
        }
      }

      TapHandler {
        acceptedButtons: Qt.LeftButton
        onTapped: {
          tab.releaseInputFocus()
          tab.togglePresetMenu()
        }
      }

      HoverHandler {
        id: presetHover

        cursorShape: tab.powered ? Qt.PointingHandCursor : Qt.ArrowCursor
        onHoveredChanged: tab.refreshPresetTip()
      }
    }

    // Overwriting the loaded preset is the header's confirmation action, not a
    // control in the preset menu. A dirty save has no frame: only its icon is
    // lit. The first press arms the filled accent button, and the second writes
    // the working curve over that same file. Right-click discards the edits.
    Button {
      id: presetSaveButton

      readonly property bool usable: tab.powered && tab.preset !== ""
        && tab.presetDirty
      readonly property bool armed: tab.presetSaveArmed
      readonly property string reason: !tab.powered
        ? "Turn on the equalizer to save this curve"
        : (tab.preset === ""
          ? "Open the preset list to save this curve"
          : (!tab.presetDirty ? "No changes to save"
            : (presetSaveButton.armed ? "Press one more time to save"
              : "Save changes to " + tab.preset + "; right-click to revert")))

      // The pointer can already be over the button when an edit makes it
      // usable, and can stay there when the first press arms it. Re-read the
      // live reason instead of relying only on hoveredChanged, so the tooltip
      // appears and updates without leaving the button.
      function refreshTip() {
        if (tab.mixerRef === null || tab.mixerRef === undefined) return
        if (presetSaveHover === null || presetSaveHover === undefined) return
        if (presetSaveHover.hovered === true && presetSaveButton.enabled === true
            && presetSaveButton.reason !== "") {
          tab.mixerRef.showTip(presetSaveButton, presetSaveButton.reason)
        } else {
          tab.mixerRef.hideTip(presetSaveButton)
        }
      }
      onReasonChanged: presetSaveButton.refreshTip()

      Accessible.role: Accessible.Button
      Accessible.name: !presetSaveButton.usable ? "Save preset"
        : (presetSaveButton.armed
          ? "Confirm overwrite preset " + tab.preset
          : "Overwrite preset " + tab.preset)
      // The reason already distinguishes off, no preset, clean and armed;
      // expose it where the disabled button cannot raise a hover bubble.
      Accessible.description: presetSaveButton.reason
      label: ""
      icon: ""
      variant: presetSaveButton.armed ? "primary" : "ghost"
      accentColor: Ui.solid("accent")
      // A disabled action is not a keyboard stop either: Save and Reset only
      // enter the chain while they can actually do something.
      tabStop: presetSaveButton.usable
      padH: 0
      enabled: presetSaveButton.usable
      onClicked: {
        tab.releaseInputFocus()
        tab.requestPresetSave()
      }
      Layout.preferredWidth: tab.controlHeight
      Layout.preferredHeight: tab.controlHeight
      Layout.alignment: Qt.AlignVCenter

      TapHandler {
        acceptedButtons: Qt.RightButton
        onTapped: tab.requestPresetRevert()
      }

      HoverHandler {
        id: presetSaveHover

        onHoveredChanged: presetSaveButton.refreshTip()
      }

      Icon {
        anchors.centerIn: parent
        z: 2
        name: "save"
        colorKey: presetSaveButton.armed ? "background_0"
          : (presetSaveButton.usable ? "accent" : "foreground_0")
        size: 15
      }
    }

    // A faint rule divides the preset file actions from the curve actions.
    // It is only a visual break; it takes no pointer or keyboard input.
    Item {
      Layout.preferredWidth: 1
      Layout.preferredHeight: tab.controlHeight
      Layout.alignment: Qt.AlignVCenter

      Rectangle {
        anchors.centerIn: parent
        width: 1
        height: Math.round(parent.height * 0.55)
        color: Ui.tint("foreground_1", 0.18)
      }
    }

    // The reset action, filled red: a whole ladder is a lot of dialling to undo
    // by hand, and the warning colour says this throws it away. It uses the
    // power switch's filled silhouette so the two ends of the row read as the
    // same kind of control. Inert when the EQ is off and when the curve is
    // already flat; Button supplies the muted ink.
    Button {
      id: flatButton

      readonly property bool usable: tab.powered && !tab.flat

      Accessible.role: Accessible.Button
      Accessible.name: "Reset the equalizer to flat"
      variant: "primary"
      accentColor: Ui.solid("red")
      label: ""
      tabStop: flatButton.usable
      padH: 0
      enabled: flatButton.usable
      onClicked: {
        // Reset is the whole ladder, not just its values: the band that was
        // selected before the press would otherwise keep the header fields
        // live over a flat curve. The clear drops every pointer, the header
        // fields and their keyboard focus, so no bar is left wearing the
        // active outline after the reset.
        tab.clearBandSelection()
        tab.flatRequested()
      }
      Layout.preferredWidth: tab.controlHeight
      Layout.preferredHeight: tab.controlHeight
      Layout.alignment: Qt.AlignVCenter

      Icon {
        anchors.centerIn: parent
        z: 2
        name: "update"
        colorKey: "background_0"
        size: 16
      }
    }

    // The filter's gate, and the last control on the row. A push button rather
    // than a switch: pressed is a command ("turn it on/off"). It keeps the
    // same filled silhouette as Reset and dims when off, so the two generic
    // actions read as one pair. It is a real filter bypass, not a visual one:
    // off unlinks the smart filter and returns the streams to the physical
    // device. The glyph is drawn rather than set through `Button.icon`: that
    // slot takes a URL, and a bare theme name there would decode as nothing.
    Button {
      id: powerButton

      variant: "primary"
      label: ""
      Accessible.role: Accessible.Button
      Accessible.name: tab.powered ? "Turn the equalizer off" : "Turn the equalizer on"
      padH: 0
      // The fill is permanent; off is the same button dimmed, not a different
      // outline control. The button stays interactive so it can turn back on.
      opacity: tab.powered ? 1 : 0.45
      // With the ladder disabled, this is the only keyboard stop that can
      // turn the filter back on. The focus ring stays: the filled silhouette
      // shows on/off, not whether the keyboard is here.
      tabStop: true
      onClicked: {
        tab.releaseInputFocus()
        tab.powerToggled()
      }
      Layout.preferredWidth: tab.controlHeight
      Layout.preferredHeight: tab.controlHeight
      Layout.alignment: Qt.AlignVCenter

      Icon {
        anchors.centerIn: parent
        z: 2
        name: "power"
        colorKey: "background_0"
        size: 14
      }
    }
  }

  Item {
    id: plot

    anchors.left: parent.left
    anchors.leftMargin: Ui.outerPad
    anchors.right: parent.right
    anchors.rightMargin: Ui.outerPad
    anchors.top: header.bottom
    anchors.topMargin: Ui.l
    anchors.bottom: labels.top
    anchors.bottomMargin: Ui.s
    opacity: tab.powered ? 1 : 0.35
    Behavior on opacity {
      enabled: MotionPolicy.enabled
      NumberAnimation { duration: Ui.fastMs }
    }
    // Dropping the plot out of the enabled tree disables every band's press,
    // wheel and key handlers in one place. The guard below still owns the
    // pointer, so a press there releases the text-field focus.
    enabled: tab.powered

    // The one reference every band is compared against. Drawn under the faders
    // so a fill crosses it rather than being cut by it.
    Rectangle {
      y: Math.round(parent.height / 2)
      width: parent.width
      height: 1
      color: Ui.tint("foreground_1", 0.2)
    }

    Repeater {
      id: bandRepeater

      model: tab.active ? tab.shownBands : 0

      delegate: EqualizerBand {
        required property int index

        x: index * tab.cellWidth
        width: tab.cellWidth
        height: plot.height
        enabled: tab.powered
        gain: index < tab.gains.length ? tab.gains[index] : 0
        active: tab.activeIndex === index
        selected: tab.selectedIndex === index
        frequencyLabel: Model.frequencyName(tab.frequencyAt(index))
        minimum: Model.minimum
        maximum: Model.maximum
        step: Model.step

        onHoveredChanged: {
          if (hovered) tab.hoverBand(index)
          else tab.leaveBand(index)
        }
        onMoved: function(value) {
          tab.selectBand(index)
          tab.gainMoved(index, value)
        }
        onActivated: {
          tab.releaseInputFocus()
          tab.selectBand(index)
        }
        onNextRequested: tab.focusBandRelative(index, 1)
        onPreviousRequested: tab.focusBandRelative(index, -1)
        onResetRequested: {
          tab.releaseInputFocus()
          tab.selectBand(index)
          tab.resetBand(index)
        }
        onDeselectRequested: tab.clearBandSelection()
      }
    }

    // Leaving the ladder hands the highlight back to the band an explicit
    // gesture chose, or clears it when nothing was chosen. Hover is a preview
    // along the way; the click's band is what the pointer finds again when it
    // returns.
    HoverHandler {
      onHoveredChanged: {
        if (hovered) return
        tab.hoveredIndex = -1
        tab.restoreSelection()
      }
    }
  }

  // Every band prints its centre and unit on one line - "16Hz", "1.25KHz" -
  // under the bar it belongs to. At 32 bands the axis needs the room the wider
  // window gives it; a single row is read as a scale, two staggered rows read
  // as two scales. No space between the number and its unit keeps "12.5KHz"
  // inside one cell.
  Item {
    id: labels

    anchors.left: plot.left
    anchors.right: plot.right
    anchors.bottom: parent.bottom
    anchors.bottomMargin: Ui.s
    // The text alone marks a modified band by its accent color. Keeping the
    // box to one line and a small gap moves the frequency print up close to
    // the bars, with no overline left between them.
    height: tab.labelFontSize + 4
    opacity: tab.powered ? 1 : 0.35
    Behavior on opacity {
      enabled: MotionPolicy.enabled
      NumberAnimation { duration: Ui.fastMs }
    }

    Repeater {
      model: tab.active ? tab.shownBands : 0

      delegate: Item {
        id: tick

        required property int index

        // A band is modified when its gain leaves the centre detent, its
        // centre leaves the ISO ladder, or its Q leaves the spacing default.
        // The frequency print and the overline read this one state, so the
        // neutral style returns only when all three values are back at their
        // defaults.
        readonly property real storedGain: tick.index < tab.gains.length
          ? Number(tab.gains[tick.index]) : 0
        readonly property bool gainModified: isFinite(tick.storedGain)
          && Math.abs(tick.storedGain) >= 0.001
        readonly property real defaultFrequency: tab.defaultFrequencies[tick.index] === undefined
          ? 0 : Number(tab.defaultFrequencies[tick.index])
        readonly property bool frequencyModified: Math.abs(tab.frequencyAt(tick.index)
          - tick.defaultFrequency) >= 0.001
        readonly property real defaultQuality: tab.defaultQualities[tick.index] === undefined
          ? 0 : Number(tab.defaultQualities[tick.index])
        readonly property bool qualityModified: Math.abs(tab.qualityAt(tick.index)
          - tick.defaultQuality) >= 0.001
        readonly property bool modified: tick.gainModified || tick.frequencyModified
          || tick.qualityModified

        x: index * tab.cellWidth
        width: tab.cellWidth
        height: labels.height

        Title {
          id: tickLabel

          anchors.left: parent.left
          anchors.right: parent.right
          anchors.top: parent.top
          anchors.topMargin: 1
          horizontalAlignment: Text.AlignHCenter
          level: 4
          color: tick.modified ? Ui.solid("accent") : Ui.tint("foreground_1", 0.5)
          // Restoring the band returns its label to the quiet foreground;
          // fade that swap instead of snapping the whole row of labels.
          Behavior on color {
            enabled: MotionPolicy.enabled
            ColorAnim {}
          }
          font.pixelSize: tab.labelFontSize
          // A hair tighter than the body face. "12.5KHz" is the widest print
          // the ISO table produces; this is what keeps it inside a 1240px
          // window's 36.6px cell instead of touching its neighbour. A panel
          // narrower than that floor still gets an axis rather than overlapping
          // labels, so the cell elides at its right edge.
          font.letterSpacing: -0.3
          elide: Text.ElideRight
          text: Model.frequencyName(tab.frequencyAt(tick.index))
        }
      }
    }
  }

  // The entire plotting area is one refusal when the EQ is off: dimmed by the
  // opacity above and covered by a single pointer target that prevents every
  // press from reaching a band. It covers the labels too, because they are the
  // same readout.
  MouseArea {
    id: barsGuard

    anchors.left: plot.left
    anchors.right: plot.right
    anchors.top: plot.top
    anchors.bottom: labels.bottom
    visible: !tab.powered
    enabled: visible
    acceptedButtons: Qt.AllButtons
    onPressed: tab.releaseInputFocus()
  }

  // A one-press arm is a transient prompt, not a mode. Three seconds without
  // the confirming press returns every preset delete/save button to rest.
  Timer {
    id: presetConfirmTimer

    interval: 3000
    repeat: false
    onTriggered: tab.cancelPresetConfirmations()
  }

  // While an arm is pending, Escape cancels that arm instead of closing the
  // menu or the mixer. Once it has expired this shortcut disables itself and
  // the window's own Escape behavior is back.
  Shortcut {
    sequence: "Escape"
    enabled: tab.active
      && (tab.presetSaveArmed || tab.presetRowDeleteName !== "")
    onActivated: tab.cancelPresetConfirmations()
  }

  // The preset list and naming field. The scrim is a sibling below the panel so
  // a click anywhere outside retires the menu without first reaching a fader;
  // the panel is above it so its own list, field and buttons remain live.
  MouseArea {
    id: presetScrim

    anchors.fill: parent
    z: 20
    visible: tab.presetMenuOpen
    enabled: visible
    acceptedButtons: Qt.AllButtons
    onClicked: tab.closePresetMenu()
  }

  // A focus scope, not a plain panel: the search field takes the caret when
  // the menu appears, and Escape closes the menu without the window's own
  // Escape handler running first. The surface below is only the background.
  FocusScope {
    id: presetMenu

    readonly property real panelWidth: Math.min(300, Math.max(220, tab.width - 2 * Ui.s))
    // The header is laid out after this overlay is built, and mapToItem() is
    // not a bindable dependency. Read the two boxes' own geometry so the
    // panel follows the chip when the row settles or the window resizes.
    readonly property real anchorX: header.x + presetControl.x + presetControl.width
    readonly property real anchorY: header.y + presetControl.y + presetControl.height + Ui.s
    readonly property real maxHeight: Math.max(0, Math.min(330, tab.height - 2 * Ui.s))

    z: 21
    visible: tab.presetMenuOpen
    width: panelWidth
    height: Math.min(maxHeight, presetColumn.implicitHeight + 2 * Ui.s)
    // Right-align under the chip, then hold inside the tab. A menu wider than
    // the chip grows leftward, which keeps its right edge on the control that
    // opened it instead of escaping the window.
    x: Math.max(Ui.s, Math.min(tab.width - width - Ui.s, anchorX - width))
    y: Math.max(Ui.s, Math.min(tab.height - height - Ui.s, anchorY))
    focus: true

    Rectangle {
      anchors.fill: parent
      radius: RoundingPolicy.radius
      color: Ui.solid("background_1")
      border.width: 1
      // The menu is the open state of the preset button, so it wears the same
      // accent edge as the button that opened it rather than a faint tint.
      border.color: Theme.color("accent")
      clip: true
    }

    // The panel is a surface of its own. Without this, a press or hover in the
    // gaps between rows reached the scrim and the faders underneath, and the
    // pointer could pick up a bar behind the open menu. Clicks on the blank
    // area keep keyboard focus here as well.
    MouseArea {
      anchors.fill: parent
      hoverEnabled: true
      acceptedButtons: Qt.AllButtons
      preventStealing: true
      onPressed: function(mouse) {
        mouse.accepted = true
        presetMenu.forceActiveFocus()
      }
      onWheel: function(wheel) {
        wheel.accepted = true
      }
    }

    Keys.onEscapePressed: function(event) {
      event.accepted = true
      tab.closePresetMenu()
    }

    Column {
      id: presetColumn

      anchors.top: parent.top
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.margins: Ui.s
      spacing: Ui.s

      // The search takes the title's place and gives the panel its extra
      // height; the list below keeps its full four-row viewport.
      InputField {
        id: presetSearchField

        width: parent.width
        height: tab.controlHeight
        placeholder: "Search presets"
        inputRole: "search"
        value: tab.presetSearch
        fontSize: Ui.fontS
        basePadding: 8
        onEdited: tab.presetSearch = text
        onAccepted: tab.activateFirstPreset()
        onEscaped: tab.closePresetMenu()
      }

      // Local Flickable, not the shared List: this list is pointer-only
      // by design and its keyboard route is the search field above, which
      // owns focus on open and Enter (activateFirstPreset: the first
      // usable row). A List cursor would need that field to route
      // Up/Down/Enter to the list while staying focused (forwardNavigation
      // also traps Tab, which reaches the save-name field below), would
      // re-seat after every keystroke's model reset (presetResults is a
      // fresh array per filter character), and would paint a cursor bar
      // over a surface that has never had one - a second highlight beside
      // the loaded preset's accent row. Rows also carry favorite/delete
      // sub-buttons over their click area and variable 28/42px heights
      // for invalid files, whose mouse click must still explain itself
      // while keyboard selection must skip them. The ScrollBar below
      // keeps its manual y for the same nested-column reason either way:
      // the bar is a sibling of this column, not of the list.
      Flickable {
        id: presetList

        readonly property int visibleRows: 4
        readonly property int rowHeight: 28
        readonly property int rowGap: Math.round(Ui.s / 2)
        readonly property int rowFavoriteSize: 22
        readonly property int rowDeleteSize: 22
        readonly property int rowActionGap: 2
        // Reserved for the accent thumb at the panel's right edge.
        readonly property int scrollGutter: 8
        // Exactly four standard rows fit before the list scrolls. The height
        // includes the three gaps so the fourth row is not clipped.
        readonly property int rowsHeight: visibleRows * rowHeight
          + (visibleRows - 1) * rowGap

        width: parent.width - scrollGutter
        height: Math.min(rowsHeight, presetListColumn.implicitHeight)
        contentHeight: presetListColumn.implicitHeight
        clip: true
        boundsBehavior: Flickable.StopAtBounds

        Column {
          id: presetListColumn

          width: presetList.width
          // A small gap separates every row, including the invalid ones, so the
          // list reads as a stack of rows rather than one solid block.
          spacing: presetList.rowGap

          Repeater {
            model: tab.presetResults

            delegate: Rectangle {
              id: presetRow

              required property var modelData

              readonly property bool current: presetRow.modelData.name === tab.preset
              readonly property bool usable: presetRow.modelData.valid === true

              width: presetList.width
              height: presetRow.usable ? presetList.rowHeight : 42
              radius: RoundingPolicy.radius
              // Every row carries the same faint ground, brightened under the
              // pointer; the selected preset keeps its stronger accent wash.
              color: presetRow.current ? Ui.tint("accent", 0.16)
                : rowMouse.containsMouse ? Ui.tint("foreground_1", 0.09)
                : Ui.tint("foreground_1", 0.045)

              Column {
                anchors.left: parent.left
                anchors.leftMargin: Ui.s
                anchors.right: parent.right
                anchors.rightMargin: Ui.s + presetList.rowFavoriteSize
                  + presetList.rowDeleteSize + presetList.rowActionGap
                anchors.verticalCenter: parent.verticalCenter
                spacing: 0

                ScrollLabel {
                  width: parent.width
                  level: 3
                  // Kept explicit at the former default so flipping
                  // ScrollLabel's default moves no existing label.
                  opticalCenter: true
                  text: presetRow.modelData.name
                  color: presetRow.current ? Theme.color("accent")
                    : (presetRow.usable ? Ui.solid("foreground_1")
                      : Ui.tint("foreground_1", 0.55))
                  fontBold: presetRow.current
                  scrolling: rowMouse.containsMouse
                }

                Title {
                  width: parent.width
                  visible: !presetRow.usable
                  level: 4
                  text: presetRow.modelData.reason
                  color: Ui.solid("yellow")
                  elide: Text.ElideRight
                }
              }

              MouseArea {
                id: rowMouse

                anchors.fill: parent
                hoverEnabled: true
                cursorShape: presetRow.usable ? Qt.PointingHandCursor : Qt.ArrowCursor
                onClicked: {
                  if (!presetRow.usable) {
                    // A broken file cannot be loaded, and the menu no longer
                    // overwrites files. Leave its name alone and say why this
                    // row cannot become the next save.
                    tab.presetNotice = "This file is invalid; delete it to reuse its name"
                    return
                  }
                  tab.presetSelected(presetRow.modelData.name)
                  tab.closePresetMenu()
                }
              }

              // The favorite sits immediately before delete. It is a list
              // action, so it does not load or change the curve; the filled
              // yellow star is the saved favorite, the outline star is not.
              Button {
                id: rowFavoriteButton

                readonly property bool favorite: tab.isFavorite(presetRow.modelData.name)
                readonly property string reason: rowFavoriteButton.favorite
                  ? "Remove " + presetRow.modelData.name + " from favorites"
                  : "Add " + presetRow.modelData.name + " to favorites"

                z: 2
                width: presetList.rowFavoriteSize
                height: presetList.rowFavoriteSize
                anchors.right: rowDeleteButton.left
                anchors.rightMargin: presetList.rowActionGap
                anchors.verticalCenter: parent.verticalCenter
                label: ""
                icon: ""
                variant: "ghost"
                focusRing: false
                padH: 0
                enabled: presetRow.usable
                onClicked: tab.presetFavoriteToggled(presetRow.modelData.name)
                Accessible.role: Accessible.Button
                Accessible.name: rowFavoriteButton.reason

                HoverHandler {
                  onHoveredChanged: {
                    if (tab.mixerRef === null || tab.mixerRef === undefined) return
                    if (hovered) tab.mixerRef.showTip(rowFavoriteButton, rowFavoriteButton.reason)
                    else tab.mixerRef.hideTip(rowFavoriteButton)
                  }
                }

                Icon {
                  anchors.centerIn: parent
                  z: 2
                  name: rowFavoriteButton.favorite ? "star-filled" : "star"
                  colorKey: rowFavoriteButton.favorite ? "yellow" : "foreground_1"
                  size: 14
                }
              }

              // The per-row delete sits above the row's select area, so its
              // press removes this file without first loading it. The first
              // press arms the red confirmation; the second removes the file.
              Button {
                id: rowDeleteButton

                readonly property bool armed: tab.presetRowDeleteName === presetRow.modelData.name
                readonly property string reason: "Delete preset " + presetRow.modelData.name

                z: 2
                width: presetList.rowDeleteSize
                height: presetList.rowDeleteSize
                anchors.right: parent.right
                anchors.rightMargin: Math.round((presetList.rowHeight - width) / 2)
                anchors.verticalCenter: parent.verticalCenter
                label: ""
                icon: ""
                variant: rowDeleteButton.armed ? "primary" : "outline"
                accentColor: Ui.solid("red")
                focusRing: false
                padH: 0
                onClicked: tab.requestPresetRowDelete(presetRow.modelData.name)
                Accessible.role: Accessible.Button
                Accessible.name: rowDeleteButton.armed
                  ? "Confirm delete preset " + presetRow.modelData.name
                  : rowDeleteButton.reason

                HoverHandler {
                  onHoveredChanged: {
                    if (tab.mixerRef === null || tab.mixerRef === undefined) return
                    if (hovered) tab.mixerRef.showTip(rowDeleteButton, rowDeleteButton.reason)
                    else tab.mixerRef.hideTip(rowDeleteButton)
                  }
                }

                Icon {
                  anchors.centerIn: parent
                  z: 2
                  name: "remove"
                  colorKey: rowDeleteButton.armed ? "background_0" : "red"
                  size: 13
                }
              }

              Accessible.role: Accessible.MenuItem
              Accessible.name: presetRow.modelData.name
              Accessible.description: presetRow.usable ? ""
                : "invalid: " + presetRow.modelData.reason
            }
          }
        }
      }

      Title {
        width: parent.width
        visible: tab.presetResults.length === 0
        level: 4
        text: tab.presetEmptyText
        color: Ui.tint("foreground_1", 0.55)
        elide: Text.ElideRight
      }

      Divider {
        width: parent.width
      }

      RowLayout {
        width: parent.width
        spacing: Ui.s

        InputField {
          id: presetNameField

          Layout.fillWidth: true
          Layout.preferredHeight: tab.controlHeight
          placeholder: "New preset name"
          value: tab.presetSaveName
          fontSize: Ui.fontS
          basePadding: 8
          clearable: false
          input.maximumLength: Model.presetMaxNameLength + 5
          onEdited: function(text) {
            tab.presetSaveName = text
            tab.presetNotice = ""
          }
          onAccepted: tab.commitPresetSave()
          onEscaped: tab.closePresetMenu()
        }

        // This is the new-file path only. The loaded preset's overwrite is
        // the header Save's second press; an existing name is refused here.
        Button {
          label: tab.presetSaveAction
          variant: "primary"
          focusRing: false
          enabled: tab.presetSaveId !== "" && !tab.presetSaveNameTaken
          Layout.preferredWidth: 88
          Layout.preferredHeight: tab.controlHeight
          onClicked: tab.commitPresetSave()
          Accessible.name: "Save preset as " + tab.presetSaveName
        }
      }

      Title {
        width: parent.width
        visible: tab.presetMessage !== ""
        level: 4
        text: tab.presetMessage
        color: Ui.solid("yellow")
        wrapMode: Text.WordWrap
        maximumLineCount: 2
        elide: Text.ElideRight
      }
    }

    // The thumb sits in the gutter the list gave up, not over the row text.
    ScrollBar {
      flickable: presetList

      anchors.right: parent.right
      anchors.rightMargin: Ui.s + 2
      // The bar is a sibling of the preset column, not of the Flickable
      // nested inside it, so follow the list's geometry directly.
      y: presetColumn.y + presetList.y
      height: presetList.height
      thickness: 2
      minThumb: 12
      radius: 1
      autoHide: false
      thumbColor: Ui.solid("accent")
    }
  }
}
