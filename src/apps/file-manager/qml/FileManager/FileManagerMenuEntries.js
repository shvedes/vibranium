.pragma library

// Menu entry models for the File Manager sort and group menus. The window
// supplies the current pane prefs; entries are plain objects consumed by the
// context menu, so the check and payload rules can be unit-tested here.

function sortCascadeEntries(key, descending, hiddenLast, foldersFirst, tree) {
  return [
    { label: "Name", indicator: "radio", checked: key === "name", payload: "sort:name" },
    { label: "Size", indicator: "radio", checked: key === "size", payload: "sort:size" },
    { label: "Modified", indicator: "radio", checked: key === "modified", payload: "sort:modified" },
    { label: "Type", indicator: "radio", checked: key === "type", payload: "sort:type" },
    { label: "Git", indicator: "radio", checked: key === "git", payload: "sort:git" },
    { label: "Created", indicator: "radio", checked: key === "created", payload: "sort:created" },
    { separator: true },
    { label: "Ascending", indicator: "radio", checked: !descending, payload: "direction:asc" },
    { label: "Descending", indicator: "radio", checked: descending, payload: "direction:desc" },
    { separator: true },
    { label: "Hidden files last", indicator: "check", checked: hiddenLast === true, payload: "hiddenLast" },
    { label: "Folders first", indicator: "check", checked: foldersFirst !== false, payload: "foldersFirst" },
    { label: "Tree view", indicator: "check", checked: tree === true, payload: "tree" }
  ]
}

function groupCascadeEntries(key) {
  return [
    { label: "Don't group", indicator: "radio", checked: key === "none", payload: "group:none" },
    { separator: true },
    { label: "Name", indicator: "radio", checked: key === "name", payload: "group:name" },
    { label: "Type", indicator: "radio", checked: key === "type", payload: "group:type" },
    { label: "Size", indicator: "radio", checked: key === "size", payload: "group:size" },
    { label: "Date modified", indicator: "radio", checked: key === "modified", payload: "group:modified" },
    { label: "Date created", indicator: "radio", checked: key === "created", payload: "group:created" }
  ]
}
