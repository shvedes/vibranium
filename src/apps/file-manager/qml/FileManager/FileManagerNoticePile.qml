pragma ComponentBehavior: Bound

// Operation progress notices and drag feedback overlays for the File Manager
// window. The window is the single state owner for the notice entries, their
// row mirror and the text notice; this component owns the NoticeEntry type,
// the backend task Connections, the pile's stack geometry functions and the
// presentation tree, and routes every state read/write through `window`.
// Entries are QObjects rather than plain records because a running card has
// to follow the task the backend replaces on every progress event without
// rebuilding the delegate that draws it.
import QtQuick
import QtQml.Models
import Vibranium.Common.Ui 1.0
import "NotificationTimeout.js" as NotificationTimeout
import "FileManagerNoticeLayout.js" as NoticeLayout

Item {
  id: root

  required property var window
  required property real statusBarHeight

  ListModel {
    id: noticeRows
  }

  Component.onCompleted: root._seedNoticePile()

  component NoticeEntry: QtObject {
    property int noticeId: 0
    // The task this card reports; null for a plain text notice.
    property var task: null
    property string slot: ""
    property string text: ""
    property bool failed: false
    // True once the card has nothing left to report and its dwell runs.
    property bool settled: false
    // Milliseconds before the card leaves; 0 keeps it up until the backend
    // clears it, which is what a conflict or a password prompt needs.
    property int dwellMs: 0
    // A prompt is tied to a backend notice rather than to a task that is gone.
    property bool prompt: false
    property bool leaving: false
    property bool hovered: false
    property real cardHeight: 0
  }

  // The window root has no default property, so the factory is held here and
  // owned by this component for the window's _addNotice path.
  property Component noticeEntryComp: Component {
    NoticeEntry {}
  }

  // The notice pile. A card is one notification: a running operation, the
  // same operation settled, or a plain text notice. Entries are oldest first,
  // which is also top to bottom, and the cards are placed from the pile's
  // bottom-right anchor by their own `y` - so a newcomer takes the bottom slot
  // and the older cards move up as the stack grows. Not a Column: a Column
  // assigns its children's y itself and would swallow the shift.
  function _noticeDwellForTask(task): int {
    if (!task) return NotificationTimeout.MIN_MS
    if (task.conflict !== undefined || task.retry !== undefined) return 0
    return NotificationTimeout.readingMs({
      title: root.window._operationTitle(task),
      lines: [root.window._operationStats(task), root.window._operationSummary(task)],
      importance: task.failed === true ? "error"
        : task.cancelled === true ? "cancelled" : "normal"
    })
  }

  // A card follows the operation it was opened for by the backend's token, not
  // by the key object: a task travels through a signal argument and a
  // createObject seed, and both marshal JS objects by value.
  function _noticeEntryFor(task) {
    if (!task || task.token === undefined) return null
    for (let i = 0; i < root.window.notices.length; i++) {
      const entry = root.window.notices[i]
      if (entry && entry.task && entry.task.token === task.token) return entry
    }
    return null
  }

  function _addNotice(props): var {
    if (!noticeRows) return null
    root.window._noticeSeq++
    const entry = noticeEntryComp.createObject(root.window, Object.assign(
      { noticeId: root.window._noticeSeq }, props))
    if (!entry) return null
    root.window.notices = root.window.notices.concat([entry])
    root._syncNoticeRows()
    root._rebuildNoticeY()
    return entry
  }

  function _releaseNotice(entry): void {
    if (!entry || entry.leaving) return
    entry.leaving = true
  }

  function _removeNotices(gone): void {
    if (!gone || gone.length === 0) return
    const keep = []
    for (let i = 0; i < root.window.notices.length; i++) {
      const entry = root.window.notices[i]
      if (gone.indexOf(entry) < 0) keep.push(entry)
    }
    root.window.notices = keep
    root._syncNoticeRows()
    root._rebuildNoticeY()
    Qt.callLater(function () {
      for (let i = 0; i < gone.length; i++) {
        try { gone[i].destroy() } catch (e) {}
      }
    })
  }

  function _dropNotice(entry): void {
    root._removeNotices([entry])
  }

  // A window opened while work is already running missed every lifecycle
  // signal: seed the pile from the backend's live tasks so their cards are
  // there from the first frame.
  function _seedNoticePile(): void {
    const live = [FileManagerBackend.fileTask, FileManagerBackend.archiveTask]
    for (let i = 0; i < live.length; i++) {
      const task = live[i]
      if (!task || !task.slot || task.running !== true || task.notified !== true) continue
      if (root._noticeEntryFor(task)) continue
      root._addNotice({ task: task, slot: String(task.slot) })
    }
  }

  // Prompt cards follow the backend notice they belong to: a discarded
  // conflict or an answered password has no card left to explain.
  function _dropPromptNotices(slot): void {
    const gone = []
    for (let i = 0; i < root.window.notices.length; i++) {
      const entry = root.window.notices[i]
      if (entry && entry.prompt && entry.slot === slot) gone.push(entry)
    }
    root._removeNotices(gone)
  }

  function _dropTextNotices(): void {
    const gone = []
    for (let i = 0; i < root.window.notices.length; i++) {
      const entry = root.window.notices[i]
      if (entry && entry.task === null && !entry.prompt) gone.push(entry)
    }
    root._removeNotices(gone)
  }

  // One row per card, mirrored row-wise: a surviving delegate keeps its
  // identity, and therefore its slide, when another card arrives or leaves.
  function _syncNoticeRows(): void {
    if (!noticeRows) return
    const want = root.window.notices
    const have = root.window._noticeRowsApplied.slice()
    for (let i = have.length - 1; i >= 0; i--) {
      if (want.indexOf(have[i]) >= 0) continue
      noticeRows.remove(i)
      have.splice(i, 1)
    }
    for (let i = 0; i < want.length; i++) {
      if (have[i] === want[i]) continue
      const from = have.indexOf(want[i])
      if (from < 0) {
        noticeRows.insert(i, { entry: want[i] })
        have.splice(i, 0, want[i])
        continue
      }
      noticeRows.move(from, i, 1)
      have.splice(from, 1)
      have.splice(i, 0, want[i])
    }
    root.window._noticeRowsApplied = have
  }

  // The stack's geometry: each card's offset upward from the pile's bottom
  // anchor, keyed by noticeId. Rebuilt eagerly from the only two writers of
  // its inputs (the entry list and a card height), never from the read path -
  // `y` is a binding, and a write there would loop it.
  function _rebuildNoticeY(): void {
    root.window._noticeYById = NoticeLayout.stackOffsets(
      root.window.notices, root.window.noticeGap)
  }

  function _noticeY(entry): real {
    if (!entry) return 0
    const y = root.window._noticeYById[entry.noticeId]
    return y === undefined ? 0 : Number(y)
  }

  function _noteNoticeHeight(entry, height): void {
    if (!entry) return
    const h = Number(height) || 0
    if (entry.cardHeight === h) return
    entry.cardHeight = h
    root._rebuildNoticeY()
  }

  // The pile's inputs come from the backend rather than from the two slot
  // properties the single card used to read: every task gets its own card,
  // and a task that settles keeps the card it already had.
  // Cards are presentation owned by the window whose operation they
  // report; a sibling window's work never cards here. Unowned tasks
  // (direct backend callers) fall back to every window, matching the
  // backend's busyFor rule.
  function _noticeMine(task) {
    return !task?.owner || task.owner === root.window._windowKey
  }

  property Connections _noticeTasks: Connections {
    target: FileManagerBackend

    function onTaskStarted(task) {
      if (!task || !task.slot || task.notified !== true || !root._noticeMine(task)) return
      if (root._noticeEntryFor(task)) return
      const slot = String(task.slot)
      if (slot === "archive") root._dropPromptNotices(slot)
      root._addNotice({ task: task, slot: slot })
    }

    function onTaskUpdated(task) {
      if (!root._noticeMine(task)) return
      const entry = root._noticeEntryFor(task)
      if (entry) {
        entry.task = task
        return
      }
      // A window constructed after the operation was promoted missed its
      // start signal. Adopt the eligible task on its next update.
      if (task?.notified === true && task.slot) {
        root._addNotice({ task: task, slot: String(task.slot) })
      }
    }

    function onTaskFinished(task) {
      if (!root._noticeMine(task)) return
      const entry = root._noticeEntryFor(task)
      if (entry) root._releaseNotice(entry)
    }

    function onNoticeSettled(notice, slot) {
      if (!notice || !root._noticeMine(notice)) return
      const prompt = notice.conflict !== undefined || notice.retry !== undefined
      const entry = root._noticeEntryFor(notice)
      if (entry) {
        entry.task = notice
        entry.settled = true
        entry.prompt = prompt
        entry.dwellMs = root._noticeDwellForTask(notice)
        return
      }
      root._addNotice({
        task: notice,
        slot: String(slot),
        settled: true,
        prompt: prompt,
        dwellMs: root._noticeDwellForTask(notice)
      })
    }

    function onNoticeCleared(slot, owner) {
      if (owner && owner !== root.window._windowKey) return
      root._dropPromptNotices(String(slot))
    }
  }

  // The notice pile, anchored at the bottom-right corner above the status
  // bar: every card is placed from this point, upward, by its own `y`. The
  // newest card therefore sits at the bottom and the older ones move up as
  // the stack grows.
  Item {
    id: noticePile

    x: root.width - 16
    y: root.height - root.statusBarHeight - 12
    width: 0
    height: 0

    Repeater {
      model: noticeRows

      // A holder carries the card and its elevation halo so the two move
      // together: the halo paints behind the card, as a sibling.
      delegate: Item {
        id: noticeHolder

        // A live ListModel role has to be read through `modelData`: a
        // `required property entry` receives nothing on this build.
        required property var modelData
        readonly property var entry: noticeHolder.modelData
        // The first layout learns the card's height at the same moment the
        // entry is placed; animating that frame would drop the card out of
        // the anchor instead of filling the bottom slot.
        property bool placed: false

        width: card.width
        height: card.height
        x: -width
        y: root._noticeY(noticeHolder.entry)
        Behavior on y {
          enabled: noticeHolder.placed && MotionPolicy.enabled
          NumberAnimation {
            duration: root.window.noticeMotionMs
            easing.type: Easing.OutQuint
          }
        }
        Component.onCompleted: Qt.callLater(function () { noticeHolder.placed = true })
        onHeightChanged: if (noticeHolder.entry) root._noteNoticeHeight(noticeHolder.entry, noticeHolder.height)

        SoftShadow { host: card; z: -1; opacity: card.opacity }

        OperationNotice {
          id: card
          entry: noticeHolder.entry
        }
      }
    }
  }

  component OperationNotice: FileManagerOperationToast {
    id: operationCard
    required property var entry

    readonly property var task: operationCard.entry ? operationCard.entry.task : null
    readonly property string slot: operationCard.entry ? operationCard.entry.slot : ""
    readonly property string fallbackMessage: operationCard.entry ? operationCard.entry.text : ""
    readonly property bool fallbackFailed: operationCard.entry ? operationCard.entry.failed : false
    readonly property bool needsPassword: operationCard.task?.retry !== undefined

    z: 60
    maxWidth: Math.max(0, root.width - 32)
    namePrefix: operationCard.slot === "archive" ? "fileManagerArchiveToast" : "fileManagerToast"
    // The entry keeps the content for the whole fade, so the last frame is
    // the notification the user was reading, not an empty card.
    active: operationCard.entry !== null && !operationCard.entry.leaving
    busy: operationCard.task?.running === true
    failed: operationCard.task
      ? operationCard.task.failed === true
      : operationCard.fallbackFailed === true
    cancelled: operationCard.task?.cancelled === true
    // The bar reports progress. A settled card has none left to report,
    // and a full bar under a finished label reads as work still running.
    showProgress: busy
    completion: root.window._operationFraction(operationCard.task)
    glyph: failed ? "circle-alert" : cancelled ? "xmark"
      : needsPassword ? "lock" : operationCard.task ? "check" : "info"
    message: operationCard.task ? (root.window._operationTitle(operationCard.task) || operationCard.fallbackMessage) : operationCard.fallbackMessage
    richMessage: root.window._operationTitleRich(operationCard.task)
    stats: root.window._accentCounts(root.window._operationStats(operationCard.task))
    summary: root.window._accentCounts(root.window._operationSummary(operationCard.task))
    showAction: needsPassword || FileManagerBackend.canCancelOperation(operationCard.task)
    actionEnabled: operationCard.task?.cancelling !== true
    actionIcon: needsPassword ? "key" : "xmark"
    actionTip: needsPassword ? "Enter archive password" : !actionEnabled ? "Stopping"
      : operationCard.slot === "archive" ? "Cancel archive operation" : "Cancel operation"
    onActionRequested: {
      if (needsPassword) root.window._openArchiveRetry()
      else FileManagerBackend.cancelOperation(operationCard.task)
    }

    onHoveredChanged: if (operationCard.entry) operationCard.entry.hovered = hovered

    // One dwell per card: it leaves on its own clock, and a pointer resting
    // on it pauses only that card, resuming in full when it leaves. A
    // prompt's dwell is 0 until the backend clears it.
    Timer {
      interval: Math.max(1, operationCard.entry ? operationCard.entry.dwellMs : 1)
      running: operationCard.entry !== null && operationCard.entry.settled
        && operationCard.entry.dwellMs > 0 && !operationCard.entry.hovered
        && !operationCard.entry.leaving
      onTriggered: root._releaseNotice(operationCard.entry)
    }
    // The card's own fade publishes no edge; this bounds the wait before
    // the entry leaves the stack and the cards above it close the gap.
    Timer {
      interval: root.window.noticeExitMs
      running: operationCard.entry !== null && operationCard.entry.leaving
      onTriggered: root._dropNotice(operationCard.entry)
    }
  }

  // A dragged entry keeps its real row identity under the pointer: the
  // same icon and filename the listing shows, plus the pending action.
  Rectangle {
    objectName: "fileManagerDragOverlay"
    // Stay mapped for the fade-out; the card keeps the last pointer
    // position because a drag reset never rewrites the content point.
    visible: root.window._dragActive || opacity > 0.001
    z: 94
    x: Math.min(root.width - width - 8,
      Math.max(8, root.window._dragContentX - width / 2))
    // Sit above the pointer: centered on it, the card hides the very
    // row it names. The gap keeps the cursor visible over the top edge.
    y: Math.max(8, root.window._dragContentY - height - Ui.m)
    width: Math.min(260, Math.max(190,
      Math.max(120, dragOverlayName.implicitWidth + 92)))
    height: 48
    radius: RoundingPolicy.radius
    color: Ui.solid("background_0")
    opacity: root.window._dragActive ? 0.96 : 0
    Behavior on opacity {
      enabled: MotionPolicy.enabled
      NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
    }
    border.width: 1
    border.color: root.window._bookmarkDragHot || root.window._dragDropPane !== ""
      || root.window._dragDropFolder !== ""
      ? Ui.tint("accent", 0.55) : Ui.tint("foreground_1", 0.2)
    Row {
      anchors.fill: parent
      anchors.leftMargin: Ui.m
      anchors.rightMargin: Ui.m
      spacing: Ui.s
      Icon {
        objectName: "fileManagerDragOverlayIcon"
        width: 26
        height: 26
        anchors.verticalCenter: parent.verticalCenter
        size: 26
        name: root.window._dragIcon
        colorKey: root.window._dragIsDir ? "accent" : "foreground_1"
      }
      Column {
        anchors.verticalCenter: parent.verticalCenter
        width: parent.width - 26 - Ui.s
        spacing: 1
        Text {
          id: dragOverlayName
          objectName: "fileManagerDragOverlayName"
          width: parent.width
          text: root.window._dragName !== "" ? root.window._dragName
            : root.window._dragPaths.length + " items"
          color: Ui.solid("foreground_0")
          font.family: Ui.fontFamily
          font.pixelSize: root.window.viewFont
          elide: Text.ElideMiddle
          textFormat: Text.PlainText
        }
        Text {
          width: parent.width
          text: root.window._dragDropPane !== "" || root.window._dragDropFolder !== ""
            ? root.window._dragLabel
            : root.window._bookmarkDragHot ? "Drop on Bookmarks"
            : root.window._dragPaths.length > 1
              ? root.window._dragPaths.length + " items" : "Drag to the other pane"
          color: root.window._dragDropPane !== "" || root.window._dragDropFolder !== ""
            || root.window._bookmarkDragHot
            ? Ui.tint("accent", 0.85) : Ui.tint("foreground_1", 0.5)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontXs
          elide: Text.ElideMiddle
          textFormat: Text.PlainText
        }
      }
    }
  }
}
