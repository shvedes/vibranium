.pragma library

// Pure Vim key translation for the text editor window. Qt's key and modifier
// constants are supplied by the caller so the same mapping is unit-testable
// in node-vm without a QML engine.

function modifiersOf(event, qt) {
  const m = Number(event.modifiers) || 0
  return {
    ctrl: (m & (qt.ControlModifier | qt.MetaModifier)) !== 0,
    shift: (m & qt.ShiftModifier) !== 0,
    alt: (m & qt.AltModifier) !== 0
  }
}

function commandKeyForEvent(event, qt) {
  const key = Number(event.key)
  const mods = modifiersOf(event, qt)
  if (key === qt.Key_Escape) return "Escape"
  if (key === qt.Key_Return || key === qt.Key_Enter) return mods.shift ? "S-Enter" : "Enter"
  if (key === qt.Key_Backspace) return "Backspace"
  if (key === qt.Key_Delete) return "Delete"
  if (key === qt.Key_Left) return "Left"
  if (key === qt.Key_Right) return "Right"
  if (key === qt.Key_Home) return "Home"
  if (key === qt.Key_End) return "End"
  if (mods.ctrl) {
    if (key === qt.Key_W) return "C-w"
    if (key === qt.Key_D) return "C-d"
    if (key === qt.Key_A) return "C-a"
    if (key === qt.Key_E) return "C-e"
    if (key === qt.Key_B) return "C-b"
    if (key === qt.Key_F) return "C-f"
    return ""
  }
  if (mods.alt) {
    if (key === qt.Key_B) return "A-b"
    if (key === qt.Key_A || key === qt.Key_F) return "A-f"
    return ""
  }
  return String(event.text || "")
}

function normalKeyForEvent(event, qt) {
  const key = Number(event.key)
  const mods = modifiersOf(event, qt)
  if (mods.ctrl) {
    if (key === qt.Key_R) return "C-r"
    if (key === qt.Key_F) return "C-f"
    if (key === qt.Key_B) return "C-b"
    return ""
  }
  if (key === qt.Key_Escape) return "Escape"
  if (key === qt.Key_Return || key === qt.Key_Enter) return mods.shift ? "S-Enter" : "Enter"
  if (key === qt.Key_Backspace) return "h"
  if (key === qt.Key_Delete) return "x"
  if (key === qt.Key_Left) return "Left"
  if (key === qt.Key_Right) return "Right"
  if (key === qt.Key_Up) return "Up"
  if (key === qt.Key_Down) return "Down"
  if (key === qt.Key_Home) return "Home"
  if (key === qt.Key_End) return "End"
  if (key === qt.Key_PageUp) return "PageUp"
  if (key === qt.Key_PageDown) return "PageDown"
  if (key === qt.Key_Tab) return "Tab"
  return String(event.text || "")
}

function replaceKeyForEvent(event, qt) {
  const key = Number(event.key)
  if (key === qt.Key_Escape) return "Escape"
  if (key === qt.Key_Backspace) return "Backspace"
  if (key === qt.Key_Return || key === qt.Key_Enter) return "Enter"
  return String(event.text || "")
}

// Decide what one key event means for the Vim engine. `paste` requests a
// system-clipboard paste; `handled: false` lets normal TextEdit typing through;
// `handled: true` consumes the event, with an empty `key` swallowing it.
function vimKeyForEvent(event, state, qt) {
  const key = Number(event.key)
  const mods = modifiersOf(event, qt)
  if (mods.ctrl && key === qt.Key_V) {
    return { handled: true, key: "", paste: mods.shift }
  }
  if (state.mode === "insert") {
    if (key === qt.Key_Escape) return { handled: true, key: "Escape", paste: false }
    if (mods.ctrl && key === qt.Key_W) return { handled: true, key: "C-w", paste: false }
    if (state.replace === true) {
      return { handled: replaceKeyForEvent(event, qt) !== "",
        key: replaceKeyForEvent(event, qt), paste: false }
    }
    return { handled: false, key: "", paste: false }
  }
  if (state.mode === "command") {
    return { handled: true, key: commandKeyForEvent(event, qt), paste: false }
  }
  // An unmapped Ctrl chord in normal mode falls through to the native
  // TextEdit bindings; empty plain text is swallowed instead.
  const mapped = normalKeyForEvent(event, qt)
  if (mods.ctrl && mapped === "") return { handled: false, key: "", paste: false }
  return { handled: true, key: mapped, paste: false }
}
