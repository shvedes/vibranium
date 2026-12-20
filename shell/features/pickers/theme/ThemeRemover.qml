pragma Singleton
pragma ComponentBehavior: Bound

// qmllint disable signal-handler-parameters
import QtQml
import Quickshell
import Quickshell.Io
import Qt.labs.folderlistmodel
import qs.common
import qs.common as QSCommon
import qs.features.menu
import "../../../common/text/UnitIpc.js" as UnitIpc
import "../../../common/text/IpcCatalog.js" as Catalog
import "./ThemeScan.js" as ThemeScan
import Vibranium.Common.Core 1.0

// Theme remover service. Unlike the picker's overlay deck, this remains a
// Menu page whose rows carry a `palette` array (hex swatches) rendered as
// little filled dots under the label in Entry.qml. It lists only community
// themes (user dirs with no official counterpart, the set vb-theme-remove
// takes) and runs the removal backend per row.
//
// Discovery mirrors vb-theme-set but entirely in the shell: enumerates
// $VIBRANIUM/themes (exclusion names only) and $XDG_CONFIG_HOME/vibranium/
// themes, reads colors.list via FileView. No bash middleman: MenuLib does
// the bundle, Entry does the visuals, and the deletion is an argv
// invocation of vb-theme-remove <folder>.
//
// The folder is a directory name on the user's own disk, so it is data and
// nothing guarantees a tidy spelling. It is passed as one argv element
// (no quoting step can split or drop it) and PathPolicy holds it to a
// single segment below the user themes root, so it cannot name a path
// outside it; the check is lexical and reports containment as unverified.
// The staged confirmation runs through a Menu provider rather than a
// `confirm.command` template, because that field is bash source by
// definition and would put the folder back into source text.
//
// Performance: same shape as ThemePicker (async FolderListModels, sync
// FileView reads only for community themes, session cache). Both listings
// are armed at the first real need, so a session that never removes a
// theme scans no directory. Removal rows carry no active marker: they
// offer no state.
//
// Daemon client: the community
// set comes from `vibranium theme list` (user entries with no official
// counterpart); removal itself stays vb-theme-remove (which purges the
// wallpaper pointer through the daemon). There is no local
// FolderListModel scan path.
Singleton {
  id: root

  readonly property string tag: "themeRemover"
  readonly property string pageId: "themeRemove"

  property var _cached: null
  property bool _pendingShow: false

  // The daemon listing run, same shape as
  // ThemePicker's: asked of `vibranium theme list` on every scan. The
  // themes-roots listing pair (ThemeRoots below) still gates when a
  // scan may run, as an arming/settle edge; it supplies no rows.
  property bool _daemonListRunning: false
  property bool _daemonListQueued: false

  property int _daemonListGen: 0

  Process {
    id: daemonListProc
    property int listGen: 0
    stdout: StdioCollector { id: daemonListOut }
    stderr: StdioCollector {}
    onExited: (code, status) => {
      if (daemonListProc.listGen !== root._daemonListGen) return
      root._daemonListRunning = false
      daemonListWatch.stop()
      const queued = root._daemonListQueued
      root._daemonListQueued = false
      const show = root._pendingShow
      const landed = code === 0 ? root._applyDaemonList(daemonListOut.text) : false
      if (!landed) {
        // No local scan fallback: keep the previous cache, drop the
        // pending show (an empty answer here would wrongly raise the
        // "no community themes" notice in _show).
        root._pendingShow = false
        Log.warn("themeRemover: vibranium theme list failed (exit " + code + "); keeping previous rows")
      }
      else if (queued) root._doScan(show)
    }
  }

  // A daemon binary that cannot start never reports an exit, so the
  // watchdog retires the run (generation bump) and warns - the same
  // deadline shape as Settings.qml's transact. Previous rows stand.
  Timer {
    id: daemonListWatch
    interval: 5000
    repeat: false
    onTriggered: {
      if (!root._daemonListRunning) return
      root._daemonListGen++
      root._daemonListRunning = false
      root._daemonListQueued = false
      daemonListProc.running = false
      root._pendingShow = false
      Log.warn("themeRemover: vibranium theme list did not answer; keeping previous rows")
    }
  }

  // --- directory listings (pure QML, no bash) ---
  // FolderListModel auto-updates count when the directory changes - use
  // onCountChanged to invalidate cache live.
  //
  // The folder is left unset and assigned by _armFolders at the first real
  // need: a bound folder opens the directory at construction, so a boot that
  // never opens this picker would pay for two listings of the theme roots
  // and then read colors.list for every row in them.
  //
  // An unset folder is not an empty folder. FolderListModel resolves it to
  // the process working directory and reports status Ready with that
  // directory's subdirectories in count, so the model's own status cannot
  // tell "not listed yet" from "listed and empty". _listed is the
  // discriminator, and it matters more here than in the picker: a scan that
  // ran against an unarmed listing would build uninstall rows out of the
  // working directory, and an empty row set is what raises the "no
  // community themes" notice. No row can ever be built that way.
  // The two theme roots, armed at the first real need: the shared component
  // owns the listing pair, the watchers and the settle/re-arm policy.
  ThemeRoots {
    id: roots

    onReady: {
      if (root._pendingShow) {
        root._doScan(true)
        return
      }
      // Background refresh recomposes live when the remover is the top frame,
      // so a change that lands while it is open never leaves a stale page up.
      if (root._cached !== null) root._doScan(roots.isPageOpen(root.pageId))
    }
    onChanged: {
      root._cached = null
      if (roots.isPageOpen(root.pageId)) {
        if (roots.listed) root._doScan(true)
        else root._pendingShow = true
      } else if (roots.listed) {
        Qt.callLater(() => root._doScan(false))
      }
    }
  }

  Component.onCompleted: {
    IpcRouter.register("themeRemover", root, {
      "themeRemover.open": function () { return ipc.open() },
      "themeRemover.close": function () { return ipc.close() },
      "themeRemover.refresh": function () { return ipc.refresh() },
      "themeRemover.toggle": function () { return ipc.toggle() },
      "themeRemover.status": function () { return ipc.status() },
      "themeRemover.ping": function () { return ipc.ping() }
    })
    Registry.offer("themeRemover", {
      title: "Theme remover",
      description: "Uninstall community themes",
      verbNames: Catalog.topLevelVerbs("themeRemover")
    })
    // Registry.call routes the menu row's runCall spec ("themeRemover
    // summon %v") here; offer alone only feeds the IPC manifest.
    Registry.register("themeRemover", root)
  }

  Component.onDestruction: {
    IpcRouter.unregister("themeRemover", root)
    // Teardown releases the whole per-row provider set: the surfaces close
    // over this root, so a survivor would keep a dead confirm closure on a
    // row that can no longer be uninstalled.
    root._releaseProviders()
    Registry.unregister("themeRemover")
  }

  // --- helpers: keep them tiny and allocation-light ---
  FileView {
    id: reader
    printErrors: false
  }

  function _readFile(path) {
    reader.path = ""
    reader.path = path
    if (!reader.waitForJob()) return ""
    return reader.text()
  }

  // Scan entry: the community set is asked of `vibranium theme list`.
  // A scan asked while the listing runs queues behind it. A failed or
  // unrecognized reply keeps the previous cache (the caller in
  // daemonListProc logs it); there is no local scan fallback.
  function _doScan(show) {
    root._pendingShow = show
    if (!roots.listed) return
    if (root._daemonListRunning) {
      root._daemonListQueued = true
      return
    }
    root._daemonListRunning = true
    root._daemonListGen++
    daemonListProc.listGen = root._daemonListGen
    daemonListProc.command = ["vibranium", "--json", "theme", "list"]
    daemonListProc.running = true
    daemonListWatch.restart()
  }

  // One daemon listing answer: catalog entries {folder, source,
  // display?, isLight?, colors?}; user entries minus official
  // counterparts (the same exact-match rule the removal backend
  // applies). A colors map in the entry supplies the palette directly;
  // without one, colors.list is read for that folder only. Returns
  // false when the reply carries no catalog entries at all; the caller
  // then keeps the previous cache and logs the failure.
  function _applyDaemonList(text) {
    let reply = null
    try { reply = JSON.parse(String(text || "")) } catch (e) { return false }
    if (reply === null || typeof reply !== "object") return false
    const result = reply.result !== null && typeof reply.result === "object" ? reply.result : reply
    let entries = null
    if (Array.isArray(result)) entries = result
    else if (Array.isArray(result.themes)) entries = result.themes
    else if (Array.isArray(result.list)) entries = result.list
    if (entries === null || entries.length === 0) return false

    const official = {}
    for (let i = 0; i < entries.length; i++) {
      const e = entries[i]
      if (e === null || typeof e !== "object") continue
      if (e.source !== "user" && typeof e.folder === "string" && e.folder !== "") official[e.folder] = true
    }
    const userRoot = Paths.themesUserRoot
    const out = []
    for (let i = 0; i < entries.length; i++) {
      const e = entries[i]
      if (e === null || typeof e !== "object" || e.source !== "user") continue
      const folder = typeof e.folder === "string" ? e.folder : ""
      if (folder === "" || official[folder] === true) continue
      const label = typeof e.display === "string" && e.display !== "" ? e.display
        : (typeof e.label === "string" && e.label !== ""
          ? e.label : ThemeScan.displayName(folder))
      let palette = []
      if (e.colors !== null && typeof e.colors === "object") {
        const keys = ["red", "green", "blue", "yellow", "orange", "cyan", "purple"]
        for (let k = 0; k < keys.length; k++) {
          const v = e.colors[keys[k]]
          if (typeof v === "string" && v !== "") palette.push(v.toLowerCase())
        }
      } else {
        palette = ThemeScan.extractPalette(root._readFile(StringUtils.joinPath(userRoot, folder + "/colors.list")))
      }
      out.push({ folder: folder, label: label === "" ? folder : label, palette: palette })
    }
    root._finishScanRows(out)
    return true
  }

  function _finishScanRows(out) {
    out.sort((a, b) => a.label.localeCompare(b.label))
    root._cached = out
    if (root._pendingShow) {
      root._pendingShow = false
      root._show(out)
    }
  }

  function _buildItems(data) {
    const items = []
    const ids = []
    for (let i = 0; i < data.length; i++) {
      const e = data[i]
      items.push({
        type: "action",
        id: e.folder,
        label: e.label,
        sub: "",
        icon: "theme",
        palette: e.palette,
        // The folder is the row payload: hideValue keeps it out of the
        // readout, and the confirm stage reads it back from the row.
        value: e.folder,
        hideValue: true,
        // Staged uninstall confirmation, same three-way flow as the
        // launcher's app deletion and the clipboard's pinned removal:
        // hint -> armed -> confirm. The confirm stage reaches _remove
        // through the row's Menu provider (see _registerProviders) and
        // recomposes the list; the menu stays up.
        confirm: {
          stages: 2,
          hint: "Press <b>Enter</b> or <b>Delete</b> again to uninstall this theme",
          armed: "<b><u>Press again to confirm uninstall</u></b>",
          label: "Uninstall"
        }
      })
      ids.push(e.folder)
    }
    // Composing the page is the only moment the id set is exact, so this
    // is the sole registration trigger: every _show path runs
    // _buildItems, and each compose replaces the full set.
    root._registerProviders(ids)
    return items
  }

  // One confirm provider per listed row, keyed by the row id, so the
  // staged confirmation lands on the argv path instead of the bash
  // `confirm.command` template. Providers for rows the rescan dropped are
  // released here, so the menu's provider map tracks the page and nothing
  // else. ProviderHost holds the set under this unit as owner and replays
  // it when Menu registers as its host, so a row composed before the menu
  // singleton exists still reaches it.
  property var _providerIds: []

  function _releaseProviders() {
    // Snapshot first: the loop must not walk a collection it rewrites.
    const ids = root._providerIds
    root._providerIds = []
    for (let i = 0; i < ids.length; i++)
      ProviderHost.unregisterProvider(ids[i], root)
  }

  function _registerProviders(ids) {
    root._releaseProviders()
    const fresh = []
    for (let i = 0; i < ids.length; i++) {
      ProviderHost.claimProvider(ids[i], {
        runConfirm: (item, ctx) => {
          root._remove(item.value)
          return true
        }
      }, root)
      fresh.push(ids[i])
    }
    root._providerIds = fresh
  }

  // The theme name is accepted only as a single path segment below the
  // user themes root. leafRelative drops anything carrying a separator or
  // a `..`, so a row value can neither walk up nor name an absolute path.
  function _contained(folder) {
    return QSCommon.PathPolicy.check(Paths.themesUserRoot, folder, {
      operation: "theme_dir",
      mode: "write",
      leafRelative: true,
      relative: true
    }).ok === true
  }

  // One argv element, no shell: a folder name holding a space, an
  // apostrophe, a semicolon, a dollar or a backtick reaches
  // vb-theme-remove whole and unexpanded.
  function _remove(folder) {
    const name = String(folder ?? "")
    if (name === "" || !root._contained(name)) return
    Exec.run([Paths.vibraniumHome + "/bin/vb-theme-remove", name])
  }

  function _notifyEmpty() {
    Exec.notify("No community themes installed", null, { replaceId: 3, timeoutMs: 2000 })
    // Last row went away while the page was on top (confirm-stage
    // removal): pushed summon pops back to the chain below; a standalone
    // summon (single frame) closes outright, which is the `vb-shell menu
    // close` behavior. Guarded on the page being the current frame, so a
    // deferred scan landing under some other page never pops its frame.
    if (roots.isPageOpen(root.pageId)) {
      if (Menu.stack.length > 1) Menu.pop()
      else Menu.close()
    }
  }

  function _show(data) {
    if (!data || data.length === 0) {
      root._notifyEmpty()
      return
    }
    // No width: the card is as wide as the rows it shows (MenuPanel measures
    // them), and a declared width only holds a gutter open beside short rows.
    const page = {
      id: root.pageId,
      title: "Uninstall theme",
      items: root._buildItems(data)
    }
    const bundleText = JSON.stringify(page)
    try {
      // Both injects opt out of the global index: uninstall rows are meant
      // to be reachable from the menu's theme-removal entry, where the
      // scoped filter trims them, and not as answers to a search in every
      // other menu. The page still registers, so navigation and the push/peel
      // below are the same either way.
      if (roots.isPageOpen(root.pageId)) {
        // Live update the already-open picker: re-inject the page so the
        // rev/condRev bump re-renders its rows in place. loadText here
        // (a fresh single-frame stack) would drop the chain below and
        // reset the scroll. (The cache is already current - _doScan and
        // the open cache path both set it before calling _show.)
        // The trailing false is the search opt-out: a theme is reachable
        // from this picker and nowhere else, so its rows must not answer a
        // query typed in Settings or any other menu.
        Menu.injectPage(Menu.buildDynamicPage(root.pageId, page.title,
          page.width, page.items), null, false)
      } else if (Menu.open) {
        // Summoned from inside another menu (Remove -> Theme): seat the
        // page as a dynamic page and PUSH it onto the live stack, so the
        // chain below survives and Esc pops back to it. Same opt-out as
        // above.
        Menu.injectPage(Menu.buildDynamicPage(root.pageId, page.title,
          page.width, page.items), null, false)
        if (Menu.stack.some(f => f && f.id === root.pageId)) {
          // Already sitting somewhere on this stack (summon -> Esc ->
          // summon): peel back to the existing frame instead of stacking
          // a twin the user would have to Esc through twice.
          while (Menu.open && Menu.frame && Menu.frame.id !== root.pageId) Menu.pop()
        } else {
          Menu.push(root.pageId)
        }
      } else {
        Menu.openJson(bundleText)
      }
    } catch (e) {
    }
  }

  // --- public API ---

  function open() {
    if (roots.isPageOpen(root.pageId)) return "ok"
    // The user shelf is external state: a folder added/removed while the
    // remover was closed leaves any served cache stale. The community set
    // is small and the scan is synchronous, so every open re-arms (picks
    // up a root created since) and rescans instead of serving the cache.
    // Refresh explicitly via `refresh` after editing theme files in place.
    roots.arm()
    roots.rearmUnready()
    if (!roots.listed) {
      root._pendingShow = true
      return "ok"
    }
    root._doScan(true)
    return "ok"
  }

  // Manual rescan for in-place theme file edits (the dir watcher only
  // fires on added/removed themes). Recomposes live when open,
  // otherwise just refreshes the cache. A listing that was never armed
  // holds no rows to rescan and answers error, the same answer the
  // not-Ready gate gives while a scan is still in flight.
  function refresh() { return roots.refreshPage(root) }

  // Registry method behind the Remove -> Theme menu row (call spec
  // "themeRemover summon"): refresh the cache silently and open the
  // picker without touching the menu chain below - the push path in
  // _show lands the page on top of the stack so Esc walks back.
  function summon() {
    root._cached = null
    return root.open()
  }

  function close() { return roots.closePage(root) }
  function toggle() { return roots.togglePage(root, function() { return root.open() }) }

  function status() {
    return JSON.stringify({
      cached: root._cached ? root._cached.length : 0,
      pending: root._pendingShow,
      open: Menu.open && Menu.frame ? Menu.frame.id : ""
    })
  }

  IpcHandler {
    id: ipc
    target: "themeRemover"
    function help(command: string): string {
      return UnitIpc.help("themeRemover", "Theme remover", "Uninstall community themes", [
        { name: "close", help: "hide the remover" },
        { name: "open", help: "show the remover" },
        { name: "refresh", help: "rescan folders for new themes" },
        { name: "toggle", help: "toggle the remover panel" },
      ], command)
    }
    function ping(): string { return "pong" }
    function open(): string { return root.open() }
    function close(): string { return root.close() }
    function refresh(): string { return root.refresh() }
    function toggle(): string { return root.toggle() }
    function status(): string { return root.status() }
  }
}
