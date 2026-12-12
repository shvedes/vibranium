pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import qs.common
import qs.features.bar.control

// Base for every bar module. Owns the pieces a module would otherwise hand-roll:
//
//  - the module contract: barScreen / barWindow (set by the slot wrapper
//    right after instantiation) and the implicit-size contract
//    (implicitHeight: bar.height, width follows implicitWidth);
//  - the settings-command click: clickSetting()/clickCommand() resolve
//    shell.statusbar.<moduleId><action> and run the command through Exec;
//  - the hover surface: a built-in fill MouseArea (pointing-hand cursor,
//    hoverEnabled) that reports `hovered` and forwards clicks to the
//    module's `onClicked`. The fill sits raised above module content (z=1)
//    so the click surface covers the whole module. Sibling MouseAreas do not
//    share hover (the top one exits the one below), so content with its own
//    hover areas must OR them in itself - the tray does (fill gaps + item
//    hovers, row above the fill). Modules whose content owns the whole
//    surface with its own MouseAreas (Volume's per-icon areas) set
//    builtinFill to false and keep theirs.
//
//  - the island declaration: a module that can open an island assigns its
//    content Component to `islandComponent`, and that single assignment is
//    what `hasIsland` reports.
//    It is declared rather than derived from a click handler because a
//    handler can call islandHost.toggle from a path that is not "this module
//    opens an island" (Volume's mic pill does not).
//
// The module id is assigned by the slot wrapper (Zone.onLoaded / the
// group's member wiring), never derived from filenames.
Item {
  id: root

  // Module contract: set by the slot wrapper right after instantiation.
  // barWindow is what islands/tooltips anchor to; barScreen identifies the
  // monitor this module renders on.
  property ShellScreen barScreen: null
  property var barWindow: null

  // Whether this module's island is the one the bar host has open. Read
  // through the module so every consumer asks the host the same question
  // rather than re-deriving it from an anchor check of its own.
  readonly property bool islandOpen: !!(root.barWindow && root.barWindow.islandHost && root.barWindow.islandHost.isOpenFor(root))

  // Whether a fullscreen window covers this module's screen, or any screen
  // while the slot wrapper has not named one yet. A bar announcement parks
  // while true so it cannot grow the bar over fullscreen content.
  readonly property bool fullscreenActive: root.barScreen ? FullscreenProbe.screenActive(root.barScreen.name) : FullscreenProbe.anyActive

  // The module's layout slot id. The settings-key namespace for this
  // module's click commands: shell.statusbar.<moduleId><action>.
  property string moduleId: ""

  // The island content this module opens, or null. Declared here so one
  // line in a module says "left-click opens this"; `openIsland()` is then
  // the single call every such click handler makes, so a handler cannot
  // drift from the declaration.
  property Component islandComponent: null
  readonly property bool hasIsland: root.islandComponent !== null

  // Open this module's island through the shared host. The one place a
  // module opens its own island, so every click handler agrees about what
  // "open" means (toggle vs show, and which anchor item).
  function openIsland() {
    if (!root.hasIsland || !root.barWindow) return false
    root.barWindow.islandHost.toggle(root, root.islandComponent)
    return true
  }

  // Close this module's island through the shared host. The mirror of
  // openIsland(), for a module action that takes the island's place: the
  // lyrics window is a toplevel, so leaving the card open under it would put
  // two surfaces on the same job.
  function closeIsland() {
    if (!root.barWindow || !root.barWindow.islandHost) return false
    root.barWindow.islandHost.close()
    return true
  }

  // Tooltip contract: a module declares what the bubble should say while
  // hovered, and this base owns the single ToolTipRequest that reports to the
  // shared host. Every module used to repeat the anchor/barWindow/host trio
  // and its own hover gate; the gate now defaults to `hovered && !islandOpen`
  // and a module only narrows it further when the bubble must also follow
  // its own state. The island suppression is the base's either way: the
  // request below also binds `suppressed: root.islandOpen`, so a module
  // whose narrower gate replaces the default is still suppressed while its
  // island is the open one.
  property string barTipText: ""
  property var barTipLines: []
  property bool barTipMarkup: false
  property int barTipMaxWidth: 260
  property bool barTipActive: root.hovered && !root.islandOpen

  ToolTipRequest {
    host: root.barWindow ? root.barWindow.toolTipHost : null
    anchor: root
    window: root.barWindow
    suppressed: root.islandOpen
    active: root.barTipActive
      && (root.barTipText !== "" || root.barTipLines.length > 0)
    text: root.barTipText
    lines: root.barTipLines
    markup: root.barTipMarkup
    maxWidth: root.barTipMaxWidth
  }

  // The built-in fill surface. Modules whose content already covers the
  // whole module with its own MouseAreas set this to false and keep theirs.
  property bool builtinFill: true
  // Which buttons the fill surface accepts; modules narrow this to their
  // click contract (e.g. a right-click-only module).
  property int fillButtons: Qt.LeftButton | Qt.RightButton

  // Scaled bar metrics (F4): every module boxes into these instead of raw
  // Ui constants, so bar height + icon preset rescale everything.
  readonly property int iconSlot: BarControl.iconSlot
  readonly property int iconCanvas: BarControl.iconCanvas
  readonly property real textScale: BarControl.textScale

  // Implicit-size contract: the bar row sizes modules by bar.height and
  // their own implicitWidth.
  implicitHeight: BarControl.height
  width: implicitWidth
  height: implicitHeight

  // The module's click surface, overridable per module.
  signal clicked(mouse: var)

  // True while the cursor sits on the fill itself. Sibling content with
  // its own MouseAreas above the fill exits this (see the hover-surface
  // note) - such modules OR this with their own hovers (the tray does).
  readonly property bool hovered: fillArea.containsMouse

  // Resolve one click-command setting (shell.statusbar.<moduleId><action>,
  // e.g. "rightClick") as a trimmed string; "" when unset.
  function clickSetting(action): string {
    // Callers pass camelCase verb stems ("rightClick"); the catalog names the
    // key with a capitalised suffix (shell.statusbar.volumeRightClick). Joining
    // verbatim built "volumerightClick", which matched no option, so every
    // click override read "" and silently fell back to the builtin action.
    const suffix = action.charAt(0).toUpperCase() + action.slice(1)
    const raw = Settings.value("shell.statusbar." + root.moduleId + suffix)
    return String(raw !== undefined ? raw : "").trim()
  }

  // Run a module click command: resolve the <action> setting and Exec.shell
  // it when non-empty, else run `fallback` (the module's default command).
  // Returns true when a command ran, false when neither path is available -
  // callers use the return to fall back to their own non-command behavior.
  function clickCommand(action, fallback): bool {
    const cmd = root.clickSetting(action)
    if (cmd !== "") {
      Exec.shell(cmd)
      return true
    }
    if (fallback !== undefined && fallback !== null && String(fallback).trim() !== "") {
      Exec.shell(fallback)
      return true
    }
    return false
  }

  MouseArea {
    id: fillArea

    visible: root.builtinFill
    anchors.fill: parent
    // Raised above default module content (which never raises above z 1),
    // so the click surface covers the whole module. Hover does not follow:
    // a sibling MouseArea above this exits it - content with its own hover
    // must sit above (the tray row is z=2) and OR its hover in.
    z: 1
    hoverEnabled: true
    cursorShape: Qt.PointingHandCursor
    acceptedButtons: root.fillButtons
    onClicked: mouse => root.clicked(mouse)
  }

}
