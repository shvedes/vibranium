.pragma library

function labelFor(item) {
  switch (String(item.kind ?? "track")) {
  case "artist": return "Artists"
  case "album": return "Albums"
  case "playlist": return "Playlists"
  case "track": return item.itemType === "video" ? "Videos" : "Songs"
  case "page":
    return item.id === "FEmusic_moods_and_genres_category" ? "Moods & genres" : "Browse"
  default: return "Browse"
  }
}

function backendTitle(section) {
  const title = String(section.title ?? "").trim()
  return title === "Results" ? "" : title
}

function searchHeading(section) {
  const title = backendTitle(section)
  if (title !== "")
    return title
  const items = section.items ?? []
  if (items.length === 0)
    return ""
  const kind = String(items[0].kind ?? "track")
  if (!items.every(item => String(item.kind ?? "track") === kind))
    return ""
  if (kind === "track")
    return items.every(item => item.itemType === "video") ? "Videos" : "Songs"
  return kind === "artist" || kind === "album" || kind === "playlist"
    ? labelFor(items[0]) : ""
}

function exploreSections(sections) {
  const display = []
  for (const section of sections) {
    if (backendTitle(section) !== "") {
      display.push(section)
      continue
    }

    // A flat, untitled shelf may contain several destinations or kinds.
    // The groups appear in first-seen order and keep their item order.
    const groups = new Map()
    for (const item of section.items ?? []) {
      const label = labelFor(item)
      if (!groups.has(label))
        groups.set(label, { title: label, items: [] })
      groups.get(label).items.push(item)
    }
    const first = groups.values().next().value
    if (section.more) {
      if (first)
        first.more = section.more
      else
        display.push({ title: "Browse", items: [], more: section.more })
    }
    for (const group of groups.values())
      display.push(group)
  }
  return display
}
