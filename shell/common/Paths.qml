pragma Singleton
import QtCore
import QtQml
import Quickshell
import qs.common
import Vibranium.Common.Core 1.0

// Resolved XDG/Vibranium paths. Mirrors data/system/uwsm/env fallbacks so the
// shell works identically under uwsm and bare sessions. The env rules
// mirror the C++ resolver in src/lib/paths (vb::paths) exactly: values
// are trailing-slash trimmed, XDG_*_HOME and XDG_RUNTIME_DIR are accepted
// only when absolute, and an unset HOME falls back to the platform home
// instead of producing root-relative paths like "/.local/share".
Singleton {
  id: root

  // Quickshell.env() returns null for an unset variable (and null !== ""
  // is true), so every env read goes through here: unset reads as empty.
  function _env(name) {
    const value = Quickshell.env(name)
    return value === null || value === undefined ? "" : String(value)
  }

  function _trimSlashes(value) {
    let out = String(value ?? "")
    while (out.length > 1 && out.endsWith("/"))
      out = out.slice(0, -1)
    return out
  }

  function _absoluteEnv(value) {
    const trimmed = root._trimSlashes(value)
    return trimmed.startsWith("/") ? trimmed : ""
  }

  function _join(base, tail) {
    const trimmedBase = root._trimSlashes(base)
    let trimmedTail = String(tail)
    while (trimmedTail.startsWith("/"))
      trimmedTail = trimmedTail.slice(1)
    if (trimmedBase === "" || trimmedTail === "")
      return trimmedBase === "" ? trimmedTail : trimmedBase
    return trimmedBase === "/" ? "/" + trimmedTail : trimmedBase + "/" + trimmedTail
  }

  // writableLocation may return a file:// URL on some builds, so strip
  // the scheme (and trailing slashes) to keep a plain path.
  function _location(kind) {
    return root._trimSlashes(String(StandardPaths.writableLocation(kind)).replace(/^file:\/\//, ""))
  }

  readonly property string home: {
    const env = root._trimSlashes(root._env("HOME"))
    return env !== "" ? env : root._location(StandardPaths.HomeLocation)
  }
  readonly property string xdgConfigHome: root._env("XDG_CONFIG_HOME")
  readonly property string xdgCacheHome: root._env("XDG_CACHE_HOME")
  readonly property string xdgDataHome: root._env("XDG_DATA_HOME")
  readonly property string xdgStateHome: root._env("XDG_STATE_HOME")
  readonly property string xdgRuntimeDir: root._env("XDG_RUNTIME_DIR")
  readonly property string vibraniumHome: {
    const env = root._trimSlashes(root._env("VIBRANIUM"))
    return env !== "" ? env : root._join(root.dataHome, "vibranium")
  }
  readonly property string binRoot: {
    const env = root._trimSlashes(root._env("VIBRANIUM_PATH"))
    return env !== "" ? env : (root.vibraniumHome !== "" ? root._join(root.vibraniumHome, "bin") : "")
  }
  readonly property string vibraniumState: {
    const env = root._trimSlashes(root._env("VIBRANIUM_STATE"))
    return env !== "" ? env : root._join(root.stateHome, "vibranium")
  }
  readonly property string vibraniumCache: {
    const env = root._trimSlashes(root._env("VIBRANIUM_CACHE"))
    return env !== "" ? env : root._join(root.cacheHome, "vibranium")
  }
  readonly property string vibraniumRuntime: {
    const env = root._trimSlashes(root._env("VIBRANIUM_RUNTIME"))
    if (env !== "")
      return env
    const runtime = root._absoluteEnv(root.xdgRuntimeDir)
    return runtime !== "" ? root._join(runtime, "vibranium") : ""
  }

  // XDG home with native fallback: an absolute explicit value wins,
  // otherwise the platform default.
  readonly property string configHome: {
    const configured = root._absoluteEnv(root.xdgConfigHome)
    return configured !== "" ? configured : root._location(StandardPaths.ConfigLocation)
  }
  readonly property string cacheHome: {
    const configured = root._absoluteEnv(root.xdgCacheHome)
    return configured !== "" ? configured : root._location(StandardPaths.GenericCacheLocation)
  }
  readonly property string dataHome: {
    const configured = root._absoluteEnv(root.xdgDataHome)
    if (configured !== "")
      return configured
    return root.home.startsWith("/") ? root._join(root.home, ".local/share") : ""
  }
  readonly property string stateHome: {
    const configured = root._absoluteEnv(root.xdgStateHome)
    if (configured !== "")
      return configured
    return root.home.startsWith("/") ? root._join(root.home, ".local/state") : ""
  }
  readonly property string themesUserRoot: root.configHome + "/vibranium/themes"

  // Three-root runtime layout: a Quickshell process points QS_CONFIG_PATH at
  // <generation>/shell, so the generation and its share root are derivable
  // without VIBRANIUM. Only an absolute config path (trailing slashes
  // trimmed) counts; anything else leaves generationRoot empty and the
  // checkout resolution below applies.
  readonly property string generationRoot: {
    const cfg = root._trimSlashes(root._env("QS_CONFIG_PATH"))
    return cfg.startsWith("/") && cfg.endsWith("/shell") ? cfg.slice(0, -6) : ""
  }
  readonly property string shareRoot: {
    if (root.generationRoot === "")
      return ""
    // Package layout points QS_CONFIG_PATH at <share>/shell, so the
    // generation root and VIBRANIUM share root are the same directory.
    if (root.generationRoot === root.vibraniumHome)
      return root.vibraniumHome
    return root._join(root.generationRoot, "share/vibranium")
  }
  // Installed packages root the shell at /usr/share/vibranium/shell; checkout
  // generations and developer overlays always live under user paths.
  readonly property bool packageMode: root.generationRoot === "/usr/share/vibranium"

  // The share-root catalog is used only when it actually exists: a
  // development checkout also presents as <root>/shell, but has no
  // <root>/share/vibranium tree, and must keep resolving the in-tree
  // checkout catalog. FilePresence.track() takes its first verdict
  // synchronously, and this handle lives for the process lifetime
  // because the catalog location is settled at startup.
  readonly property string shareCatalogPath: root.shareRoot !== "" ? root.shareRoot + "/shell/common/settings/catalog.jsonc" : ""
  // Guarded: if the FilePresence type cannot be created in this context
  // (partial install without the staged Host plugin), presence reads as
  // absent and the checkout fallback below applies instead of failing
  // the whole Paths singleton.
  function _trackShareCatalog() {
    try {
      return FilePresence.track("Paths.shareCatalog", root.shareCatalogPath)
    } catch (ignored) {
      return null
    }
  }
  // Assigned once in onCompleted, never inside a binding: track() reads
  // then replaces FilePresence._entries, so evaluating it from a binding
  // would re-trigger itself on every other track/release and leak an
  // observer per evaluation. (ReadingMode.qml uses the same pattern.)
  property var _shareCatalogPresence: null
  Component.onCompleted: {
    if (root.shareCatalogPath !== "")
      root._shareCatalogPresence = root._trackShareCatalog()
  }
  readonly property bool _shareCatalogPresent: root._shareCatalogPresence !== null && root._shareCatalogPresence.present

  // Shell-managed settings, edited by components themselves.
  readonly property string settingsFile: root.configHome + "/vibranium/settings.json"
  // The mixer's equalizer presets, one curve per *.json file, plus the
  // session document beside them. The hidden state file carries the active
  // curve, selected preset, physical output and power state; the visible files
  // are the presets the user saves and loads.
  readonly property string equalizerDir: root.configHome + "/vibranium/equalizer"
  readonly property string equalizerStateFile: root.equalizerDir + "/.state.json"

  // Schema-driven settings catalog: single source of truth for every
  // managed option and its generated menu pages. One file next to the
  // shell that reads it: settings `pages` plus menu `menus`.
  readonly property string settingsSchemaDir: root._shareCatalogPresent ? root.shareRoot + "/shell/common/settings" : root.vibraniumHome + "/shell/common/settings"
  // The path that means "the settings bundle" to the menu. The menu renders
  // the live bundle the store builds, not this file's text, so the file is a
  // handle rather than a source: the pickers open it to route into the
  // settings pages, and the menu swaps in the pages Settings.menuPages
  // derives from it.
  // Doubles as the menu bundle file: MenuLib.parseBundle reads `menus`
  // from this same document, with an optional #page fragment selecting
  // the entry (main, utilities) instead of the settings index.
  readonly property string settingsCatalogPath: root.settingsSchemaDir + "/catalog.jsonc"
  readonly property string settingsBundlePath: root.settingsCatalogPath

  // Validated KEY=VAL projection - the single bash contract. Rendered by
  // the shell from schema + user settings on boot, atomic-swapped on each
  // change, and restored by a watcher if deleted or tampered with live.
  readonly property string runtimeEnvFile: root.vibraniumRuntime + "/settings.env"

  // Active theme name lives here, written by vb-theme-set.
  readonly property string themeNameFile: root.vibraniumState + "/theme.name"

  // Generated theme payload (colors.json, backgrounds/,...).
  readonly property string themeStateDir: root.vibraniumState + "/theme"
  // Screenshots output dir. Bash used ${XDG_PICTURES_DIR:-$HOME}/Screenshots;
  // Quickshell.env reads the same session env, null falls back to $HOME
  // so the resolved path always matches the bash tool's choice.
  readonly property string screenshotsDir: {
    const xdg = root._env("XDG_PICTURES_DIR")
    return (xdg !== null && xdg !== "" ? xdg : root.home) + "/Screenshots"
  }
  readonly property string themeBackgroundsDir: root.themeStateDir + "/backgrounds"
  readonly property string themeColorsFile: root.themeStateDir + "/qs.json"

  // Per-theme wallpaper pointer, owned by the shell's Wallpaper singleton.
  // wallpaper.json: { "<theme>": "<rel-path|abs-path>" }
  // A plain JSON document, with no symlink and no side file anywhere in
  // the theme payload. Watch-driven on disk; atomic-writes echo deduped.
  // Stored at $VIBRANIUM_STATE/wallpaper.json (outside theme payload so
  // an atomic theme swap does not wipe per-theme memory).
  readonly property string wallpaperStateJson: root.vibraniumState + "/wallpaper.json"

  // Builtin wallpapers the user disabled, as "<theme>/<basename>" keys.
  // Shipped images cannot be removed from the install tree, so removing one
  // is recorded here instead (see common/state/HiddenWallpapers.qml).
  readonly property string hiddenWallpapersJson: root.vibraniumState + "/hidden-wallpapers.json"

  function userThemesDir(theme) {
    return StringUtils.joinPath(root.themesUserRoot, theme)
  }

  // User-level AppLauncher plugins; scanned after the built-in root.
  readonly property string launcherUserPluginsDir: root.configHome + "/vibranium/shell/AppLauncher/plugins"

  // Drun cache - most-used sorting, cached across sessions. JSON at
  // $XDG_CACHE_HOME/vibranium/druncache.json.
  readonly property string drunCacheFile: root.cacheHome + "/vibranium/druncache.json"

  // Saved drawings retain references to these imported image assets.
  readonly property string canvasImagesDir: root.vibraniumState + "/canvas"

  // Hyprland native configs (managed by the daemon's hypr domain)
  readonly property string hyprInputFile: root.configHome + "/hypr/hyprland.conf.d/input.lua"
  readonly property string hyprAppearanceFile: root.configHome + "/hypr/hyprland.conf.d/look-and-feel.lua"
  readonly property string hyprAdvancedFile: root.configHome + "/hypr/hyprland.conf.d/advanced.lua"
  readonly property string hyprSmartGapsFile: root.configHome + "/hypr/hyprland.conf.d/smart-gaps.lua"
  readonly property string hyprAnimationsFile: root.configHome + "/hypr/hyprland.conf.d/animations.lua"

  function userBackgroundsDir(theme) {
    return root.userThemesDir(theme) + "/backgrounds"
  }

  // Absolute path to encoded file:// URL, one encodeURIComponent per
  // segment so spaces, "#" and unicode survive (encodeURI leaves those).
  // Shared by WallpaperView and LockscreenSurfaceView. The empty and root
  // paths stay the bare scheme, which is the form the directory fields
  // compare against.
  function toFileUrl(path) {
    return FileUri.toUri(path, { blankNull: true, bareRoot: true })
  }

  // A `file:` URL as the canonical encoded file:// URL the Image loader
  // accepts. The remainder is decoded to a path and re-encoded per segment,
  // so an already-encoded "%23" and a raw "#" both land on "%23" instead of
  // one double-encoding or the other truncating at the fragment delimiter.
  function normalizeFileUrl(url) {
    return root.toFileUrl(FileUri.fromUri(url))
  }
}
