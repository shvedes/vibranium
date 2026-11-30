.pragma library

// Grid page composition: section headers woven into a flat cell list.
//
// A new section tag starts a fresh row with a full-width header slot followed
// by invisible spacers up to the next column boundary. The pool keeps chrome
// slots identity-stable between recompositions, because the row diff compares
// object identity rather than value - a fresh spacer object per weave would
// read as a replaced row every time.
//
// Pure JS: the caller owns the pool handle and the column count, so startup
// preload can weave with the deterministic count derived from the page
// declaration while the live panel uses its measured grid.

function createPool() {
  return { spacers: [], headers: {} }
}

function spacerAt(pool, i) {
  while (pool.spacers.length <= i) {
    pool.spacers.push({
      type: "spacer",
      uid: "sp#" + pool.spacers.length,
      selectable: false
    })
  }
  return pool.spacers[i]
}

function headerFor(pool, section) {
  if (pool.headers[section] === undefined) {
    pool.headers[section] = {
      type: "header",
      uid: "hdr:" + section,
      label: section,
      selectable: false
    }
  }
  return pool.headers[section]
}

// The install plan for a row set. A wholesale install cannot glide: its rows
// arrive through one model write, so there is no gap or displaced row for a
// transition to describe. A ranked search re-orders most rows per keystroke,
// so it installs instantly too. The caller supplies the live flags because
// the panel and the menu singleton own them.
function rowSyncPlan(input) {
  const wideProjection = input.searching && input.rowCount > input.fullRows
  const reveal = input.intent === "reveal"
  const scopedGiant = reveal && input.scopedActive && !input.searching
    && input.sourceCount > input.fullRows
  // Clearing the "/" filter restores the whole row set under a card that is
  // still growing. Add/remove transitions here slide rows through a viewport
  // narrower than their final layout, which reads as a content jump on top of
  // the height tween. Install the restored set at its final positions instead.
  const modeRestore = input.modeRestore === true
  const wholesale = !reveal || wideProjection
  const ranked = input.searching
  const glide = !wholesale && !ranked && !scopedGiant && !modeRestore
    && input.rowCount <= input.fullRows && input.animationsEnabled
  const blocker = reveal
    ? (wideProjection ? "wide-projection"
      : (ranked ? "ranked-projection" : (modeRestore ? "mode-restore" : "")))
    : input.intent
  return {
    intent: input.intent,
    wholesale: wholesale,
    glide: glide,
    blocker: blocker
  }
}

function composeGridRows(pool, items, cols) {
  const c = Math.max(1, Math.floor(Number(cols) || 1))
  const out = []
  let lastSection = null
  const padToRowEnd = () => {
    while (out.length % c !== 0)
      out.push(spacerAt(pool, out.length))
  }
  for (let i = 0; i < items.length; i++) {
    const item = items[i]
    // A search bucket arrives as a labelled separator, not a `section` tag.
    // In a list it paints as a divider; in a grid it was painted as an action
    // cell whose glyph fell back to the label's first letter ("A" from "All
    // emojis"), unselectable but in the cursor order. Weave it as a header
    // instead and consume the separator row.
    const label = String(item.label ?? "")
    const sepHeader = item.type === "separator" && label !== ""
    const section = sepHeader ? label : String(item.section ?? "")
    if (section !== "" && section !== lastSection) {
      padToRowEnd()
      out.push(headerFor(pool, section))
      while (out.length % c !== 0)
        out.push(spacerAt(pool, out.length))
      lastSection = section
    }
    if (!sepHeader) out.push(item)
  }
  return out
}
