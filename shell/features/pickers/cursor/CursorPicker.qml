pragma Singleton
pragma ComponentBehavior: Bound

import QtQml
import Quickshell
import Quickshell.Io
import qs.common
import qs.features.menu

// Efficient cursor theme/size picker - daemon-backed.
//
// The adopted MiscSettings publication is the only writer of the
// visible theme/size: themes and sizes come from its cursor pairs,
// sets commit through MiscSettings.setOption (the daemon commits the
// pair, then MiscSettings applies it), and this picker only mirrors
// the published pair into its own current-theme/size state.
Singleton {
    id: root
    readonly property string tag: "cursorPicker"
    readonly property string pageId: "cursor-picker"

    // Cached theme list: [{folder, pretty}]
    property var _themes: null
    property var _sizeCache: ({})
    property string _currentTheme: "Adwaita"
    property int _currentSize: 24
    property bool _loading: false
    // Monotone size-scan generation: each _ensureSizes start claims a new
    // one, so an answer from a superseded run is retired even when the theme
    // name came back around (A -> B -> A).
    property int _scanGen: 0

    Component.onCompleted: {
        Registry.register("cursorPicker", root)
        root._adoptCurrent()
    }
    Component.onDestruction: Registry.unregister("cursorPicker")

    // The daemon pairs as this picker speaks them: {folder, pretty, sizes}.
    // Empty until the first publication adoption lands.
    function _daemonPairs() {
        return Array.isArray(MiscSettings.cursorPairs) ? MiscSettings.cursorPairs : []
    }

    function _adoptCurrent() {
        const theme = MiscSettings.value("misc.cursorTheme")
        const size = MiscSettings.value("misc.cursorSize")
        root._themes = root._daemonPairs()
        root.applyCurrent(typeof theme === "string" && theme !== "" ? theme : null,
                          typeof size === "number" ? size : null)
    }

    Connections {
        target: MiscSettings
        function onOptionChanged(key, value) {
            if (key === "misc.cursorTheme" || key === "misc.cursorSize")
                root._adoptCurrent()
        }
        function onRevChanged() { root._adoptCurrent() }
    }

    // One writer of the visible theme/size: the MiscSettings publication
    // values. Set verbs delegate to MiscSettings.setOption and wait for
    // this publish, so gesture, search and IPC take the same route. A new
    // theme needs its sizes published by the same adoption.
    function applyCurrent(theme, size) {
        const t = theme === null ? root._currentTheme : theme
        const s = size === null ? root._currentSize : size
        const themeChanged = t !== root._currentTheme
        if (themeChanged) root._currentTheme = t
        if (s !== root._currentSize) root._currentSize = s
        if (themeChanged) root._ensureSizes(root._currentTheme)
    }

    // --- daemon pairs: themes and sizes come from the publication ---

    function _ensureThemes(force) {
        void force
        root._themes = root._daemonPairs()
        if (root._themes.length > 0 && typeof MiscSettings !== "undefined" && MiscSettings.updateThemeOptions) {
            MiscSettings.updateThemeOptions(root._themes)
        }
    }

    function _ensureSizes(theme) {
        const scanTheme = String(theme)
        const pairs = root._daemonPairs()
        for (let i = 0; i < pairs.length; i++) {
            if (String(pairs[i].folder) === scanTheme) {
                const sizes = Array.isArray(pairs[i].sizes) && pairs[i].sizes.length > 0 ? pairs[i].sizes : [24]
                root._sizeCache[scanTheme] = sizes
                root._updateSizeOptions(scanTheme, sizes)
                return
            }
        }
        root._updateSizeOptions(scanTheme, [24])
    }

    function _updateSizeOptions(theme, sizes) {
        if (String(theme) !== String(root._currentTheme)) return
        if (typeof MiscSettings !== "undefined" && MiscSettings.updateSizeOptions) {
            MiscSettings.updateSizeOptions(sizes, theme)
        }
    }

    function _pushToMisc() {
        if (root._themes && typeof MiscSettings !== "undefined" && MiscSettings.updateThemeOptions) {
            MiscSettings.updateThemeOptions(root._themes)
        }
        const theme = root._currentTheme
        const curSizes = root._sizeCache[theme]
        if (curSizes && typeof MiscSettings !== "undefined" && MiscSettings.updateSizeOptions) {
            MiscSettings.updateSizeOptions(curSizes, theme)
        }
    }

    function open() {
        root._adoptCurrent()
        root._ensureThemes(true)
        root._ensureSizes(root._currentTheme)
        if (typeof MiscSettings !== "undefined") root._pushToMisc()
        if (Menu.open) {
            if (Menu.frame && Menu.frame.id === "general") return "ok"
            Menu.push("general")
        } else {
            Menu.openFile(Paths.settingsBundlePath)
            Qt.callLater(() => Menu.push("general"))
        }
        return "ok"
    }
    function close() { return "ok" }
    function toggle() { return root.open() }

    function setTheme(theme) {
        if (typeof MiscSettings !== "undefined" && MiscSettings.setOption) {
            return MiscSettings.setOption("misc.cursorTheme", theme) ? "ok" : "error"
        }
        return "error"
    }
    function setSize(size) {
        const n = parseInt(size, 10)
        if (isNaN(n)) return "error"
        if (typeof MiscSettings !== "undefined" && MiscSettings.setOption) {
            return MiscSettings.setOption("misc.cursorSize", n) ? "ok" : "error"
        }
        return "error"
    }

}
