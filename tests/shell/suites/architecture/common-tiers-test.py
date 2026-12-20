#!/usr/bin/env python3
"""Suite: common-tiers - each Vibranium.Common module compiles alone.

The shared modules under qml/Vibranium/Common must load in a plain Qt
host with no Quickshell and no shell tree behind them:
Core is pure JS plus three leaf QML types, Menu is pure JS, Context is
interface singletons with no-op defaults, Ui is the QtQuick component
set over Core and Context, Music and Graph are the heavy Ui-facing
sets, and Io is the process/portal tier over Vibranium.Host. This
suite proves that per module: a static tier scan (no Quickshell, no
qs.*, no import escaping the Common tree, Core reaching nothing,
Ui/Music/Graph never reaching Host or Io, Io the only Host importer),
a qmllint pass over a generated probe, and a qmltestrunner engine run
that instantiates representative QML types and touches every JS
namespace.

It also pins the final shape: the symlink forwarders at the
old shell paths are gone, the moved files live only under
qml/Vibranium/Common, and shell imports name the Vibranium modules.
"""
from __future__ import annotations

import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "lib"))
from harness_py import Harness  # noqa: E402

REPO = Path(__file__).resolve().parents[4]
COMMON = REPO / "qml" / "Vibranium" / "Common"
MODULES = ("Core", "Menu", "Context", "Ui", "Music", "Graph", "Io")

# The module imports each tier may name. A prefix entry allows the
# module itself and its submodules (QtQuick.Controls under QtQuick).
TIER_MODULE_IMPORTS = {
    "Core": ("QtQml",),
    "Context": ("QtQml",),
    "Menu": ("QtQml", "Vibranium.Common.Core", "Vibranium.Common.Menu"),
    "Ui": ("QtQml", "QtQuick", "QtMultimedia",
           "Vibranium.Common.Core", "Vibranium.Common.Context",
           "Vibranium.Common.Ui"),
    "Music": ("QtQml", "QtQuick",
              "Vibranium.Common.Core", "Vibranium.Common.Context",
              "Vibranium.Common.Ui", "Vibranium.Common.Music"),
    "Graph": ("QtQml", "QtQuick",
              "Vibranium.Common.Core", "Vibranium.Common.Context",
              "Vibranium.Common.Ui", "Vibranium.Common.Graph"),
    "Io": ("QtQml", "QtQuick", "Vibranium.Host",
           "Vibranium.Common.Core", "Vibranium.Common.Context",
           "Vibranium.Common.Io"),
}

# The Common-relative import targets each tier may reach by relative
# path: its own directory, plus Core for the shared JS libraries.
TIER_RELATIVE_ROOTS = {
    "Core": ("Core",),
    "Context": ("Context",),
    "Menu": ("Menu", "Core"),
    "Ui": ("Ui", "Core"),
    "Music": ("Music", "Core"),
    "Graph": ("Graph", "Core"),
    "Io": ("Io", "Core"),
}

# move inventory: old shell path -> new Common path (module-relative).
FORWARDERS = {
    "shell/common/text/StringUtils.js": "Core/text/StringUtils.js",
    "shell/common/text/Format.js": "Core/text/Format.js",
    "shell/common/text/Duration.js": "Core/text/Duration.js",
    "shell/common/text/FileUri.js": "Core/text/FileUri.js",
    "shell/common/text/DropPayload.js": "Core/text/DropPayload.js",
    "shell/common/text/SearchLib.js": "Core/text/SearchLib.js",
    "shell/common/text/Clock.js": "Core/text/Clock.js",
    "shell/common/text/ImageExts.js": "Core/text/ImageExts.js",
    "shell/common/math/Color.js": "Core/math/Color.js",
    "shell/common/math/FuncLib.js": "Core/math/FuncLib.js",
    "shell/common/math/Range.js": "Core/math/Range.js",
    "shell/common/collections/BoundedCache.js": "Core/collections/BoundedCache.js",
    "shell/common/collections/DeviceList.js": "Core/collections/DeviceList.js",
    "shell/common/collections/EntryMap.js": "Core/collections/EntryMap.js",
    "shell/common/collections/FrozenFootprint.js": "Core/collections/FrozenFootprint.js",
    "shell/common/collections/Recency.js": "Core/collections/Recency.js",
    "shell/common/collections/StoreGuards.js": "Core/collections/StoreGuards.js",
    "shell/common/collections/TableSort.js": "Core/collections/TableSort.js",
    "shell/common/collections/ZoneGeometry.js": "Core/collections/ZoneGeometry.js",
    "shell/common/collections/ListFrameState.qml": "Core/collections/ListFrameState.qml",
    "shell/common/collections/OptimisticSet.qml": "Core/collections/OptimisticSet.qml",
    "shell/common/path/PathPolicy.js": "Core/path/PathPolicy.js",
    "shell/common/process/CommandSpec.js": "Core/process/CommandSpec.js",
    "shell/common/process/JobResult.js": "Core/process/JobResult.js",
    "shell/common/log/LogCore.js": "Core/log/LogCore.js",
    "shell/common/log/LogSpec.js": "Core/log/LogSpec.js",
    "shell/common/log/LogScope.js": "Core/log/LogScope.js",
    "shell/common/window/WindowMatch.js": "Core/window/WindowMatch.js",
    "shell/common/theme/Appearance.js": "Core/theme/Appearance.js",
    "shell/common/theme/FileIcons.js": "Core/theme/FileIcons.js",
    "shell/common/theme/DeviceIcons.js": "Core/theme/DeviceIcons.js",
    "shell/common/request/RequestGate.qml": "Core/request/RequestGate.qml",
    "shell/features/menu/MenuGuard.js": "Menu/MenuGuard.js",
    "shell/features/menu/MenuIndex.js": "Menu/MenuIndex.js",
    "shell/features/menu/MenuIpc.js": "Menu/MenuIpc.js",
    "shell/features/menu/MenuLayout.js": "Menu/MenuLayout.js",
    "shell/features/menu/MenuLib.js": "Menu/MenuLib.js",
    "shell/features/menu/MenuPage.js": "Menu/MenuPage.js",
    "shell/features/menu/MenuQuiesce.js": "Menu/MenuQuiesce.js",
    "shell/features/menu/MenuRow.js": "Menu/MenuRow.js",
    "shell/features/menu/MenuRows.js": "Menu/MenuRows.js",
    "shell/features/menu/MenuSpawnProbe.js": "Menu/MenuSpawnProbe.js",
    "shell/features/menu/MenuState.js": "Menu/MenuState.js",
    "shell/features/menu/RowRule.js": "Menu/RowRule.js",
}


# move inventory: Ui (incl. motion and file presentation), Music,
# Graph and Io. Generated from the symlink inventory at the time of
# the move; the assertion below keeps it honest against the tree.
FORWARDERS.update({
    "shell/common/LyricsEdgeEffect.qml": "Ui/LyricsEdgeEffect.qml",
    "shell/common/LyricsPane.qml": "Ui/LyricsPane.qml",
    "shell/common/NowPlaying.js": "Ui/NowPlaying.js",
    "shell/common/ui/FileArtTile.qml": "Ui/FileArtTile.qml",
    "shell/common/ui/FileBookmarkColumn.qml": "Ui/FileBookmarkColumn.qml",
    "shell/common/ui/FileDragPreview.qml": "Ui/FileDragPreview.qml",
    "shell/common/ui/FileListLayout.js": "Ui/FileListLayout.js",
    "shell/common/ui/FileListRow.qml": "Ui/FileListRow.qml",
    "shell/common/ui/FilePreviewVideo.qml": "Ui/FilePreviewVideo.qml",
    "shell/common/ui/FileRowArtwork.qml": "Ui/FileRowArtwork.qml",
    "shell/common/ui/FileSelectionOutline.qml": "Ui/FileSelectionOutline.qml",
    "shell/common/ui/FileSidebarHeader.qml": "Ui/FileSidebarHeader.qml",
    "shell/common/ui/FileSidebarReorderColumn.qml": "Ui/FileSidebarReorderColumn.qml",
    "shell/common/ui/FileSidebarRow.qml": "Ui/FileSidebarRow.qml",
    "shell/common/ui/FileThumbnail.qml": "Ui/FileThumbnail.qml",
    "shell/common/ui/NetworkDrives.js": "Ui/NetworkDrives.js",
    "shell/common/ui/CapsJitter.js": "Ui/CapsJitter.js",
    "shell/common/ui/Marquee.js": "Ui/Marquee.js",
    "shell/common/ui/MotionPolicy.qml": "Ui/MotionPolicy.qml",
    "shell/common/ui/RoundingPolicy.qml": "Ui/RoundingPolicy.qml",
    "shell/common/ui/SkeletonWave.qml": "Ui/SkeletonWave.qml",
    "shell/common/music/ArtImage.qml": "Music/ArtImage.qml",
    "shell/common/music/ArtistLine.qml": "Music/ArtistLine.qml",
    "shell/common/music/DetailsHeader.qml": "Music/DetailsHeader.qml",
    "shell/common/music/LoadMoreCard.qml": "Music/LoadMoreCard.qml",
    "shell/common/music/LyricsPanel.qml": "Music/LyricsPanel.qml",
    "shell/common/music/MediaCard.qml": "Music/MediaCard.qml",
    "shell/common/music/MusicAdapter.qml": "Music/MusicAdapter.qml",
    "shell/common/music/PlaybackBar.qml": "Music/PlaybackBar.qml",
    "shell/common/music/QueuePanel.qml": "Music/QueuePanel.qml",
    "shell/common/music/SectionHeading.qml": "Music/SectionHeading.qml",
    "shell/common/music/StickyPageTitle.qml": "Music/StickyPageTitle.qml",
    "shell/common/music/TrackRow.qml": "Music/TrackRow.qml",
    "shell/common/process/NativeBackend.qml": "Io/NativeBackend.qml",
    "shell/common/ui/BodyText.qml": "Ui/BodyText.qml",
    "shell/common/ui/BusySpinner.qml": "Ui/BusySpinner.qml",
    "shell/common/ui/Button.qml": "Ui/Button.qml",
    "shell/common/ui/Calendar.qml": "Graph/Calendar.qml",
    "shell/common/ui/CalendarLib.js": "Graph/CalendarLib.js",
    "shell/common/ui/CapsEcho.qml": "Ui/CapsEcho.qml",
    "shell/common/ui/Card.qml": "Ui/Card.qml",
    "shell/common/ui/CheckBox.qml": "Ui/CheckBox.qml",
    "shell/common/ui/Chevron.qml": "Ui/Chevron.qml",
    "shell/common/ui/Chip.qml": "Ui/Chip.qml",
    "shell/common/ui/ColorAnim.qml": "Ui/ColorAnim.qml",
    "shell/common/ui/ColorPicker.qml": "Ui/ColorPicker.qml",
    "shell/common/ui/ConfirmSlot.qml": "Ui/ConfirmSlot.qml",
    "shell/common/ui/ConfirmStage.qml": "Ui/ConfirmStage.qml",
    "shell/common/ui/ContextMenu.qml": "Ui/ContextMenu.qml",
    "shell/common/ui/ContextMenuPlace.js": "Ui/ContextMenuPlace.js",
    "shell/common/ui/CrossfadeIcon.qml": "Ui/CrossfadeIcon.qml",
    "shell/common/ui/DismissNet.qml": "Ui/DismissNet.qml",
    "shell/common/ui/Divider.qml": "Ui/Divider.qml",
    "shell/common/ui/Dot.qml": "Ui/Dot.qml",
    "shell/common/ui/Dropdown.qml": "Ui/Dropdown.qml",
    "shell/common/ui/DropdownButton.qml": "Ui/DropdownButton.qml",
    "shell/common/ui/DropdownField.qml": "Ui/DropdownField.qml",
    "shell/common/ui/DropdownPlace.js": "Ui/DropdownPlace.js",
    "shell/common/ui/DropdownSlot.qml": "Ui/DropdownSlot.qml",
    "shell/common/ui/EmptyState.qml": "Ui/EmptyState.qml",
    "shell/common/ui/FieldLabel.qml": "Ui/FieldLabel.qml",
    "shell/common/ui/FlashReveal.qml": "Ui/FlashReveal.qml",
    "shell/common/ui/FunctionGraph.qml": "Graph/FunctionGraph.qml",
    "shell/common/ui/GlassPill.qml": "Ui/GlassPill.qml",
    "shell/common/ui/Glide.qml": "Ui/Glide.qml",
    "shell/common/ui/GridList.qml": "Ui/GridList.qml",
    "shell/common/ui/Icon.qml": "Ui/Icon.qml",
    "shell/common/ui/IconButton.qml": "Ui/IconButton.qml",
    "shell/common/ui/IconDebugBounds.qml": "Ui/IconDebugBounds.qml",
    "shell/common/ui/IconIndicatorLayer.qml": "Ui/IconIndicatorLayer.qml",
    "shell/common/ui/IconSweep.qml": "Ui/IconSweep.qml",
    "shell/common/ui/IconWarmer.qml": "Ui/IconWarmer.qml",
    "shell/common/ui/InputField.qml": "Ui/InputField.qml",
    "shell/common/ui/IslandNav.qml": "Ui/IslandNav.qml",
    "shell/common/ui/KeyHint.js": "Ui/KeyHint.js",
    "shell/common/ui/List.qml": "Ui/List.qml",
    "shell/common/ui/LiveMeter.qml": "Ui/LiveMeter.qml",
    "shell/common/ui/MenuOverlayShadow.qml": "Ui/MenuOverlayShadow.qml",
    "shell/common/ui/MoonPhaseLib.js": "Graph/MoonPhaseLib.js",
    "shell/common/ui/NavKeys.js": "Ui/NavKeys.js",
    "shell/common/ui/Notice.qml": "Ui/Notice.qml",
    "shell/common/ui/PanelCard.qml": "Ui/PanelCard.qml",
    "shell/common/ui/PanelFocus.qml": "Ui/PanelFocus.qml",
    "shell/common/ui/PanelKeys.js": "Ui/PanelKeys.js",
    "shell/common/ui/PasswordBox.qml": "Ui/PasswordBox.qml",
    "shell/common/ui/PickerChipKeys.js": "Ui/PickerChipKeys.js",
    "shell/common/ui/PointerGuard.qml": "Ui/PointerGuard.qml",
    "shell/common/ui/ProgressBar.qml": "Ui/ProgressBar.qml",
    "shell/common/ui/ReorderHandle.qml": "Ui/ReorderHandle.qml",
    "shell/common/ui/ReorderableColumn.qml": "Ui/ReorderableColumn.qml",
    "shell/common/ui/RowHeightProbe.qml": "Ui/RowHeightProbe.qml",
    "shell/common/ui/RowMetrics.js": "Ui/RowMetrics.js",
    "shell/common/ui/ScreenCeiling.qml": "Ui/ScreenCeiling.qml",
    "shell/common/ui/ScrollBar.qml": "Ui/ScrollBar.qml",
    "shell/common/ui/ScrollLabel.qml": "Ui/ScrollLabel.qml",
    "shell/common/ui/ScrollMath.js": "Ui/ScrollMath.js",
    "shell/common/ui/SectionLabel.qml": "Ui/SectionLabel.qml",
    "shell/common/ui/SettingsActionRow.qml": "Ui/SettingsActionRow.qml",
    "shell/common/ui/SettingsCard.qml": "Ui/SettingsCard.qml",
    "shell/common/ui/SettingsChoiceRow.qml": "Ui/SettingsChoiceRow.qml",
    "shell/common/ui/SettingsFieldRow.qml": "Ui/SettingsFieldRow.qml",
    "shell/common/ui/SettingsNavRow.qml": "Ui/SettingsNavRow.qml",
    "shell/common/ui/SettingsSection.qml": "Ui/SettingsSection.qml",
    "shell/common/ui/SettingsToggleRow.qml": "Ui/SettingsToggleRow.qml",
    "shell/common/ui/SkeletonBar.qml": "Ui/SkeletonBar.qml",
    "shell/common/ui/SkeletonPulse.qml": "Ui/SkeletonPulse.qml",
    "shell/common/ui/SlideSwap.qml": "Ui/SlideSwap.qml",
    "shell/common/ui/Slider.qml": "Ui/Slider.qml",
    "shell/common/ui/SliderRow.qml": "Ui/SliderRow.qml",
    "shell/common/ui/SlotGrowth.js": "Ui/SlotGrowth.js",
    "shell/common/ui/SoftShadow.qml": "Ui/SoftShadow.qml",
    "shell/common/ui/SortHeader.qml": "Ui/SortHeader.qml",
    "shell/common/ui/SunLib.js": "Graph/SunLib.js",
    "shell/common/ui/Title.qml": "Ui/Title.qml",
    "shell/common/ui/Toggle.qml": "Ui/Toggle.qml",
    "shell/common/ui/ToolTip.js": "Ui/ToolTip.js",
    "shell/common/ui/ToolTip.qml": "Ui/ToolTip.qml",
    "shell/common/ui/ToolTipRequest.qml": "Ui/ToolTipRequest.qml",
    "shell/common/ui/TwoPaneMetrics.qml": "Ui/TwoPaneMetrics.qml",
    "shell/common/ui/Ui.qml": "Ui/Ui.qml",
    "shell/common/ui/Vignette.qml": "Ui/Vignette.qml",
    "shell/common/ui/WheelBoost.qml": "Ui/WheelBoost.qml",
    "shell/common/ui/ZebraRow.qml": "Ui/ZebraRow.qml",
    "shell/features/pickers/filePicker/FilePickerBackend.qml": "Io/FilePickerBackend.qml",
})

MOD_RE = re.compile(r'^[ \t]*import[ \t]+([A-Za-z_][A-Za-z0-9_.]*)', re.M)
REL_RE = re.compile(r'^[ \t]*\.?import[ \t]+"([^"]+)"', re.M)


def parse_qmldir(module):
    """Entries of one module qmldir: (kind, name, version, file)."""
    text = (COMMON / module / "qmldir").read_text(encoding="utf-8")
    entries = []
    module_line = ""
    vb_version = ""
    for raw in text.splitlines():
        line = raw.strip()
        if line.startswith("# vb-version"):
            vb_version = line.split()[-1]
            continue
        if not line or line.startswith("#"):
            continue
        fields = line.split()
        if fields[0] == "module":
            module_line = fields[1]
            continue
        if fields[0] == "singleton":
            entries.append(("singleton", fields[1], fields[2], fields[3]))
        elif fields[0] == "internal":
            entries.append(("internal", fields[1], "-", fields[2]))
        else:
            entries.append(("type", fields[0], fields[1], fields[2]))
    return module_line, vb_version, entries


def resolve(base_dir, spec):
    parts = []
    for part in (Path(base_dir) / spec).parts:
        if part == "..":
            if parts:
                parts.pop()
        elif part not in (".", ""):
            parts.append(part)
    return Path(*parts) if parts else Path(".")


def module_files(module):
    out = []
    for root, _dirs, names in os.walk(COMMON / module):
        for name in sorted(names):
            if name.endswith((".qml", ".js")):
                out.append(Path(root) / name)
    return sorted(out)


def main():
    t = Harness("common-tiers", "each Vibranium.Common module compiles alone in a plain Qt host")

    parsed = {}
    for module in MODULES:
        t.true(f"{module}/qmldir exists", (COMMON / module / "qmldir").is_file())
        if not (COMMON / module / "qmldir").is_file():
            continue
        mod_line, vb_version, entries = parse_qmldir(module)
        parsed[module] = entries
        t.eq(f"{module} declares its module uri", f"Vibranium.Common.{module}", mod_line)
        t.eq(f"{module} carries a vb-version line", "1.0", vb_version)
        compat = (COMMON / module / "Compat.qml").read_text(encoding="utf-8")
        t.true(f"{module} Compat is 1.0",
               "property int major: 1" in compat and "property int minor: 0" in compat)
        missing = [f"{name} -> {rel}" for _k, name, _v, rel in entries
                   if not (COMMON / module / rel).is_file()]
        t.eq(f"{module}: every qmldir entry names a real file", "", "\n".join(missing))

    t.section("tier rules: no Quickshell, no qs.*, nothing leaves the Common tree")
    for module in MODULES:
        bad = []
        for path in module_files(module):
            text = path.read_text(encoding="utf-8", errors="replace")
            rel = path.relative_to(COMMON)
            for spec in MOD_RE.findall(text):
                if spec.startswith("Quickshell") or spec.startswith("qs."):
                    bad.append(f"{rel}: import {spec}")
                elif not any(spec == prefix or spec.startswith(prefix + ".")
                             for prefix in TIER_MODULE_IMPORTS[module]):
                    bad.append(f"{rel}: import {spec} is outside the {module} tier")
            for spec in REL_RE.findall(text):
                target = resolve(rel.parent, spec)
                if str(target).startswith("..") or "shell" in target.parts:
                    bad.append(f"{rel}: relative import escapes Common: {spec}")
                elif target.parts[:1] not in [(root,) for root in TIER_RELATIVE_ROOTS[module]]:
                    bad.append(f"{rel}: {module} reaches outside "
                               f"{TIER_RELATIVE_ROOTS[module]}: {spec}")
            if path.suffix == ".js" and ".pragma library" not in text:
                bad.append(f"{rel}: JS entry has no .pragma library")
        t.eq(f"{module}: no tier violation", "", "\n".join(bad))

    t.section("old shell paths are gone; moved files live only in Common")
    bad_links = []
    for old, new in sorted(FORWARDERS.items()):
        old_path = REPO / old
        if old_path.exists() or old_path.is_symlink():
            bad_links.append(f"{old}: still present at the old shell path")
        if not (COMMON / new).is_file():
            bad_links.append(f"{old}: moved file missing at {new}")
    t.eq("every moved file lives only at its Common path", "", "\n".join(bad_links))
    for bridge in ("shell/features/Core", "shell/boot/VibraniumContext",
                   "shell/common/Core", "shell/Core"):
        t.true(f"{bridge} symlink bridge is gone",
               not (REPO / bridge).exists() and not (REPO / bridge).is_symlink())
    t.eq("the settings tree reads LogSpec through the Core module",
         "import Vibranium.Common.Core 1.0",
         [ln.strip() for ln in (REPO / "shell/common/settings/Settings.qml")
          .read_text(encoding="utf-8").splitlines()
          if "import Vibranium.Common.Core" in ln][0])

    t.section("plain Qt host: qmltestrunner loads each module alone")
    runner = (os.environ.get("QMLTESTRUNNER_BIN")
              or shutil.which("qmltestrunner")
              or "/usr/lib/qt6/bin/qmltestrunner")
    lint = os.environ.get("QMLLINT_BIN") or "/usr/lib/qt6/bin/qmllint"
    if not os.path.isfile(runner) or not os.access(runner, os.X_OK):
        t.block(f"qmltestrunner not at {runner}")
    if not os.path.isfile(lint):
        t.block(f"qmllint not at {lint}")

    work = Path(tempfile.mkdtemp(prefix="vb-common-tiers.", dir=os.environ.get("TMPDIR", "/tmp")))
    try:
        for module in MODULES:
            entries = parsed[module]
            js_names = sorted(name for kind, name, _v, rel in entries
                              if rel.endswith(".js") and kind == "type")
            if module == "Core":
                extra = (
                    '    compare(Core.Range.clamp(5, 0, 3), 3)\n'
                    '    verify(typeof Core.StringUtils.shellQuote === "function")\n'
                    '    var gate = Core.RequestGate.begin("core-tiers", "probe")\n'
                    '    verify(gate > 0)\n'
                    '    verify(Core.RequestGate.current({scope: "core-tiers", key: "probe", id: gate}))\n'
                    '    compare(Core.Compat.major, 1)\n'
                    '    compare(Core.Compat.minor, 0)\n'
                    '    verify(Core.VbCompat.require("Vibranium.Common.Core", 1, 0) === true)\n'
                    '    var threw = false\n'
                    '    try { Core.VbCompat.require("Vibranium.Common.Core", 2, 0) } catch (e) { threw = true }\n'
                    '    verify(threw)\n')
                head = ('  property var lfs: Core.ListFrameState {}\n'
                        '  property var os: Core.OptimisticSet {}\n')
            elif module == "Menu":
                extra = (
                    '    verify(typeof Core.MenuLib.substitute === "function")\n'
                    '    verify(Core.MenuIpc.ok({}).ok === true)\n'
                    '    compare(Core.Compat.major, 1)\n')
                head = ""
            elif module == "Ui":
                extra = (
                    '    compare(Core.Ui.fontS, 11)\n'
                    '    compare(Core.MotionPolicy.duration(5), 5)\n'
                    '    compare(Core.MotionPolicy.scaled(100), 100)\n'
                    '    verify(probeBtn !== null)\n'
                    '    verify(probeIcon !== null)\n'
                    '    compare(Core.Compat.major, 1)\n')
                head = ('  property var probeBtn: Mod.Button {}\n'
                        '  property var probeIcon: Mod.Icon {}\n')
            elif module == "Music":
                extra = (
                    '    verify(probeAdapter !== null)\n'
                    '    compare(Core.Compat.major, 1)\n')
                head = '  property var probeAdapter: Mod.MusicAdapter {}\n'
            elif module == "Graph":
                extra = (
                    '    verify(typeof Core.CalendarLib.monthGrid === "function")\n'
                    '    verify(probeCal !== null)\n'
                    '    verify(probeGraph !== null)\n'
                    '    compare(Core.Compat.major, 1)\n')
                head = ('  property var probeCal: Mod.Calendar {}\n'
                        '  property var probeGraph: Mod.FunctionGraph {}\n')
            elif module == "Io":
                extra = (
                    '    verify(probeNb !== null)\n'
                    '    verify(probeCh !== null)\n'
                    '    compare(probeCh.busy, false)\n'
                    '    compare(Core.Compat.major, 1)\n')
                head = ('  property var probeNb: Mod.NativeBackend { command: ["/bin/true"]; serviceName: "probe" }\n'
                        '  property var probeCh: Mod.Chooser {}\n')
            else:
                extra = (
                    '    verify(Core.VbContext.theme !== null)\n'
                    '    compare(Core.VbContext.motion.duration(5), 5)\n'
                    '    compare(Core.VbContext.icons.resolve("x"), "")\n'
                    '    compare(Core.VbContext.paths.home, "")\n'
                    '    verify(typeof Core.VbContext.log.at("s").info === "function")\n'
                    '    verify(Core.VbContext.settings.value("k") === undefined)\n'
                    '    compare(Core.VbContext.settings.rev, 0)\n'
                    '    compare(Core.VbContext.exec.run([]), null)\n'
                    '    compare(Core.VbContext.exec.detached([]), false)\n'
                    '    compare(Core.VbContext.chooser.open({}), 0)\n'
                    '    compare(Core.VbContext.chooser.busy, false)\n'
                    '    compare(Core.Compat.major, 1)\n')
                head = ""
            checks = []
            for name in js_names:
                alias = "Core" if module == "Core" else "Mod"
                checks.append(f'    verify(typeof {alias}.{name} === "object", "{name} namespace")')
                checks.append(f'    verify(Object.keys({alias}.{name}).length > 0, "{name} is not empty")')
            prefix = "Core" if module == "Core" else "Mod"
            body = "\n".join(checks) + "\n" + extra.replace("Core.", prefix + ".")
            probe = (
                "import QtQuick\nimport QtTest\n"
                f"import Vibranium.Common.{module} 1.0 as {prefix}\n"
                "TestCase {\n"
                f'  name: "{module.lower()}"\n'
                + head
                + f"  function test_{module.lower()}() {{\n{body}  }}\n}}\n")
            probe_path = work / f"tst_{module.lower()}.qml"
            probe_path.write_text(probe, encoding="utf-8")

            env = dict(os.environ)
            env["QT_QPA_PLATFORM"] = "offscreen"
            env["QML_IMPORT_PATH"] = str(REPO / "qml")
            proc = subprocess.run([runner, "-input", str(probe_path)],
                                  stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                  text=True, errors="replace", env=env, timeout=60)
            fails = [ln for ln in proc.stdout.splitlines()
                     if ln.startswith("FAIL!") or "Uncaught" in ln]
            t.eq(f"{module}: engine load has no failure", "", "\n".join(fails))
            t.true(f"{module}: qmltestrunner totals report 0 failed",
                   "0 failed" in proc.stdout)
            t.note(f"{module}: {len(js_names)} JS namespaces exercised")

            lint_targets = [str(probe_path)] + [str(p) for p in module_files(module)]
            lproc = subprocess.run([lint, "-I", str(REPO / "qml")] + lint_targets,
                                   stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                   text=True, errors="replace", env=env, timeout=60)
            errors = [ln for ln in lproc.stdout.splitlines() if "Error:" in ln]
            t.eq(f"{module}: qmllint reports no errors", "", "\n".join(errors[:5]))
    finally:
        shutil.rmtree(work, ignore_errors=True)

    return t.summary()


if __name__ == "__main__":
    sys.exit(main())
