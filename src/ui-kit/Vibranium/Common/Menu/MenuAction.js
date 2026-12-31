.pragma library

// Pure decision rules for the menu's shared row actions.
//
// MenuRowActions.qml owns the mutations a row can cause (state writes,
// command/call execution, focus and collapse callbacks). What it does not
// own is the arithmetic and shape of those decisions: how a Registry call
// spec is tokenized and routed, how an editor's numeric text is parsed and
// quantized, how a flow backtrack prunes its answered stages, and what the
// two-stage delete confirmation says. Those rules live here so they can be
// pinned without constructing a shell.
//
// The caller performs every side effect; nothing here touches QML objects,
// stores or global state.

.import "MenuLib.js" as MenuLib

// Tokenize an internal call spec: "<target> <method> [args...]" with %v
// substitution in the arguments (performed by the caller). A spec with fewer
// than two tokens is not a call.
function callSpec(spec) {
  const parts = String(spec ?? "").trim().split(/\s+/).filter(p => p !== "")
  if (parts.length < 2) return null
  return { target: parts[0], method: parts[1], args: parts.slice(2) }
}

// Standalone apps have no shell Registry facade: their call specs route
// through the vb-shell D-Bus client instead of Registry.call.
function isStandalone(target, ids) {
  return !!(ids && ids[target] === true)
}

// The numeric seed an editor shows when it opens on a number/range row:
// the live store value, else the row's own value, else its minimum.
function numericSeed(item, liveValue) {
  if (!item) return 0
  const fallback = liveValue === undefined || liveValue === null
    ? (item.value !== undefined ? item.value : item.min)
    : liveValue
  const n = Number(fallback)
  return isFinite(n) ? n : Number(item.min) || 0
}

// Quantized, clamped result of stepping a numeric row. `stepSize`, `lo` and
// `hi` are already resolved by the caller (delegate context overrides the
// normalized row). Returns the current value when the step cannot move.
function stepValue(current, direction, stepSize, lo, hi) {
  const size = Number(stepSize) || 1
  const next = MenuLib.quantize(MenuLib.clamp(
    Number(current) + Number(direction) * size, lo, hi))
  return next
}

// Parse the text an editor committed for a number/range row. Returns null
// when there is nothing to commit (empty or non-numeric text), otherwise the
// quantized, clamped value.
function commitNumeric(raw, lo, hi) {
  const typed = MenuLib.leadingNumber(String(raw ?? "").trim())
  if (typed === null) return null
  return MenuLib.quantize(MenuLib.clamp(typed, lo, hi))
}

// Copy-on-write backtrack of a staged flow's answered values and visited
// stages. Revisiting `prev` clears every value answered at or after it,
// drops visited entries at or after it, and appends `prev` as the new tip.
function flowBacktrack(flow, currentIndex) {
  const values = flow && flow.values && typeof flow.values === "object" ? flow.values : {}
  const visited = Array.isArray(flow && flow.visited) ? flow.visited : []
  let prev = visited.length > 1 ? visited[visited.length - 2] : Number(currentIndex) - 1
  if (!Number.isInteger(prev) || prev < 0) prev = Number(currentIndex) - 1
  const keep = {}
  for (const k in values) if (Number(k) < prev) keep[k] = values[k]
  return {
    index: prev,
    values: keep,
    visited: visited.filter(i => Number(i) < prev).concat([prev])
  }
}

// The two-stage confirmation descriptor for a row carrying `delCommand`.
// A row without one has no delete confirmation.
function deleteConfirm(item) {
  if (!item || typeof item.delCommand !== "string" || item.delCommand === "") return null
  return {
    stages: 2,
    hint: "Press Delete again to remove " + String(item.label ?? "this item"),
    armed: "<b><u>Press Delete again to confirm removal</u></b>",
    label: "Remove " + String(item.label ?? "item")
  }
}
