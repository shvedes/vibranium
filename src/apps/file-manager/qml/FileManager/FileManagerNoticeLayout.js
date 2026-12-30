.pragma library

// Stack offsets for the File Manager operation notice pile. Entries are
// oldest first, and each card is placed upward from the pile's bottom anchor
// by its own negative y; the newest card therefore takes the bottom slot and
// older cards move up as the stack grows. Rebuilt eagerly from the entry list
// and measured card heights, never from the y binding itself.
function stackOffsets(notices, gap) {
  const byId = {}
  const list = Array.isArray(notices) ? notices : []
  const spacing = Number(gap) || 0
  let offset = 0
  for (let i = list.length - 1; i >= 0; i--) {
    const entry = list[i]
    if (!entry) continue
    const h = Number(entry.cardHeight) || 0
    byId[entry.noticeId] = -(offset + h)
    offset += h + spacing
  }
  return byId
}
