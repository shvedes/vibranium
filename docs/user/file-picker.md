# File picker

Vibranium has a native file picker shared by its apps and available to
scripts. Text Editor, Paint, Canvas and the Media Player open it for saving,
opening and choosing folders, and `vb-shell filePicker` gives any other
program the same window.

## The window

The sidebar holds the usual places and the folders from both GTK bookmark
files (`~/.config/gtk-3.0/bookmarks` and `~/.config/gtk-4.0/bookmarks`). Drag
its right edge to resize it; the book button in the toolbar slides the whole
panel in and out. Right click a folder to bookmark it, or a file to bookmark
its parent folder. Remote GTK bookmarks are kept untouched. A local bookmark
change is written to the GTK3 file and, when that file exists, to the GTK4
file as well, so a removal cannot return from the other version. A GTK
bookmark that is already one of the Places folders is hidden from the
Bookmarks list instead of appearing twice; hiding it does not edit the file.

Places only lists folders that actually exist, following directory symlinks,
so a machine without a Desktop or Music folder does not offer dead rows. If
`XDG_DESKTOP_DIR` points at `$HOME`, the duplicate Desktop alias is dropped.
Mounted filesystems other than the root and the system pseudo-filesystems
appear under **Devices**, read from `/proc/mounts`; the list refreshes
whenever the window opens. Clicking a device opens its mount point.

One toolbar button cycles the three views **icons** → **list** → **details**;
a right click walks the same ring backwards, and its tooltip names the current
view. The picker never selects an entry on its own; opening a folder starts
with an empty selection. Switching views fades the listing out and back in on
the same short beat as entering a folder; the listing holds its scroll position through
the swap, including the header row that only the details view carries. List and
details rows are zebra striped, and the stripes stay put when a tree branch
collapses. The details view adds size, type and modification columns whose
headers sort the listing; drag a column edge to resize it. The sorted column
shows a small chevron pointing down for ascending and up for descending. The
sort menu also carries **Hidden files last** and **Folders first** checkboxes.
The tree button in the details view expands folders in place, sliding the
disclosure chevrons in and rotating them as a branch opens, with one lazy scan
per opened folder, including symlinked folders. A sheet stops at 300 entries
and says it is showing the first 300; the flat view still lists the whole
folder. Branches larger than 120 children fade in at full height instead of
staggering, and leaving tree mode with a large sheet returns to the flat list
without the collapse animation. In tree mode a double click on a folder expands
or collapses it instead of entering it; the folder's context menu keeps **Open
in this window** for a real visit. Sorting, the view, hidden
files, the two sort options, the preview pane, tree mode, bookmarks panel, zoom,
column widths and the sidebar width are remembered in the `filePicker` section
of `$VIBRANIUM_STATE/shell.json`, together with the last folder per caller.

Click the path in the top bar to type a new location. The field itself expands
into a dimmed dropdown with matching folders as you type; while it is open the
field and dropdown share one continuous outline. Enter opens the highlighted
folder and Escape closes it. The chevron at the field's right edge stays
visible: it points up while the dropdown is open and puts the field away
without leaving, and points down while closed to open it again. Ctrl+W in either path field deletes one path segment rather than the
whole line. The footer path field has a clear button at its right edge that
turns red on hover. The file type filter sits beside **Cancel** in the footer.
The status bar is the bottommost strip and reports visible folders, files,
their total size and the free space on the current filesystem, each with its
own icon.

Detailed columns have visible separators: drag one to resize the column. The
whole file view, column headers included, scrolls horizontally when the window
is too narrow. Clicking anywhere outside the footer path field returns focus to
the file view, so the arrow keys and Ctrl+A work immediately. The mouse wheel
scrolls in the conventional direction (wheel up moves toward the top); a wheel
notch eases through a short step, and a trackpad's pixel deltas are applied
directly.

Use Ctrl + `+` / Ctrl + `-` or Ctrl+wheel over the listing to zoom all three
views; Ctrl+0 restores the default size.

Dragging from empty space draws a selection box and highlights every row it
touches; in a single-file request the drag resolves to the last touched row
when the mouse is released. The selected row, or each contiguous run of
selected rows, is framed by a faint one-pixel outline drawn inside the row, so
the border never changes the row height. Icon tiles are inset from their grid
cells, leaving a small margin between neighbouring entries, and dot entries are
drawn slightly dimmed in every view. Ctrl-click
toggles one row and Ctrl+A selects all. Mouse
dragging no longer scrolls the list, so it cannot steal the rubber band. The
preview pane slides in and out with the motion policy, decodes images at
thumbnail size and shows small text files; its frame follows the picture's
aspect ratio, and other formats keep their icon. The selected filename scrolls
smoothly when it does not fit, even with animations reduced. Audio and video
selections also show a short MediaInfo summary (duration, resolution, codecs,
channels, sample rate and bitrate) with an icon per fact. Image thumbnails are
drawn without a frame.

Modified times use the shell's clock format (`shell.time.format`): the same
shared `Clock.js` labels the bar, notifications and this picker.

| Action | What it does |
|---|---|
| Double click a folder | Enters it (tree mode expands or collapses it) |
| Double click a file | Opens it (save mode fills the name instead) |
| ++enter++ | Opens the selection, or enters the selected folder |
| Drag from empty space | Selects a range of rows in a multi-file request |
| ++up++ / ++down++ | Moves the selection |
| ++backspace++ | Goes to the parent folder |
| ++ctrl++ + ++l++ | Opens the top path dropdown |
| ++ctrl++ + ++w++ | Deletes one segment in a path field |
| Ctrl + `+` / Ctrl + `-` | Zooms the file view |
| Ctrl + `0` | Resets the file-view zoom |
| ++ctrl++ + ++h++ | Toggles hidden files |
| ++escape++ | Closes the path dropdown, then closes the picker |

The path field at the bottom accepts a typed path and `~`; its icon switches
between file and folder as the target changes. The clear button on its right
edge empties the field and returns focus to it. The file type filter, **Cancel**
and the action button follow it. **Cancel** dismisses the request. The action
button reads **Open**, **Select Folder** or **Save** depending on the request.
A save to an existing file asks for a second press before replacing it.

## Options

A request can set:

| Option | Meaning |
|---|---|
| `mode` | `open`, `save` or `folder` (default `open`) |
| `title` | Window title |
| `multiple` | Allow a multi-file open; save and folder mode ignore it |
| `filters` | `[{name, globs}]`, a list of globs, or bare extensions |
| `path` | Directory to start in; `~` is expanded |
| `name` | Save-mode file name |
| `minSize`, `maxSize` | Size gate in bytes |

Filters are case-insensitive. `*.png`, `.png` and `png` all mean the same
thing, and `?` matches one character. An **All files** filter is always
appended.

## From a script

`pick` opens the window, blocks until it settles, and prints one shell-quoted
absolute path per line:

```sh
vb-shell filePicker pick '{"mode":"open","multiple":true,"filters":[{"name":"Images","globs":["*.png","*.jpg"]}]}'
vb-shell filePicker pick '{"mode":"save","path":"/tmp","name":"note.txt"}'
vb-shell filePicker pick '{"mode":"folder","title":"Choose a project"}'
```

Escape and **Cancel** exit with status 1 and print nothing. Picking a file
exits 0.

The other calls control the same window without blocking:

```sh
vb-shell filePicker open '{"mode":"open"}'
vb-shell filePicker status
vb-shell filePicker cancel
vb-shell filePicker close
vb-shell filePicker toggle
```

`open` starts the picker and returns `{id, pending}`. `status` reports the
open visit. `close` hides the window, and `cancel` discards the pending
selection. The `pick` variant is the one to use in a script that needs the
answer.

Apps use the same component internally: `FilePicker.ask(options, caller)`
returns a request id, and their handlers listen for `accepted(id, paths)` or
`dismissed(id)`. Calls without an explicit `path` resume that caller's last
folder. Starting a second request while one is open returns 0 instead of
replacing the visit.

Bare `vb-shell filePicker pick` and `filePicker open` requests always start
in `$HOME`; an explicit `path` in the JSON options still wins.
