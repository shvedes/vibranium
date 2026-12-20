// Shared annotation vocabulary: the tool order, each tool's icon/key/tip/label
// and the ink palette. The media player's edit panel and its keyboard verbs
// both read this table, so a tool added here gains its control and its
// shortcut without a second list to keep in step.
.pragma library

// The tools the viewer offers: the hand that moves the picture, every ink
// tool, the eraser and the picture blur. Pan is a viewer-only utility; crop is
// the viewer's full-width document action, not a grid tool.
var VIEWER_TOOLS = ["pan", "brush", "line", "arrow", "arrowCorner", "rect",
  "ellipse", "text", "eraser", "blur"]

var PALETTE = ["#ffffff", "#000000", "#ff5555", "#50fa7b",
  "#8be9fd", "#f1fa8c", "#bd93f9", "#ffb86c"]

var TOOL_META = {
  pan: { icon: "hand", key: "H", tip: "Move (H)", label: "Move" },
  brush: { icon: "brush", key: "B", tip: "Brush (B)", label: "Brush" },
  line: { icon: "line", key: "L", tip: "Line (L)", label: "Line" },
  eraser: { icon: "eraser", key: "E", tip: "Eraser (E)", label: "Eraser" },
  arrow: { icon: "arrow", key: "A", tip: "Arrow (A)", label: "Arrow" },
  arrowCorner: { icon: "arrow-corner", key: "N", tip: "Elbow arrow (N)", label: "Elbow" },
  rect: { icon: "selection", key: "G", tip: "Rectangle (G)", label: "Rectangle" },
  ellipse: { icon: "circle", key: "O", tip: "Ellipse (O)", label: "Ellipse" },
  blur: { icon: "hypr-blur", key: "D", tip: "Blur (D)", label: "Blur" },
  text: { icon: "text", key: "T", tip: "Text (T)", label: "Text" }
}

var COLOR_NAMES = {
  "#ffffff": "white", "#000000": "black", "#ff5555": "red",
  "#50fa7b": "green", "#8be9fd": "cyan", "#f1fa8c": "yellow",
  "#bd93f9": "purple", "#ffb86c": "orange"
}

function viewerTools() {
  return VIEWER_TOOLS.slice()
}

function palette() {
  return PALETTE.slice()
}

// The tool a printable shortcut selects, or "" when the key belongs to
// something else. One table owns both the visible tip and the binding, so a
// rebound tool cannot advertise the old letter.
function toolForShortcut(letter) {
  const wanted = String(letter ?? "").toUpperCase()
  if (wanted.length !== 1) return ""
  for (let i = 0; i < VIEWER_TOOLS.length; i++) {
    const tool = VIEWER_TOOLS[i]
    const meta = TOOL_META[tool]
    if (meta !== undefined && meta.key === wanted) return tool
  }
  return ""
}

// The palette's spoken names, for the one place a tool label names a color.
// Anything outside the palette is echoed verbatim, which keeps a caller's
// custom ink readable instead of blank.
function colorName(value) {
  return COLOR_NAMES[value] || value
}
