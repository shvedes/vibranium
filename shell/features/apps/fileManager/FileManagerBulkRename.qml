pragma ComponentBehavior: Bound

import QtQuick
import qs.common
import qs.features.apps.fileManager

// Native bulk rename surface.
//
// The dialog owns only presentation state: the rule stack, the sort order, the
// live preview and the exclusion set. Every name it shows comes from the
// backend's transformation engine, and Rename sends that same rule list back
// with the preview digest, so the plan the user reviewed is the plan that
// executes. Entries are addressed by pathKey; a display name is never sent as
// a rename target.
FocusScope {
  id: dialog

  property bool opened: false
  property real reveal: 0
  property string rootPath: ""
  property string rootKey: ""
  // Selected identities (pathKeys). Empty means every immediate child of the
  // folder, filtered by `applyTo`.
  property var selectionKeys: []
  property bool showHidden: false
  property string applyTo: "both"
  property string sort: "name"
  property string filterText: ""
  property double stamp: 0
  property string plan: ""
  property var entries: []
  property var summary: ({})
  property var excludedKeys: ({})
  property int previewGeneration: 0
  property bool previewing: false
  property bool running: false
  property int renameId: 0
  property string errorText: ""
  property int ruleMenuIndex: -1
  property Item ruleMenuAnchor: null
  property Item sortMenuAnchor: null
  property real cardWidth: 980
  property real cardHeight: 640
  // The preview never trades below this while the window has room: adding
  // rules grows the card instead of squeezing the list.
  readonly property int previewFloor: 240

  // How much of the rule stack the card can show without taking the preview
  // below its floor. Four rows are the most; in a short window the stack
  // yields and scrolls instead of pushing the Preview out of the card.
  readonly property real ruleViewportCap: {
    const unit = ruleReorder.unit
    const chrome = headingBlock.height + footerBlock.height
      + 3 * layout.spacing
      + 2 * Ui.m + rulesHeadingRow.height + layout.spacing
    return Math.max(unit, Math.min(4 * unit - ruleReorder.rowGap,
      layout.height - chrome - dialog.previewFloor))
  }

  // One tooltip owns the whole surface. A ToolTip declared inside a row
  // delegate reparents itself onto the window while that delegate is still
  // being built, and on this Qt build the delegate's next sibling then never
  // paints - that is how the preview rows lost their names and the rule type
  // field disappeared. A single bubble anchored to the row under the pointer
  // keeps every delegate free of tooltips: one instance, no reparenting out of
  // a row, and the anchor is released with the hover.
  property Item tipAnchor: null
  property string tipText: ""
  property string tipSide: "right"
  // Where the pointer is, in this surface's coordinates. The preview rows
  // anchor their hint here instead of to the row: a row is nearly the whole
  // dialog wide, so a bubble hung off its edge sits far from the pointer or
  // outside the window. The bubble follows the cursor and the shared placement
  // engine keeps it inside the window.
  property real tipX: 0
  property real tipY: 0

  // A hint about the thing under the pointer. `item` and the local point are
  // mapped into the surface, so the anchor moves with the row while it scrolls.
  function tipAt(item, localX, localY, text) {
    if (item === null || item === undefined || text === null
        || text === undefined || String(text) === "") {
      dialog.clearTip()
      return
    }
    const point = item.mapToItem(dialog, localX, localY)
    dialog.tipX = point.x
    dialog.tipY = point.y
    dialog.tipText = String(text)
    dialog.tipSide = "top"
    dialog.tipAnchor = tipCursor
  }

  // The bubble only shows while its anchor is real. A row destroyed by a
  // preview refresh would otherwise place the bubble at the surface origin for
  // the frames before the hover clears; the pointer anchor always qualifies.
  function tipReady() {
    const anchor = dialog.tipAnchor
    if (anchor === null || anchor === undefined) return false
    if (anchor === tipCursor) return true
    return anchor.visible === true && anchor.window !== null
  }

  function setTip(anchor, text, side) {
    if (anchor === null || anchor === undefined || text === null
        || text === undefined || String(text) === "") {
      dialog.clearTip()
      return
    }
    dialog.tipAnchor = anchor
    dialog.tipText = String(text)
    dialog.tipSide = side === undefined ? "right" : side
  }

  function clearTip() {
    dialog.tipAnchor = null
    dialog.tipText = ""
  }

  // A press on the surface's own empty space hands focus back to the dialog,
  // so an active Find or filter field can be let go without clicking another
  // control. The focused child is cleared first: a FocusScope that already
  // reports active focus for that child will not take the focus away from it
  // on its own, and forceActiveFocus alone then leaves the field armed.
  // Exposed as a function: the surface MouseArea is the only caller, and the
  // behavior is checkable without synthesizing a pointer event.
  function releaseFieldFocus() {
    const win = dialog.Window.window
    const focused = win !== null && win !== undefined ? win.activeFocusItem : null
    if (focused !== null && focused !== undefined && focused !== dialog)
      focused.focus = false
    dialog.forceActiveFocus()
  }

  readonly property var visibleEntries: {
    const needle = dialog.filterText.trim().toLowerCase()
    if (needle === "") return dialog.entries
    return dialog.entries.filter(entry =>
      String(entry?.original ?? "").toLowerCase().indexOf(needle) >= 0
      || String(entry?.proposed ?? "").toLowerCase().indexOf(needle) >= 0)
  }
  readonly property int visibleCount: dialog.visibleEntries.length
  readonly property int totalCount: dialog.entries.length
  readonly property var allVisibleIncluded: {
    for (const entry of dialog.visibleEntries) {
      // Protected, no-access and unchanged rows are not selectable, so they
      // neither satisfy nor veto select-all.
      if (entry.status === "protected" || entry.status === "inaccessible"
          || entry.status === "unchanged") continue
      if (entry.included !== true) return false
    }
    return true
  }
  readonly property string folderName: {
    const parts = String(dialog.rootPath).split('/').filter(part => part !== "")
    return parts.length > 0 ? parts[parts.length - 1] : "/"
  }
  readonly property int titleCount: dialog.selectionKeys.length
  readonly property bool folderMode: dialog.titleCount === 0
  // The contextual value names what is actually being renamed: the folder's
  // own basename in current-directory mode, the selection count otherwise.
  // Never a generic placeholder, never the whole path.
  readonly property string titleContext: dialog.folderMode
    ? dialog.folderName
    : dialog.titleCount + (dialog.titleCount === 1 ? " item" : " items")
  readonly property string titleHtml: "Bulk Rename (<font color=\""
    + Theme.color("accent") + "\">" + dialog._escape(dialog.titleContext)
    + "</font>)"

  property ListModel ruleModel: ListModel {}

  signal closed()
  signal completed(int renamed, string token, string rootPath)
  signal activationRequested()

  component RuleToggle: Item {
    id: toggle

    property bool checked: false
    property string label: ""
    // What the chip means. Shown through the surface's single tooltip, never
    // through a bubble declared in this row.
    property string hint: ""
    signal toggled()

    width: content.implicitWidth
    height: 30

    HoverHandler {
      id: toggleHover

      onHoveredChanged: {
        if (hovered && toggle.hint !== "") dialog.setTip(toggle, toggle.hint, "bottom")
        else if (dialog.tipAnchor === toggle) dialog.clearTip()
      }
    }

    Row {
      id: content
      anchors.centerIn: parent
      spacing: 4
      CheckBox { checked: toggle.checked }
      Text {
        anchors.verticalCenter: parent.verticalCenter
        text: toggle.label
        color: Ui.tint("foreground_1", 0.65)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontXs
        textFormat: Text.PlainText
      }
    }
    MouseArea {
      anchors.fill: parent
      cursorShape: Qt.PointingHandCursor
      onClicked: toggle.toggled()
    }
  }

  readonly property var ruleTypes: [
    { id: "replace", label: "Find and replace" },
    { id: "prefix", label: "Add prefix" },
    { id: "suffix", label: "Add suffix" },
    { id: "insert", label: "Insert characters" },
    { id: "remove", label: "Remove characters" },
    { id: "numbering", label: "Numbering" },
    { id: "template", label: "Filename template" },
    { id: "case", label: "Change case" },
    { id: "whitespace", label: "Normalize whitespace" },
    { id: "extension", label: "Change extension" }
  ]
  readonly property var sortOptions: [
    { id: "name", label: "Name (A -> Z)" },
    { id: "nameDesc", label: "Name (Z -> A)" },
    { id: "modified", label: "Modified (oldest first)" },
    { id: "modifiedDesc", label: "Modified (newest first)" },
    { id: "size", label: "Size (smallest first)" },
    { id: "sizeDesc", label: "Size (largest first)" }
  ]

  readonly property int conflictCount: Number(dialog.summary.conflicts ?? 0)
  readonly property int changedCount: Number(dialog.summary.changed ?? 0)
  readonly property bool truncated: dialog.summary.truncated === true
  readonly property bool canSubmit: dialog.opened && !dialog.running
    && dialog.plan !== "" && dialog.changedCount > 0 && dialog.conflictCount === 0
    && !dialog.truncated
  readonly property var ruleTypeEntries: dialog.ruleTypes.map(option => ({
    id: option.id, label: option.label
  }))
  readonly property string ruleMenuCurrent: {
    if (dialog.ruleMenuIndex < 0 || dialog.ruleMenuIndex >= dialog.ruleModel.count) return ""
    return String(dialog.ruleModel.get(dialog.ruleMenuIndex).type ?? "")
  }
  readonly property var sortEntries: dialog.sortOptions.map(option => ({
    id: option.id, label: option.label
  }))
  readonly property var ruleRows: {
    void dialog.ruleModel.count
    const rows = []
    for (let i = 0; i < dialog.ruleModel.count; i++) rows.push(i)
    return rows
  }
  readonly property string renameLabel: dialog.running ? "Renaming\u2026"
    : dialog.changedCount === 1 ? "Rename 1 item"
    : dialog.changedCount > 1 ? "Rename " + dialog.changedCount + " items" : "Rename"
  readonly property string sortLabel: {
    const option = dialog.sortOptions.find(item => item.id === dialog.sort)
    return option !== undefined ? option.label : dialog.sortOptions[0].label
  }

  visible: dialog.opened || dialog.reveal > 0.001
  focus: dialog.visible

  Behavior on reveal {
    enabled: MotionPolicy.enabled
    NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
  }

  function _escape(text) {
    return String(text).replace(/&/g, "&amp;").replace(/</g, "&lt;")
      .replace(/>/g, "&gt;").replace(/\"/g, "&quot;")
  }

  function open(spec) {
    dialog.opened = true
    dialog.reveal = 1
    dialog.rootPath = String(spec.root ?? "")
    dialog.rootKey = String(spec.rootKey ?? "")
    dialog.selectionKeys = Array.isArray(spec.selectionKeys) ? spec.selectionKeys.slice() : []
    dialog.showHidden = spec.showHidden === true
    dialog.applyTo = String(spec.applyTo ?? "both")
    dialog.sort = "name"
    dialog.filterText = ""
    dialog.stamp = Date.now()
    dialog.excludedKeys = ({})
    dialog.errorText = ""
    dialog.running = false
    dialog.renameId = 0
    dialog.plan = ""
    dialog.entries = []
    dialog.summary = ({})
    dialog.cardWidth = Math.min(980, Math.max(560, dialog.width - 64))
    dialog.cardHeight = Math.min(660, Math.max(560, dialog.height - 64))
    dialog.ruleMenuIndex = -1
    dialog.ruleMenuAnchor = null
    dialog.sortMenuAnchor = null
    dialog.ruleModel.clear()
    const stored = dialog._storedRules()
    for (const rule of stored) dialog.ruleModel.append(rule)
    if (dialog.ruleModel.count === 0) dialog.ruleModel.append(dialog._newRule())
    dialog.requestPreview()
    Qt.callLater(function() { dialog.forceActiveFocus() })
  }

  function _storedRules() {
    const source = FileManagerApp.prefs.bulkRenameRules
    if (!Array.isArray(source)) return []
    const known = dialog.ruleTypes.map(item => item.id)
    const out = []
    for (const raw of source.slice(0, 50)) {
      if (raw === null || typeof raw !== "object") continue
      if (!known.includes(String(raw.type))) continue
      const rule = dialog._newRule()
      rule.type = String(raw.type)
      rule.enabled = raw.enabled !== false
      rule.find = String(raw.find ?? "")
      rule.replace = String(raw.replace ?? "")
      rule.regex = raw.regex === true
      rule.caseSensitive = raw.caseSensitive !== false
      rule.all = raw.all !== false
      rule.text = String(raw.text ?? "")
      rule.position = Math.trunc(Number(raw.position) || 0)
      rule.count = Math.trunc(Number(raw.count) || 0)
      rule.start = Math.trunc(Number(raw.start) || 1)
      rule.step = Math.trunc(Number(raw.step) || 1)
      rule.padding = Math.trunc(Number(raw.padding) || 0)
      rule.place = String(raw.place ?? "suffix")
      rule.pattern = String(raw.pattern ?? "")
      rule.mode = String(raw.mode ?? "lower")
      out.push(rule)
    }
    return out
  }

  function _saveRules() {
    FileManagerApp.setPref("bulkRenameRules", dialog.serializedRules())
  }

  function openRuleMenu(index, anchor) {
    if (index < 0 || index >= dialog.ruleModel.count) return
    dialog.ruleMenuIndex = index
    dialog.ruleMenuAnchor = anchor
    ruleTypeDropdown.show(anchor)
  }

  function openSortMenu(anchor) {
    dialog.sortMenuAnchor = anchor
    sortDropdown.show(anchor)
  }

  // Select-all applies to the rows the filter is showing. Protected and
  // no-access rows are already excluded natively and stay excluded; the
  // checkbox therefore never promises them.
  function toggleAllVisible() {
    const select = !dialog.allVisibleIncluded
    const next = Object.assign({}, dialog.excludedKeys)
    for (const entry of dialog.visibleEntries) {
      if (entry.status === "protected" || entry.status === "inaccessible"
          || entry.status === "unchanged") continue
      const key = String(entry.pathKey ?? "")
      if (key === "") continue
      if (select) delete next[key]
      else next[key] = true
    }
    dialog.excludedKeys = next
    dialog.requestPreview()
  }

  function close() {
    if (!dialog.opened) return
    if (rulesSaveTimer.running) {
      rulesSaveTimer.stop()
      dialog._saveRules()
    }
    dialog.opened = false
    dialog.reveal = 0
    dialog.previewGeneration += 1
    dialog.closed()
  }

  function _newRule() {
    return {
      type: "replace", enabled: true, find: "", replace: "", regex: false,
      caseSensitive: true, all: true, text: "", position: 0, count: 1,
      start: 1, step: 1, padding: 3, place: "suffix", pattern: "{name}-{n}",
      mode: "lower"
    }
  }

  function addRule() {
    dialog.ruleModel.append(dialog._newRule())
    dialog.rulesChanged()
    Qt.callLater(dialog._fitCard)
  }

  // Keep the preview's floor when a rule row is added: the extra row is taken
  // from the window, not from the list. The card still never exceeds the
  // viewport, and an explicit resize of the card is respected afterwards.
  function _fitCard() {
    if (!dialog.opened) return
    const needed = 2 * Ui.l + headingBlock.height + rulesBlock.height
      + footerBlock.height + 3 * layout.spacing + dialog.previewFloor
    const cap = dialog.height - 32
    if (needed <= dialog.cardHeight) return
    dialog.cardHeight = Math.min(needed, cap)
  }

  function removeRule(index) {
    if (index < 0 || index >= dialog.ruleModel.count) return
    dialog.ruleModel.remove(index)
    dialog.rulesChanged()
  }

  function moveRule(index, delta) {
    dialog.moveRuleTo(index, index + delta)
  }

  function moveRuleTo(from, to) {
    if (from < 0 || to < 0 || from >= dialog.ruleModel.count
        || to >= dialog.ruleModel.count || from === to) return
    dialog.ruleModel.move(from, to, 1)
    dialog.rulesChanged()
  }

  function setRuleType(index, type) {
    if (index < 0 || index >= dialog.ruleModel.count) return
    dialog.ruleModel.setProperty(index, "type", type)
    dialog.rulesChanged()
  }

  function ruleLabel(type) {
    const option = dialog.ruleTypes.find(item => item.id === type)
    return option !== undefined ? option.label : "Rule"
  }

  function rulesChanged() {
    dialog.errorText = ""
    // A stale bubble must not survive a rule edit: the row it described is
    // about to be rebuilt, and showing it at the old geometry for a frame is
    // exactly how a hint appeared in front of the Add rule button.
    dialog.clearTip()
    rulesSaveTimer.restart()
    dialog.schedulePreview()
  }

  function serializedRules() {
    const out = []
    for (let i = 0; i < dialog.ruleModel.count; i++) {
      const rule = dialog.ruleModel.get(i)
      out.push({
        type: String(rule.type),
        enabled: rule.enabled === true,
        find: String(rule.find ?? ""),
        replace: String(rule.replace ?? ""),
        regex: rule.regex === true,
        caseSensitive: rule.caseSensitive !== false,
        all: rule.all !== false,
        text: String(rule.text ?? ""),
        position: Number(rule.position) || 0,
        count: Number(rule.count) || 0,
        start: Number(rule.start) || 1,
        step: Number(rule.step) || 1,
        padding: Number(rule.padding) || 0,
        place: String(rule.place ?? "suffix"),
        pattern: String(rule.pattern ?? ""),
        mode: String(rule.mode ?? "lower")
      })
    }
    return out
  }

  function previewArgs() {
    const args = {
      root: dialog.rootPath,
      rules: dialog.serializedRules(),
      sort: dialog.sort,
      showHidden: dialog.showHidden,
      applyTo: dialog.applyTo,
      timestamp: dialog.stamp,
      excluded: Object.keys(dialog.excludedKeys),
      replaceKey: "bulkRenamePreview"
    }
    if (dialog.rootKey !== "") args.rootKey = dialog.rootKey
    if (dialog.selectionKeys.length > 0)
      args.selection = dialog.selectionKeys.map(key => ({ pathKey: String(key) }))
    return args
  }

  function schedulePreview() {
    if (!dialog.opened || dialog.running) return
    previewTimer.restart()
  }

  function requestPreview() {
    if (!dialog.opened || dialog.running) return
    previewTimer.stop()
    dialog.clearTip()
    const generation = ++dialog.previewGeneration
    dialog.previewing = true
    FileManagerBackend.request("bulkRenamePreview", dialog.previewArgs(), result => {
      if (generation !== dialog.previewGeneration) return
      dialog.previewing = false
      dialog.plan = String(result.plan ?? "")
      dialog.entries = Array.isArray(result.entries) ? result.entries : []
      dialog.summary = result.summary && typeof result.summary === "object"
        ? result.summary : ({})
      dialog.errorText = result.summary?.truncated === true
        ? "This folder is too large to rename in one batch." : ""
    }, error => {
      if (generation !== dialog.previewGeneration) return
      dialog.previewing = false
      dialog.plan = ""
      dialog.entries = []
      dialog.summary = ({})
      dialog.errorText = String(error.message ?? "Could not build the preview")
    })
  }

  function toggleEntry(entry) {
    if (!entry || entry.status === "unchanged") return
    const key = String(entry.pathKey ?? "")
    if (key === "") return
    const next = Object.assign({}, dialog.excludedKeys)
    if (next[key] === true) delete next[key]
    else next[key] = true
    dialog.excludedKeys = next
    dialog.requestPreview()
  }

  function setSort(id) {
    if (dialog.sort === id) return
    dialog.sort = id
    dialog.requestPreview()
  }

  function setScope(scope) {
    if (dialog.applyTo === scope) return
    dialog.applyTo = scope
    dialog.excludedKeys = ({})
    dialog.requestPreview()
  }

  function statusColor(status) {
    if (status === "exists" || status === "duplicate" || status === "invalid"
        || status === "unsupported" || status === "protected-target")
      return Ui.solid("red")
    if (status === "excluded" || status === "unchanged"
        || status === "protected" || status === "inaccessible")
      return Ui.tint("foreground_1", 0.45)
    return Ui.solid("accent")
  }

  function statusLabel(entry) {
    if (!entry) return ""
    if (entry.status === "protected") return "Protected"
    if (entry.status === "inaccessible") return "No access"
    if (entry.status === "protected-target") return "Protected"
    if (entry.status === "excluded") return "Excluded"
    if (entry.status === "unchanged") return "Unchanged"
    if (entry.reason) return String(entry.reason)
    return ""
  }

  function tooltipFor(entry) {
    if (!entry) return ""
    if (entry.status === "protected" || entry.status === "inaccessible"
        || entry.status === "protected-target") return String(entry.reason ?? "")
    if (entry.reason) return String(entry.reason)
    return ""
  }

  function rowDimmed(entry) {
    if (!entry) return true
    return entry.included !== true || entry.status === "protected"
      || entry.status === "inaccessible"
  }

  function submit() {
    if (!dialog.canSubmit) return
    dialog.running = true
    dialog.errorText = ""
    const args = dialog.previewArgs()
    args.plan = dialog.plan
    dialog.renameId = FileManagerBackend.mutate("bulkRename", args, result => {
      dialog.running = false
      dialog.renameId = 0
      const cancelled = result.cancelled === true
      const failed = result.failed === true
      if (cancelled || failed) {
        let message = String(result.message
          ?? (cancelled ? "The rename was cancelled." : "The rename did not complete."))
        const remaining = Array.isArray(result.remaining) ? result.remaining : []
        if (remaining.length > 0)
          message += " These temporary names remain: " + remaining.join(", ")
        dialog.errorText = message
        // The folder was rolled back, so the previous plan is no longer a
        // trustworthy description of what is on disk.
        dialog.requestPreview()
        return {
          label: cancelled ? "Bulk rename cancelled" : "Bulk rename failed",
          cancelled: cancelled, failed: true, detail: message
        }
      }
      const renamed = Number(result.renamed ?? 0)
      const token = String(result.undoToken ?? "")
      dialog.completed(renamed, token, dialog.rootPath)
      dialog.close()
      return {
        label: renamed === 1 ? "Renamed 1 item" : "Renamed " + renamed + " items",
        summary: result.summary
      }
    }, error => {
      dialog.running = false
      dialog.renameId = 0
      // Cancellation is a normal outcome, not a failure: the engine has
      // already rolled the batch back and there is nothing to report as an
      // error. A cancelled plan is stale, so the preview is rebuilt.
      if (String(error.code ?? "") === "cancelled") {
        dialog.requestPreview()
        return { label: "Bulk rename cancelled", cancelled: true }
      }
      dialog.errorText = String(error.message ?? "Could not rename the selection")
      return { label: dialog.errorText, failed: true }
    }, {
      slot: "files", kind: "bulkRename", cancellable: true,
      label: "Bulk renaming\u2026", phase: "running"
    })
    if (dialog.renameId === 0) dialog.running = false
  }

  function cancelAction() {
    if (dialog.running && dialog.renameId !== 0) {
      FileManagerBackend.request("cancel", { target: dialog.renameId })
      return
    }
    dialog.close()
  }

  Timer {
    id: previewTimer
    // Short enough that the preview follows while the user is still typing a
    // rule; the request still coalesces a burst of keystrokes.
    interval: 45
    onTriggered: dialog.requestPreview()
  }

  // Rule edits rewrite the preference file. Doing that on every keystroke put
  // disk work in the typing path, so persistence is coalesced as well;
  // closing still flushes the latest stack.
  Timer {
    id: rulesSaveTimer
    interval: 120
    onTriggered: dialog._saveRules()
  }

  Keys.onEscapePressed: dialog.cancelAction()

  // Shared choice lists. One Dropdown belongs to the rule type slot and one
  // to the sort control; both are the same primitive the Print as… dialog uses.
  Dropdown {
    id: ruleTypeDropdown
    objectName: "fileManagerBulkRenameRuleMenu"
    anchors.fill: parent
    z: 40
    // Exactly the trigger's width: a panel wider than the button it belongs
    // to reads as a detached popup. The trigger itself already fits the
    // longest preset name.
    fitAnchor: true
    maxHeight: 340
    title: "Transformation rule"
    entries: dialog.ruleTypeEntries
    currentId: dialog.ruleMenuCurrent
    onActivated: entry => {
      dialog.setRuleType(dialog.ruleMenuIndex, String(entry?.id ?? "replace"))
      dialog.ruleMenuIndex = -1
    }
    onClosed: dialog.ruleMenuIndex = -1
  }

  Dropdown {
    id: sortDropdown
    objectName: "fileManagerBulkRenameSortMenu"
    anchors.fill: parent
    z: 40
    // The panel matches the 240px trigger exactly, so every sort label reads
    // in full in both states.
    minWidth: 240
    maxWidth: 240
    maxHeight: 340
    title: "Sort order"
    entries: dialog.sortEntries
    currentId: dialog.sort
    onActivated: entry => dialog.setSort(String(entry?.id ?? "name"))
  }

  Rectangle {
    anchors.fill: parent
    opacity: dialog.reveal
    color: "#7A000000"

    MouseArea {
      anchors.fill: parent
      enabled: dialog.opened
      acceptedButtons: Qt.AllButtons
      onClicked: dialog.cancelAction()
      onWheel: wheel => { wheel.accepted = true }
    }
  }

  Rectangle {
    id: card
    objectName: "fileManagerBulkRenameDialog"
    opacity: dialog.reveal
    scale: 0.97 + 0.03 * dialog.reveal
    transformOrigin: Item.Center
    anchors.centerIn: parent
    // The card is user-resizable, but a shrinking window still wins: the
    // dialog can never be laid out wider or taller than its own viewport.
    width: Math.min(dialog.cardWidth, dialog.width - 32)
    height: Math.min(dialog.cardHeight, dialog.height - 32)
    radius: RoundingPolicy.radius
    color: Ui.solid("background_1")
    border.width: 1
    border.color: Ui.tint("foreground_1", 0.18)
    clip: false

    // Resize grip. The popup is a working surface for long rule stacks and
    // large previews, so its size belongs to the user for the duration of the
    // visit; the bounds keep it on screen.
    Item {
      anchors.right: parent.right
      anchors.bottom: parent.bottom
      width: 18
      height: 18
      z: 5
      MouseArea {
        id: resizeArea
        anchors.fill: parent
        cursorShape: Qt.SizeFDiagCursor
        property real startX: 0
        property real startY: 0
        property real startW: 0
        property real startH: 0
        onPressed: mouse => {
          resizeArea.startX = mouse.x
          resizeArea.startY = mouse.y
          resizeArea.startW = dialog.cardWidth
          resizeArea.startH = dialog.cardHeight
        }
        onPositionChanged: mouse => {
          if (!pressed) return
          dialog.cardWidth = Math.max(560, Math.min(dialog.width - 24,
            resizeArea.startW + mouse.x - resizeArea.startX))
          dialog.cardHeight = Math.max(560, Math.min(dialog.height - 24,
            resizeArea.startH + mouse.y - resizeArea.startY))
        }
      }
      Icon {
        anchors.centerIn: parent
        name: "resize-grip"
        size: 10
        colorKey: "foreground_1"
        opacity: 0.35
      }
    }

    MouseArea {
      objectName: "fileManagerBulkRenameSurface"
      anchors.fill: parent
      // A press on the surface's own empty space hands focus back to the
      // dialog, so an active Find or filter field can be let go without
      // clicking another control.
      onClicked: dialog.releaseFieldFocus()
      onWheel: wheel => { wheel.accepted = true }
    }

    Column {
      id: layout
      anchors.fill: parent
      anchors.margins: Ui.l
      spacing: Ui.s

      // ------------------------------------------------------------- heading
      Item {
        id: headingBlock
        objectName: "fileManagerBulkRenameHeading"
        width: parent.width
        height: 32

        // What the batch applies to sits opposite the title, with no caption
        // row of its own: the buttons say the whole thing, and the choice only
        // exists when there was no selection to take the scope from.
        Row {
          id: scopeRow
          objectName: "fileManagerBulkRenameScope"
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          height: 26
          spacing: Ui.s
          visible: dialog.selectionKeys.length === 0

          Button {
            objectName: "fileManagerBulkRenameScopeFiles"
            height: 26
            variant: dialog.applyTo === "files" ? "primary" : "outline"
            label: "Files"
            onClicked: dialog.setScope("files")
          }
          Button {
            objectName: "fileManagerBulkRenameScopeFolders"
            height: 26
            variant: dialog.applyTo === "folders" ? "primary" : "outline"
            label: "Folders"
            onClicked: dialog.setScope("folders")
          }
          Button {
            objectName: "fileManagerBulkRenameScopeBoth"
            height: 26
            variant: dialog.applyTo === "both" ? "primary" : "outline"
            label: "Both"
            onClicked: dialog.setScope("both")
          }
        }

        Text {
          objectName: "fileManagerBulkRenameTitle"
          anchors.left: parent.left
          anchors.right: scopeRow.visible ? scopeRow.left : parent.right
          anchors.rightMargin: Ui.s
          anchors.verticalCenter: parent.verticalCenter
          text: dialog.titleHtml
          color: Ui.solid("foreground_0")
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontCardTitle
          font.bold: true
          elide: Text.ElideRight
          textFormat: Text.StyledText
        }
      }

      // ------------------------------------------------------------- rules
      Rectangle {
        id: rulesBlock
        objectName: "fileManagerBulkRenameRulesBlock"
        width: parent.width
        height: rulesColumn.implicitHeight + 2 * Ui.m
        radius: RoundingPolicy.radius
        color: Ui.tint("foreground_0", 0.03)
        border.width: 1
        border.color: Ui.tint("foreground_1", 0.10)

        Column {
          id: rulesColumn
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.top: parent.top
          anchors.margins: Ui.m
          spacing: Ui.s / 2

          Item {
            id: rulesHeadingRow
            width: parent.width
            height: 26

            Text {
              anchors.left: parent.left
              anchors.verticalCenter: parent.verticalCenter
              text: "Transformation rules"
              color: Ui.solid("foreground_0")
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontS
              font.bold: true
              textFormat: Text.PlainText
            }
            Row {
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              spacing: Ui.s

              Text {
                width: Math.min(implicitWidth, 220)
                anchors.verticalCenter: parent.verticalCenter
                text: dialog.truncated ? "This folder is too large" : ""
                color: Ui.tint("foreground_1", 0.45)
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontXs
                elide: Text.ElideRight
                textFormat: Text.PlainText
              }
              Button {
                objectName: "fileManagerBulkRenameAddRule"
                height: 26
                variant: "outline"
                padH: Ui.s
                icon: "plus"
                label: "Add rule"
                onClicked: dialog.addRule()
              }
            }
          }

          Item {
            id: ruleViewport
            objectName: "fileManagerBulkRenameRuleViewport"
            width: parent.width
            height: Math.min(ruleReorder.height, dialog.ruleViewportCap)
            // Dedicated bar gutter. The list and its bar are siblings and the
            // list stops before the strip, so the shared scrollbar never
            // paints over a rule, its controls or its background. The strip is
            // always reserved, so the rows do not shift when the bar appears.
            readonly property int barGutter: 12

            Flickable {
              id: ruleFlick
              objectName: "fileManagerBulkRenameRules"
              anchors.left: parent.left
              anchors.top: parent.top
              anchors.bottom: parent.bottom
              width: parent.width - ruleViewport.barGutter
              contentHeight: ruleReorder.height
              contentWidth: width
              clip: true
              boundsBehavior: Flickable.StopAtBounds
              flickableDirection: Flickable.VerticalFlick

              ReorderableColumn {
              id: ruleReorder
              objectName: "fileManagerBulkRenameRuleOrder"
              width: ruleFlick.width
              rows: dialog.ruleRows
              rowHeight: 46
              rowGap: 4
              flickable: ruleFlick
              showInsertionLine: true
              onMoved: (from, to) => dialog.moveRuleTo(from, to)

              Repeater {
                model: dialog.ruleModel

                delegate: Rectangle {
                  id: ruleRow
                  required property int index
                  required property string type
                  required property bool enabled
                  required property string find
                  required property string replace
                  required property bool regex
                  required property bool caseSensitive
                  required property bool all
                  required property string text
                  required property int position
                  required property int count
                  required property int start
                  required property int step
                  required property int padding
                  required property string place
                  required property string pattern
                  required property string mode

                  objectName: "fileManagerBulkRenameRule" + index
                  width: ruleReorder.width
                  height: ruleReorder.rowHeight
                  y: ruleReorder._rowY(index)
                  Behavior on y {
                    enabled: ruleReorder._rowShiftAnimated(index)
                    NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
                  }
                  radius: RoundingPolicy.radius
                  color: Ui.tint("foreground_0", 0.035)
                  opacity: enabled ? 1 : 0.55
                  // Disabling a rule fades the whole strip, switch included,
                  // instead of snapping dim on one frame.
                  Behavior on opacity {
                    enabled: MotionPolicy.enabled
                    NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
                  }
                  readonly property real paramWidth: Math.max(70,
                    (width - 16 - 20 - 200 - 26 - 30 - 170) / 2)

                  Row {
                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.leftMargin: Ui.s / 2
                    anchors.rightMargin: 32
                    anchors.verticalCenter: parent.verticalCenter
                    height: 30
                    spacing: Ui.s / 2

                    Item {
                      width: 20
                      height: parent.height
                      CheckBox {
                        anchors.centerIn: parent
                        checked: ruleRow.enabled
                      }
                      MouseArea {
                        anchors.fill: parent
                        cursorShape: Qt.PointingHandCursor
                        onClicked: {
                          dialog.ruleModel.setProperty(ruleRow.index, "enabled", !ruleRow.enabled)
                          dialog.rulesChanged()
                        }
                      }
                    }

                    ReorderHandle {
                      objectName: "fileManagerBulkRenameRuleHandle" + index
                      index: ruleRow.index
                      anchors.verticalCenter: parent.verticalCenter
                      // No bubble in a rule row: the shared handle keeps its
                      // drag gesture, and the type field stays in the row's
                      // child list instead of being dropped while the row is
                      // built.
                      tipText: ""
                    }

                    DropdownField {
                      id: ruleTypeField
                      objectName: "fileManagerBulkRenameRuleType" + ruleRow.index
                      // Room for a full preset name in the closed state too:
                      // "Normalize whitespace" used to ellipsize here.
                      width: 200
                      height: 30
                      compact: true
                      value: dialog.ruleLabel(ruleRow.type)
                      dropdown: ruleTypeDropdown
                      onActivated: dialog.openRuleMenu(ruleRow.index, ruleTypeField.controlItem)
                    }

                    // Find and replace.
                    Row {
                      height: parent.height
                      spacing: Ui.s / 2
                      visible: ruleRow.type === "replace"
                      InputField {
                        objectName: "fileManagerBulkRenameFind" + ruleRow.index
                        width: ruleRow.paramWidth
                        height: 30
                        placeholder: "Find"
                        value: ruleRow.find
                        onEdited: text => {
                          dialog.ruleModel.setProperty(ruleRow.index, "find", text)
                          dialog.rulesChanged()
                        }
                      }
                      Text {
                        anchors.verticalCenter: parent.verticalCenter
                        text: "->"
                        color: Ui.tint("foreground_1", 0.55)
                        font.family: Ui.fontFamily
                        font.pixelSize: Ui.fontS
                      }
                      InputField {
                        objectName: "fileManagerBulkRenameReplace" + ruleRow.index
                        width: ruleRow.paramWidth
                        height: 30
                        placeholder: "Replace"
                        value: ruleRow.replace
                        onEdited: text => {
                          dialog.ruleModel.setProperty(ruleRow.index, "replace", text)
                          dialog.rulesChanged()
                        }
                      }
                      RuleToggle {
                        objectName: "fileManagerBulkRenameToggleRegex" + ruleRow.index
                        checked: ruleRow.regex
                        label: "Regex"
                        hint: "Use Regex in Find field"
                        onToggled: {
                          dialog.ruleModel.setProperty(ruleRow.index, "regex", !ruleRow.regex)
                          dialog.rulesChanged()
                        }
                      }
                      RuleToggle {
                        objectName: "fileManagerBulkRenameToggleCase" + ruleRow.index
                        checked: ruleRow.caseSensitive
                        label: "Aa"
                        hint: "Case sensitive"
                        onToggled: {
                          dialog.ruleModel.setProperty(ruleRow.index, "caseSensitive",
                            !ruleRow.caseSensitive)
                          dialog.rulesChanged()
                        }
                      }
                      RuleToggle {
                        objectName: "fileManagerBulkRenameToggleAll" + ruleRow.index
                        checked: ruleRow.all
                        label: "All"
                        hint: "Replace every occurrence"
                        onToggled: {
                          dialog.ruleModel.setProperty(ruleRow.index, "all", !ruleRow.all)
                          dialog.rulesChanged()
                        }
                      }
                    }

                    // Literal text rules and explicit extension changes.
                    Row {
                      height: parent.height
                      spacing: Ui.s / 2
                      visible: ruleRow.type === "prefix" || ruleRow.type === "suffix"
                        || ruleRow.type === "insert" || ruleRow.type === "remove"
                        || ruleRow.type === "extension"

                      InputField {
                        objectName: "fileManagerBulkRenameRuleText" + ruleRow.index
                        width: ruleRow.type === "prefix" || ruleRow.type === "suffix"
                          ? 300 : 190
                        height: 30
                        placeholder: ruleRow.type === "prefix" ? "Text before the name"
                          : ruleRow.type === "suffix" ? "Text after the name"
                          : ruleRow.type === "insert" ? "Characters to insert"
                          : ruleRow.type === "remove" ? "Characters removed"
                          : "New extension (empty removes it)"
                        visible: ruleRow.type !== "remove"
                        value: ruleRow.text
                        onEdited: text => {
                          dialog.ruleModel.setProperty(ruleRow.index, "text", text)
                          dialog.rulesChanged()
                        }
                      }
                      InputField {
                        width: 68
                        height: 30
                        placeholder: "Position"
                        visible: ruleRow.type === "insert" || ruleRow.type === "remove"
                        value: String(ruleRow.position)
                        onEdited: text => {
                          dialog.ruleModel.setProperty(ruleRow.index, "position",
                            Math.trunc(Number(text) || 0))
                          dialog.rulesChanged()
                        }
                      }
                      InputField {
                        width: 60
                        height: 30
                        placeholder: "Count"
                        visible: ruleRow.type === "remove"
                        value: String(ruleRow.count)
                        onEdited: text => {
                          dialog.ruleModel.setProperty(ruleRow.index, "count",
                            Math.trunc(Number(text) || 0))
                          dialog.rulesChanged()
                        }
                      }
                    }

                    // Numbering.
                    Row {
                      height: parent.height
                      spacing: Ui.s / 2
                      visible: ruleRow.type === "numbering"

                      Text {
                        anchors.verticalCenter: parent.verticalCenter
                        text: "Start"
                        color: Ui.tint("foreground_1", 0.65)
                        font.family: Ui.fontFamily
                        font.pixelSize: Ui.fontXs
                      }
                      InputField {
                        width: 48
                        height: 30
                        value: String(ruleRow.start)
                        onEdited: text => {
                          dialog.ruleModel.setProperty(ruleRow.index, "start",
                            Math.trunc(Number(text) || 1))
                          dialog.rulesChanged()
                        }
                      }
                      Text {
                        anchors.verticalCenter: parent.verticalCenter
                        text: "Step"
                        color: Ui.tint("foreground_1", 0.65)
                        font.family: Ui.fontFamily
                        font.pixelSize: Ui.fontXs
                      }
                      InputField {
                        width: 48
                        height: 30
                        value: String(ruleRow.step)
                        onEdited: text => {
                          dialog.ruleModel.setProperty(ruleRow.index, "step",
                            Math.trunc(Number(text) || 1))
                          dialog.rulesChanged()
                        }
                      }
                      Text {
                        anchors.verticalCenter: parent.verticalCenter
                        text: "Padding"
                        color: Ui.tint("foreground_1", 0.65)
                        font.family: Ui.fontFamily
                        font.pixelSize: Ui.fontXs
                      }
                      InputField {
                        width: 48
                        height: 30
                        value: String(ruleRow.padding)
                        onEdited: text => {
                          dialog.ruleModel.setProperty(ruleRow.index, "padding",
                            Math.trunc(Number(text) || 0))
                          dialog.rulesChanged()
                        }
                      }
                      Button {
                        width: 92
                        height: 30
                        variant: "outline"
                        padH: Ui.s
                        label: ruleRow.place === "prefix" ? "Prefix" : "Suffix"
                        onClicked: {
                          dialog.ruleModel.setProperty(ruleRow.index, "place",
                            ruleRow.place === "prefix" ? "suffix" : "prefix")
                          dialog.rulesChanged()
                        }
                      }
                    }

                    // Template.
                    Row {
                      height: parent.height
                      spacing: Ui.s / 2
                      visible: ruleRow.type === "template"
                      InputField {
                        width: 292
                        height: 30
                        placeholder: "{name}-{n:3}{ext}"
                        value: ruleRow.pattern
                        onEdited: text => {
                          dialog.ruleModel.setProperty(ruleRow.index, "pattern", text)
                          dialog.rulesChanged()
                        }
                      }
                      Text {
                        anchors.verticalCenter: parent.verticalCenter
                        text: "{name} {ext} {n} {date} {time}"
                        color: Ui.tint("foreground_1", 0.45)
                        font.family: Ui.fontFamily
                        font.pixelSize: Ui.fontXs
                      }
                    }

                    // Case.
                    Row {
                      height: parent.height
                      visible: ruleRow.type === "case"
                      Button {
                        width: 96
                        height: 30
                        variant: "outline"
                        padH: Ui.s
                        label: ruleRow.mode === "upper" ? "UPPERCASE"
                          : ruleRow.mode === "title" ? "Title Case" : "lowercase"
                        onClicked: {
                          const next = ruleRow.mode === "lower" ? "upper"
                            : ruleRow.mode === "upper" ? "title" : "lower"
                          dialog.ruleModel.setProperty(ruleRow.index, "mode", next)
                          dialog.rulesChanged()
                        }
                      }
                    }

                    Text {
                      visible: ruleRow.type === "whitespace"
                      anchors.verticalCenter: parent.verticalCenter
                      text: "Collapse runs of whitespace and trim the ends"
                      color: Ui.tint("foreground_1", 0.5)
                      font.family: Ui.fontFamily
                      font.pixelSize: Ui.fontXs
                    }

                  }

                  IconButton {
                    objectName: "fileManagerBulkRenameRemoveRule" + index
                    anchors.right: parent.right
                    anchors.rightMargin: Ui.s / 2
                    anchors.verticalCenter: parent.verticalCenter
                    width: 26
                    height: 26
                    slotSize: 26
                    name: "trash"
                    colorKey: "red"
                    iconSize: 14
                    tipText: "Remove rule"
                    onClicked: dialog.removeRule(ruleRow.index)
                  }
                }
              }
            }

            }

            // Sibling of the list, never its child: the bar must not scroll
            // with the rows or be clipped by them. It sits in the reserved
            // gutter at the viewport's own right edge.
            ScrollBar {
              objectName: "fileManagerBulkRenameRulesScroll"
              flickable: ruleFlick
              anchors.right: parent.right
              anchors.rightMargin: 2
              anchors.top: parent.top
              anchors.bottom: parent.bottom
              thickness: 3
            }
          }
        }
      }

      // ------------------------------------------------------------ preview
      Rectangle {
        id: previewBlock
        objectName: "fileManagerBulkRenamePreview"
        width: parent.width
        height: Math.max(150, layout.height - headingBlock.height - rulesBlock.height
          - footerBlock.height - 3 * layout.spacing)
        // A preview without rules can only say every name is unchanged, so the
        // whole section reads as idle and refuses the pointer until a rule
        // exists again.
        opacity: dialog.ruleRows.length === 0 ? 0.45 : 1
        enabled: dialog.ruleRows.length > 0
        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }
        radius: RoundingPolicy.radius
        color: Ui.tint("foreground_0", 0.025)
        border.width: 1
        border.color: Ui.tint("foreground_1", 0.10)

        Column {
          id: previewColumn
          anchors.fill: parent
          anchors.margins: Ui.s
          spacing: Ui.s / 2
          // Dedicated bar gutter, mirroring the rules list. The list is this
          // much narrower than the block, so the bar is never painted over a
          // row, a name, a control or a zebra stripe, and the reserved width
          // does not change when the bar appears.
          readonly property int barGutter: 12

          Item {
            id: previewHeaderRow
            width: previewColumn.width - previewColumn.barGutter
            height: 28

            Text {
              id: previewTitle
              anchors.left: parent.left
              anchors.verticalCenter: parent.verticalCenter
              text: "Preview"
              color: Ui.solid("foreground_0")
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontS
              font.bold: true
              textFormat: Text.PlainText
            }
            Row {
              id: summaryRow
              anchors.left: previewTitle.right
              anchors.leftMargin: Ui.s
              anchors.right: previewSpinner.left
              anchors.rightMargin: Ui.s
              anchors.verticalCenter: parent.verticalCenter
              spacing: Ui.s / 2
              clip: false
              Text {
                text: dialog.visibleCount !== dialog.totalCount
                  ? dialog.visibleCount + " of " + dialog.totalCount + " items"
                  : dialog.totalCount + (dialog.totalCount === 1 ? " item" : " items")
                color: Ui.tint("foreground_1", 0.6)
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontXs
                textFormat: Text.PlainText
              }
              Text {
                text: "\u00b7 " + dialog.changedCount + " changes"
                color: Ui.tint("foreground_1", 0.6)
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontXs
                textFormat: Text.PlainText
              }
              Text {
                text: "\u00b7 " + dialog.conflictCount + " conflicts"
                color: dialog.conflictCount > 0 ? Ui.solid("red")
                  : Ui.tint("foreground_1", 0.6)
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontXs
                textFormat: Text.PlainText
              }
            }
            // The busy glyph sits directly before the filter field: it reports
            // the rebuild at the control the user is typing in, and its slot
            // is always reserved so the field never shifts while it turns.
            BusySpinner {
              id: previewSpinner
              objectName: "fileManagerBulkRenamePreviewSpinner"
              anchors.right: previewSearch.left
              anchors.rightMargin: Ui.s
              anchors.verticalCenter: parent.verticalCenter
              size: 14
              colorKey: "foreground_1"
              running: dialog.previewing
              opacity: dialog.previewing ? 0.75 : 0
              Behavior on opacity {
                enabled: MotionPolicy.enabled
                NumberAnimation { duration: Ui.fastMs }
              }
            }
            InputField {
              id: previewSearch
              objectName: "fileManagerBulkRenameSearch"
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              width: Math.min(220, Math.max(120, parent.width * 0.3))
              height: 26
              placeholder: "Filter names"
              inputRole: "search"
              fontSize: Ui.fontXs
              clearable: true
              value: dialog.filterText
              onEdited: text => { dialog.filterText = text }
              onCleared: dialog.filterText = ""
            }
          }

          // Column headings. The checkbox column and name split mirror the
          // rows exactly, so a row cannot drift from its heading.
          Rectangle {
            id: previewHeading
            width: previewColumn.width - previewColumn.barGutter
            height: 24
            color: Ui.tint("foreground_1", 0.06)
            radius: RoundingPolicy.radius
            Item {
              anchors.fill: parent
              anchors.leftMargin: 6
              anchors.rightMargin: 12

              Item {
                id: selectAllCell
                width: 20
                anchors.left: parent.left
                anchors.top: parent.top
                anchors.bottom: parent.bottom
                CheckBox {
                  anchors.centerIn: parent
                  checked: dialog.allVisibleIncluded
                  opacity: dialog.visibleCount === 0 ? 0.4 : 1
                }
                MouseArea {
                  id: selectAllArea
                  objectName: "fileManagerBulkRenameSelectAll"
                  anchors.fill: parent
                  enabled: dialog.visibleCount > 0
                  hoverEnabled: true
                  cursorShape: Qt.PointingHandCursor
                  onClicked: dialog.toggleAllVisible()
                  onContainsMouseChanged: {
                    if (containsMouse && dialog.visibleCount > 0) {
                      dialog.setTip(selectAllArea, dialog.filterText !== ""
                        ? "Select all shown: " + dialog.visibleCount + " of "
                          + dialog.totalCount + " items"
                        : "Select all " + dialog.totalCount + " items", "bottom")
                    } else if (dialog.tipAnchor === selectAllArea) {
                      dialog.clearTip()
                    }
                  }
                }
              }
                              Text {
                id: headingOriginal
                objectName: "fileManagerBulkRenameHeadingOriginal"
                anchors.left: selectAllCell.right
                anchors.leftMargin: Ui.s / 2
                anchors.verticalCenter: parent.verticalCenter
                width: Math.max(80, (parent.width - 40) * 0.44)
                text: "Original name"
                color: Ui.tint("foreground_1", 0.65)
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontXs
                elide: Text.ElideRight
                textFormat: Text.PlainText
              }
              Text {
                anchors.left: headingOriginal.right
                anchors.leftMargin: Ui.s / 2
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                text: "New name"
                color: Ui.tint("foreground_1", 0.65)
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontXs
                elide: Text.ElideRight
                textFormat: Text.PlainText
              }
            }
          }

          // The viewport owns the list and its scrollbar together: a Column
          // refuses to lay out around a vertically-anchored child, and the
          // bar has to be the list's sibling, not part of its scrolling
          // content.
          Item {
            id: previewViewport
            width: previewColumn.width
            height: Math.max(0, parent.height - previewHeaderRow.height
              - previewHeading.height - 2 * parent.spacing)

          ListView {
            id: previewList
            objectName: "fileManagerBulkRenameEntries"
            anchors.left: parent.left
            anchors.top: parent.top
            anchors.bottom: parent.bottom
            width: parent.width - previewColumn.barGutter
            model: dialog.visibleEntries
            clip: true
            boundsBehavior: Flickable.StopAtBounds
            // A filter or a new preview replaces the model wholesale; reusing
            // the visible delegates keeps the list responsive instead of
            // rebuilding every row for one more character.
            reuseItems: true
            cacheBuffer: 240

            delegate: Rectangle {
                                id: previewRow
                  objectName: "fileManagerBulkRenameRow" + index
                  required property int index
                  required property var modelData

                  readonly property bool inaccessible: modelData.status === "inaccessible"
              readonly property bool locked: inaccessible || modelData.status === "protected"
                || modelData.status === "unchanged"
              // The pointer affordance this row asks for. Exposed so the
              // refusal is observable, not implied by a handler's internals.
              readonly property int hoverCursor: previewRowHover.cursorShape
              width: previewList.width
              height: 30
              color: index % 2 === 1 ? Ui.tint("foreground_1", 0.03) : "transparent"
              opacity: modelData.status === "protected" ? 0.55
                : modelData.included === true ? 1
                : inaccessible ? 0.7 : 0.5
              // Hover feeds the one surface tooltip; the delegate itself owns
              // no bubble, so nothing reparents out of it while its children
              // are being built. The anchor follows the pointer, so the hint
              // sits above the name being read rather than at the row's edge.
              HoverHandler {
                id: previewRowHover

                readonly property point pointer: point.position

                // Protected, unchanged and no-access rows say so before they
                // are clicked: the pointer refuses them.
                cursorShape: previewRow.locked ? Qt.ForbiddenCursor : Qt.ArrowCursor

                onHoveredChanged: {
                  if (hovered)
                    dialog.tipAt(previewRow, pointer.x, pointer.y,
                      dialog.tooltipFor(previewRow.modelData))
                  else if (dialog.tipAnchor === tipCursor)
                    dialog.clearTip()
                }
                onPointerChanged: if (hovered)
                  dialog.tipAt(previewRow, pointer.x, pointer.y,
                    dialog.tooltipFor(previewRow.modelData))
              }

              Row {
                anchors.fill: parent
                anchors.leftMargin: 6
                anchors.rightMargin: 12
                spacing: Ui.s / 2

                Item {
                  width: 20
                  height: parent.height
                  CheckBox {
                    objectName: "fileManagerBulkRenameInclude" + previewRow.index
                    anchors.centerIn: parent
                    checked: previewRow.modelData.included === true
                    opacity: previewRow.locked ? 0.4 : 1
                  }
                  MouseArea {
                    objectName: "fileManagerBulkRenameIncludeHit" + previewRow.index
                    anchors.fill: parent
                    enabled: !previewRow.locked
                    cursorShape: Qt.PointingHandCursor
                    onClicked: dialog.toggleEntry(previewRow.modelData)
                  }
                }

                Text {
                  id: originalText
                  objectName: "fileManagerBulkRenameOriginal" + previewRow.index
                  width: Math.max(80, (parent.width - 120) * 0.42)
                  anchors.verticalCenter: parent.verticalCenter
                  text: String(previewRow.modelData.original ?? "")
                  color: previewRow.inaccessible ? Ui.solid("red")
                    : modelData.included === true ? Ui.solid("foreground_0")
                    : Ui.tint("foreground_1", 0.5)
                  font.family: Ui.fontFamily
                  font.pixelSize: Ui.fontS
                  elide: Text.ElideMiddle
                  textFormat: Text.PlainText
                }

                Text {
                  width: 16
                  anchors.verticalCenter: parent.verticalCenter
                  text: "->"
                  color: Ui.tint("foreground_1", 0.35)
                  font.family: Ui.fontFamily
                  font.pixelSize: Ui.fontXs
                  textFormat: Text.PlainText
                }

                Text {
                  objectName: "fileManagerBulkRenameProposed" + previewRow.index
                  width: parent.width - originalText.width - 16
                    - statusText.width - parent.spacing * 3
                  anchors.verticalCenter: parent.verticalCenter
                  text: String(previewRow.modelData.proposed ?? "")
                  color: previewRow.inaccessible ? Ui.tint("foreground_1", 0.4)
                    : dialog.statusColor(String(previewRow.modelData.status ?? ""))
                  font.family: Ui.fontFamily
                  font.pixelSize: Ui.fontS
                  elide: Text.ElideMiddle
                  textFormat: Text.PlainText
                }

                Text {
                  id: statusText
                  width: 78
                  anchors.verticalCenter: parent.verticalCenter
                  text: dialog.statusLabel(previewRow.modelData)
                  visible: text !== "" && previewRow.modelData.status !== "ok"
                  color: previewRow.inaccessible ? Ui.tint("foreground_1", 0.4)
                    : dialog.statusColor(String(previewRow.modelData.status ?? ""))
                  font.family: Ui.fontFamily
                  font.pixelSize: Ui.fontXs
                  elide: Text.ElideRight
                  textFormat: Text.PlainText
                }
              }
            }
          }

          ScrollBar {
            objectName: "fileManagerBulkRenamePreviewScroll"
            flickable: previewList
            anchors.right: parent.right
            anchors.rightMargin: 2
            anchors.top: parent.top
            anchors.bottom: parent.bottom
            thickness: 3
          }
          }

          Text {
            width: parent.width
            visible: dialog.visibleEntries.length === 0
            text: dialog.previewing ? "Building the preview\u2026"
              : dialog.filterText !== "" && dialog.totalCount > 0 ? "No names match this filter."
              : dialog.errorText !== "" ? dialog.errorText
              : "No entries match this selection."
            color: dialog.errorText !== "" ? Ui.solid("red")
              : Ui.tint("foreground_1", 0.5)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontXs
            wrapMode: Text.Wrap
            textFormat: Text.PlainText
          }
        }
      }

      // ------------------------------------------------------------- footer
      Item {
        id: footerBlock
        objectName: "fileManagerBulkRenameFooter"
        width: parent.width
        height: 48

        Text {
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.top: parent.top
          height: 14
          text: dialog.errorText
          visible: text !== ""
          color: Ui.solid("red")
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontXs
          elide: Text.ElideRight
          textFormat: Text.PlainText
        }

        Row {
          id: sortRow
          anchors.left: parent.left
          anchors.bottom: parent.bottom
          spacing: Ui.s

          Text {
            anchors.verticalCenter: parent.verticalCenter
            text: "Sort by:"
            color: Ui.tint("foreground_1", 0.65)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
          }
                      DropdownField {
            objectName: "fileManagerBulkRenameSort"
            // Wide enough for "Modified (newest first)" in full.
            width: 240
            compact: true
            // The control sits in the footer, so its list always unfolds
            // upward; the glyph points up before it opens, then down while
            // the list is showing.
            opensUp: true
            value: dialog.sortLabel
            dropdown: sortDropdown
          }
        }

        Row {
          id: actionsRow
          anchors.right: parent.right
          anchors.bottom: parent.bottom
          spacing: Ui.s

          Button {
            id: cancelButton
            objectName: "fileManagerBulkRenameCancel"
            height: 28
            variant: "outline"
            label: dialog.running ? "Stop" : "Cancel"
            onClicked: dialog.cancelAction()
          }
          Button {
            id: renameButton
            objectName: "fileManagerBulkRenameAccept"
            height: 28
            variant: "primary"
            label: dialog.renameLabel
            enabled: dialog.canSubmit
            onClicked: dialog.submit()
          }
        }

      }
    }
  }

  // The pointer anchor: one point that the row hints hang off. It has no
  // paint, only a position the placement engine reads.
  Item {
    id: tipCursor

    objectName: "fileManagerBulkRenameTipAnchor"
    width: 1
    height: 1
    visible: false
    x: dialog.tipX
    y: dialog.tipY
  }

  // The surface's only tooltip. Declared last: its first reparent onto the
  // window must not leave a later sibling behind, and every hint in the dialog
  // (row reason, select-all scope) is routed through this one bubble.
  ToolTip {
    id: surfaceTip

    objectName: "fileManagerBulkRenameTip"
    host: null
    anchorItem: dialog.tipAnchor
    text: dialog.tipText
    side: dialog.tipSide
    open: dialog.tipAnchor !== null && dialog.tipText !== "" && dialog.tipReady()
    maxWidth: 320
  }
}
