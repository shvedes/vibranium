pragma ComponentBehavior: Bound
import QtQuick
import Vibranium.Common.Ui 1.0

// Pure staged-confirm state shared by panels with in-flow delete/confirm
// slots. A panel owns its key namespace, the service calls and every view
// binding; this type only tracks which key is armed and how far its
// confirmation has advanced.
//
// KEY IDENTITY: `key` is the caller's STABLE row id (the clipboard record
// id, the launcher record uid, the power-menu action id - each panel
// normalizes it to a non-empty string), never a list index. Indices shift
// under filter/reorder while a confirm is open, so an index-keyed confirm
// can name the wrong row after a resort; an id-keyed one follows its row
// or refuses (see advance). null/undefined/"" are not keys: arm refuses
// them, so a row whose id lookup came up empty cannot arm anything.
//
// STAGES (the one vocabulary ConfirmSlot renders): 0 = closed, 1 = hint
// (the first press armed the slot), >= 2 = armed (the next advance, key
// or armed-surface click, executes). `isArmed(key)` keeps its historical
// meaning here - "this key is the open one" - for the gates that ask it
// imperatively; view bindings should read stageFor(key), which is 0 for
// every row but the open one and the live stage for the open one.
//
// advance(key) returns an enum string, not a bool, so a caller cannot
// mistake "moved to armed" for "nothing happened" or execute on a stale
// key: "ignored" when key is not the open key (closed, or a different
// row - the caller must not execute), "armed" when this advance took
// the hint to the armed stage, "confirmed" when the stage was already
// armed and the caller runs its destructive action (and closes).
//
// REACTIVITY: `key`/`stage` carry their automatic property-change
// signals (keyChanged/stageChanged), and arm/advance/close emit
// confirmStateChanged for imperative subscribers. (The obvious name,
// armedChanged, is already this type's `armed` property notify signal
// and cannot be declared again - qmllint reports it duplicated-name.)
// Bindings re-evaluate through stageFor(key)'s reads of key/stage, so
// a delegate's deleteOpen / deleteStage follows the machine without
// polling it.
QtObject {
  id: confirm

  // null when closed. Panels pass the stable identity they key rows by.
  property var key: null
  property int stage: 0

  readonly property bool open: confirm.key !== null
  readonly property bool armed: confirm.open && confirm.stage >= 1

  signal confirmStateChanged()

  function isArmed(key) {
    return confirm.open && confirm.key === key
  }

  // The stage this key's row should render: the live stage for the open
  // key, 0 for any other. The binding form of isArmed+stage above.
  function stageFor(key) {
    return confirm.isArmed(key) ? confirm.stage : 0
  }

  function arm(key) {
    if (key === null || key === undefined || key === "") return
    confirm.key = key
    confirm.stage = 1
    confirm.confirmStateChanged()
  }

  // Advance the open key's confirmation by one press. A key that is not
  // the open key is refused outright ("ignored") - identity, not the
  // caller's current index, decides whether anything may execute.
  function advance(key) {
    if (!confirm.isArmed(key)) return "ignored"
    if (confirm.stage >= 2) return "confirmed"
    confirm.stage++
    confirm.confirmStateChanged()
    return "armed"
  }

  function close() {
    if (!confirm.open && confirm.stage === 0) return
    confirm.key = null
    confirm.stage = 0
    confirm.confirmStateChanged()
  }
}
