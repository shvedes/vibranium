# Dropdowns

`src/ui-kit/Vibranium/Common/Ui/Dropdown.qml`,
`src/ui-kit/Vibranium/Common/Ui/DropdownField.qml`,
`src/ui-kit/Vibranium/Common/Ui/FieldLabel.qml` and
`src/ui-kit/Vibranium/Common/Ui/DropdownPlace.js` are the shell's dropdowns. A
surface declares one `Dropdown` and as many `DropdownField`s as it has
list-shaped options; a field requests the list, the
list owns everything about being open.

## Components

| Type | Responsibility |
| --- | --- |
| `DropdownField` | The heading, the visible control, its value and inline status, the expanding chevron, the pointer and keyboard gesture that requests the list. |
| `FieldLabel` | A heading with an optional explanation glyph and the shared `ToolTip`. Also used by non-dropdown form fields. |
| `Dropdown` | The panel: entries, placement, the keyboard, focus, dismissal, motion, and the selection mark. |
| `DropdownPlace.js` | The pure placement decision, unit tested without a window. |

The visible trigger belongs to the field, and the list belongs to the surface,
so one list serves every field and a form never builds a hidden popup tree per
row.

## Field interface

| Property | Meaning |
| --- | --- |
| `label` | The heading above the control. |
| `help` | Explanation shown by the heading's info glyph. Empty removes the glyph. |
| `helpObjectName` | Name reported by the glyph, for probes and accessibility tooling. |
| `value` | The text on the control. Empty paints `Not available`. |
| `detail` / `detailError` | Secondary text on the value's line; `detailError` paints it red. |
| `available` | The full disabled state: dimmed field, blocked click, forbidden cursor. |
| `leadingIcon` / `leadingIconAccent` | Optional glyph inside the control, optionally in the accent color. |
| `dropdown` | The shared `Dropdown` this field opens. Null makes the field a read-only display. |
| `controlItem`, `helpItem`, `hitArea` | Read-only handles for anchoring and probes. |
| `expanded` | True while the shared list is open and anchored to this control. |

`open()` emits `activated` (the host can name the option it is about to show)
and then asks the list to open. The hit area is the control only: the heading
and the space above it never open, close, or highlight the trigger.

## List interface

| Property | Meaning |
| --- | --- |
| `entries` | Array of entry records. May be replaced while open; the cursor is re-synced by selection id. |
| `currentId` | The entry in effect. Matched by `id`, never by index. |
| `title` | Accessible name for the list. |
| `anchorItem` | The control the panel hangs off. Set by `show()`. |
| `open` | True from the open request until the close starts. The reveal is separate. |
| `rowHeight`, `rowSpacing`, `padding` | List rhythm. |
| `minWidth`, `maxWidth`, `maxHeight` | Panel size bounds. |
| `edge`, `gap` | Surface inset and distance from the trigger. |
| `listObjectName` | Name of the flickable, for probes and accessibility tooling. |

Methods: `show(anchor)`, `close()`, `toggle(anchor)`. Signals: `activated(entry)`,
`closed()`.

Entry records:

```qml
{ id: "a4", label: "A4", detail: "", icon: "printer",
  disabled: false, default: false }
```

`detail` is secondary text on the label's line. `icon` names a themed glyph.
`default` accents that glyph. `disabled` dims the row, refuses activation, and
keeps keyboard navigation off it. Separator records are skipped the same way.
An empty model never opens, and a list whose model empties while open closes.

## Placement

`DropdownPlace.place()` receives the trigger rectangle, the surface bounds, the
desired panel size, the gap and the edge inset:

1. Below the trigger when the lower side can hold the whole panel.
2. Above only when the lower side cannot and the upper side can.
3. Otherwise the side that can hold at least one row; if both can, the roomier
   side.
4. The panel height is capped to the chosen side's room and the list scrolls
   inside it. The panel therefore does not spill onto its own trigger.
5. The cross axis clamps inside the surface; the width is capped the same way.

The one unavoidable overlap is a trigger that leaves no room on either side of
itself; there the panel fits inside the surface as a last resort. Placement is
re-evaluated from live anchor geometry, so a row that moves or resizes
re-places the panel.

The panel is an item of the surface that declares it, so it is clipped by that
surface's window. This is the platform restriction: a plain application window
paints only inside itself, and a Quickshell popup surface cannot attach to one
(a popup window parent must be a Quickshell window). A dropdown in a shell
surface gets the same placement decision against that surface's bounds.

## Lifecycle and input

`open` reports the destination from the first frame while `_reveal` carries the
presentation, so an interrupted open or close reverses from its live value.
`MotionPolicy.enabled` gates the reveal; with motion off the value lands in the
same tick. `closed()` fires for every dismissal, including the close that
follows an activation.

The list owns focus while open: Up/Down, Home/End, Return/Space/Enter, Escape
and Tab, plus pointer hover and click. A disabled row is skipped by all of
them. On close, focus returns to the control that opened the list unless the
host has already moved it elsewhere.

The list never writes the host's selection. `activated(entry)` hands the record
back untouched, so a refused or replaced activation cannot leave the list and
its trigger disagreeing.

## Consumer checklist

- Declare one `Dropdown` filling the surface's overlay area.
- Bind `entries`, `currentId` and `title` to the option the active field is
  serving; they stay live while the list is open.
- Give each field `dropdown: <that list>` and route `activated` to the action
  that records which option is open.
- Handle the list's `activated(entry)` by writing the selection through the
  host's own state, then let the list close itself.
- No per-instance placement overrides, timers, or duplicate open flags.

`src/apps/file-manager/qml/FileManager/FileManagerPrintDialog.qml` is the
reference consumer.
