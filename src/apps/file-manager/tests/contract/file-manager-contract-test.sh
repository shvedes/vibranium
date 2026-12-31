#!/bin/bash
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../../.. && pwd)"
  export VB_REPO_ROOT
fi
# Suite: file-manager-contract - the contracts a runtime probe cannot see:
# module and client boundaries, IPC/desktop integration, native protocol
# security and data integrity, device/remote/root handling, persistence and
# notification policy.
#
# Behavioral workflows (tabs, split, search, rename, undo, archive, networks,
# preview, settings) live in the qml/file-manager-* suites. This half is
# deliberately small: it reads a source only for an external contract, a
# security guard or a data-integrity rule, never for layout, styling or the
# shape of a widget's wiring.
source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"
t_init "file-manager-contract" "File Manager module, IPC, security and backend contracts"
require_tools awk c++ pkg-config sed
FM="$VIBRANIUM_DIR/src/apps/file-manager/qml/FileManager"
FM_BACKEND="$VIBRANIUM_DIR/src/apps/file-manager"
QMLDIR="$FM/qmldir"
APP="$FM/FileManagerApp.qml"
WINDOW="$FM/FileManagerWindow.qml"
LISTING="$FM/FileManagerListing.js"
MENU="$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/ContextMenu.qml"
BACKEND_QML="$FM/FileManagerBackend.qml"
SHARED_THUMB="$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/FileThumbnail.qml"
NATIVE_BACKEND_QML="$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Io/NativeBackend.qml"
APP_WINDOW="$FM/AppWindow.qml"
APP_WINDOW_LOADER="$FM/AppWindowLoader.qml"
CONTROLLER="$FM/FileManagerController.qml"
WINDOW_FOCUS="$SHELL_DIR/common/window/WindowFocus.qml"
VB_SHELL="$VIBRANIUM_DIR/src/commands/vb-shell"
CATALOG="$VIBRANIUM_DIR/src/commands/vb-shell"
DESKTOP="$VIBRANIUM_DIR/src/apps/file-manager/share/org.vibranium.FileManager.desktop"
FIRST_RUN="$VIBRANIUM_DIR/data/system/install/first-run/11-mimetype.sh"
BINDS="$VIBRANIUM_DIR/data/hypr/binds.lua"
BUILD="$VIBRANIUM_DIR/src/commands/vb-native"
DEVICE_SRC="$(cat "$FM_BACKEND"/src/deviceservice.cpp "$FM_BACKEND"/src/deviceservice_*.cpp "$FM_BACKEND"/src/deviceservice_*.h)"
REMOTE_SRC="$(<"$FM_BACKEND/src/remoteservice.cpp")"
ENTRY_SRC="$(<"$FM_BACKEND/src/fileentry.cpp")"
TREE_SRC="$(<"$FM_BACKEND/src/filetree.cpp")"
DISPATCH_SRC="$(<"$FM_BACKEND/src/dispatcher.cpp")"
DISPATCH_HDR="$(<"$FM_BACKEND/src/dispatcher.h")"
FS_SRC="$(<"$FM_BACKEND/src/fsbackend.cpp")"
LISTING_SRC="$(<"$FM_BACKEND/src/listing.cpp")"
STATOPS_SRC="$(<"$FM_BACKEND/src/statops.cpp")"
ACCESS_SRC="$(<"$FM_BACKEND/src/fileaccess.cpp")"
CUPS_SRC="$(<"$FM_BACKEND/src/cupservice.cpp")"
FM_MAKEFILE="$(<"$FM_BACKEND/Makefile")"
PRINT_DIALOG="$(<"$FM/FileManagerPrintDialog.qml")"
PRINT_ROW="$(<"$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/DropdownField.qml")"
DROPDOWN="$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/Dropdown.qml"
DROPDOWN_FIELD="$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/DropdownField.qml"
FIELD_LABEL="$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/FieldLabel.qml"
DROPDOWN_PLACE="$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/DropdownPlace.js"
COMMON_QMLDIR="$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/qmldir"
PRINT_PREVIEW="$FM/FileManagerPrintPreview.qml"
SURFACE="$FM/FileManagerSurface.qml"
SETTINGS_SECTION="$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/SettingsSection.qml"
t_section "the module declares its public types"
t_file_contains "it declares the file manager module" "module FileManager" "$QMLDIR"
DECLARED="$(awk '$1 == "singleton" { print $2 } $1 != "singleton" && $1 != "internal" && NF && $1 != "module" { print $1 }' "$QMLDIR" | LC_ALL=C sort | paste -sd' ' -)"
t_eq "the module declares the facade, backend, controller, surface, content and shared sidebar movement" \
  "AppWindow AppWindowLoader Exec FileDragPreview FileManagerApp FileManagerBackend FileManagerController FileManagerSurface FileManagerWindow Icons Log Paths ShellState SidebarReorderColumn TimeFormat" "$DECLARED"
t_eq "the module exports exactly eight singletons" "8" "$(grep -c '^singleton ' "$QMLDIR")"
source "$VB_REPO_ROOT/src/apps/file-manager/tests/contract/file-manager-lint.inc.sh"
t_section "the facade owns the app id and its requests"
t_file_contains "it carries the fileManager session section" 'readonly property string sessionSection: "fileManagerSession"' "$APP"
t_file_contains "the tag is the app id" 'readonly property string tag: "fileManager"' "$APP"
t_file_contains "openPath is a facade verb" "function openPath(" "$APP"
t_file_contains "openPath accepts network URIs" "function _isRemoteLocation" "$APP"
t_file_contains "status is a facade verb" "function status()" "$APP"
t_file_contains "close is a facade verb" "function hide()" "$APP"
t_file_contains "paths go through the shared file URI rule" "FileUri.localAbsolutePath" "$APP"
t_file_contains "trash: is accepted as a pseudo-location" 'asked === "trash:"' "$APP"
t_file_contains "the facade uses the shared window loader per window" 'AppWindowLoader {' "$APP"
t_file_contains "the first window starts the backend session" 'if (wasEmpty) {' "$APP"
t_file_contains "the facade owns the open-window list" 'property var windowIds: []' "$APP"
t_file_contains "visibility derives from the window list" 'readonly property bool visible: root.windowIds.length > 0' "$APP"
t_file_contains "newWindow is a facade verb" "function newWindow(" "$APP"
t_file_contains "showItems is a facade verb" "function showItems(" "$APP"
t_file_not_contains "no shell entrance gates precompilation in the standalone host" 'DesktopLayoutState.bootEntrancePlayed' "$APP_WINDOW_LOADER"
t_file_contains "preparation compiles the content off-thread" 'Component.Asynchronous, root)' "$APP_WINDOW_LOADER"

t_section "the vb-shell client row and dispatch"
t_file_contains "the client knows the fileManager bus name" '"org.vibranium.FileManager"' "$VB_SHELL"
FM_SPEC="$(sed -n '/_APP_CALL_SPEC = {/,/^}/p' "$VB_SHELL" | sed -n '/    "fileManager": {/,/    "mpdPlayer": {/p')"
t_contains "the row offers open, newWindow, showItems and status" '"openPath": {' "$FM_SPEC"
t_contains "newWindow has a dispatch spec" '"newWindow": {' "$FM_SPEC"
t_contains "showItems has a dispatch spec" '"showItems": {' "$FM_SPEC"
t_file_contains "openPath has a dispatch closure" 'if verb == "openPath":' "$VB_SHELL"
t_file_contains "the route is registered" 'elif verb == "newWindow" and app_id == "fileManager":' "$VB_SHELL"
t_contains "status has a dispatch spec" '"status": {"usage": "status", "description": "File Manager status"' "$FM_SPEC"
t_contains "the help table documents openPath" '"usage": "openPath [<PATH>...]"' "$FM_SPEC"
t_contains "the help table documents trash:" 'vb-shell app call fileManager openPath trash:' "$FM_SPEC"

t_section "the command catalog and desktop integration"
t_file_contains "fileManager is an allowed app id" '"org.vibranium.FileManager"' "$CATALOG"
t_file_contains "the client documents openPath" '"description": "Open a folder or reveal a file in <PATH>"' "$CATALOG"
t_file_contains "the client documents status" '"description": "File Manager status"' "$CATALOG"
t_file_contains "the per-app help examples exist" 'vb-shell app call fileManager openPath /home/user/Documents' "$CATALOG"
desktop_field() { sed -n "s/^$1=//p" "$DESKTOP" | head -1; }
t_eq "the entry activates the standalone app with the opened folders" "@EXECUTABLE@ %U" "$(desktop_field Exec)"
t_eq "it is D-Bus activatable" "true" "$(desktop_field DBusActivatable)"
t_eq "it is a file manager" "System;FileManager;" "$(desktop_field Categories)"
t_eq "it claims directories" "inode/directory;" "$(desktop_field MimeType)"
t_file_contains "a fresh install defaults directories to it" '[inode/directory]=org.vibranium.FileManager.desktop' "$FIRST_RUN"
FM1_MIGRATION="$VIBRANIUM_DIR/migrations/1798900000.sh"
t_file_contains "the FileManager1 service ships in the component share" 'Exec=@EXECUTABLE@ --dbus-activate' "$VIBRANIUM_DIR/src/apps/file-manager/share/org.freedesktop.FileManager1.service"
t_file_not_contains "the desktop migration leaves FileManager1 to the generation" 'org.freedesktop.FileManager1.service' "$FM1_MIGRATION"
t_file_not_contains "the desktop migration leaves the MIME cache to the generation" 'update-desktop-database' "$FM1_MIGRATION"
t_file_contains "the migration only repairs a dangling directory default" 'desktop_exists "$current"' "$FM1_MIGRATION"
t_file_contains "the migration repairs to the current File Manager id" 'default_desktop="org.vibranium.FileManager.desktop"' "$FM1_MIGRATION"
t_file_contains "the GUI hosts FileManager1 natively" 'org.freedesktop.FileManager1' "$FM_BACKEND/app/filemanagerservice.cpp"
t_file_contains "the GUI enables FileManager1 at startup" 'startFileManager1()' "$FM_BACKEND/app/main.cpp"
t_file_not_contains "the main binary no longer dispatches a backend service mode" '--filemanager1' "$FM_BACKEND/app/main.cpp"
t_true "the shipping source has no separate backend entry" "$([ ! -f \"$FM_BACKEND/src/main.cpp\" ] && echo true || echo false)"
t_file_contains "the GUI entry dispatches the headless picker backend" '--vb-backend' "$FM_BACKEND/app/main.cpp"
t_file_not_contains "the GUI entry resolves no backend executable" 'resolveBackendPath' "$FM_BACKEND/app/main.cpp"
t_file_not_contains "the thumbnail decoder no longer uses worker supervision" 'supervisedchild' "$FM_BACKEND/src/thumbnaildecoder.cpp"
t_file_not_contains "the Makefile no longer links worker supervision" 'lib/worker' "$FM_BACKEND/Makefile"
t_file_contains "the in-process thumbnail pool is bounded" 'setMaxThreadCount' "$FM_BACKEND/src/thumbnailrunner.cpp"
t_not_contains "no Python FileManager1 publisher remains" 'fm1-publisher' "$(grep -rl fm1-publisher src/apps/file-manager/qml/FileManager 2>/dev/null | paste -sd' ' -)"
t_file_contains "Super+E opens the file manager through the app gateway (works without the shell process)" \
  'hl.dsp.exec_raw("vb-shell app open fileManager")' "$BINDS"
t_true "the build helper is executable" "$([ -x "$BUILD" ] && echo true || echo false)"

t_section "the native protocol and listing contract"
t_file_contains "it lists through the native backend" 'root._request("list"' "$WINDOW"
t_file_contains "it asks for streamed listings" 'stream: wantStream' "$WINDOW"
WATCH_CHANGE="$(awk '/function _directoryChanged\(/,/^  }$/' "$WINDOW")"
t_contains "watcher reloads paged listings" 'page.cursor !== ""' "$WATCH_CHANGE"
t_contains "watcher patches complete listings with removed identities" 'new Set(payload.removed ?? [])' "$WATCH_CHANGE"
t_file_contains "model edits preserve an ordered subsequence" 'function subsequenceEdits' "$LISTING"
t_file_contains "streamed rows merge into the current sort" 'Model.mergeRows' "$WINDOW"
t_file_contains "the shared sorter exposes a linear merge" 'function mergeRows' "$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Io/FilePickerModel.js"
t_file_contains "the backend routes id-tagged events" 'entry.onEvent(message)' "$NATIVE_BACKEND_QML"
t_file_contains "the backend uses the in-process bridge" 'vbFileManagerBackend' "$BACKEND_QML"
t_file_not_contains "the shell no longer spawns a backend process" 'VbProcess' "$BACKEND_QML"
t_file_not_contains "the shell no longer shells out to a backend command" 'command: [root.backendPath' "$BACKEND_QML"
t_file_contains "the shell delegates requests to the in-process bridge" 'root._backendBridge.request(' "$BACKEND_QML"
t_file_contains "the backend requires protocol 1" 'requiredProtocol: 1' "$BACKEND_QML"
t_contains "the ready event identifies the protocol" '{"protocol", 1}' "$(<"$FM_BACKEND/src/backend_main.cpp")"
t_file_contains "the in-process bridge emits the ready handshake" "QStringLiteral(\"event\"), QStringLiteral(\"ready\")" "$FM_BACKEND/app/filemanagerbackendbridge.cpp"
t_file_contains "the in-process bridge routes id-tagged events" 'payload.contains(QStringLiteral("id"))' "$FM_BACKEND/app/filemanagerbackendbridge.cpp"
t_contains "the IPC archive is linked statically" 'VB_NATIVE_IPC_LIBRARY' "$(<"$FM_BACKEND/Makefile")"
t_not_contains "no private shared IPC library is produced" 'libvb-native-ipc.so' "$(<"$FM_BACKEND/Makefile")"
t_contains "the scheduler frames entry events" 'frameEntries' "$DISPATCH_SRC"
t_contains "a streamed list still reports its stats" 'streamed ? "true" : "false"' "$LISTING_SRC"
t_contains "the listing family parses requests at the JSON boundary" 'listingCommandFromJson' "$LISTING_SRC"
t_contains "the listing family fills typed results" 'handleListing' "$FS_SRC"
t_contains "the backend exposes mount" 'command == QLatin1String("mount")' "$FS_SRC"
t_contains "the backend exposes unmount" 'command == QLatin1String("unmount")' "$FS_SRC"
t_contains "the backend exposes encrypted unlock" 'command == QLatin1String("unlock")' "$FS_SRC"
t_contains "the backend exposes a media probe" 'command == QLatin1String("mediaInfo")' "$FS_SRC"
t_contains "the backend reports daemon diagnostics" 'command == QLatin1String("diagnostics")' "$FS_SRC"
t_contains "the backend exposes a network inventory" 'command == QLatin1String("networks")' "$FS_SRC"
t_contains "open terminal launches xdg-terminal-exec" 'QByteArrayLiteral("xdg-terminal-exec")' "$FS_SRC"
t_contains "open terminal passes the folder as its working directory" 'QByteArrayLiteral("--dir=") + folder' "$FS_SRC"
t_contains "the backend exposes native drive facts" 'command == QLatin1String("deviceInfo")' "$FS_SRC"
t_contains "the backend lists unmounted filesystems" "unmountedDevices(" "$DEVICE_SRC"
t_contains "the scheduler handles mutation cancellation" "cancelMutation" "$DISPATCH_SRC"
t_contains "every job owns a cancellation token" "CancelToken cancel;" "$DISPATCH_HDR"
t_contains "the backend checks cancellation inside recursive work" "cancel.cancelled()" "$TREE_SRC"
# copy_file_range(2) can return 0 without reaching EOF on virtual filesystems.
# Treating that as a terminal condition would truncate the copy silently, so
# the buffered loop takes over instead.
t_contains "a zero copy_file_range falls back to buffered copying" 'useRange = false;' "$TREE_SRC"
ZERO_RANGE="$(awk '/copied == 0/,/continue;/' "$FM_BACKEND/src/filetree.cpp")"
t_not_contains "a zero copy_file_range is not treated as EOF" \
  'terminal = true' "$ZERO_RANGE"
t_contains "a completed copy keeps its prepared data on a metadata failure" \
  'fchmod(output, stat.mode & 0777u)' "$TREE_SRC"
t_not_contains "there is no process-wide cancel flag" "_cancelRequested" "$FS_SRC"
t_contains "copy reports a completion summary" 'QStringLiteral("summary")' "$STATOPS_SRC"
t_contains "progress reports live bandwidth" 'QStringLiteral("bytesPerSecond")' "$(<"$FM_BACKEND/src/operationprogress.h")"
t_contains "empty trash reports files left behind" 'QStringLiteral("failedFiles")' "$STATOPS_SRC"
t_contains "backend reports octal permissions" '\"octal\":' "$ENTRY_SRC"
t_contains "entries are encoded without a tree of JSON values" "appendEntryBody" "$ENTRY_SRC"
t_contains "listings stat children relative to the open folder" "describeAt(directory.fd()" "$FS_SRC"
t_contains "list replies carry the folder owner" 'result.owner = userName(folderStat.uid);' "$FS_SRC"
t_contains "list replies encode the folder owner" 'appendJsonString(out, result.owner);' "$LISTING_SRC"
t_contains "local entries report chmod capability" 'facts->executableEditable = stat.isRegular() && (who.uid == 0 || who.uid == stat.uid);' "$ENTRY_SRC"
t_contains "entries serialize the chmod capability" 'out += facts.executableEditable ? "true" : "false";' "$ENTRY_SRC"
t_contains "remote entries report mode capability" 'facts.executableEditable = !isSymlink && g_file_info_get_file_type(info) == G_FILE_TYPE_REGULAR;' "$REMOTE_SRC"

t_section "selection identities stay lossless and constant-time"
# A scalar identity is a raw path key or an exact display path. Both indexes
# are built once per adopted listing, so translating a 10 000-entry selection
# never rescans the pane; a reintroduced per-value row walk would restore the
# multi-second preparation this contract exists to prevent.
KEYED_ARG="$(awk '/function _keyedArg\(value\)/,/^  }$/' "$WINDOW")"
t_contains "a scalar identity resolves through the known-path index" \
  'root._knownPaths[text]' "$KEYED_ARG"
t_contains "a display path resolves through the exact-path index" \
  'root._knownPathKeys[text]' "$KEYED_ARG"
t_contains "a keyed identity carries the raw path key" 'pathKey: text' "$KEYED_ARG"
t_not_contains "a scalar identity is resolved without scanning rows" 'for (' "$KEYED_ARG"
t_contains "prepared arguments preserve an object identity" \
  'if (typeof value === "object") return value' "$(<"$WINDOW")"
# Open With and printing resolve MIME per path from the request, so their
# identities must keep the entry's type even though the keyed lookup path
# deliberately omits it for mutations that never read it.
t_contains "an entry identity keeps its MIME type" 'arg.mime = String(row.mime)' "$(<"$WINDOW")"
t_contains "printing sends the entry identities" 'targets.push(target)' "$(<"$WINDOW")"
t_contains "Open with sends the entry identities" \
  'targets.push(root._identityArg(entry))' "$(<"$WINDOW")"

# FS_IOC_GETFLAGS needs a readable file description: on an O_PATH descriptor
# the kernel answers EBADF and every immutable entry would look writable.
IMMUTABLE_SRC="$(awk '/^bool entryImmutable/,/^}$/' "$FM_BACKEND/src/fileaccess.cpp")"
t_contains "the immutable attribute is read through a readable descriptor" \
  'O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC' "$IMMUTABLE_SRC"
t_not_contains "the immutable query never opens an O_PATH descriptor" \
  'O_PATH | O_NOFOLLOW' "$IMMUTABLE_SRC"
t_contains "the directory's own immutable attribute is checked" \
  'hasImmutableFlag(directoryFd)' "$ACCESS_SRC"
t_contains "the immutable query skips device nodes and FIFOs" \
  'entry.isRegular() || entry.isDir()' "$ACCESS_SRC"
t_contains "the read-only mount state is checked before permissions" \
  'space.f_flag & ST_RDONLY' "$ACCESS_SRC"

# Every read that carries a replaceKey is admitted to native supersession, so a
# newer viewport read can cancel the older one instead of queueing behind it.
t_contains "a split tab keeps the rows painted before a switch" \
  '(!root.splitLoading || root.splitBaseEntries.length > 0)' "$(<"$WINDOW")"
t_contains "a restored split tab refreshes silently" \
  'root._loadSplitDir(tab.dir, false, tab.selectedPath, cachedHere)' "$(<"$WINDOW")"

# Every read that carries a replaceKey is admitted to native supersession, so a
# newer viewport read can cancel the older one instead of queueing behind it.
t_contains "the scheduler supersedes reads by replacement key" \
  'interactive && (command == QLatin1String("list")' "$DISPATCH_SRC"
t_contains "the scheduler cancels an active superseded job" \
  'worker.active->cancel.cancel()' "$DISPATCH_SRC"
t_contains "the scheduler answers a queued superseded job" \
  'sendRawReply(job->request.value(QStringLiteral("id")), supersededReply())' "$DISPATCH_SRC"

# Bulk rename is deliberately stricter than the generic writability badge: an
# entry the kernel refuses to rename is excluded with its own status and the
# sequence number is not consumed.
t_contains "bulk rename gates on the kernel permission answer" \
  'entryModifiable(rootFd, name.constData()' "$(<"$FM_BACKEND/src/bulkrename.cpp")"
t_contains "bulk rename consumes the rejection reason" \
  'access.reason' "$(<"$FM_BACKEND/src/bulkrename.cpp")"

t_section "open with reuses the desktop entry database"
APP_SVC="$(<"$FM_BACKEND/src/applicationservice.cpp")"
t_contains "applications are discovered through GIO" "g_app_info_get_all()" "$APP_SVC"
t_contains "MIME associations come from the system database" "g_app_info_get_all_for_type" "$APP_SVC"
t_contains "launching goes through the desktop entry implementation" \
  "g_app_info_launch(G_APP_INFO(info), files, context, &error)" "$APP_SVC"
t_contains "hidden and non-showable entries are filtered" "g_app_info_should_show" "$APP_SVC"
t_contains "TryExec is resolved against PATH" "g_find_program_in_path" "$APP_SVC"
t_not_contains "no shell command is assembled" "system(" "$APP_SVC"
t_not_contains "no shell command is assembled for launching" '"sh", "-c"' "$APP_SVC"
t_contains "association caches are invalidated by file monitors" \
  "G_CALLBACK(onMonitorChanged)" "$APP_SVC"
t_contains "associations are invalidated by mimeapps.list" "mimeapps.list" "$APP_SVC"
t_contains "folder types resolve to inode/directory" '"inode/directory"' "$APP_SVC"
t_contains "history ids are resolved from the same registry" \
  'QStringLiteral("recentApps")' "$APP_SVC"
t_contains "history resolution is capped at three" "recentApps.size() >= 3" "$APP_SVC"
t_contains "the shared default is computed across every type" \
  'QStringLiteral("sharedDefaultId")' "$APP_SVC"
t_contains "diagnostics report the desktop entry library" 'QStringLiteral("glib")' "$DEVICE_SRC"
t_contains "the desktop entry check reports the runtime version" 'glib_major_version' "$DEVICE_SRC"
t_contains "a missing GVfs blocks its dependent MTP check" 'mtpRow.state = QStringLiteral("blocked")' "$DEVICE_SRC"
t_contains "a missing CUPS library blocks the server check" 'server.state = QStringLiteral("blocked")' "$CUPS_SRC"
t_contains "the summary separates required from optional failures" 'requiredFailures' "$DEVICE_SRC"
t_file_contains "the local thumbnail budget has a 250 MiB ceiling" \
  "250 * 1024 * 1024" "$APP"
t_file_contains "local thumbnails send their own budget" "localMaxBytes: root.localMaxBytes" \
  "$SHARED_THUMB"
t_file_contains "a runtime local limit change rebinds the request" \
  "vbFileManager.app.localThumbnailBudget()" "$FM/FileManagerThumbnail.qml"
t_file_contains "the local budget is part of the thumbnail identity" \
  "root.localMaxBytes]" "$SHARED_THUMB"
t_contains "the backend enforces a local thumbnail budget" \
  'QStringLiteral("localMaxBytes")' "$(<"$FM_BACKEND/src/thumbnails.cpp")"
t_contains "the local budget is checked before the cache and decoder" \
  'source.st_size > localMaxBytes' "$(<"$FM_BACKEND/src/thumbnails.cpp")"
t_contains "the local ceiling is 250 MiB" "250 * 1024 * 1024" \
  "$(<"$FM_BACKEND/src/thumbnails.cpp")"
t_contains "the applications work has its own lane" '"fm-applications"' "$DISPATCH_SRC"
t_contains "open-with resolution is routed to that lane" \
  'command == QLatin1String("openWithCandidates")' "$DISPATCH_SRC"
t_file_contains "the context menu builds an Open with cascade" "function _openWithEntry" "$WINDOW"
t_file_contains "the cascade always ends with the picker" 'label: "Choose app"' "$WINDOW"
t_file_not_contains "the empty association placeholder is gone" \
  "No compatible applications" "$WINDOW"
t_file_contains "no association set becomes the direct picker action" \
  "openWithDirect: true" "$WINDOW"
t_file_contains "unresolved metadata is not an empty result" \
  "function _openWithHasApps" "$WINDOW"
t_file_contains "folder actions consolidate under Open in" \
  "function _openInEntry" "$WINDOW"
t_file_contains "the Open in parent owns the folder actions" \
  'label: "Open in", icon: "file-folder"' "$WINDOW"
t_file_contains "availability reaches consolidated actions" \
  "disable(cascade)" "$WINDOW"
t_file_contains "the root action is Open as Root" 'label: "Open as Root"' "$WINDOW"
t_file_not_contains "the old root label is gone" "Browse as Root" "$WINDOW"
t_file_contains "the picker receives the target captured at open" \
  'openWithPicker.open({ paths: targets, label: label, recommended: recommended })' "$WINDOW"
t_file_contains "the Open row can wear the default application icon" \
  'iconSource: root._openWithRowIcon(selected, "main")' "$WINDOW"
t_file_contains "history is written after a successful launch" \
  "root._rememberOpenWith(normalized, appId)" "$WINDOW"
t_file_contains "history keeps at most three entries per type" ".slice(0, 3)" "$WINDOW"
t_file_contains "history is persisted through the facade" 'key === "recentOpenWith"' "$APP"
t_file_contains "history entries are validated on load" "function _recentOpenWith" "$APP"
t_file_contains "the picker title names the target" \
  'objectName: "fileManagerOpenWithTarget"' "$FM/FileManagerOpenWithPicker.qml"
t_file_contains "the target is accent coloured" 'color: Ui.solid("accent")' \
  "$FM/FileManagerOpenWithPicker.qml"
t_file_contains "the categories reuse the settings heading" \
  'SettingsSection {' "$FM/FileManagerOpenWithPicker.qml"
t_file_contains "headings are ordinary rows with stable ids" \
  '"__header:" + label' "$FM/FileManagerOpenWithPicker.qml"
t_file_contains "headings keep their probe identity" \
  'fileManagerOpenWithSection' "$FM/FileManagerOpenWithPicker.qml"
t_file_not_contains "the picker has no Qt section delegates" 'section.delegate' \
  "$FM/FileManagerOpenWithPicker.qml"
t_file_contains "the picker reserves a scrollbar column" \
  'anchors.rightMargin: picker.scrollGutter' "$FM/FileManagerOpenWithPicker.qml"
t_file_contains "the status bar reads the selection" \
  'objectName: "fileManagerOpenWithStatusInfo"' "$FM/FileManagerOpenWithPicker.qml"
t_file_not_contains "the status bar carries no hint" 'Click again or Enter to open' \
  "$FM/FileManagerOpenWithPicker.qml"
t_file_contains "the settings heading has one shared definition in Vibranium.Common.Ui" \
  'SettingsSection 1.0 SettingsSection.qml' "$COMMON_QMLDIR"
t_file_contains "the file manager keeps its heading probe identity" \
  'labelObjectName: "fileManagerSettingsSectionTitle"' "$FM/FileManagerSettingsDialog.qml"
t_file_not_contains "the window no longer defines its own heading" \
  "component SettingsSectionTitle" "$WINDOW"
t_file_not_contains "the window no longer defines its own section heading" \
  "component FileManagerSectionTitle" "$WINDOW"
t_file_contains "the icon column paints exactly one icon" \
  'entryRow.iconSource === "" || entryIcon.status === Image.Error' "$MENU"
t_file_contains "one click selects and a second confirms" "function _click(index)" \
  "$FM/FileManagerOpenWithPicker.qml"
t_file_contains "the compact status bar separates itself" \
  'objectName: "fileManagerOpenWithStatus"' "$FM/FileManagerOpenWithPicker.qml"
t_file_contains "the scrollbar is bound to the list" "flickable: list" \
  "$FM/FileManagerOpenWithPicker.qml"
t_file_contains "a launch failure is reported" \
  'root._showNotice(String(error.message ?? ("Could not open with " + name)), true)' "$WINDOW"
t_file_contains "the picker syncs rows by application identity" "appModel.move(at, i, 1)" "$FM/FileManagerOpenWithPicker.qml"
t_file_contains "the picker filters reactively" "picker._filter()" "$FM/FileManagerOpenWithPicker.qml"
t_file_contains "the search field forwards keyboard navigation" "onNavigationRequested" "$FM/FileManagerOpenWithPicker.qml"
t_file_contains "Tab cycling wraps at both ends" "picker._move(1, true)" \
  "$FM/FileManagerOpenWithPicker.qml"
t_file_contains "Shift+Tab cycles backwards" "picker._move(-1, true)" \
  "$FM/FileManagerOpenWithPicker.qml"
t_file_contains "type-to-search keeps the first character" "function _typeAhead" \
  "$FM/FileManagerOpenWithPicker.qml"
t_file_not_contains "opening the picker does not focus the field" \
  "Qt.callLater(picker.focusField)" "$FM/FileManagerOpenWithPicker.qml"
t_file_contains "the picker focuses the list on open" \
  "Qt.callLater(picker.grabListFocus)" "$FM/FileManagerOpenWithPicker.qml"
t_file_contains "the picker never edits MIME associations" "function setApps" "$FM/FileManagerOpenWithPicker.qml"
t_file_not_contains "the picker has no association writer" "mimeapps" "$FM/FileManagerOpenWithPicker.qml"

t_section "security and privacy"
t_contains "unlock sends the passphrase through UDisks2 Encrypted.Unlock" 'QStringLiteral("Unlock")' "$DEVICE_SRC"
t_contains "unlock targets the UDisks2 encrypted interface" 'kUDisksEncryptedInterface' "$DEVICE_SRC"
t_contains "mounts ask UDisks2, and UDisks2 asks polkit" 'QStringLiteral("Mount")' "$DEVICE_SRC"
t_not_contains "the backend has no udisksctl subprocess" 'udisksctl' "$DEVICE_SRC"
t_not_contains "the backend writes no key file" 'QTemporaryFile keyFile' "$DEVICE_SRC"
t_file_contains "the network dialog carries a password field" 'objectName: "fileManagerNetworkPassword"' "$FM/FileManagerNetworkDialog.qml"
t_file_contains "the network dialog says passwords are not saved" 'text: "Passwords are not saved."' "$FM/FileManagerNetworkDialog.qml"
t_file_not_contains "the network dialog no longer promises to remember credentials" 'SSH keys and your session ssh-agent are used automatically' "$FM/FileManagerNetworkDialog.qml"
t_file_contains "network Properties redacts the address userinfo" 'function _networkDisplayAddress(uri)' "$WINDOW"
t_file_contains "encrypted prompts still mask their passphrase" 'sensitive: root.window.displayPrompt.sensitive === true' "$FM/FileManagerPromptCard.qml"
t_file_contains "the password prompt uses the shared field" 'objectName: "fileManagerPromptField"' "$FM/FileManagerPromptCard.qml"
t_file_contains "Caps Lock reaches the shared password field" 'capsActive: root.window.displayPrompt.sensitive === true && root.window.capsOn' "$FM/FileManagerPromptCard.qml"
t_file_not_contains "the window does not reach into prompt card ids" 'promptField\.' "$WINDOW"
t_file_not_contains "the window does not reach into prompt card widget ids" 'promptCard\.' "$WINDOW"
t_file_contains "the prompt overlay sends field focus to the card" 'promptOverlay.focusField()' "$WINDOW"
t_file_contains "the prompt overlay selects the suggested name" 'promptOverlay.selectName(base.length)' "$WINDOW"
t_file_contains "the prompt overlay restores the window-level z" 'z: root.closePrompt === null ? 80 : 98' "$WINDOW"
t_file_contains "remote file URIs are rejected" 'authority.toLowerCase() !== "localhost"' "$LISTING"
t_file_contains "remote file URIs show a notice" 'Only local file links can be opened' "$WINDOW"
t_file_contains "copy absolute path is shell-quoted" \
  'Quickshell.clipboardText = root._absolutePathForClipboard(target.path)' "$WINDOW"
t_file_not_contains "focus never shells out to hyprctl" 'hyprctl' "$CONTROLLER"
t_file_contains "protected root folders are detected" 'row.isDir === true && Number(row.uid) === 0' "$WINDOW"
t_file_contains "protected folders report Permission denied" 'root._showNotice("Permission denied", true)' "$WINDOW"
t_file_contains "the address validator requires an authority" 'const authority = rest.split(/[/?#]/)[0]' "$WINDOW"
t_file_contains "the address validator rejects non-network schemes" 'if (!root._networkSchemeSupported(scheme)) return true' "$WINDOW"

t_section "data integrity and destructive actions"
t_file_contains "trash rows restore" "restoreTrash" "$WINDOW"
t_file_contains "restore is gated on a selection" 'present: root.window.trashOpen && root.window.selectedCount > 0' "$FM/FileManagerHeader.qml"
t_file_contains "the trash menu empties permanently" "Empty Trash" "$WINDOW"
t_file_contains "trash restores everything from blank space" 'function _restoreAllTrash()' "$WINDOW"
t_file_contains "trash double click does not restore" $'if (root.trashOpen) return\n    if (root._denyRestrictedFolder(row)) return' "$WINDOW"
t_file_contains "trash is excluded from media previews" 'if (root.prefs.preview !== true || root.trashOpen) return null' "$WINDOW"
t_file_contains "remote rows delete instead of trashing" 'A phone or camera has no Trash' "$WINDOW"
t_file_contains "the remote delete key skips the Trash" 'root.rootBrowseActive || root._isRemoteUri(root.dir)) {' "$WINDOW"
t_file_contains "the remote split delete key skips the Trash" 'root.splitRootBrowseActive || root._isRemoteUri(root.splitDir)) {' "$WINDOW"
t_file_contains "pasting checks for existing targets first" 'root._request("conflicts"' "$WINDOW"
t_file_contains "cross-pane drops check conflicts first" 'root._request("conflicts", {' "$WINDOW"
t_file_contains "the shared conflict prompt can overwrite" 'root.window._resolveFileConflict(true)' "$FM/FileManagerPromptCard.qml"
t_file_contains "the conflict prompt renames" 'accept: "Rename"' "$WINDOW"
t_contains "pasting into the same folder still checks conflicts" 'if (!exists(target))' "$FS_SRC"
t_contains "same-path Keep Both gets a numbered target" 'target = uniqueTarget(destination, requestedName)' "$FS_SRC"
t_file_contains "empty trash summary names unremoved items" 'could not be deleted' "$WINDOW"
t_file_contains "closing during work asks before stopping" 'kind: "closeBusy"' "$WINDOW"
t_file_contains "the close prompt can stop and close its own window" 'FileManagerBackend.beginCloseAfterOperations(key)' "$APP"
t_file_contains "the native surface forwards close requests" 'root.closeRequested()' "$APP_WINDOW"
t_file_contains "the window uses the app close guard" 'onCloseRequested: root.app.requestCloseWindow(root.windowId, "wm-close")' "$CONTROLLER"
t_file_contains "the row menu parent block is one shared helper" 'function _paneEntryWriteBlock(' "$WINDOW"
t_file_contains "rename refuses on the parent capability" 'const block = root._paneEntryWriteBlock(false)' "$WINDOW"
t_contains "the backend exposes operation capabilities" 'command == QLatin1String("capabilities")' "$STATOPS_SRC"
t_contains "remote listings derive writability instead of assuming it" \
  'writeAccessFor(uri, rootInfo.get(), space.get())' "$REMOTE_SRC"
t_not_contains "remote listings no longer hardcode writable" \
  'const bool writable = true;' "$REMOTE_SRC"
t_contains "remote writability reads the filesystem readonly flag" \
  'G_FILE_ATTRIBUTE_FILESYSTEM_READONLY' "$REMOTE_SRC"
t_contains "the watcher keeps named per-window slots" 'QHash<QString, Slot> _slots' "$FS_SRC"
t_file_contains "the tabs-instead preference exists" 'openNewTabInstead: false' "$APP"
t_file_contains "the facade routes external opens to tabs on request" 'function _openTabInstead(' "$APP"
t_file_contains "present is the authoritative launch action" 'function launch()' "$APP"
t_file_contains "toggle launches for the file manager, never closes" 'ToggleLaunches (AppHost)' "$APP"
t_file_contains "explicit New Window passes force" 'function newWindow(raw, forceWindow)' "$APP"
t_file_contains "the mounted Open in group is shared" 'function _mountedOpenInEntry(' "$WINDOW"
t_file_contains "the external drag preview ends with the native drag" \
  'FileDragPreview.end(root._windowKey)' "$WINDOW"
t_file_contains "read-only folders guard creation" 'if (!root.canCreateHere)' "$WINDOW"
t_file_contains "only a finished listing enables directory writes" 'root.dirWritable = listing.writable === true' "$WINDOW"
t_file_contains "paste menu rows follow the actual destination permissions" \
  'enabled: root.canPaste && target.writable' "$WINDOW"
t_file_contains "root browsing remains writable" 'root.rootBrowseActive || root.dirWritable' "$WINDOW"
t_file_contains "the cancel request carries the task id" 'root.request("cancel", { target: task.id }' "$BACKEND_QML"

t_section "devices, networks and remote locations"
t_contains "the backend discovers GVfs devices" "g_volume_monitor_get_volumes(monitor)" "$DEVICE_SRC"
t_contains "GVfs mounts go through GIO without a gio subprocess" 'g_file_mount_enclosing_volume' "$DEVICE_SRC"
t_not_contains "GVfs mount no longer shells out to gio" 'runTool(gio' "$DEVICE_SRC"
t_contains "network URIs stay on the remote service" "RemoteService::list" "$FS_SRC"
t_contains "network opens stay on the remote service" "RemoteService::open" "$FS_SRC"
t_contains "remote folder reads use GIO's file API" "g_file_enumerate_children" "$REMOTE_SRC"
t_contains "unmounted network locations mount through GIO" "g_file_mount_enclosing_volume" "$REMOTE_SRC"
t_contains "remote authentication is reported, not guessed" '"auth-required"' "$REMOTE_SRC"
t_contains "remote folders are created through GIO" "RemoteService::mkdir" "$FS_SRC"
t_contains "remote files are created through GIO" "RemoteService::newFile" "$FS_SRC"
t_contains "remote renames are performed by GIO" "RemoteService::rename" "$FS_SRC"
t_contains "remote pastes are planned through GIO" "RemoteService::conflicts" "$FS_SRC"
t_contains "remote copies and moves use the GIO service" "RemoteService::copy" "$FS_SRC"
t_contains "remote trash uses the GIO service" "RemoteService::trash" "$FS_SRC"
t_contains "remote deletes use the GIO service" "RemoteService::remove" "$FS_SRC"
t_contains "network inventory asks GVfs for its live schemes" "g_vfs_get_supported_uri_schemes" "$DEVICE_SRC"
t_contains "network inventory distinguishes a missing GVfs" "snapshot.available" "$DEVICE_SRC"
t_contains "network schemes include MTP" 'QStringLiteral("mtp")' "$DEVICE_SRC"
t_contains "network schemes include SMB" 'QStringLiteral("smb")' "$DEVICE_SRC"
t_contains "network schemes include WebDAV" 'QStringLiteral("webdav")' "$DEVICE_SRC"
t_contains "network mounts are not duplicated as removable disks" 'if (networkScheme(rawScheme))' "$DEVICE_SRC"
t_contains "network requests forward the username" 'request.value(QStringLiteral("username"))' "$FS_SRC"
t_contains "remote mounts prefer the requested username" 'requestedUser.isEmpty() ? parsed.userName()' "$REMOTE_SRC"
t_contains "locked LUKS volumes are marked" 'QStringLiteral("locked"),' "$DEVICE_SRC"
t_contains "locked LUKS volumes follow the crypto type" 'fsType == QLatin1String("crypto_LUKS")' "$DEVICE_SRC"
t_contains "mounted block devices detect the removable bit" "removableBlockDevice" "$DEVICE_SRC"
t_not_contains "a /run/media mount is not evidence of a removable disk" 'mount.startsWith(QLatin1String("/run/media/"))' "$DEVICE_SRC"
t_contains "sysfs decides the removable bit when lsblk has no row" 'removableBlockDevice(devicePath));' "$DEVICE_SRC"
t_contains "dm-crypt removable bits follow their slave chain" 'QStringLiteral("/slaves")' "$DEVICE_SRC"
t_contains "GVfs announces device changes" "mount-added" "$DEVICE_SRC"
t_contains "the backend mounts admin through GIO" "g_file_mount_enclosing_volume" "$DEVICE_SRC"
t_contains "admin directories are read through GIO" "adminListResult" "$DEVICE_SRC"
t_contains "admin paths use a virtual root" "/run/vibranium/admin" "$DEVICE_SRC"
t_contains "admin search is available" "walkAdminSearch" "$DEVICE_SRC"
t_contains "admin properties walk the tree" "walkAdminUsage" "$DEVICE_SRC"
t_contains "the scheduler confines elevated work to Devices" 'FsBackend::usesAdminSession(command, request)' "$DISPATCH_SRC"
t_contains "root writes route through the admin session" "adminMkdir" "$(<"$FM_BACKEND/src/deviceservice.h")"
t_contains "root deletes route through the admin session" "return statOperationOutcome(_devices.adminRemove(remove, id, cancel));" "$FS_SRC"
t_contains "root copy and move route through the admin session" "adminCopy" "$FS_SRC"
t_contains "leaving root unmounts the backend mount" "unmountAdmin(" "$DEVICE_SRC"
t_contains "re-entering root accepts an already-mounted admin volume" "G_IO_ERROR_ALREADY_MOUNTED" "$DEVICE_SRC"
t_contains "leaving root force-unmounts the private admin mount" "G_MOUNT_UNMOUNT_FORCE" "$DEVICE_SRC"
t_contains "a failed admin unmount keeps its session" "unmounted = state.ok" "$DEVICE_SRC"
t_contains "the admin mount returns the virtual root" '{QStringLiteral("path"), adminVirtualRoot()}' "$DEVICE_SRC"
t_contains "root mount reports an unusable gvfs path" "Mounted, but the GVfs mount path is unavailable" "$DEVICE_SRC"
t_file_contains "a new tab opens the real folder unprivileged" 'dir: clean === "trash:" ? root.dir : root._unrootedLocation(clean)' "$WINDOW"
t_file_contains "a split pane never inherits root elevation" 'clean = root._unrootedLocation(clean)' "$WINDOW"
t_file_contains "root mode is stored per tab" 'const rootPath = root.rootBrowseActive ? root._rootBrowsePath : ""' "$WINDOW"
t_file_contains "split root mode is stored per split tab" 'const rootPath = root.splitRootBrowseActive ? root._splitRootBrowsePath : ""' "$WINDOW"
t_file_contains "the root banner warns and offers an exit" 'Root mode is active. Be careful with your actions!' "$FM/FileManagerRootWarningBanner.qml"

t_section "SMART drive health contracts"
t_contains "the backend exposes the health overview command" 'command == QLatin1String("deviceHealth")' "$FS_SRC"
t_contains "the backend exposes health attributes" 'command == QLatin1String("deviceHealthAttributes")' "$FS_SRC"
t_contains "the backend exposes health Refresh" 'command == QLatin1String("deviceHealthRefresh")' "$FS_SRC"
t_contains "the backend keeps NVMe sampling available out of band" 'command == QLatin1String("deviceHealthSample")' "$FS_SRC"
t_contains "health commands stay on the Devices lane" 'command == QLatin1String("deviceHealth")' "$DISPATCH_SRC"
t_contains "drive health uses the UDisks2 ATA interface" 'org.freedesktop.UDisks2.Drive.Ata' "$DEVICE_SRC"
t_contains "drive health uses the UDisks2 NVMe controller" 'org.freedesktop.UDisks2.NVMe.Controller' "$DEVICE_SRC"
t_contains "SMART reads use SmartGetAttributes" 'QStringLiteral("SmartGetAttributes")' "$DEVICE_SRC"
t_contains "Refresh uses SmartUpdate" 'QStringLiteral("SmartUpdate")' "$DEVICE_SRC"
t_contains "ATA SMART reads pass nowakeup" 'options.insert(QStringLiteral("nowakeup"), true);' "$DEVICE_SRC"
t_contains "Refresh forbids interactive authorization" 'options.insert(QStringLiteral("auth.no_user_interaction"), true);' "$DEVICE_SRC"
t_contains "partitions and encrypted volumes resolve by drive relationship" 'ResolvedHealthTarget healthTargetForReference' "$DEVICE_SRC"
t_contains "ambiguous physical targets stay unavailable" 'The physical drive for this device is ambiguous.' "$DEVICE_SRC"
t_contains "health results cache per drive" 'HealthDetailCache' "$DEVICE_SRC"
t_file_contains "the Disk properties page is one scrollable page" 'objectName: "fileManagerDevicePropertiesPage"' "$FM/FileManagerPromptCard.qml"
t_file_contains "the page stacks the General and Drive Health sections" 'text: "DRIVE HEALTH"' "$FM/FileManagerPromptCard.qml"
t_file_contains "the Drive Health title carries the state label after a dot" 'statusText: root.window._deviceHealthStatusLabel()' "$FM/FileManagerPromptCard.qml"
t_file_contains "the Drive Health state opens a tooltip with the explanation" 'statusTooltip: root.window._deviceHealthStatusMessage()' "$FM/FileManagerPromptCard.qml"
t_file_contains "the shared heading draws the status after a dot" 'text: "·"' "$SETTINGS_SECTION"
t_file_contains "the shared heading opens its tooltip on hover" 'open: statusHover.hovered' "$SETTINGS_SECTION"
t_file_contains "the status tooltip uses the shared ToolTip" 'ToolTip {' "$SETTINGS_SECTION"
t_file_contains "the shared heading accepts a trailing action" 'property Component trailingComponent: null' "$SETTINGS_SECTION"
t_file_contains "the heading rule stops before the trailing action" 'trailingLoader.left' "$SETTINGS_SECTION"
t_file_contains "the popup title is assembled from the disk name" 'function _devicePropertiesTitleHtml()' "$WINDOW"
t_file_contains "the popup title accents the disk name" 'Listing.escapeHtml(name)' "$WINDOW"
t_file_contains "the popup title ends with Properties" "</font> Properties" "$WINDOW"
t_file_not_contains "the popup title no longer says Disk properties" 'title: "Disk properties"' "$FM/FileManagerPromptCard.qml"
t_file_not_contains "the popup header no longer repeats the disk label" 'fileManagerDevicePropertiesName' "$FM/FileManagerPromptCard.qml"
t_file_not_contains "the popup header no longer has its own separator" 'fileManagerDevicePropertiesSeparator' "$FM/FileManagerPromptCard.qml"
t_file_contains "SMART attributes is a sub-section with its own heading" 'objectName: "fileManagerDeviceHealthAttributesHeader"' "$FM/FileManagerPromptCard.qml"
t_file_contains "SMART attributes uses the uppercase section title" 'text: "SMART ATTRIBUTES"' "$FM/FileManagerPromptCard.qml"
t_file_contains "SMART attributes has its own separator" 'ruleObjectName: "fileManagerDeviceHealthAttributesRule"' "$FM/FileManagerPromptCard.qml"
t_file_contains "Refresh is a trailing action of the SMART attributes heading" 'trailingComponent: Component {' "$FM/FileManagerPromptCard.qml"
t_eq "Refresh appears once in the SMART attributes heading" "1" "$(grep -c 'objectName: "fileManagerDeviceHealthRefresh"' "$FM/FileManagerPromptCard.qml")"
t_eq "SMART attributes and Drive Health share the two-column grid rule" "2" "$(grep -c 'columns: width >= 420 ? 2 : 1' "$FM/FileManagerPromptCard.qml")"
t_file_contains "the health overview is loaded once on open" 'root._sendDeviceHealthRequest("deviceHealth"' "$WINDOW"
t_file_contains "attributes are loaded after the overview" 'root._sendDeviceHealthRequest("deviceHealthAttributes"' "$WINDOW"
t_file_contains "Refresh is the only health re-read" 'function _refreshDeviceHealth()' "$WINDOW"
t_file_not_contains "the health page has no body message Text" 'fileManagerDeviceHealthMessage' "$FM/FileManagerPromptCard.qml"
t_file_not_contains "the health page has no sample timestamp" 'fileManagerDeviceHealthTimestamp' "$FM/FileManagerPromptCard.qml"
t_file_not_contains "the health page has no 1 Hz sample checkbox" 'fileManagerDeviceHealthSample' "$FM/FileManagerPromptCard.qml"
t_file_not_contains "the health page has no attributes dropdown" 'fileManagerDeviceHealthAttributesToggle' "$FM/FileManagerPromptCard.qml"
t_file_not_contains "the health page hides attributes behind expand state" '_deviceHealthExpanded' "$FM/FileManagerPromptCard.qml"
t_file_not_contains "the window never polls health on a timer" '_deviceHealthTimer' "$WINDOW"
t_file_not_contains "the window never starts live NVMe sampling" 'deviceHealthSample' "$WINDOW"
t_file_not_contains "the window no longer hardcodes the healthy message" 'Drive health is good' "$WINDOW"
t_file_contains "SMART attributes stay directly visible" 'objectName: "fileManagerDeviceHealthAttributes"' "$FM/FileManagerPromptCard.qml"
t_section "media probes and preview"
t_contains "media probes use their own lane" "Metadata" "$DISPATCH_HDR"
t_contains "media facts include the serialized duration" '{QStringLiteral("durationMs"), double(facts.durationMs)}' "$FS_SRC"
t_contains "media facts carry the audio tag fields" "facts->artist = field" "$(<"$VIBRANIUM_DIR/src/lib/mediainfo/src/mediainfo.cpp")"
t_contains "media facts extract a year from date tags" "yearField(" "$(<"$VIBRANIUM_DIR/src/lib/mediainfo/src/mediainfo.cpp")"
t_contains "media facts classify audio separately from cover art" 'facts->kind = QStringLiteral("audio")' "$(<"$VIBRANIUM_DIR/src/lib/mediainfo/src/mediainfo.cpp")"
t_contains "video stream bandwidth is carried separately" "streamBitRate" "$FS_SRC"
t_contains "video container format stays separate from codec fallback" "facts->container = field" "$(<"$VIBRANIUM_DIR/src/lib/mediainfo/src/mediainfo.cpp")"
t_contains "MediaInfo never opens non-regular files" "QFileInfo(path).isFile()" "$(<"$VIBRANIUM_DIR/src/lib/mediainfo/src/mediainfo.cpp")"
t_file_contains "the preview asks the backend for media facts" 'root._request("mediaInfo"' "$WINDOW"
t_file_contains "preview audio is always muted" "muted: true" "$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/FilePreviewVideo.qml"
t_file_contains "preview audio is held at zero volume" "volume: 0" "$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/FilePreviewVideo.qml"
t_not_match "the preview has no text-file loader" \
  '(^|[^[:alnum:]_])(Vb)?FileView[[:space:]]*\{' "$(<"$WINDOW")"
t_section "printing stays optional and outside the UI"
t_file_contains "QtDBus, GIO and libvips are checked build dependencies" \
  "Qt6Core Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Network Qt6Concurrent,qt6-base qt6-declarative" "$FM_BACKEND/Makefile"
t_file_contains "the shared host dependency check names its packages" \
  "gio-2.0 gio-unix-2.0 libsystemd libpulse,glib2 systemd-libs libpulse" "$FM_BACKEND/Makefile"
t_file_contains "libvips is a checked build dependency" \
  "libvips development files for the shared image library,vips,libvips" "$FM_BACKEND/Makefile"
t_file_contains "the base package set can build the print lane" \
  "cups" "$VIBRANIUM_DIR/data/system/install/vb-base.pkgs"
t_file_not_contains "the backend no longer links the dynamic loader" "LDLIBS += -ldl" "$FM_BACKEND/Makefile"
t_file_contains "CUPS links libcups when present at build time" 'LDLIBS += $(shell $(PKG_CONFIG) --libs cups)' "$FM_BACKEND/Makefile"
t_contains "libcups is called directly when compiled in" "HAVE_CUPS" "$CUPS_SRC"
t_not_contains "libcups is not loaded at runtime" "dlopen(" "$CUPS_SRC"
t_not_contains "libcups does not use dlsym" "dlsym(" "$CUPS_SRC"
t_contains "CUPS uses an explicit HTTP connection" "httpConnect2" "$CUPS_SRC"
t_contains "CUPS read and write timeouts use libcups" "httpSetTimeout" "$CUPS_SRC"
t_contains "CUPS cancellation uses the native cancel flag" "cupsCancel" "$CUPS_SRC"
t_contains "printer discovery is one CUPS-Get-Printers request" \
  "IPP_OP_CUPS_GET_PRINTERS" "$CUPS_SRC"
t_not_contains "discovery does not use the unsupported standard op" \
  "IPP_OP_GET_PRINTERS" "$CUPS_SRC"
t_contains "the capability cache has a bounded lifetime" "kAttributesTtlMs" "$CUPS_SRC"
t_not_contains "there is no CUPS subprocess worker" "--cups-worker" "$CUPS_SRC"
t_not_contains "the print service never forks" "fork(" "$CUPS_SRC"
t_not_contains "the print service never execs" "execl(" "$CUPS_SRC"
t_contains "a missing library answers unavailable instead of failing" \
  'QStringLiteral("library"), false' "$CUPS_SRC"
t_contains "missing CUPS is a diagnostics row" '"cups"' "$CUPS_SRC"
t_contains "a missing default printer is its own diagnostics row" "cups-default" "$CUPS_SRC"
t_contains "printing has a dedicated dispatcher lane" '"fm-print"' "$DISPATCH_SRC"
t_contains "the backend routes printer status" 'command == QLatin1String("printStatus")' "$FS_SRC"
t_contains "the backend routes printer capabilities" 'command == QLatin1String("printCapabilities")' "$FS_SRC"
t_contains "the backend routes submission" 'command == QLatin1String("printSubmit")' "$FS_SRC"
t_contains "the backend routes job reads" 'command == QLatin1String("printJobs")' "$FS_SRC"
t_contains "the backend routes cancellation" 'command == QLatin1String("printCancel")' "$FS_SRC"
t_contains "CUPS is called through its IPP API" "ippAddStrings" "$CUPS_SRC"
t_contains "requested attributes are one multi-value attribute" \
  '"requested-attributes"' "$CUPS_SRC"
t_contains "printability is the queue's format contract" "document-format-supported" "$CUPS_SRC"
t_contains "a rejecting default queue is not offered for Print" \
  "defaultAccepting && allSupported" "$CUPS_SRC"
t_contains "raw queues accept any document" "application/vnd.cups-raw" "$CUPS_SRC"
t_contains "MIME types come from the shared database" "QMimeDatabase" "$CUPS_SRC"
t_not_contains "printer state is not polled on a timer" "QTimer" "$CUPS_SRC"
t_not_contains "printing is not driven through a shell command" "QProcess" "$CUPS_SRC"
t_contains "the job row carries its title, owner and queue" "job-originating-user-name" "$CUPS_SRC"
t_contains "multi-document jobs are one CUPS job" "cupsStartDocument" "$CUPS_SRC"
t_contains "submission uses the owned connection" "createJob(conn" "$CUPS_SRC"
t_contains "a timed-out submission is reported as uncertain" \
  "the job may still print" "$CUPS_SRC"
t_contains "status reports the captured MIME types" 'QStringLiteral("mimeTypes")' "$CUPS_SRC"
t_file_contains "the print dialog is internal to the module" \
  "internal FileManagerPrintDialog FileManagerPrintDialog.qml" "$QMLDIR"
t_file_contains "the shared dropdown exports a trigger field" \
  "DropdownField 1.0 DropdownField.qml" "$COMMON_QMLDIR"
t_file_contains "the shared dropdown exports a field heading" \
  "FieldLabel 1.0 FieldLabel.qml" "$COMMON_QMLDIR"
t_file_contains "the schematic print preview is internal to the module" \
  "internal FileManagerPrintPreview FileManagerPrintPreview.qml" "$QMLDIR"
t_contains "the backend reports paper dimensions for the preview" \
  'QStringLiteral("mediaSizes")' "$CUPS_SRC"
t_contains "media size parsing keeps millimetre ratios" \
  "QJsonObject mediaSizeMm" "$CUPS_SRC"
t_file_contains "the dialog splits preview and configuration" \
  'objectName: "fileManagerPrintPreviewPane"' "$FM/FileManagerPrintDialog.qml"
t_file_contains "the dialog selects a preview skeleton by type" \
  'kind: dialog.imageOnly ? "image" :' "$FM/FileManagerPrintDialog.qml"
t_file_contains "the preview follows the selected orientation" \
  "landscape: dialog.landscape" "$FM/FileManagerPrintDialog.qml"
t_file_contains "the preview waits for resolved capability values" \
  "visible: dialog.previewReady" "$FM/FileManagerPrintDialog.qml"
t_file_not_contains "the header has no dedicated close action" \
  'objectName: "fileManagerPrintClose"' "$FM/FileManagerPrintDialog.qml"
t_file_contains "the queue moved out of configuration into the footer" \
  'objectName: "fileManagerPrintQueue"' "$FM/FileManagerPrintDialog.qml"
t_file_not_contains "the configuration has no Jobs section" '"JOBS"' "$FM/FileManagerPrintDialog.qml"
t_file_contains "the queue is a nested surface" 'objectName: "fileManagerPrintQueuePanel"' \
  "$FM/FileManagerPrintDialog.qml"
t_file_contains "nested surfaces disable the card underneath" \
  "enabled: !dialog.overlayOpen" "$FM/FileManagerPrintDialog.qml"
t_file_contains "the chooser is the shared dropdown primitive" \
  "Dropdown {" "$FM/FileManagerPrintDialog.qml"
t_file_contains "the chooser anchors to the row that opened it" \
  "chooserDrop.show(field.controlItem)" "$FM/FileManagerPrintDialog.qml"
t_file_not_contains "the chooser is not a centered panel" \
  "chooserPanel" "$FM/FileManagerPrintDialog.qml"
t_file_contains "dropdown rows carry inline secondary text" \
  "text: row.detail" "$DROPDOWN"
t_file_contains "the dropdown lists entry icons" \
  '"dropdownEntryIcon"' "$DROPDOWN"
t_file_contains "the default printer icon uses the accent color" \
  'row.modelData.default === true ? "accent"' "$DROPDOWN"
t_file_contains "the dropdown delegates placement to the shared engine" \
  "Place.place({" "$DROPDOWN"
t_file_contains "placement prefers the lower side" \
  'if (below >= desired) side = "bottom"' "$DROPDOWN_PLACE"
t_file_contains "placement caps the panel to the side it uses" \
  "let height = Math.min(desired, room)" "$DROPDOWN_PLACE"
t_file_contains "the panel height comes from the placement result" \
  "readonly property real _panelHeight: root._place.height" "$DROPDOWN"
t_file_contains "the dropdown owns the keyboard" \
  "Qt.Key_Escape" "$DROPDOWN"
t_file_contains "choice rows animate the trigger chevron" \
  "Behavior on rotation" "$DROPDOWN_FIELD"
t_file_contains "printer status is inline on the printer row" \
  "detail: dialog._printerStatus()" "$FM/FileManagerPrintDialog.qml"
t_file_contains "image-only options are gated by the captured MIME types" \
  'return !dialog.imageOnly' "$FM/FileManagerPrintDialog.qml"
t_file_contains "disabled options are omitted from submission" \
  "dialog._submissionValues()" "$FM/FileManagerPrintDialog.qml"
t_file_contains "the copies field accepts mouse selection" \
  "input.selectByMouse = true" "$FM/FileManagerPrintDialog.qml"
t_file_contains "the copies field steps with the wheel" "WheelHandler {" "$FM/FileManagerPrintDialog.qml"
t_file_not_contains "there is no More settings grouping" '"More settings"' \
  "$FM/FileManagerPrintDialog.qml"
t_file_not_contains "the configuration has no expansion flag" '"moreOpen"' \
  "$FM/FileManagerPrintDialog.qml"
t_file_contains "the configuration is one continuous list" \
  'objectName: "fileManagerPrintConfigControls"' "$FM/FileManagerPrintDialog.qml"
t_file_contains "the capability skeleton holds the same layout" \
  'objectName: "fileManagerPrintSkeleton"' "$FM/FileManagerPrintDialog.qml"
t_file_contains "the skeleton is driven by capability readiness" \
  "visible: dialog.configLoading" "$FM/FileManagerPrintDialog.qml"
t_file_contains "the real controls appear on readiness" \
  "visible: dialog.configReady" "$FM/FileManagerPrintDialog.qml"
t_file_contains "empty popup space releases field focus" \
  'objectName: "fileManagerPrintScrollBackground"' "$FM/FileManagerPrintDialog.qml"
t_file_contains "the trigger hit area stops at the control" \
  "anchors.fill: control" "$DROPDOWN_FIELD"
t_file_contains "a field heading reuses the shared tooltip" \
  "ToolTip {" "$FIELD_LABEL"
t_file_contains "the preview follows the reactive color value" \
  "monochrome: dialog.monochrome" "$FM/FileManagerPrintDialog.qml"
t_file_contains "the preview palette has a monochrome branch" \
  "root.monochrome ? root.ink" "$PRINT_PREVIEW"
t_file_contains "the preview blocks follow the global rounding" \
  "RoundingPolicy.radius" "$PRINT_PREVIEW"
t_file_contains "the queue reveal uses the card's motion primitive" \
  "Behavior on queueReveal" "$FM/FileManagerPrintDialog.qml"
t_file_contains "the queue stays mapped through its close fade" \
  "visible: dialog.queueOpen || dialog.queueReveal > 0.001" \
  "$FM/FileManagerPrintDialog.qml"
t_file_not_contains "no timer synchronizes the queue reveal" "Timer {" \
  "$FM/FileManagerPrintDialog.qml"
t_file_contains "startup paints no centered loading label" 'loadingLabel: ""' "$SURFACE"
t_file_contains "the startup chrome keeps its status bar" \
  'objectName: "fileManagerLoadingStatusBar"' "$SURFACE"
t_file_contains "the startup bar names what is loading" \
  'text: "Loading File Manager..."' "$SURFACE"
t_file_contains "the startup icon sits left of the reading order" \
  'objectName: "fileManagerStartupLabel"' "$SURFACE"
t_contains "the dialog escapes the captured file name" "function _escapeHtml" "$PRINT_DIALOG"
t_contains "the title names the file or the item count" '"Print <font color=' "$PRINT_DIALOG"
t_contains "a stale capability reply is ignored" \
  "requestId !== dialog._capabilityRequest" "$PRINT_DIALOG"
t_contains "a stale job reply is ignored" "requestId !== dialog._jobsRequest" "$PRINT_DIALOG"
t_contains "unsupported printers cannot submit" \
  "!dialog._printerSupports(nextRecord)" "$PRINT_DIALOG"
t_contains "printers rejecting jobs are not offered" \
  "nextRecord.accepting === false" "$PRINT_DIALOG"
t_contains "printer format lists decide printability" \
  "function _printerSupports(printerRecord)" "$PRINT_DIALOG"
t_contains "media constraints filter sources" \
  'key === "source" ? dialog.constraints.sourcesByMedia' "$PRINT_DIALOG"
t_contains "the option row paints the current value" 'text: root.value !== "" ? root.value' "$PRINT_ROW"
t_contains "the option row paints an inline detail" "text: root.detail" "$PRINT_ROW"
t_contains "the option row turns its chevron when expanded" \
  "root.expanded === root.opensUp ? 90 : 270" "$PRINT_ROW"
t_file_contains "the print menu is built from local rows and the status cache" \
  'root._printMenuEntries(selected, "main")' "$WINDOW"
t_file_contains "the split menu has its own print entry point" \
  'root._printMenuEntries(selected, "split")' "$WINDOW"
t_file_contains "the menu only offers regular local files" \
  'entry.isDir === true' "$WINDOW"
t_file_contains "a rejecting default queue is not offered for Print" \
  'defaultRecord.accepting !== false' "$WINDOW"
t_file_contains "the plain Print action sends no options" \
  'printer: printer, paths: selection.targets, options: {}' "$WINDOW"
DIALOGS="$FM/FileManagerDialogs.qml"
t_file_contains "the plain action reports acceptance, not pages" '"Sent " + documents' "$DIALOGS"
t_file_contains "the dialogs refresh printer status after submission" \
  "root.window._refreshPrintStatus()" "$DIALOGS"
t_file_contains "the print surface is loaded on demand" "id: printDialogLoaderItem" "$DIALOGS"
t_file_contains "the print loader starts idle" "active: false" "$DIALOGS"
t_file_contains "the dialog overlays route state through window" 'required property var window' "$DIALOGS"
t_file_contains "the window owns the dialog claim" 'root.window._beginDialog("archive")' "$DIALOGS"
t_file_contains "the print dialog lives behind the loader" \
  "readonly property var printDialog: printDialogLoader.item" "$WINDOW"
t_file_contains "print discovery starts when the app opens" \
  "FileManagerBackend.refreshPrintStatus(true)" "$APP"
t_file_not_contains "a print reply never edits an open menu" \
  "root._patchPrintMenu()" "$WINDOW"
t_file_contains "only one print discovery request runs at a time" \
  "if (root.printStatusLoading || !root.acceptingRequests) return" "$BACKEND_QML"
t_file_contains "a refused print read releases its latch" \
  "if (id === 0) root.printStatusLoading = false" "$BACKEND_QML"
t_file_contains "the last print snapshot survives a window close" \
  "property var printStatus: null" "$BACKEND_QML"
t_file_contains "the session owns the in-flight print read" \
  "property bool printStatusLoading: false" "$BACKEND_QML"
t_file_contains "a window starts from the session print snapshot" \
  "property var _printStatus: FileManagerBackend.printStatus" "$WINDOW"
t_file_contains "a surface that fades content raises its loading chrome" \
  "if (root.fadeColdContent) root._showWhileLoading = true" "$APP_WINDOW"
t_file_contains "a warm presentation maps its loading surface first" \
  $'if (root.fadeColdContent && root.presented && root.contentView === null)\n      root._showWhileLoading = true' "$APP_WINDOW"
t_contains "the pages field documents its range syntax" \
  "Page numbers or ranges" "$PRINT_DIALOG"
t_contains "the pages help is a hover tooltip" \
  'helpObjectName: "fileManagerPrintPagesHelp"' "$PRINT_DIALOG"
t_file_contains "the footer buttons keep their leading icons" \
  'Icons.url("printer", "background_0")' "$FM/FileManagerPrintDialog.qml"
t_file_contains "Print as remembers its per-printer values" \
  'setPref("printOptions"' "$WINDOW"
t_contains "the preferences store the print configuration per printer" \
  'printOptions: ({})' "$(<"$APP")"
t_contains "the preferences remember the last Print as printer" \
  'printPrinter: ""' "$(<"$APP")"
PERSISTED_KEYS="$(sed -n '/function _persistedValues/,/return out/p' "$FM/FileManagerPrintDialog.qml")"
t_contains "the print configuration still persists per printer" '"collate", "media"' "$PERSISTED_KEYS"
t_not_contains "page ranges stay session-scoped" "pageRanges" "$PERSISTED_KEYS"
t_not_contains "the copy count stays session-scoped" '"copies"' "$PERSISTED_KEYS"
MENU_BUILD="$(sed -n '/function _printMenuEntries/,/^  }/p' "$FM/FileManagerWindow.qml")"
t_not_contains "building a menu never queries CUPS" "_request(" "$MENU_BUILD"
# The fallback half is not reachable from a normal build on a machine with
# CUPS headers, but it must still compile: that is what makes CUPS optional.
CUPS_FALLBACK_ERR="$(mktemp)"
if c++ -std=c++20 -fsyntax-only -I"$FM_BACKEND/src" \
    -I"$VIBRANIUM_DIR/src/lib/ipc/include" $(pkg-config --cflags Qt6Core) \
    "$FM_BACKEND/src/cupservice.cpp" 2>"$CUPS_FALLBACK_ERR"; then
  t_ok "the print service compiles without CUPS headers" "no errors"
else
  t_no "the print service compiles without CUPS headers" "$(<"$CUPS_FALLBACK_ERR")"
fi
rm -f "$CUPS_FALLBACK_ERR"
t_section "preferences and session persistence"
t_file_contains "split view persists its open state" 'setPref("splitOpen"' "$WINDOW"
t_file_contains "column order is persisted" 'setPref("columnOrder"' "$WINDOW"
t_file_contains "the preview width is persisted" 'setPref("previewWidth"' "$WINDOW"
t_contains "the split pane persists its view mode" 'splitView: "details"' "$(<"$APP")"
t_contains "the split pane persists its sort key" 'splitSortKey: "name"' "$(<"$APP")"
t_contains "grouping defaults to off" 'groupKey: "none"' "$(<"$APP")"
t_contains "the split pane persists its group key" 'splitGroupKey: "none"' "$(<"$APP")"
t_file_contains "group preferences validate against the shared key list" \
  'Grouping.KEYS.includes(String(value))' "$APP"
t_file_contains "grouping is projected in the display layer" 'Grouping.projectDisplay' "$WINDOW"
t_file_contains "the runtime group setter validates its key" \
  'const clean = Grouping.normalizeGroupKey(key)' "$WINDOW"
t_file_contains "empty menus offer a Sort by cascade" \
  '{ label: "Sort by", icon: "sort", cascade: root._sortCascadeEntries("main") }' "$WINDOW"
t_file_contains "empty menus offer a Group by cascade" \
  '{ label: "Group by", icon: "group", cascade: root._groupCascadeEntries("main") }' "$WINDOW"
t_file_contains "split empty menus scope grouping to the split pane" \
  '{ label: "Group by", icon: "group", cascade: root._groupCascadeEntries("split") }' "$WINDOW"
t_file_contains "group chrome is not an interactive row" \
  'if (row.groupHeader === true) return -2' "$WINDOW"
t_file_contains "details grouping uses native ListView sections" \
  'section.property: "section"' "$WINDOW"
t_file_contains "details sections project rows and labels" \
  'Grouping.projectSections' "$WINDOW"
t_file_not_contains "resizing never reprojects the grouped model" \
  '_scheduleGroupReproject' "$WINDOW"
t_file_not_contains "geometry-dependent filler cells are gone" \
  'FillerCell' "$WINDOW"
t_file_not_contains "group projection emits no filler entries" \
  'fillerEntry' "$FM/FileManagerGrouping.js"
t_file_contains "group headers toggle collapse from the shared hit test" \
  'function _toggleGroupCollapsed' "$WINDOW"
t_file_contains "group headers draw a chevron" \
  'name: "chevron-right"' "$WINDOW"
t_file_contains "collapsed groups keep a section placeholder" \
  'collapsedPlaceholder' "$FM/FileManagerGrouping.js"
t_file_contains "group entry transitions are animated" \
  'component GroupAddTransition: Transition {' "$WINDOW"
t_file_contains "grouped grid views project into chunks" \
  'Grouping.projectChunks' "$WINDOW"
t_file_contains "group header typography scales with the pane zoom" \
  'FileListLayout.groupHeaderFont' "$WINDOW"
t_file_contains "grouped grid resize never reprojects the model" \
  'function _scheduleGroupedRelayout' "$WINDOW"
t_file_contains "grouped views virtualize chunks in a dedicated flickable" \
  'component GroupedChunkView: Flickable {' "$WINDOW"
t_file_contains "group chunk metrics read the pane zoom explicitly" \
  'return groupView.splitPane ? root.splitCellWidth : root.cellWidth' "$WINDOW"
t_file_contains "group chunk delegates qualify their pane state" \
  'readonly property real cellW: chunkIcons.splitPane' "$WINDOW"
t_file_contains "group headers qualify their pane state" \
  'readonly property int headerHeightPx: headerBar.splitPane' "$WINDOW"
t_file_contains "the shared sorter recognizes Created and Git" \
  '["name", "size", "modified", "created", "type", "git"]' \
  "$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Io/FilePickerModel.js"
t_file_contains "group headers carry a first-group marker" \
  'first: first === true' "$FM/FileManagerGrouping.js"
t_file_not_contains "group headers draw no folder icons" 'folderGlyph' "$WINDOW"
t_file_not_contains "grouping uses bucket identity without hidden/folder decoration" \
  'hiddenClass' "$WINDOW"
t_contains "the split pane persists its hidden-file choice" "splitShowHidden: false" "$(<"$APP")"
t_contains "the split pane persists its zoom" "splitZoom: 0" "$(<"$APP")"
t_contains "the preview width persists" "previewWidth: 256" "$(<"$APP")"
t_contains "detail columns persist visibility" 'columnVisible: ({ size: true, type: true, path: true, modified: true' "$(<"$APP")"
t_contains "hidden device state persists" "hiddenDevices: []" "$(<"$APP")"
t_contains "device order persists" 'deviceOrder: []' "$(<"$APP")"
t_contains "startup mode defaults to the last folder" 'startupMode: "last"' "$(<"$APP")"
t_contains "the startup path is a stored preference" 'startupPath: ""' "$(<"$APP")"
t_contains "startup mode writes are validated" '["last", "home", "path"].includes(String(value))' "$(<"$APP")"
t_file_contains "startup paths expand the home shorthand" 'raw.startsWith("$HOME/")' "$WINDOW"
t_file_contains "startup resolution validates with a stat" 'replaceKey: "startup"' "$WINDOW"
t_file_contains "a bad startup folder falls back to Home" "function _startupFallback" "$WINDOW"
t_contains "last folder memory is session-only" 'property string lastDir: ""' "$(<"$APP")"
t_not_contains "the last folder is no longer persisted" 'lastDir: ""' "$(sed -n '/property var prefs:/,/^  })/p' "$APP")"

t_section "the mountinfo parser decodes kernel escapes"
MOUNTINFO_OUT="$(mktemp)"
MOUNTINFO_ERR="$(mktemp)"
MOUNTINFO_RUN="$(mktemp)"
if c++ -std=c++17 -O2 -I"$FM_BACKEND/src" $(pkg-config --cflags Qt6Core) \
    "$TESTS_SHELL_DIR/fixtures/static/fixtures/file-manager-mountinfo.cpp" \
    $(pkg-config --libs Qt6Core) -o "$MOUNTINFO_OUT" 2>"$MOUNTINFO_ERR"; then
  if "$MOUNTINFO_OUT" >"$MOUNTINFO_RUN"; then
    t_ok "escapes, spaces and optional fields decode" "$(tail -1 "$MOUNTINFO_RUN")"
  else
    t_no "escapes, spaces and optional fields decode" "exit $?"
  fi
else
  t_no "the mountinfo parser harness builds" "$(<"$MOUNTINFO_ERR")"
fi
rm -f "$MOUNTINFO_OUT" "$MOUNTINFO_ERR" "$MOUNTINFO_RUN"
t_contains "mount events are watched without polling" 'QSocketNotifier::Exception' "$DEVICE_SRC"

t_section "notification eligibility follows execution, not a size threshold"
POLICY_OUT="$(mktemp)"
POLICY_ERR="$(mktemp)"
POLICY_RUN="$(mktemp)"
if c++ -std=c++17 -O2 -I"$FM_BACKEND/src" $(pkg-config --cflags Qt6Core) \
    "$TESTS_SHELL_DIR/fixtures/static/fixtures/file-manager-policy.cpp" \
    $(pkg-config --libs Qt6Core) -o "$POLICY_OUT" 2>"$POLICY_ERR"; then
  if "$POLICY_OUT" >"$POLICY_RUN"; then
    t_ok "quiet starts, substantial work, preparation and latching" "$(tail -1 "$POLICY_RUN")"
  else
    t_no "quiet starts, substantial work, preparation and latching" "$(<"$POLICY_RUN")"
  fi
else
  t_no "the notification policy harness builds" "$(<"$POLICY_ERR")"
fi
rm -f "$POLICY_OUT" "$POLICY_ERR" "$POLICY_RUN"
t_contains "eligibility is a native policy" "class NotificationPolicy" "$(<"$FM_BACKEND/src/notificationpolicy.h")"
t_contains "silent progress is still streamed" '{QStringLiteral("notice"), eligible}' "$(<"$FM_BACKEND/src/operationprogress.h")"
t_file_contains "the window imports the reading-time policy" 'import "NotificationTimeout.js" as NotificationTimeout' "$WINDOW"
t_file_contains "settled cards use the content-aware dwell" 'entry.dwellMs = root._noticeDwellForTask(notice)' "$FM/FileManagerNoticePile.qml"
t_contains "the quiet windows are centralized" "RunningQuietMs = 450" "$(<"$FM_BACKEND/src/notificationpolicy.h")"

t_section "the native backend reports busy through AppControl1"
t_file_not_contains "the app has no CLI ping mode" "--ping" "$FM_BACKEND/app/main.cpp"
t_file_not_contains "the bridge hosts no control socket" "ControlServer" "$FM_BACKEND/app/filemanagerbackendbridge.cpp"
t_file_not_contains "the backend Makefile lists no control service" "controlservice" "$FM_BACKEND/Makefile"
t_file_contains "the shell uses the in-process bridge" 'vbFileManagerBackend' "$BACKEND_QML"
t_contains "the scheduler exposes active mutations" "activity()" "$DISPATCH_HDR"
t_contains "the bridge reports dispatcher busy detail" "busyDetail()" "$(<"$FM_BACKEND/app/filemanagerbackendbridge.cpp")"
t_contains "the status provider merges backend busy" "backendBridge.busyDetail()" "$(<"$FM_BACKEND/app/main.cpp")"
t_file_contains "the native helper refuses a busy backend" "vb::file_manager_busy" "$BUILD"
t_contains "the update helper refuses a busy backend" "vb::file_manager_busy" "$(<"$VIBRANIUM_DIR/src/commands/vb-update")"
t_contains "the busy helper queries AppControl1 Status" "org.vibranium.AppControl1 Status" "$(<"$VIBRANIUM_DIR/src/commands/vb-lib-core")"

t_section "drag routing is wired to a live instance"
t_file_contains "the content exposes the drag router" "property alias dragRouting: dragRouting" "$WINDOW"
t_file_contains "the drag router instance has an id" "id: dragRouting" "$WINDOW"
t_file_contains "the window owns external drag state" "property bool _externalDragActive: false" "$WINDOW"

t_summary
