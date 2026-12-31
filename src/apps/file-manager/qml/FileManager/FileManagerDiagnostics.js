.pragma library

// Diagnostics presentation and plain-text report helpers. The window owns
// the loaded report state; these functions derive the summary labels, count
// rows, health-bar segments and copied report from that state.

function summaryLabel(state) {
  if (state === "healthy") return "Operational"
  if (state === "partial") return "Partially operational"
  if (state === "degraded") return "Degraded"
  return "Unknown"
}

function countRows(summary) {
  const counts = summary?.counts ?? ({})
  const rows = []
  const states = ["healthy", "degraded", "missing", "blocked"]
  for (let i = 0; i < states.length; i++) {
    const count = Number(counts[states[i]] ?? 0)
    if (count > 0) rows.push({ state: states[i], count: count })
  }
  return rows
}

function segments(summary) {
  const total = Number(summary?.total ?? 0)
  if (total <= 0) return []
  return countRows(summary)
}

// The report is a plain-text rendering of the same backend contract the
// dialog shows, including every message, detail, impact and resolution. It
// never adds a fact the backend did not report.
function report(summary, daemons, groups) {
  const state = summary?.state
  const daemonCount = Array.isArray(daemons) ? daemons.length : 0
  const total = Number(summary?.total ?? daemonCount)
  const lines = ["Diagnostics", "",
    summaryLabel(String(state ?? "")) + " · " + total + " checks"]
  const counts = countRows(summary)
  if (counts.length > 0)
    lines.push(counts.map(row => row.count + " " + row.state).join("   "))

  const list = Array.isArray(groups) ? groups : []
  for (let g = 0; g < list.length; g++) {
    const group = list[g]
    lines.push("", String(group.title ?? "").toUpperCase())
    const checks = Array.isArray(group.checks) ? group.checks : []
    for (let c = 0; c < checks.length; c++) {
      const check = checks[c]
      const id = String(check.id ?? check.name ?? "")
      const version = String(check.version ?? "")
      const description = String(check.description ?? "")
      let head = id
      if (version !== "") head += " " + version
      if (description !== "") head += (version !== "" ? " · " : "  ") + description
      lines.push(head + " — " + String(check.state ?? ""))
      const message = String(check.message ?? "")
      if (message !== "") lines.push("  " + message)
      const details = Array.isArray(check.details) ? check.details : []
      for (let d = 0; d < details.length; d++)
        lines.push("  " + String(details[d] ?? ""))
      const impact = String(check.impact ?? "")
      if (impact !== "") lines.push("  Impact: " + impact)
      const resolution = String(check.resolution ?? "")
      if (resolution !== "") lines.push("  Resolution: " + resolution)
    }
  }
  return lines.join("\n") + "\n"
}
