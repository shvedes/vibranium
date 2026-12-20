.pragma library

// The Paint tool rail. One table owns the button, the shortcut and the spoken
// label, so a rebound tool cannot advertise its old letter.

var TOOLS = [
  { id: "brush", icon: "brush", key: "B", label: "Brush" },
  { id: "pencil", icon: "pencil", key: "P", label: "Pencil" },
  { id: "spray", icon: "spray", key: "S", label: "Spray" },
  { id: "eraser", icon: "eraser", key: "E", label: "Eraser" },
  { id: "line", icon: "line", key: "L", label: "Line" },
  { id: "rect", icon: "selection", key: "R", label: "Rectangle" },
  { id: "ellipse", icon: "circle", key: "O", label: "Ellipse" },
  { id: "fill", icon: "droplet", key: "F", label: "Fill" }
]

// Brush widths offered by the size control. Brush, pencil and eraser all
// follow the chosen width; the pencil is not a hidden one-pixel tool.
var SIZES = [1, 2, 3, 5, 8, 12, 20, 32, 48, 64]

function has(id) {
  const wanted = String(id === undefined || id === null ? "" : id)
  for (let i = 0; i < TOOLS.length; i++) {
    if (TOOLS[i].id === wanted) return true
  }
  return false
}

function resolve(id) {
  const wanted = String(id === undefined || id === null ? "" : id)
  return has(wanted) ? wanted : "brush"
}

function meta(id) {
  const wanted = resolve(id)
  for (let i = 0; i < TOOLS.length; i++) {
    if (TOOLS[i].id === wanted) return TOOLS[i]
  }
  return TOOLS[0]
}

function toolForShortcut(letter) {
  const wanted = String(letter === undefined || letter === null ? "" : letter).toUpperCase()
  if (wanted.length !== 1) return ""
  for (let i = 0; i < TOOLS.length; i++) {
    if (TOOLS[i].key === wanted) return TOOLS[i].id
  }
  return ""
}

function clampSize(value) {
  const n = Math.round(Number(value))
  if (!isFinite(n)) return 6
  return Math.max(1, Math.min(64, n))
}

// Airbrush output for one sample. Classic Paint is deliberately sparse: the
// same spot darkens as the pointer is held, instead of a dense stipple. The
// surface calls this every pointer sample and on its continuous spray clock.
function sprayCount(width, distance) {
  const rawWidth = Number(width)
  const rawTravel = Number(distance)
  const radius = Math.max(1.5, Math.abs(isFinite(rawWidth) ? rawWidth : 0) / 2)
  const travel = Math.max(0, isFinite(rawTravel) ? rawTravel : 0)
  return Math.max(1, Math.min(18, Math.round(radius * 0.45 + travel * 0.2)))
}

// The next stop in the size ladder; the wheel and the +/- keys walk it.
function stepSize(current, direction) {
  const value = clampSize(current)
  const dir = Number(direction) < 0 ? -1 : 1
  if (dir > 0) {
    for (let i = 0; i < SIZES.length; i++) {
      if (SIZES[i] > value) return SIZES[i]
    }
    return 64
  }
  for (let i = SIZES.length - 1; i >= 0; i--) {
    if (SIZES[i] < value) return SIZES[i]
  }
  return 1
}
