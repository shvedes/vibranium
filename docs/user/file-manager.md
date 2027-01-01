# File Manager

Vibranium's file manager is a native Quickshell window with a single native
backend. Browsing, metadata, copying, moving, renaming, searching, trash and
opening files all go through `vb-file-manager`, a small C++ process speaking
newline-delimited JSON: the QML side never calls `QDir` or `QFile` for an
operation. The window is built from the same tokens as the native file picker,
so the toolbar, path field, zebra rows, accent selection frame, preview pane and
footer match the rest of the shell.

Open it from the launcher, with `Super+E`, or through IPC:

```sh
vb-shell app call fileManager openPath /home/user/Documents
vb-shell app call fileManager openPath /home/user/Pictures/photo.png
vb-shell app call fileManager openPath sftp://host/home/user
vb-shell app call fileManager status
```

A folder path opens that folder. A file path opens its parent folder with the
file selected, so `vb-shell app call fileManager openPath .` from a terminal
works as expected. With no path it starts at Home on a cold shell; reopening
it during the same session returns to the folder last visited and brings the
window to the front. `openPath trash:` opens the Trash view directly.

Several windows can be open at once, each with its own tabs, split view,
history, selection and search state: `Ctrl+N`,
`vb-shell app call fileManager newWindow [PATH]`, or simply invoking the
File Manager again (keybind, launcher, `app open`) — every invocation adds
one window. They share
one native backend, so closing one never interrupts another's operations;
the backend stops only when the last window closes, and a cold reopen
restores the most recent window's tabs (subject to **Restore
tabs**). The **Open new tabs instead of windows** setting (Settings →
Windows) redirects external launches — the keybind, the launcher,
`app open`, `xdg-open`, "open containing folder",
`ShowFolders`/`ShowItems` — to a new tab in the active window instead of a
new window; `Ctrl+N` always opens a window. A mounted network or disk
row's context menu offers the same **Open in** group as a regular folder
(New Tab, Split View, and Terminal for local mounts), so a drive can be
opened directly in the preferred browsing mode. The shell also owns `org.freedesktop.FileManager1`, so
other applications' "Show in Folder" actions open the folder here with
the item selected.

## Archives

Right-click a local archive and hover over **Extract**. **Extract here** uses
the archive’s own folder. **Extract to…** lets you type a destination or
choose one with the folder picker. **Extract & trash archive** extracts the
archive into its own folder and moves the archive to the Trash after the
extraction succeeds. The actions stay disabled until the destination is
writable. If the archive is encrypted, the File Manager prompts for the
password.

Select local files or folders and choose **Compress**. Leave the destination
blank to create the archive in the current folder; a typed destination is
checked as you type, and its field turns red while the folder is missing or
not writable. The archive name carries the chosen format's extension inside
the field, so only the part before the extension is editable. Choose a format,
then set the compression level or add a password when that format supports it.
The dialog remembers the last format you picked, and every format keeps its own
compression level. ZIP
and ZIPX use AES-256 for password protection. RAR is available for extraction.
The operation card shows progress and offers cancellation. Archive creation,
extraction, and paste use the same conflict dialog. **Rename** lets you
choose a new name or accept a numbered one. **Overwrite** replaces the
conflicting items, including the contents of any folders being replaced.
You can keep browsing and performing ordinary file operations while an archive
runs. Closing the File Manager window leaves the archive running, and its
progress is visible when you reopen the window.

The File Manager selects archive workers automatically. TAR.XZ, TAR.ZST
and ZIPX support parallel compression. ZIP and ZIPX can extract independent
files in parallel, and XZ extraction can use multiple workers when the stream
has independent blocks. **Settings → Diagnostics** reports the archive
libraries available to this build.

## The window

The sidebar starts with Places, then the bookmark list, then Networks, then
Disks. Each of those four sections has its own Show switch in the SIDEBAR
section of Settings, so unused sections can be hidden without collapsing the
sidebar; a hidden section folds its height shut under the motion policy
instead of vanishing in one frame. Opening the window does not play that
animation: sections are already at full height, even while the bookmark rows
are still arriving. The bookmark list
mirrors the GTK bookmark file: a folder that is also an XDG place keeps its
bookmark row here, with its own remove star and reorder slot, instead of being
filtered out as a Places duplicate. Every bookmark row shows a filled accent
star followed by its folder icon in the neutral text color; only the star is
accented, and its hover ink crossfades under the motion policy. Clicking the star on its own removes that
bookmark without opening the folder. Dragging a folder
over the section draws an accent insertion line before the row it will land
above; the inserted row is otherwise silent. Right clicking a Places row opens
the same two open actions without the bookmark metadata, and the Trash row at
the end of Places has its own menu with a red Empty Trash action that asks for
confirmation without opening the Trash view first. The Trash glyph dims to 70%
while the Trash is empty and returns to full ink with its first item; the
sidebar follows the backend inventory, so the opening frame is already
correct. Disks follows, beginning
with the root filesystem under
its partition label (`/`, or File System when it has no label), then the fixed
block devices. Removable disks get their own section only while something is
connected. Disk rows have a small gap between them. A volume keeps that
section after it is mounted, and mounted and unmounted rows share one height,
so the list does not jump when a volume mounts. Mounted volumes show a live usage bar under their title, inset from the icon
and the row edge, and open on click; unmounted filesystems mount on click through
UDisks2, which asks polkit for authentication. Their tooltip names the mount
point, free and total space, and the mount action (there is no "click to open"
line). A mounted local disk's context menu also offers Open as Root, which
elevates the tab through the same admin mount as the folder action. While a mount, unlock or unmount runs, that row swaps its icon for the
shared spinner at a calmer rate and grows an indeterminate barberline progress
bar; successful disk actions are silent. Drag a disk row to reorder it: the
other rows animate out of the way, one accent line marks the snap position, and
the order persists. GVfs and the slow fallback poll update the list when media
is inserted or removed, and an unlocked LUKS volume stays in Removable disks.
Encrypted LUKS volumes use the same shared password field as Pass and the
Network island, including masked text and the animated Caps Lock indicator.
Portable disks and MTP phones are discovered through
GVfs when the optional GIO headers are available at build time; their mounted
shares appear under Networks rather than as removable disks. Right click a
disk for Open, Mount or Unmount as applicable, Properties or Hide from
sidebar. Removable media never offers Hide from sidebar and cannot be hidden:
only fixed disks and the System row have a permanent slot to clear. Properties opens a single scrollable page with a fixed title bar and a Close
button outside the scroll area. The title names the partition or disk label in
the accent colour followed by Properties, or the raw device path when no label
is reported. The General section lists the native facts: type, device node,
model, serial, revision, connection, state, removable and hot-plug flags,
rotational and read-only flags, size, filesystem, labels, UUIDs, sector sizes,
mount point, free space and mount options. Below it, Drive Health reads SMART
data once for ATA and NVMe drives, including the physical drive behind a
partition or unlocked LUKS volume. The drive state follows the Drive Health
heading after a dot, and hovering the state shows the explanation in a tooltip
instead of a message line. The section shows reported temperature, power-on
hours, ATA bad sectors and failing attributes, or NVMe wear used, available
spare, media errors and critical warnings. SMART Attributes is its own
sub-section with a separator, a two-column list matching Drive Health, and
Refresh on the right of its title. Missing readings say Not reported. Refresh
re-reads health once without waking a sleeping ATA disk; there is no polling,
live sampling or timestamp. Sleeping, unsupported, unavailable and
permission-denied drives keep General usable and show that state in Drive
Health. The page scrolls while the title bar and Close button stay reachable in
small windows. The
Disks heading itself is a context menu, opened with a right click: it
toggles Show hidden disks and refreshes the disk list. The heading stays
visually static while the pointer is over it. Hidden entries
return half-dimmed and animate in under the current motion policy, and their
context menu offers Unhide. Hidden choices and the show-or-hide switch are
stored with the other sidebar preferences and survive a restart; a mounted
volume keeps the same UUID-backed identity, so mounting it does not make it
reappear. Disk rows use a compact height and gap, so a long Places list stays
readable. The sidebar and preview panels have faint full-height borders on the
side facing the file view.

Networks is a permanent section. It is dimmed only while the backend reports
that GVfs offers no supported network schemes, so a shell built without GIO or
running without a GVfs daemon says so instead of showing a dead Add action.
Hovering the heading fades NETWORKS into a regular-type accent Add network
drive action; clicking it opens the dialog, and the heading no longer carries
a context menu. While the inventory is being read the section holds a dimmed
Reading networks... row, so it never opens with a blank gap; a loaded empty reply
turns that same row into No known networks with the ghost glyph. Mounted network shares appear automatically. Phones in USB
file-transfer mode also appear as soon as GVfs detects them. A phone is
identified from the USB vendor, manufacturer and product metadata its
activation root points at, not from its name: known phone vendors get the
generic "Phone" label when the device offers no product name, the phone glyph,
and their own name in the sidebar, tab and path bar instead of the `mtp://`
address; ordinary MTP cameras stay generic. Opening a phone from the sidebar
connects it, and GVfs owns the mount after the File Manager window closes.
While a network row is mounted, its sidebar name is italic and a capacity bar
sits under it when the backend can report free and total bytes; a share that
does not expose its capacity keeps the normal row without a fabricated bar. Right click any network row to open it,
edit it, disconnect a live mount, pin it to the sidebar permanently, unpin it,
copy its address, or open Properties; clicking a saved row reconnects when
needed. Edit is available on saved rows and on live mounts that are not saved
yet: it opens the normal network dialog titled Edit with the known name,
address and username already filled, and saving a live-only row pins it.
Saved drives carry a name, address and optional username, but never a password.
Properties is a read-only card with the network type, protocol, host, address,
username, connection state, sidebar state and mount point where one is known;
a password embedded in the address is redacted there. Disconnect unmounts the
live GVfs location and leaves a pinned drive in the sidebar as a saved row.
The add and edit dialog accepts the same fields plus a password or key
passphrase for the current connection; SSH keys and the session ssh-agent are
used automatically. The address field validates as it is typed: a scheme that
is still a real prefix of a supported protocol stays neutral, but one that has
already diverged, an unknown protocol, or an address with no host turns its
outline red and clears again once the URI is usable. The address can use any network backend GVfs advertises,
including SFTP, SSH, SMB, FTP/FTPS, WebDAV/DAV, AFP, NFS, MTP, gPhoto2, AFC
and S3 when the matching GVfs module is installed. The address, its decoded name, its
icon and its tab title stay network URIs instead of exposing a temporary GVfs
mount path. While a network location is the current folder, the status bar's
folder glyph becomes the link glyph, and the rows under NETWORKS use the same
link glyph; the path bar keeps its network icon. Network rows name their configured protocol in the tooltip, with the same
file-network glyph used by the dialog's address field. Network locations are
read-write through the same GIO mount:
folders and files can be created, pasted, renamed, copied, moved and deleted
between local and remote panes. GVfs performs the operation, so a server or
backend that refuses writes reports its own error (for example a read-only
FTP share) instead of the window pretending the location is read-only. MTP,
gPhoto2 and AFC devices use the capabilities their GVfs backend advertises;
Trash is available only where the backend implements it, while Delete
Permanently and the normal create, rename and transfer actions work through
GVfs. The mount is established while browsing, so later writes do not ask for
the password again and it is never written to disk. Folder size, recursive
search and opening a terminal still stay local-only because GVfs has no
folder-size walk and a URI is not a POSIX path.

Drag the sidebar's right edge to resize it or hide it from Settings or with
Ctrl+E. The preview pane's inner edge is also a drag handle, so the sidebar,
file view and preview can each be given the space they need. When the window is
too narrow to dock the sidebar, Ctrl+E keeps the request without painting the
panel, reserving no space and starting no transition, and a notice explains
that more width is needed; widening the window restores the requested sidebar
without another toggle. Hovering the left edge still
opens the compact sidebar overlay, and hovering the right edge in the same
compact layout opens the preview overlay with the same dwell, slide and hover
containment; neither overlay reserves space while it is closed. The Bookmarks panel is not
scrollable on its own: it grows with its rows and
the whole sidebar scrolls, so a new bookmark pushes the sections below it down
instead of shrinking the list. The row wheel events pass through to that
scroll, and a slim scrollbar marks when Places, bookmarks and Disks overflow the
sidebar. Right click a bookmark to open it, open it in a new tab, edit its
path and optional display name, or remove it. The edit popup saves into the
same GTK bookmark list; leaving the name empty uses the folder name (the final
path segment) as the label. Drag entries onto a folder row to move them into it, in the same pane or
across Split View panes. The hovered folder is the destination, not the
pane's own folder; it draws the accent drop frame, the pane-wide wash fades
while a folder is targeted, and the card under the pointer names the folder
and the action. A multiple selection moves together, Ctrl copies instead,
and a folder cannot be dropped into itself or one of its descendants.
Existing-name conflicts open the same Rename/Overwrite/Skip prompt as Paste,
and every transfer reports through the shared operation card. Drag a folder
from the listing anywhere between the
bookmark rows to insert it there; an accent line marks the gap it will occupy,
and the new row grows into place while the rows below slide down under the
current motion policy. Drag a bookmark row to reorder it: the other rows move
aside and the order is written back to the GTK bookmark file. Removing a
bookmark folds its row to zero height first, so the rows below slide up with
the same motion instead of jumping. Middle-clicking a bookmark opens it in a
background tab. Move to bookmarks in the context menu still appends it; a
folder that is already bookmarked offers Remove from bookmarks in the same
place instead. Back, forward, up and home are in the toolbar. The left cluster
is Back and Forward, then a rule, then Up and Home. The right cluster starts
with Bulk Rename, then Split View and the view-mode switch, then Sorting, and
ends with Settings. A rule is drawn only between two groups
that both have a visible button, so turning search or split view off never
leaves a stray separator. Alt+Left,
Alt+Right and Backspace work from the listing. Alt+Home also jumps straight
to $HOME from either pane or location, and does nothing while a popup or menu
is open; the keypad Home key keeps the same jump without taking over the main
Home key. Home and End animate
the focused listing to its first or last entry, while Page Up and Page Down
scroll one page at a time under the motion policy. Going back selects the
folder that was just left, ready for another open.

The gear button in the toolbar or the Ctrl+, shortcut toggles the Settings
card. The predefined path field is indented under its startup choice, so it
reads as that mode's own control, with enough vertical room around the field
to keep it from feeling cramped against the choice above it. The icon-only
folder button after the field opens the shared file picker in folder mode and
adopts the chosen directory as the startup path. The field and its folder
button are disabled until Predefined path is selected. Section titles carry a hairline
from the end of the label to the card edge, the same rule the media viewer puts
after a shelf heading. Every choice applies as it is changed,
and the Done button closes the card; there is no separate close button. It
carries a VIEW section with the Show hidden files switch, so the toolbar
spends no button on it. The switch follows the focused pane and refreshes an
open search, the same action as Ctrl+H. The same VIEW section holds the
Double-click on empty space dropdown: Select all (the default), Toggle hidden
files or Open terminal. The choice applies to empty space in both panes and is
saved with the other preferences. A BEHAVIOR section holds the Warn before
running executables switch. It is on by default: activating an executable file
opens a warning popup with Open as text, Execute and Cancel, or Execute and
Close for a binary. With the switch off, activation runs the executable file
directly. The same section holds Remember icon view per folder. When it is on, the File
Manager uses KDE Dolphin's per-folder metadata: each local folder's Icons, List
or Details view is stored in that folder's `.directory` file as `[Dolphin]`
`ViewMode` (`0` Icons, `1` Details, `2` Compact/List), and reopening the folder
restores that view. Other entries in `.directory` are preserved. The main and
split panes both use the folder's saved view; a local folder without a
`ViewMode` entry uses the shared default. Remote locations, Trash and elevated
root browsing do not read or write `.directory`. When the setting is off, one
shared view applies to every folder and `.directory` files are not read or
written. The VIEW section
also holds the Show bookmarks panel and Show preview panel switches, plus Show
Git signs (off by default), which enables every Git indicator and the Details
Git column across both panes. The context-menu Git actions remain available
when signs are hidden. A SIDEBAR section holds the four section switches. A switch changes only when its Toggle is clicked; the label
beside it is not a second hit target. Startup folder chooses Last used folder, Home folder, or Predefined path.
Last used returns to the folder visited earlier in this shell session. A
smaller Restore tabs switch stays under it and controls whether the previous
window's tabs are reopened; it is dimmed and inert unless Last used folder is
the active choice, so the option remains discoverable without applying to the
other modes. Home
always uses $HOME; Predefined path opens the path in its field, and Enter
accepts it and closes Settings. The field only accepts text while Predefined
path is selected and is dimmed otherwise. A predefined path may use `~` or
`$HOME`; if it is missing, unreadable or not a folder, Home opens instead and a
short `<folder> not found` notice names the path.

The Diagnostics row in General opens a card that reports the File Manager's
runtime dependencies in four groups: Printing, Filesystem & Devices, Media and
Archives. The summary names the overall state, counts the 12 checks per state
and draws a segmented health bar. A failing required check makes the
application degraded; an unavailable optional feature such as printing,
thumbnails or archives only makes it partially operational.

Each check names its component, version and purpose, with a right-aligned
status: healthy, degraded, missing or blocked. Blocked means the check could
not run because something it depends on is unavailable, for example the CUPS
server without the CUPS client library. Every check has an indented message
block with a status-coloured accent line. Healthy entries say what was
verified. Failures add the technical details the backend could read, the
impact on the application and a resolution where one is known, and the text
wraps instead of truncating. Copy report puts that report on the clipboard;
Recheck reads the backend again while the card stays open. Escape closes
Diagnostics first and Settings second. Only one popup card is open at a time:
opening another card dismisses the open one through its own close action, so
its cleanup, focus return and exit transition still run. Dropdowns, tooltips
and context menus belong to the card that owns them and do not count.

Clear thumbnail cache shows the cache size beside the Clear button. The
Thumbnails section enables background thumbnails independently: each row
reads "Show thumbnails for Images", Videos or Audio, with the media type in
the accent colour. A smaller BY VIEW heading adds one switch for each layout
— View, List and Details — so one view can keep its generic icons while the
others still load previews. Every toggle carries a dimmed line explaining
what it does. Audio uses embedded cover art, with a matching cover,
folder, or front image in the same folder as a fallback. The file views and
Preview Panel cache thumbnails for local files by zoom level under
`$VIBRANIUM_CACHE/file-manager` and keep the displayed thumbnail until the new
size loads. Maximum local file size, directly above BY VIEW, defaults to
25 MiB and bounds local thumbnail decoding from 0 to 250 MiB. The field steps
by one MiB with the wheel while the pointer is over it, focused or not, and
that wheel never scrolls the settings card. Zero means unlimited; a value
above the ceiling is stored as zero, and a file larger than the limit keeps
its generic icon. A yellow notice explains that higher limits increase decode time and
memory use. Local and remote limits are independent. A REMOTE subsection below
BY VIEW adds a Remote thumbnails switch, a maximum remote file size field
(0 means unlimited, up to 100 MiB), and a note that previews are downloaded
over the network: they stay off until the switch is enabled, and a file larger
than the chosen limit keeps its generic icon. The backend checks either budget
before it downloads or decodes anything, and the remote download cache keeps
its own bound. The decoder pool targets one quarter of the logical CPUs, with
at least one slot and a startup memory ceiling shared across all media types. SVG
previews use Qt.

The tab strip sits inside the file-view column, directly under the toolbar and
above the listing, and follows the file view's width as the sidebar or preview
changes. It is hidden while there is only one tab, unless split view is open.
With two or more, each tab gets an equal share of the strip and the plus button
opens a new one. The plus button fills with the accent while hovered and flips
its glyph to the contrasting background colour. The close control lives inside
every chip at a fixed inset, so it never pops in or shifts the title on hover.
Ctrl+T opens a tab, Ctrl+W closes the active one, and Ctrl+Tab cycles. Alt+1 through Alt+9 jump to that position in the strip and Alt+0 jumps to the tenth. Middle-clicking a folder, a place or a bookmark opens it in a background
tab; middle-clicking a mounted disk does the same, and middle-clicking a tab
closes it. A new tab grows in from the width its neighbours give up, and a
closing tab leaves a reserve that collapses; both come from one shared width,
so every chip and its position stay contiguous on every animation frame,
including while the pane is being resized. With animations off, the strip takes
the new share immediately. Returning to a warm tab repaints the rows it already
had and refreshes them quietly afterward, instead of sorting the folder again before
the click is drawn. All tabs share the same backend and view preferences,
except that each local folder keeps its own view in its `.directory` file when
Remember icon view per folder is on; tabs keep their own history, folder,
Trash state and selection. With Startup folder
set to Last used folder, the subordinate Restore tabs switch reopens the
previous session's tab order, selected tab and folders; the right pane's tabs
and the Split View state return with them, and each pane restores its tabs
independently. It is on by default; with Home folder or Predefined path no tab
is restored.

The path bar shows clickable breadcrumb segments. The strip measures the whole
path at the live font and only shortens it when it genuinely does not fit:
then it keeps the root, an ellipsis that opens the path editor, and the last
four segments, scrolling to the tail. Hovering the ellipsis shows the full
absolute path in a tooltip. A path with many short segments that fits
the field stays complete. Split view gives each pane its
own path bar in the same row, so either side can be typed into by clicking its
breadcrumbs or blank area without affecting the other. Segments have no hover
boxes: the pointer brightens them, and the current folder turns accent while
hovered. The whole path bar takes an accent edge whenever the pointer is
anywhere inside it, including over a breadcrumb. Right clicking the bar opens a
Copy absolute path action: on empty space it copies the whole current path, and
on a breadcrumb it copies the path up to that segment. The copied path is
shell-quoted as one argument. Press Ctrl+L to type a location; the field has no
hover tooltip. Clicking empty space in the
listing, toolbar or footer gives the field up without requiring Escape. A
`file://` URI is accepted there too: percent escapes are decoded and query or
fragment text is ignored, while a URI that names another host is refused
instead of being read as a relative path. The same field accepts network URIs
such as `sftp://host/home/user`, `smb://server/share` and `dav://host/path`.
Those locations are read through GIO directly, so the URI, its decoded name,
its breadcrumbs and its tab title all stay URIs instead of exposing a temporary
GVfs mount path. An already-mounted location opens immediately; an unmounted
one is mounted on demand, with its username and password or key passphrase
asked for in the network dialog. Creating, pasting, renaming, copying, moving,
trashing where the backend supports it, and deleting entries all run through
GVfs; searching below the folder, opening a terminal and the root-only actions
stay local because they have no URI-safe implementation. Folders, files and
their metadata can be listed, opened and inspected as before. Rows, their zebra fill and
their selection frame all follow the global corner rounding; a lone selected row
is outlined as one rounded card. The three views are one click away or on Ctrl+1/2/3, cycle with the
view button and share Ctrl + `+`, Ctrl + `-` and Ctrl+0 zoom. While search is
active, the view button and Ctrl+1/2/3 are disabled because search results
always use Details; Filter keeps the active view and leaves them enabled. Switching views
takes one frame: the incoming listing replaces the outgoing one immediately,
and Details' column headers take their final positions on that same frame, on
the first switch and every later one. Icons view
reserves a fixed three-line slot under every tile: a long filename wraps, then
elides on the third line without changing the tile's size or pushing the next
row around. Its file-type glyphs use a little more of each art tile so folders,
documents, audio and video read at a glance. In the list and details views,
long names elide in the middle so the extension stays visible. ELF executables use the
binary glyph; scripts with a known interpreter shebang (bash, sh, zsh, fish,
python, lua, perl, ruby, node, php and friends) use the code glyph. Executable
programs and scripts paint their glyph green, /dev device nodes paint theirs
yellow, and symlinks stay neutral because the executable bit belongs to the
target. List is the conventional compact view: a small icon
beside each name, filled down each column before the next column starts, with
no column header and a horizontal scrollbar when the columns overflow. Up and
Down walk one row; Left and Right move a whole column. Details adds sortable Size, Type, Path and Modified
columns; Modified always shows the date and the time, and sorting uses the
entry's timestamp rather than the displayed text. Path shows the link target for a symlink. A fact the app cannot read,
such as Unix metadata on a remote share or a filesystem without a birth time,
shows a dimmed centered dash; values an entry's kind does not have, such as a
folder's size or a regular file's link target, stay blank.

With Show Git signs enabled (off by default in Settings → VIEW), local folders
inside a Git repository carry Git signs without changing the entry's icon,
name, size or position. Icons paints a slim segmented status
line along the bottom edge of the art tile; List paints the line in the row's
leading gutter; Details adds its own Git column and paints the row-gutter line
only while that column is hidden. The Git column appears only while the view
is inside a repository (the column menu omits Git outside repos), shows
conventional colored counters — Deleted red `-N`, Modified yellow `~N`,
Added green `+N`, Untracked gray `+N`, Renamed blue `→N`, Conflict purple
`!N` — and is part of the normal column menu, resize drag and reorder drag.
Git is sortable: clicking its header orders entries by status severity
(Conflict, Deleted, Modified, Renamed, Added, Untracked, then clean), ignoring
Folders first, with names breaking ties. A folder carries the combined status
of its changed descendants, drawn as one line segment per category and one
colored counter per category. Staged and unstaged changes are distinguished:
staged counters sit on a square tinted background while unstaged counters
stay plain, and indicator segments for staged-only categories are quieter. A file counts as
one entry in each category it carries; a folder's N is the number of changed
descendants in that category. Ignored files stay clean, and a build without
libgit2 lists normally with no signs. A deleted tracked file has no
row of its own, so its deletion shows on the folder containing it inside the
listing; the repository root has no parent row, so a deletion directly below
it is not signed in that root listing. Signs update live: edits to entries in
the listed folder arrive through the directory watcher, repository metadata
watches (index, HEAD and loose branch refs) refresh the listing as soon as an
external `git add`, reset, branch switch or commit changes the status, and
returning focus to the window silently refreshes both panes for changes in
nested subfolders. Folder listings paint immediately; Git status is resolved
in the background and applied to the rows when ready, so browsing a repository
does not wait for the status scan. Ctrl+R still forces a refresh.

Right-clicking entries — or empty space — inside a repository offers a Git
submenu regardless of the Show Git signs setting. Empty space has the
folder-wide actions and Refresh Git Status. It stages unstaged additions, modifications and
deletions (`Stage`), unstages staged changes (`Unstage`), restores unstaged
tracked changes from the index (`Restore…`), and discards changes in the
selection (`Discard Changes…`). It also offers folder-wide `Stage All
Changes`, `Unstage All Changes`, `Restore All Changes…`, `Discard All
Changes…` and `Refresh Git Status`; refreshing reports success or failure in
a notice. Folder-wide actions cover the current folder and its
descendants. Discard first opens a confirmation card that says `Discard all
Git changes in <target>? This cannot be undone.` and summarizes the staged,
unstaged and untracked counts; accepting returns tracked files to HEAD and
deletes untracked or newly added files in scope while leaving ignored files
alone.

The zebra striping
runs to the bottom of the view instead of stopping with the last row. Drag a column edge, the Name column included, to resize it
without the header rebuilding under the pointer. Name is the flexible column:
it absorbs the width a wider window leaves over, and dragging its edge past
that point widens the table until the horizontal scrollbar takes over. Drag a header sideways to rearrange the columns: the header
follows the pointer, the other headers glide into their new places, and the
order is stored with the column widths. Right-click any column header to open a checked menu of
columns: Size, Type, Path, Modified, Git, Permissions, Octal, Owner, Group and
Created. Git appears when Show Git signs is enabled and the current view is
inside a repository; the extra metadata columns are off by default, and all
column visibility and widths persist across visits. When the enabled columns are wider than the
window, a horizontal scrollbar appears under the rows and the header follows
the same offset; scrolling the wheel while over that bar moves sideways. The
main vertical bar keeps a faint resting thumb, while the sidebars' bars fade
out at rest and return on hover or motion. With animations disabled, wheel
scrolling moves immediately instead of tweening to the next offset. The sort
menu carries Hidden files last, Folders first and a vertical Ascending or
Descending chevron. Type sorting groups by type; changing direction reorders
those groups without reversing the names inside a group. Folders first is
ignored only while Type sorting is active, so folders join their type group;
choosing another column restores the stored Folders first setting. Ctrl+H or
the Show hidden files switch in Settings → VIEW toggles dot files; the
directory is fetched once with hidden entries included, so turning them on or
off is a local filter instead of another disk walk.

Ctrl+F searches below the focused pane's current folder. The search field
slides over that pane's path bar and fades back out when search closes, so in
split view the left and right panes can hold separate queries and result lists
at the same time; opening search in one pane never touches the other. Results
keep their relative paths, the status bar reports how many were found, and
Up/Down in the search field moves the selection through those results without
leaving the query. Picking a result with the mouse or the arrow keys hands the
keyboard to the list while the query stays open, so the listing shortcuts
(Delete, Ctrl+D, Ctrl+C, F2 and the rest) act on the selected matches the same
way they do in a normal folder. Filter results follow the same rule, and F5 or
Ctrl+R restarts an active search walk. Escape closes only the focused pane's
search. Search is recursive and bounded, and the query matches the entry's
whole path below the searched folder, not just its name: a folder name in the middle of the path
selects the entries inside it, and each result highlights the matching run in
its name and in the parent-path subtext (a label too long for its column keeps
the usual middle ellipsis instead, so both ends stay readable). Matches are
published as the walk runs, so the first hits paint before the search finishes
and the status count grows with them; a new query supersedes the previous walk
instead of waiting for it. Ctrl+H still toggles dotfiles while a search is open,
filtering the incoming results in place without restarting the search. Results
are always shown as a details list, even when the pane was in Icons or List, so
the parent-path column and search actions stay available; closing search
returns to the view the pane had chosen. Right-clicking a file result adds
Open target path, which opens the folder containing it with the file selected.
Open with lists the compatible and recently used applications; when the target
has neither, the same row becomes a direct Open in action that opens the
application picker without an intermediate submenu. In the picker the list
owns the keyboard on open, Tab and Shift+Tab cycle through applications with
wrapping, and typing transfers focus to the search field with the first
character preserved. Moving the selection with the keyboard glides a single
focus bar from row to row under the motion policy, the same cursor the shared
menus use; opening the picker places the bar without animating it.

Print and Print as… appear in the context menu for local files whose type a
printer can accept. Ctrl+P prints the focused pane's selection on the default
printer with that queue's own defaults, and Ctrl+Shift+P opens Print as… for
the same selection under the same conditions. Printing is discovered from CUPS
at runtime; a machine
without the CUPS client library, or with no running cupsd, simply does not
get the entries. Print sends the selection to the default printer immediately
with that queue's own defaults, so nothing chosen in Print as… can change it.
Print as… captures the selected files when it opens and lists every queue,
including queues that cannot accept the current selection; those rows are
disabled and say why. The window title names the single file or the number of
items, and the file name or count is highlighted.

The Print as… card is split in two. The left pane is a recessed, schematic
preview: a paper-shaped page at the selected paper size's aspect ratio with a
text, PDF or image skeleton that follows the selected orientation. The text
sheet reads as a document, with a title, subtitle, section headings,
paragraphs built from individual word shapes, a bulleted list and a callout;
choosing Monochrome desaturates it, choosing Color repaints it from the theme,
and its blocks follow the configured window rounding. The PDF sheet carries a
title, a metadata row, headed sections and an embedded figure with a caption.
The Scaling choice is reflected live on every skeleton: Fit and Automatic
inset the document inside the sheet, Fill grows it past the sheet edges and
crops, and Actual size keeps it at 1:1. The cue is schematic, not a page
descriptor. It is illustrative and never reads or renders the document. The
right pane scrolls independently and keeps the preview still. A fixed header
holds the title and close action; a fixed footer holds the configuration
summary and the actions.

The right pane shows only options the queue advertises through IPP, all in
one continuous list: number of copies, collation when more than one copy is
requested, page ranges, paper size, orientation, color, two-sided printing,
media type, print quality, pages per sheet, scaling, paper source, resolution
and finishing. Every heading carries an info glyph whose tooltip explains what
the option changes. A queue that does not advertise an option does not get a
row for it. A single-page image cannot use pages, pages per sheet, two-sided
printing or finishing, so those controls are disabled and their values are
omitted from that job. Paper sources and media types that the queue limits to
particular paper sizes are filtered when the paper size changes, and a value
that becomes invalid moves to one the queue still accepts. Page ranges and
the number of copies belong to one job: they are never stored, and every
Print as… card starts them from the queue's own defaults, including after a
restart. The other choices are remembered per printer for the next Print as…
card and are validated against the current capabilities each time; they never
alter the system queue defaults. A stored value that the queue no
longer supports falls back to its default.

The list is presented immediately. While the queue's capabilities are still
being read, placeholder rows occupy the same headings and control boxes as
the real form, so the card never paints a control built from a guess or a
stale reply; the real controls fade in when the reply is valid. Clicking empty
space in the card, including below the form, releases field focus without
closing the card or changing a value.

The copy field accepts the pointer and text selection; scrolling over it
steps the copy count within the queue's range. The printer chooser marks each
queue with the printer glyph and paints the default queue's glyph in the
accent color.

The Queue action opens the selected queue's active jobs and the four most
recently finished ones as its own nested surface, with state, completed sheets
and the first queue reason. The surface opens and closes with the card's own
fade and grow motion, and a dismissal during the transition reverses from the
frame it is on. Active jobs can be cancelled there. The job list
is not part of the configuration pane. Print job acceptance is reported as
"Sent", not as printed pages, because the queue may still be waiting for the
printer. Sheets are shown as work completes; CUPS does not expose a reliable
percentage for a job. Settings → Diagnostics reports whether the CUPS client
library, the CUPS server and a default printer are available.

Right-click blank space for a Create submenu, Paste, and an Open in submenu
holding Open in New Tab, Open in Split View and Open in Terminal, with Open as
Root directly below the submenu, then a separate section with Copy Path and
Select All, and the current folder's Properties. New Folder and New File start
with those names filled in and selected. Create holds New Folder, New
File and the discovered file templates, with nested template folders as
submenus. Templates come from `XDG_TEMPLATES_DIR` (usually `~/Templates`) and
from KDE's `$XDG_DATA_HOME/templates` and each `$XDG_DATA_DIRS/templates`.
Raw template files appear directly, while KDE `.desktop` `Type=Link`
descriptors use their localized Name and Comment, Icon and local URL source.
Hidden, disabled, malformed and missing-source descriptors are skipped. Naming
a template copies the real file contents, or the whole folder tree for a
directory template, so the new file keeps its format; templates are offered in
local, non-root folders only. The list follows template directory changes
while the window is open. A
folder row offers the same Open in group, then Open as Root and the bookmark
action in one uninterrupted section. The children keep their own availability
rules, so Split View stays disabled while the pane is already split, and
Terminal and Root Mode are omitted where they cannot apply.
Refreshing lives on F5 and Ctrl+R rather than in the file-view menu, and the
toolbar no longer owns a Refresh button. The search toggle sits beside the path
field, not with the view controls. A folder the backend reports as read-only disables the
create and paste rows, and the same shortcuts explain that the folder is
read-only. Right-clicking a file or folder keeps only that entry's actions; a
right-click on a /dev device disables every operation in that menu, Open
included, and an entry the backend reports as not writable disables Cut, Copy,
Paste, the pane transfers, Rename, Duplicate, Trash and Delete while Open and
Copy Path stay available. A supported image offers Set as wallpaper, which
applies it to the active theme through the wallpaper service; the entry uses
the same ImageExts formats as the wallpaper picker and is omitted for remote,
Trash and root-mode rows.
creation lives on the blank space, not in a folder's menu.

Open as Root is also offered on a folder and in a mounted disk's sidebar
menu. The manager's backend mounts the
GVfs admin backend (`admin:///`) in its own process and keeps that mount for
the current root browsing session, then reads directories through GIO rather
than looking for a `gvfsd-fuse` path. The mount also exercises one authorized
admin operation before answering, so the window switches to root mode only
after the polkit answer: the warning banner and the elevated path never appear
behind an authentication dialog that is still open. The listing uses a private virtual root at
`/run/vibranium/admin`; the breadcrumb, Copy Path and Properties show the real
unprivileged paths. Root mode is a tab property, not a window property: opening
root in one tab leaves a normal tab next to it unprivileged, and switching tabs
switches elevation with the folder. Split view keeps the same rule for each
split tab, so only the pane whose tab is elevated shows the warning. The red
root banner lives inside its file view; with several tabs it sits below the tab
strip that spawned it. An elevated tab is marked by a red folder icon in its
tab, so it stays identifiable while another tab is active. Switching tabs
glides the banner to the new tab's state. The current rows stay painted while
the new tab revalidates, including when the same folder changes between its
root and normal view, so opening or closing a tab does not blank the file view.
New tabs and a newly opened split pane always start unprivileged, even when
they copy a folder that is currently viewed through root; they open the real
folder instead. The banner carries only the lock icon, the warning "Root mode
is active. Be careful with your actions!", and an Exit button at its end. The
backend also searches and measures folder size through the same mount. Exit
leaves root only for that tab; the admin mount is released when the last
elevated tab is gone. Entering root again reuses or remounts that admin volume
cleanly, including when the previous unmount has not finished yet. Split tabs also offer Open as Root on a folder and on
blank space. In normal browsing, a root-owned folder
that the current user cannot enter is marked in red (a red-tinted artwork
tile in icons view, a red icon and name in list and details); opening it reports
Permission denied.

Root browsing can change the filesystem: create folders and files, rename,
duplicate, copy, cut and paste, and permanently delete entries. These actions
run through the same GIO admin mount as browsing and recursive operations walk
folders themselves, so they work without a `gvfsd-fuse` path. The Trash and the
terminal stay hidden in root view because there is no privileged trash location
and no terminal session tied to this mount; Delete is permanent and confirmed.
A successful disk mount opens the new root in the current tab. The mount needs
GVfs administration support and a polkit agent, just like other privileged
mounts; failures are reported in the window.

Selection works like the file picker: click, Ctrl-click, Shift-click and a
rubber-band drag. Arrow keys move the cursor, Shift+arrows extend the range,
Space opens the current entry and Enter opens the selection. The Menu key or
Shift+F10 opens the context menu on the focused row, or the folder's blank-space
menu when nothing is selected. A multi-selection
opens its files only; folders are always opened one at a time. Escape dismisses
the open prompt, menu, rename, path editor, Settings or search and returns focus
to the listing. With none of those open, Escape clears the current selection;
it never quits the window. F2 turns the name itself into an
inline editor; there is no separate bordered field. Enter commits, Escape or a
click on empty space cancels and restores the normal row view, and the rest of
the listing is blocked while it is open. Typing a slash marks the name without
its extension red immediately; the change fades under the motion policy and the
extension keeps its normal colour. Symlink names are italic in every view, and a broken symlink is shown
in dimmed red. Delete moves to the freedesktop trash and
Shift+Delete asks before deleting permanently. Ctrl+D has the same behavior as
Delete, including the permanent-delete confirmation inside the Trash. Ctrl+C,
Ctrl+X and Ctrl+V copy, cut and paste. In Details tree mode a single selected
folder is the paste destination; with no folder selected, paste follows the
last opened branch that is still expanded. When a paste would land on a name that
already exists, a prompt appears before anything is written: the conflicting
name is shown in full with its file or folder icon inside the input, only the
base name is selected so typing replaces it without losing the extension, and
the title names the conflicting item in accent followed by "Already Exists".
The buttons are Cancel, Skip, Overwrite, Overwrite all when other collisions remain,
and Rename. Skip leaves the existing entry untouched and continues with the
next collision. Rename uses the typed name, or adds a ` (2)`, ` (3)` and so on
suffix when the name is unchanged or also taken; Overwrite replaces only that
existing entry and the next collision gets its own prompt. With several
collisions, Overwrite all replaces the remaining collisions of the same type
(files or folders) and still prompts for collisions of the other type. A clipboard copy is silent, and a cut marks its entries by fading
them to half opacity under the motion policy instead of raising a notice;
the mark clears on the next copy or after a paste. When a copy or move
finishes, its target entries are selected in the destination folder and any
previous selection there is cleared, so the new files are ready for the next
action. The view centers the first target with a plain jump instead of an
animated scroll, so a paste at the end of a long folder lands on the result. Copy and cut also place a file offer on
the system clipboard, so another file manager or file-aware application can
paste the selected paths. Ctrl+Shift+C copies the selected paths,
Ctrl+Shift+N creates a folder, Ctrl+Alt+T or Alt+Shift+F4 opens the current
folder in a terminal, Ctrl+Shift+T jumps to the Trash, and Ctrl+, opens
Settings. Ctrl+Z undoes the last rename, bulk rename, trash, copy or move, and
Ctrl+Shift+Z redoes it. History lasts for the session and covers clean local
operations; copied targets are removed through the Trash, and an operation that
used Overwrite or Rename is not replayed.

Bulk Rename is in the empty-space menu of the current folder and in the row
menu. The row menu keeps one rename slot: one selected item reads Rename, a
multiple selection reads Bulk Rename instead of showing a disabled Rename
beside a second entry. The entry dims for a mixed selection or a place where
the batch cannot run, and F2 opens the same surface. The empty-space entry
also opens for a folder with nothing selected, in which case a Files/Folders
choice in the dialog picks the immediate children to include. The title names the batch — `Bulk Rename (7
items)` for a selection, `Bulk Rename (folder)` for the folder workflow — and
only the context value is accented. Remote locations, the Trash and root
browsing are refused, because the operation renames entries through the same
local POSIX primitives as the rest of the window.

The dialog stacks typed rules: find and replace with an optional regular
expression, case-sensitive or all matches, add prefix or suffix, insert and
remove text at a position, numbering with start, step, padding and placement,
a template with `{name}`, `{ext}` and `{n}` tokens, case changes and
whitespace collapsing. A rule can be switched off or removed without losing
the others. Its type is chosen from the same dropdown the rest of the shell
uses, the drag handle beside the checkbox reorders the stack, and Add rule
sits at the end of the rules heading with the shared plus glyph. The stack
scrolls on its own once it outgrows four rows, so a long list never pushes the
preview or the footer buttons out of the card. The extension is preserved
unless a rule edits the whole name, so `IMG_0042.jpg` becomes
`Wallpaper_0042.jpg` rather than `Wallpaper_0042`. Numbering follows a
deterministic name order chosen at the bottom of the dialog, independent of
the order the view happened to list entries in.

The preview table shows the original and proposed name for every candidate
under fixed `Original name` and `New name` headings, the summary counts items,
changes and conflicts, and each row keeps an inclusion checkbox. The preview
scrolls independently of the rule stack and keeps its own filter field; the
footer actions stay visible at the bottom of the card. Entries across pages are included, not only the visible
ones. A destination that is already taken, or that two candidates would share,
is marked as a conflict and the action is disabled until it is resolved. The
preview is produced by the same native engine that performs the rename, and a
plan carries a digest: if the folder or the selection changes after the
preview, Rename refuses the stale plan instead of applying a different one.
The rename itself uses temporary names and no-overwrite renames, so two files
can swap names and a failed step rolls the batch back. Ctrl+Z restores the
last eight batches in the order they were applied; that journal lives for the
session only. The row menu's
terminal entry appears only for a single selected folder; an empty menu always
targets the folder being viewed. Duplicate is in the context menu and starts
silently; a long duplicate follows the same adaptive policy as any other
transfer. The row menu also copies an item's
original path, opens a folder in a terminal, browses it as root, and shows
Properties (including recursive size for folders). The Properties card puts
its read-only facts first, then a rule, then the editable control: an
Executable checkbox with a short description beside it applies its permission
change as soon as it is clicked. Folders and symbolic links always show it
checked and dimmed; the box states that the entry is traversable, never writes
a mode for them, and the tooltip explains the restriction. When this process
cannot change the mode of a regular file (one owned by another user, or a
remote location without POSIX modes), the checkbox is dimmed and its tooltip
says why instead of failing after a click. The hint lives on a fixed line, so
the card never grows or moves its buttons under the pointer; it grows only to
fit its longest fact and wraps a long value rather than eliding it. The card follows a permission change made elsewhere
while it is open. Copy path sits immediately before Close and closes the card
after the path reaches the clipboard. Renaming stays on F2, the row menu and
the inline editor; the Properties card no longer edits names. Alt+Enter opens Properties
for the selection, or for the folder shown in the focused pane when nothing is
selected. For a broken symlink, the Target path is shown in red with an italic
`(broken)` note after it. With a multiple or mixed selection, Properties
summarises the number of items, folders, files, total file size and whether
they share one location instead of disappearing.
Shred is in the row menu for one or more selected local regular files. The
entry is not offered when the selection includes a folder, a symbolic link, a
device or a broken entry, and it is hidden in remote locations, the Trash and
root browsing. The dialog lists the options GNU coreutils `shred` supports:
overwrite passes (default 3), bytes per pass, a random source file, the
wipe-and-sync, wipe or unlink method used by Shred and delete, a final zero
pass, forced write access and exact file size. The dialog has Cancel, Shred
(keep the file) and Shred and delete buttons. The last two start as red
outlines and use the two-step destructive confirmation: the first press fills
the button red, and the second press starts the shred. Changing an option or
arming the other button disarms the first. The work runs as one operation with
progress and cancellation; the backend also refuses a folder or non-regular
entry before writing anything. The dialog reopens with the options from the
last submitted shred, which are kept in the app state file.

Creating a folder or file is silent, and the new entry is selected only after
the refreshed listing arrives so a successful create cannot report a missing
path. Renaming updates the row from the backend's reply immediately instead of
waiting for a full directory reload.

The status bar's left module describes the folder being viewed: folder and file
counts, their combined size, free space, owner and search progress. The right
module describes the selection: a single file shows its size with the exact
byte count in parentheses; a single folder shows its immediate item count; a
multiple selection shows item, folder and file counts with total bytes. With
the preview pane closed, a selected symlink appends its target as italic
`-> <path>` text after the filename. A broken link colours only the target
text muted red; the filename and its icon stay normal. Long
selected names elide in the middle so the module cannot grow into the left
side. The selection no longer repeats a verbose type label beside the name. Zero-valued metadata is omitted, so a file does not report
"0 B", a folder-only selection does not report "0 files", and an empty folder
does not report "0 items". Modules are
separated by the same vertical rules as the left side, with no rule before the
selection icon. Double-click empty space in the listing to run the action chosen
in Settings → VIEW: Select all by default, Toggle hidden files or Open terminal.

File rows and bookmarks use the available file-type glyphs, including distinct
video, audio, PDF, font, archive, spreadsheet, database and code icons.
A folder whose own direct child is a `.git` folder is a repository and shows
the Git folder glyph. Its Properties card also lists the branch and upstream,
working-tree status, sync state, last commit hash and subject, commit date,
author and origin remote. Only a direct `.git` marks the folder: a
repository nested deeper inside it does not, and a plain child of a repository
is not marked.

Mounted volumes are classified from the block device's own removable/hotplug
facts. Being mounted under `/run/media` does not by itself put a fixed disk in
Removable disks.

With no selection, the preview pane says "Select a file or a folder to see its
detailed information." and hides the empty name row.

The preview pane renders images natively. For a local video it also plays a
preview from the beginning, looping until another row is selected. Preview
audio is always muted and has no controls. Hovering the picture reveals a thin
seek lane with elapsed and total time; it has no thumb and stays out of the
way otherwise. Clicking the picture pauses and resumes playback, and the seek
lane owns its own gestures, so scrubbing never toggles it. A loop fades the
next frame in without pausing the decoder. The video is created only while
that row is previewed, so image folders do not keep a multimedia decoder or
audio sink alive. It never
displays text file contents,
not even a short excerpt, and it does not preview Trash entries: while the
Trash is open it shows the selected item's facts without reading media or
thumbnail data. When the backend was built with MediaInfo, audio files
add Artist, Track name, Album, Year, Duration, Description and Audio (codec,
channels and sample rate); missing tags are omitted. An audio file's embedded
cover art never appears as Resolution. Video files add Duration, Bitrate,
Container type, Stream bandwidth, Title and Description when present. Still
images show Format and Resolution. This is a small set of useful fields, not a
dump of MediaInfo's full report. Other files keep their icon and the metadata
already shown above.

## Split view

The search toggle and the split button sit immediately after the path field in
the toolbar. Turning split view on divides the whole file view into two real
panes, Total Commander style.
The current folder stays in the left pane and the second view opens on the
right at exactly half the file-view width by default. Opening, closing and
dragging the divider resize both panes together by the same amount; there is no
overlay. While the pane opens or closes, its rows and tiles keep their settled
width and are revealed by clipping instead of reflowing frame by frame. Each pane keeps its own path, selection, view mode, sort column and direction,
zoom, and hidden-file choice, and all of these persist independently. Ctrl+H
or Settings → VIEW applies to the focused pane. Column widths and order are
shared so the two views keep the same table.
The split has no second toolbar, but the header path row becomes two pane-aware
path fields: click either a breadcrumb or a blank area to edit that pane's
location. Search opens in the focused pane's path field, with its own query,
results, progress and Escape handling on each side. The right pane also has its
own tab strip, which slides in from the
top like the main strip: split tabs open, close and cycle independently of the
main tabs, and each one keeps its own history, folder and selection. Closing
the only tab in the right pane closes the pane and forgets that folder; turning
split view back on opens beside the left pane at its current folder instead of
restoring the location that was just closed. The main tab strip shrinks to the
left pane while the split is open, so each pane owns the tabs shown in it. The Back, Forward, Up and Home toolbar buttons follow the
focused pane, and Alt+Left, Alt+Right, Backspace and the tab shortcuts act on
it too. Clicking a row, an empty area or a tab focuses that pane; hovering
never changes focus, so moving the pointer across the divider leaves the active
pane alone. The focused pane is marked by the accent line under its tab strip,
which fades across the switch under the motion policy. New tabs follow the focus:
middle-clicking a folder or choosing Open in New Tab in the right pane opens
the tab there, not in the left pane.

Both panes support click, Ctrl/Shift and rectangle selection. The status bar
and preview pane follow the focused pane's folder and selection, including a
multi-selection. Right-clicking a row or empty space opens the same menu in
either pane, and its actions use that pane's selection and folder. Each pane
scrolls with the mouse wheel exactly like the left one; dragging the pointer
over a listing selects files and never acts as touch-style scrolling.

The open state and width are saved, so a later window open or shell restart
restores the split. The pane's tabs and the selected tab are restored with it
when Last used folder is the startup choice and Restore tabs is on. The Open in
submenu's Split View entry (empty space and a single selected folder) opens
that folder in the second view; it is disabled while split view is already on. Drag a selection from either pane and
drop it over the other pane to move it into that pane's current folder; hold
Ctrl while dropping to copy instead, including when it is pressed part-way
through the drag. The drag overlay is a real row card with the entry's icon and
filename, and its second line names the pending move or copy. A name collision
opens the same Overwrite/Rename/Skip prompt as Paste before anything is written.
The target file view is outlined below its tab bar. Dropping on an inactive tab
in the other pane tints the tab and, after 300 ms, opens that tab before the
drop lands in its folder. The row menus offer Copy to Left Pane and Move to
Left Pane in the right pane, and Copy to Right Pane and Move to Right Pane in
the left pane. There is no border around the second pane; the only divider is
the single vertical separator between the two views. Drag that separator to
resize them; the cursor changes and the separator brightens while it is active.
Its grab area starts at the pane edge and extends into the right pane, leaving
the left pane's scrollbar fully reachable.
Drag selected local files or folders out of the window to drop them into
another app. The receiving app gets the file locations, and the File Manager
keeps the originals in place.
The open state, width, per-pane view, sort, zoom and hidden-file choice, and
preview width are saved for the next window. The window restores the sidebar
and preview widths before its first listing, so they are already in place on
the first paint instead of animating from the defaults while it boots. The
first listing itself is part of that paint: the content fade waits for the
initial directory read, with a short fallback if the location is slow or
unavailable. A narrow launch resolves its compact layout from the window width
before that paint, so the hidden sidebar, hidden preview and full-width listing
are correct on frame one rather than sliding into place. In that compact
layout the sidebar reveals from the left edge and the preview reveals from the
right edge on the same hover dwell, slide and containment behavior.

## Trash and operations

Moving to the trash writes a `.trashinfo` record under
`$XDG_DATA_HOME/Trash` and moves the entry to the matching `files` directory, so
it appears in the desktop's Trash. Open it from the sidebar, with Ctrl+Shift+T
or with `openPath trash:`. Right clicking the sidebar Trash row offers Empty
Trash without opening that view. The Trash view lists each item's original
folder and deletion time, and its status bar counts the items. The Original
location column shows only the parent folder, with a trailing slash, so
`~/Downloads/document.pdf` reads as `~/Downloads/`; restore still uses the
real recorded path. The location abbreviates the current user's home as `~/`,
and long locations elide inside their column instead of running into the next
one. A single selected entry offers Open original location in its row menu;
it navigates to the recorded folder without restoring or changing the entry,
and is disabled with a tooltip when that folder is missing or inaccessible. The Trash glyph slides into the path bar when the view opens and
leaves the same way. Restore puts an item
back at its recorded path, and Restore All in the blank-space context menu
restores the whole listing. A double click only selects a Trash entry; it never
restores it. Empty Trash permanently removes every file and `.trashinfo`
record after a confirmation, and its toolbar button and blank-space menu entry
are red. If
permissions keep some entries in the Trash, the notification still reports how
many were removed and adds the native count of files and folders that could not
be deleted, followed by the first error. Delete inside the Trash is permanent.

Permanent delete is a separate, confirmed action outside the Trash too. Copy,
move, duplicate, trash, delete, restore and empty-trash start silent. The
backend watches the real work and only raises a lower-right card once the
operation proves substantial: a large remaining transfer, many entries, a slow
first read, or a preparation phase that keeps running. A trivial operation
finishes without a progress or completion card. A card that does appear puts
the shared animated spinner above a thicker, motion-policy-aware progress bar
with percentage, live bandwidth plus file and folder counts, and an icon-only
xmark to cancel while the operation can still be stopped. A short label no longer collapses the card:
it keeps a readable minimum width, capped by the window, so the detail lines are
not squeezed into a sliver. Detail lines use wide bullet separators
with compact spacing. A cancelled copy removes its partial target instead of
leaving a half-written tree behind. The bar reports work in progress only: a
finished operation drops it and keeps a short summary of what changed, so a
completed card never sits under a full bar; file and folder amounts are
accented in that line. Notifications stack above the status bar with the newest
card at the bottom: each fades in and out and slides a few pixels under the
motion policy, leaves after a reading dwell based on how much text it carries,
the older cards glide up, and a pointer resting on a card pauses only that
card. Active progress never expires, a completion summary gets a fresh dwell,
and prompts wait for an answer.
A partially failed Empty Trash is
the one failure that keeps a summary, because the unremoved counts are the
useful part of its result. Delete notifications omit the repeated item count in
both the live stats and the final summary, since the label already names the
amount. A failed operation keeps only its error message instead of showing
partial item counts and timing (Empty Trash excepted, as above), and a later
notice never inherits the previous operation's count. Copying to the clipboard
and creating a file or folder stay silent. Duplicating an entry also starts
silent, but a long duplicate follows the same policy as any other substantial
operation. Disk mounts, unlocks and unmounts report in the sidebar row itself.
A compression titles its card **Compressing <archive name>**, with the final
file name and extension accented from the first phase. A preparation phase
that runs long raises that card before data moves; otherwise progress starts
when the archive writer accepts data or finishes its first entry.

Closing the window during a file or storage operation prompts you to keep
working or stop cancellable work and close. **Stop and close** waits for
cancellation and cleanup, including any operations that must finish normally.
If the work finishes while the prompt is open, the prompt dismisses and the
window stays open. Thumbnail generation and browsing run in the background.
Once the window closes, its backend and thumbnail workers exit. Opening File
Manager starts a fresh backend.

## Build

The backend is deliberately a separate executable rather than a QML plugin, so
it keeps the shell's pinned Qt 6.12.1 / Quickshell 0.3.2 ABI untouched. Package
installs ship `vb-app-file-manager` from `vibranium-file-manager` under `/usr`;
checkout installs keep the immutable generation under `~/.local/lib/vibranium/`.
Build output goes to `$XDG_CACHE_HOME/vibranium/build/`.

While developing a component, build the live checkout with:

```sh
vb-native build
```

That writes to `src/apps/file-manager/build/bin/vb-file-manager`. Set
`VIBRANIUM_FILE_MANAGER_BACKEND` to that path (or any other copy) to use it.

To install the working tree, including uncommitted changes, into the normal
runtime:

```sh
vb-native install
```
The window explains how to install the backend when it is missing.

Dialogs and menus follow the same motion policy as the Media Viewer and Canvas.
Prompt dialogs fade, scale and translate instead of snapping in; context menus
only fade, like the shell's other menus. Releasing a rubber-band selection
fades it out instead of removing it on the next frame, and the sidebar, preview
and split resize borders ease their hover accent. With motion disabled both
changes land immediately. The rest of the file view stops taking
hover or pointer input while one is open. Prompt buttons do
not tween their colors during the reveal, so a permanent-delete confirmation
opens directly on its red treatment instead of flashing through the previous
prompt's accent.


Disk listing uses `lsblk`; mounting and unmounting use `udisksctl` from
udisks2, with LUKS volumes unlocked through `udisksctl unlock`. Shredding uses
the GNU coreutils `shred` program, found on `PATH` or in the standard system
directories; when it is missing the operation reports that it is not
available. GVfs media such
as MTP phones are mounted through `gio mount`; install `libglib2.0-dev` (or
the distribution's GIO development package) before building to enable that
discovery path, otherwise block disks still work. MediaInfo preview details
come from `libmediainfo` through `pkg-config`; install `libmediainfo-dev` (or
the distribution's equivalent) before building. The build uses libvips for
image thumbnails and libffmpegthumbnailer plus the FFmpeg development
libraries for video thumbnails and audio cover art when pkg-config can find
them. The backend launches the same executable in thumbnail worker mode and
loads the selected libraries in that child process. Files whose decoder is
missing keep their file-type icon. The session needs a running
polkit authentication agent for a mount that requires authorization. Without
one the operation fails with the UDisks2 error in the notification instead of
silently doing nothing.
