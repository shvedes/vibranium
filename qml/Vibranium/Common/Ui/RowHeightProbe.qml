pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// Resting row height from the live line metrics the row delegates use.
//
// measure depends only on whether each line is empty, plus the two
// ceil(FontMetrics.height) values at Ui.fontL (label) and Ui.fontXs (sub),
// Ui.rowPadV and Ui.rowMinH. FontMetrics.height is a property of the font,
// not of the string it is read for, so there is no per-string quantity to
// cache: distinct labels with the same emptiness pattern return the same
// height, and a string-keyed cache only risks serving a height measured
// under older font tokens.
//
// The arithmetic matches the delegates: each present line contributes
// ceil(FontMetrics.height), a present sub line adds the 1px gap between
// the lines, and the result adds 2 * Ui.rowPadV and floors at Ui.rowMinH.
// measure reads the FontMetrics heights directly and mutates no state,
// so a binding that calls it re-evaluates when a height changes -> font
// settling and token changes need no cache invalidation edge.
//
// A negative return means "not measurable": both lines empty, or a needed
// FontMetrics height still <= 0. The floor belongs to the caller:
// PanelCard.rowRestHeight maps a negative answer to Ui.rowMinH, and
// TwoPaneMetrics takes Math.max(Ui.rowMinH,...) for its constant row.
Item {
  id: root

  // Retained for API compatibility -> no cache sits behind this bound, so
  // it has no effect. measure derives its result afresh on every call.
  property int maxEntries: 512
  // Family for both FontMetrics. A consumer that renders per-row fonts
  // sets this to the row's own family before measuring.
  property string probeFamily: Ui.fontFamily

  FontMetrics {
    id: labelFontMetrics
    font.pixelSize: Ui.fontL
    font.family: root.probeFamily
  }
  FontMetrics {
    id: subFontMetrics
    font.pixelSize: Ui.fontXs
    font.family: root.probeFamily
  }

  // Resting height of one row for the given label/sub emptiness pattern.
  // The strings themselves do not enter the arithmetic beyond empty vs
  // non-empty (null/undefined count as empty).
  function measure(label, sub) {
    const lab = label === undefined || label === null ? "" : String(label)
    const sb = sub === undefined || sub === null ? "" : String(sub)
    if (lab === "" && sb === "") return -1
    let colH = lab === "" ? 0 : Math.ceil(labelFontMetrics.height)
    if (colH <= 0) return -1
    if (sb !== "") {
      const sh = Math.ceil(subFontMetrics.height)
      if (sh <= 0) return -1
      colH += 1 + sh
    }
    return Math.max(Ui.rowMinH, colH + 2 * Ui.rowPadV)
  }

  // Retained for API compatibility -> nothing is cached, so there is
  // nothing to drop. Values always derive from the live FontMetrics above.
  function clear() {
  }
}
