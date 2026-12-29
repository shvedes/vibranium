#!/usr/bin/env python3
"""Behavior assertions for the QML product-seam probes.

Each probe is executed in an isolated offscreen Quickshell config mirror and
its `##KV## key=value` observation stream is asserted against observable
product behavior. No product source text is read for behavior coverage; the
mirror only stages QML imports so the real product modules can be loaded.

Modes:
  projection  - standalone PassProjection with injected five facts and sinks
  production  - real Pass singleton + real Menu gateway (MenuView stubbed)
  content     - MenuPanelContent with injected plain-Item host/deps
  wiring      - static production-wiring assertions over owned product files
"""
from __future__ import annotations
import argparse, os, re, shutil, subprocess, sys, tempfile
from pathlib import Path

ROOT = Path('/home/shved/.local/share/vibranium')
SHELL = ROOT / 'shell'
QML = ROOT / 'qml'
TESTS = ROOT / 'tools/test-runner/product-seam-tests'

STUB_TYPES = {
    'MenuWidth': 'import QtQuick\nRectangle { property var host: null; function recalcWidth() {} function clearShapeCache() {} function applyDropdownWidth() {} property real contentW: 100 }\n',
    'MenuFilterBar': 'import QtQuick\nRectangle { property var host: null; property alias field: dummyField; TextInput { id: dummyField } }\n',
    'Entry': 'import QtQuick\nRectangle { property var itm: null; property bool isSel: false; property bool selected: false; property bool searchResult: false; property int childIndex: 0; property var groupChildren: []; property var _rowUid: ""; property bool confirmOpen: false; property bool expanded: false; property var _focusedChildRow: null; property bool infoOpen: false; property var menu: null; property var panel: null; property var item: null; property bool _closing: false }\n',
    'GridCell': 'import QtQuick\nRectangle { property bool isSel: false; property bool selected: false; property var itm: null; property int childIndex: 0; property var groupChildren: []; property var _rowUid: ""; property bool confirmOpen: false; property bool expanded: false; property var _focusedChildRow: null; property bool infoOpen: false; property var menu: null; property var panel: null; property var item: null; property bool _closing: false }\n',
}

MENU_STUB = '''pragma Singleton
import QtQml
QtObject {
  readonly property bool open: false
  readonly property var frame: null
  readonly property var bundle: null
  readonly property var results: []
  readonly property string query: ""
  readonly property int rev: 0
  readonly property int condRev: 0
  readonly property bool searching: false
  readonly property bool scopedActive: false
  readonly property string scopedQuery: ""
  readonly property bool scopedSearching: false
  readonly property var stack: []
  readonly property var viewState: ({})
  readonly property int pendingSel: -1
  readonly property bool traceEnabled: false
  readonly property bool slotClosing: false
  function trace(a, b) {}
  function isExpanded(x) { return false }
  function infoOpen(x) { return false }
  function isVisible(x) { return true }
  function isListed(x) { return true }
  function pageById(id) { return null }
  function isUnavailable(x) { return false }
  function isDisabled(x) { return false }
  function isSlotClosing(x) { return false }
  function confirmFor(x) { return null }
  function guardDisabled(x) { return false }
  function savedFor(x) { return null }
}
'''

KV_RE = re.compile(r'(?:^| [A-Z]+ qml: )##KV## ([^=\s]+)=(.*)$')
DONE_RE = re.compile(r'(?:^| [A-Z]+ qml: )##DONE##\s*$')


def parse_kv(text: str) -> dict[str, str]:
    vals: dict[str, str] = {}
    done = False
    for line in text.splitlines():
        if DONE_RE.search(line):
            done = True
            break
        m = KV_RE.search(line)
        if m:
            vals[m.group(1)] = m.group(2)
    return vals if done else {}


def stage_mirror(root: Path, mode: str, imports: Path) -> Path:
    cfg = root / 'cfg'
    cfg.mkdir()
    (imports / 'Vibranium').symlink_to(QML / 'Vibranium')
    for entry in SHELL.iterdir():
        link = cfg / entry.name
        if entry.name != 'features':
            link.symlink_to(entry)
            continue
        link.mkdir()
        for feat in entry.iterdir():
            fname = feat.name
            if fname not in ('menu', 'pass'):
                (link / fname).symlink_to(feat)
                continue
            fdir = link / fname
            fdir.mkdir()
            for f in feat.iterdir():
                name = f.name
                if mode == 'projection' and fname == 'pass' and name in ('Pass.qml', 'PassController.qml', 'PassUnitHooks.qml'):
                    continue
                if mode == 'content' and fname == 'menu' and name in ('MenuPanel.qml', 'MenuView.qml'):
                    continue
                (fdir / name).symlink_to(f)
            if fname == 'pass':
                if mode == 'projection':
                    (fdir / 'qmldir').write_text('module qs.features.pass\nPassProjection 1.0 PassProjection.qml\n')
                else:
                    (fdir / 'qmldir').write_text('module qs.features.pass\n\nsingleton Pass 1.0 Pass.qml\nPassController 1.0 PassController.qml\nPassProjection 1.0 PassProjection.qml\n')
            if fname == 'menu':
                if mode == 'content':
                    (fdir / 'Menu.qml').write_text(MENU_STUB)
                    (fdir / 'qmldir').write_text('module qs.features.menu\n\nsingleton Menu 1.0 Menu.qml\nMenuPanelContent 1.0 MenuPanelContent.qml\n')
                else:
                    mq = fdir / 'Menu.qml'
                    target = mq.resolve()
                    mq.unlink()
                    mq.write_text(target.read_text().replace('  MenuView {}\n', '  Item { width: 1; height: 1 }\n'))
                    (fdir / 'MenuView.qml').write_text('import QtQuick\nItem { width: 1; height: 1 }\n')
                    (fdir / 'MenuPanel.qml').write_text('import QtQuick\nItem { width: 1; height: 1 }\n')
                    (fdir / 'qmldir').write_text((SHELL / 'features/menu/qmldir').read_text())
    tdir = cfg / 'ContentTypes'
    tdir.mkdir()
    for name, text in STUB_TYPES.items():
        (tdir / (name + '.qml')).write_text(text)
    (tdir / 'qmldir').write_text('module ContentTypes\n' +
        ''.join(n + ' 1.0 ' + n + '.qml\n' for n in STUB_TYPES))
    return cfg


def run_probe(mode: str, probe: Path, timeout: int = 25) -> tuple[dict[str, str], str]:
    with tempfile.TemporaryDirectory(prefix='vb-seam-', dir='/tmp/opencode') as d:
        root = Path(d)
        imports = root / 'imports'
        imports.mkdir()
        cfg = stage_mirror(root, mode, imports)
        shutil.copy(probe, cfg / '__realprobe.qml')
        (cfg / '__probe.qml').write_text('''import QtQuick
import qs.boot
import qs.features.menu
import ContentTypes
Item {
  ContextBinding { Component.onCompleted: {
    const c = Qt.createComponent(Qt.resolvedUrl("__realprobe.qml"))
    if (c.status === Component.Error) console.log("##ERROR## " + c.errorString())
    if (c.status === Component.Ready) c.createObject(this)
  }}
}
''')
        env = dict(os.environ, QT_QPA_PLATFORM='offscreen',
                   QML_IMPORT_PATH=str(cfg) + ':' + str(imports))
        try:
            out = subprocess.run(['setsid', 'qs', '--no-color', '-p', str(cfg / '__probe.qml')],
                                 env=env, capture_output=True, text=True, timeout=timeout)
            text = out.stdout + out.stderr
        except subprocess.TimeoutExpired as e:
            text = (e.stdout or b'').decode(errors='replace') + (e.stderr or b'').decode(errors='replace')
        if '##DONE##' not in text: pass
        return parse_kv(text), text


def check(name: str, got: str, want: str, fails: list[str]):
    if got != want:
        fails.append(f'{name}: expected {want!r}, got {got!r}')


def check_in(name: str, got: str, needle: str, fails: list[str]):
    if needle not in got:
        fails.append(f'{name}: expected {needle!r} in {got!r}')


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument('suite', choices=['pass-projection', 'pass-production', 'menu-content', 'wiring'])
    args = ap.parse_args()
    fails: list[str] = []

    if args.suite == 'pass-projection':
        kv, raw = run_probe('projection', TESTS / 'pass-projection.qml')
        if not kv:
            print('BLOCK: projection probe did not complete\n' + raw)
            return 2
        check('publishCount', kv.get('publishCount'), '1', fails)
        check('order', kv.get('order'), 'pass-menu,pass-vault', fails)
        check('menu.items', kv.get('menu.items'), 'pass:browse,pass:git', fails)
        check('browse.sub', kv.get('browse.sub'), '2 entries', fails)
        check('vault.items', kv.get('vault.items'),
              'pass:create-group:root,pass:sep,pass:dir:empty,pass:dir:mail,pass:file:bank', fails)
        check('fileGroup.children', kv.get('fileGroup.children'),
              'pass:create-group:mail,pass:sep:mail,pass:file:mail/gmail', fails)
        check('page.maxHeight', kv.get('page.maxHeight'), '1100', fails)
        check('provider.foreign', kv.get('provider.foreign'), 'true', fails)
        check('provider.delete.accent', kv.get('provider.delete.accent'), 'red', fails)
        check('provider.delete.confirm', kv.get('provider.delete.confirm'), 'true', fails)
        check('verbs.afterProviders', kv.get('verbs.afterProviders'), 'delete:bank,delete:mail', fails)
        check('verbs.afterFlows', kv.get('verbs.afterFlows'),
              'delete:bank,delete:mail,folder:work,resetFlow:u1,insert:notes,resetFlow:u2', fails)
        check('publishCountAfterNoop', kv.get('publishCountAfterNoop'), '1', fails)
        check('menuNoGit', kv.get('menuNoGit'), 'pass:browse', fails)
        check('publishCountAfterGit', kv.get('publishCountAfterGit'), '2', fails)
        check('warningMenu', kv.get('warningMenu'), 'pass:warning', fails)
        check('warningVault', kv.get('warningVault'), 'pass:vault-warning', fails)
        check('copyAccepted', kv.get('copyAccepted'), 'true', fails)
        check('copyRejectedWhileRunning', kv.get('copyRejectedWhileRunning'), 'false', fails)
        check('startedHandle', kv.get('startedHandle'), 'pass:r:mail/gmail', fails)
        check('fedHandles', kv.get('fedHandles'), 'pass:r:mail/gmail', fails)
        check('closedEdges', kv.get('closedEdges'), '1', fails)
        check('secretHandlesAfterFeed', kv.get('secretHandlesAfterFeed'), '', fails)
        check('copyIdle', kv.get('copyIdle'), 'true', fails)
        check('finishedHandle', kv.get('finishedHandle'), 'pass:r:mail/gmail', fails)
        check('probe.error', kv.get('probe.error', ''), '', fails)
        if 'No PanelWindow backend loaded' in raw or 'qs.features.menu' in raw:
            fails.append('projection probe reached Menu/PanelWindow')

    elif args.suite == 'pass-production':
        kv, raw = run_probe('production', TESTS / 'pass-production-wiring.qml')
        if not kv:
            print('BLOCK: production wiring probe did not complete\n' + raw)
            return 2
        check('tag', kv.get('tag'), 'pass', fails)
        check('status.ok', kv.get('status.ok'), 'true', fails)
        check('status.controller', kv.get('status.controller'), 'unloaded', fails)
        check('before.menu', kv.get('before.menu'), 'false', fails)
        check('publishedMenu', kv.get('publishedMenu'), 'true', fails)
        check('publishedVault', kv.get('publishedVault'), 'true', fails)
        check('published.menuItems', kv.get('published.menuItems'), 'pass:warning', fails)
        check('published.vaultItems', kv.get('published.vaultItems'), 'pass:vault-warning', fails)
        check('published.providerApi', kv.get('published.providerApi'), 'function', fails)
        check('warning.label', kv.get('warning.label'), 'Password manager unavailable', fails)
        check('probe.error', kv.get('probe.error', ''), '', fails)

    elif args.suite == 'menu-content':
        kv, raw = run_probe('content', TESTS / 'menu-content.qml')
        if not kv:
            print('BLOCK: menu content probe did not complete\n' + raw)
            return 2
        check('constructed', kv.get('constructed'), 'true', fails)
        check('objectName', kv.get('objectName'), 'menu-content', fails)
        check('maxHeight', kv.get('maxHeight'), '600', fails)
        check('probe.error', kv.get('probe.error', ''), '', fails)
        if 'No PanelWindow backend loaded' in raw or 'LayerSurface' in raw:
            fails.append('content probe reached PanelWindow/LayerSurface')

    elif args.suite == 'wiring':
        # Policy-style wiring checks over owned product files (not behavior
        # coverage; the behavior assertions live in the probes above).
        pass_qml = (SHELL / 'features/pass/Pass.qml').read_text()
        proj_qml = (SHELL / 'features/pass/PassProjection.qml').read_text()
        view_qml = (SHELL / 'features/menu/MenuView.qml').read_text()
        host_qml = (SHELL / 'features/menu/MenuPanel.qml').read_text()
        content_qml = (SHELL / 'features/menu/MenuPanelContent.qml').read_text()
        pass_qmldir = (SHELL / 'features/pass/qmldir').read_text()
        menu_qmldir = (SHELL / 'features/menu/qmldir').read_text()
        check_in('Pass wires projection', pass_qml, 'PassProjection {', fails)
        check_in('Pass wires MenuSink', pass_qml, 'menuSink: productionMenuSink', fails)
        check_in('Pass wires SecretSink', pass_qml, 'secretSink: productionSecretSink', fails)
        if 'import qs.features.menu' in proj_qml:
            fails.append('PassProjection imports qs.features.menu')
        if 'PanelWindow' in proj_qml or 'OverlayWindow' in proj_qml:
            fails.append('PassProjection reaches window types')
        check_in('qmldir declares projection', pass_qmldir, 'PassProjection 1.0 PassProjection.qml', fails)
        check_in('qmldir declares singleton Pass', pass_qmldir, 'singleton Pass 1.0 Pass.qml', fails)
        check_in('MenuView uses windowFactory', view_qml, 'property Component windowFactory: menuPanelComp', fails)
        check_in('MenuView loads windowFactory', view_qml, 'sourceComponent: win.windowFactory', fails)
        check_in('MenuPanel wires content', host_qml, 'MenuPanelContent {', fails)
        check_in('MenuPanel wires deps', host_qml, 'deps: menuDeps', fails)
        check_in('qmldir declares content', menu_qmldir, 'MenuPanelContent 1.0 MenuPanelContent.qml', fails)
        if 'import qs.features.menu' in content_qml:
            fails.append('MenuPanelContent imports qs.features.menu')
        if 'PanelWindow' in content_qml or 'OverlayWindow' in content_qml or 'LayerSurface' in content_qml:
            fails.append('MenuPanelContent reaches window types')

    for f in fails:
        print('FAIL ' + f)
    if fails:
        print(f'{len(fails)} assertion(s) failed ({args.suite})')
        return 1
    print(f'PASS all assertions ({args.suite})')
    return 0


if __name__ == '__main__':
    sys.exit(main())
