#!/usr/bin/env python3
"""Policy check architecture/common-tiers: each Vibranium.Common module compiles alone.

Relational invariants replacing the legacy exact move inventory (FORWARDERS):
* no symlink forwarder from a shell path into src/ui-kit/Vibranium/Common remains;
* no bridge symlink (shell/features/Core, shell/Core, ...) remains;
* each tier declares its module uri, vb-version 1.0, Compat 1.0/0, and every
  qmldir entry names a real file;
* tier import allowlists: no Quickshell, no qs.*, no import escaping Common,
  Js entries carry `.pragma library`, Core/Ui/Music/Graph/Io boundaries hold.

Runtime cross-check in private scratch: qmllint over each tier and a generated
qmltestrunner probe instantiating representative QML types and JS namespaces.

Blind spot: qmltestrunner/qmllint availability is environment-dependent; when
either binary is missing the runtime cross-check reports a BLOCK-style violation
so the policy gate fails closed rather than silently passing.
"""
from __future__ import annotations

import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from report import Report, repo_root, root_arg  # noqa: E402

CHECK = "architecture/common-tiers"
MODULES = ("Core", "Menu", "Context", "Ui", "Music", "Graph", "Io")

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
TIER_RELATIVE_ROOTS = {
    "Core": ("Core",), "Context": ("Context",), "Menu": ("Menu", "Core"),
    "Ui": ("Ui", "Core"), "Music": ("Music", "Core"),
    "Graph": ("Graph", "Core"), "Io": ("Io", "Core"),
}
BRIDGES = ("shell/features/Core", "shell/boot/VibraniumContext",
           "shell/common/Core", "shell/Core")
MOD_RE = re.compile(r'^[ \t]*import[ \t]+([A-Za-z_][A-Za-z0-9_.]*)', re.M)
REL_RE = re.compile(r'^[ \t]*\.?import[ \t]+"([^"]+)"', re.M)


def parse_qmldir(module: Path):
    text = (module / "qmldir").read_text(encoding="utf-8", errors="replace")
    entries, module_line, vb_version = [], "", ""
    for raw in text.splitlines():
        line = raw.strip()
        if line.startswith("# vb-version"):
            vb_version = line.split()[-1]
            continue
        if not line or line.startswith("#"):
            continue
        fields = line.split()
        if fields[0] == "module":
            module_line = fields[1] if len(fields) > 1 else ""
            continue
        if fields[0] == "singleton" and len(fields) == 4:
            entries.append(("singleton", fields[1], fields[2], fields[3]))
        elif fields[0] == "internal" and len(fields) == 3:
            entries.append(("internal", fields[1], "-", fields[2]))
        elif len(fields) == 3:
            entries.append(("type", fields[0], fields[1], fields[2]))
    return module_line, vb_version, entries


def resolve(base_dir: Path, spec: str) -> Path:
    parts = []
    for part in (base_dir / spec).parts:
        if part == "..":
            if parts:
                parts.pop()
        elif part not in (".", ""):
            parts.append(part)
    return Path(*parts) if parts else Path(".")


def module_files(module: Path) -> list[Path]:
    return sorted(Path(root) / name
                  for root, _dirs, names in os.walk(module)
                  for name in sorted(names) if name.endswith((".qml", ".js")))


def _probe_body(module: str, js_names: list[str]) -> str:
    extra = {
        "Core": ('    compare(Core.Range.clamp(5, 0, 3), 3)\n'
                 '    verify(typeof Core.StringUtils.shellQuote === "function")\n'
                 '    var gate = Core.RequestGate.begin("core-tiers", "probe")\n'
                 '    verify(gate > 0)\n'
                 '    verify(Core.RequestGate.current({scope: "core-tiers", key: "probe", id: gate}))\n'
                 '    compare(Core.Compat.major, 1)\n'
                 '    compare(Core.Compat.minor, 0)\n'
                 '    verify(Core.VbCompat.require("Vibranium.Common.Core", 1, 0) === true)\n'
                 '    var threw = false\n'
                 '    try { Core.VbCompat.require("Vibranium.Common.Core", 2, 0) } catch (e) { threw = true }\n'
                 '    verify(threw)\n'),
        "Menu": ('    verify(typeof Core.MenuLib.substitute === "function")\n'
                 '    verify(Core.MenuIpc.ok({}).ok === true)\n'
                 '    compare(Core.Compat.major, 1)\n'),
        "Ui": ('    compare(Core.Ui.fontS, 11)\n'
               '    compare(Core.MotionPolicy.duration(5), 5)\n'
               '    compare(Core.MotionPolicy.scaled(100), 100)\n'
               '    verify(probeBtn !== null)\n'
               '    verify(probeIcon !== null)\n'
               '    compare(Core.Compat.major, 1)\n'),
        "Music": ('    verify(probeAdapter !== null)\n'
                  '    compare(Core.Compat.major, 1)\n'),
        "Graph": ('    verify(typeof Core.CalendarLib.monthGrid === "function")\n'
                  '    verify(probeCal !== null)\n'
                  '    verify(probeGraph !== null)\n'
                  '    compare(Core.Compat.major, 1)\n'),
        "Io": ('    verify(probeNb !== null)\n'
               '    verify(probeCh !== null)\n'
               '    compare(probeCh.busy, false)\n'
               '    compare(Core.Compat.major, 1)\n'),
        "Context": ('    verify(Core.VbContext.theme !== null)\n'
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
                    '    compare(Core.Compat.major, 1)\n'),
    }.get(module, "")
    head = {
        "Core": ('  property var lfs: Core.ListFrameState {}\n'
                 '  property var os: Core.OptimisticSet {}\n'),
        "Ui": ('  property var probeBtn: Mod.Button {}\n'
               '  property var probeIcon: Mod.Icon {}\n'),
        "Music": '  property var probeAdapter: Mod.MusicAdapter {}\n',
        "Graph": ('  property var probeCal: Mod.Calendar {}\n'
                  '  property var probeGraph: Mod.FunctionGraph {}\n'),
        "Io": ('  property var probeNb: Mod.NativeBackend { command: ["/bin/true"]; serviceName: "probe" }\n'
               '  property var probeCh: Mod.Chooser {}\n'),
    }.get(module, "")
    alias = "Core" if module == "Core" else "Mod"
    checks = [f'    verify(typeof {alias}.{name} === "object", "{name} namespace")\n'
              f'    verify(Object.keys({alias}.{name}).length > 0, "{name} is not empty")\n'
              for name in js_names]
    prefix = "Core" if module == "Core" else "Mod"
    body = "".join(checks) + extra.replace("Core.", prefix + ".")
    return ('import QtQuick\nimport QtTest\n'
            f'import Vibranium.Common.{module} 1.0 as {prefix}\n'
            'TestCase {\n'
            f'  name: "{module.lower()}"\n'
            + head
            + f'  function test_{module.lower()}() {{\n{body}  }}\n}}\n')


def check(root: Path) -> Report:
    rep = Report(CHECK, "each Vibranium.Common module compiles alone in a plain Qt host")
    common = root / "src" / "ui-kit" / "Vibranium" / "Common"

    rep.add("common-tree-exists", [] if common.is_dir()
            else ["src/ui-kit/Vibranium/Common\tmissing Common tree"])
    parsed = {}
    for module in MODULES:
        mdir = common / module
        qpath = mdir / "qmldir"
        rep.add(f"{module}-qmldir", [] if qpath.is_file()
                else [f"{qpath.relative_to(root).as_posix()}\tmissing"])
        if not qpath.is_file():
            continue
        mod_line, vb_version, entries = parse_qmldir(mdir)
        parsed[module] = entries
        tag = f"src/ui-kit/Vibranium/Common/{module}/qmldir"
        rep.add(f"{module}-module-uri", [] if mod_line == f"Vibranium.Common.{module}"
                else [f"{tag}\tdeclares {mod_line!r}"])
        rep.add(f"{module}-vb-version", [] if vb_version == "1.0"
                else [f"{tag}\tdeclares vb-version {vb_version!r}"])
        compat = mdir / "Compat.qml"
        rep.add(f"{module}-compat", [] if compat.is_file()
                and "property int major: 1" in compat.read_text(encoding="utf-8", errors="replace")
                and "property int minor: 0" in compat.read_text(encoding="utf-8", errors="replace")
                else [f"src/ui-kit/Vibranium/Common/{module}/Compat.qml\tmissing 1.0 compat"])
        rep.add(f"{module}-qmldir-entries-exist", [
            f"{tag}\t{name} -> {rel} is missing"
            for _k, name, _v, rel in entries if not (mdir / rel).is_file()
        ])

    for module in MODULES:
        mdir = common / module
        if not mdir.is_dir():
            continue
        bad = []
        for path in module_files(mdir):
            text = path.read_text(encoding="utf-8", errors="replace")
            rel = path.relative_to(common)
            for spec in MOD_RE.findall(text):
                if spec.startswith("Quickshell") or spec.startswith("qs."):
                    bad.append(f"{rel.as_posix()}\timport {spec} is Quickshell/qs.*")
                elif not any(spec == prefix or spec.startswith(prefix + ".")
                             for prefix in TIER_MODULE_IMPORTS[module]):
                    bad.append(f"{rel.as_posix()}\timport {spec} is outside the {module} tier")
            for spec in REL_RE.findall(text):
                target = resolve(rel.parent, spec)
                if str(target).startswith("..") or "shell" in target.parts:
                    bad.append(f"{rel.as_posix()}\trelative import escapes Common: {spec}")
                elif target.parts[:1] not in [(r,) for r in TIER_RELATIVE_ROOTS[module]]:
                    bad.append(f"{rel.as_posix()}\t{module} reaches outside "
                               f"{TIER_RELATIVE_ROOTS[module]}: {spec}")
            if path.suffix == ".js" and ".pragma library" not in text:
                bad.append(f"{rel.as_posix()}\tJS entry has no .pragma library")
        rep.add(f"{module}-tier-boundaries", bad)

    # Relational replacement of the FORWARDERS inventory: no symlink bridge
    # from shell/ into Common survives, and no bridge directory link exists.
    bad_links = []
    shell = root / "shell"
    if shell.is_dir():
        for base, dirs, names in os.walk(shell):
            for name in names + dirs:
                full = Path(base) / name
                if full.is_symlink():
                    try:
                        dest = full.resolve()
                    except OSError:
                        continue
                    if common in dest.parents or dest == common:
                        bad_links.append(f"{full.relative_to(root).as_posix()}\t"
                                         "symlink forwarder into Common still present")
            dirs[:] = [d for d in dirs if not (Path(base) / d).is_symlink()]
    rep.add("no-common-forwarders", bad_links)
    rep.add("no-bridge-links", [
        f"{b}\tbridge symlink still present"
        for b in BRIDGES if (root / b).exists() or (root / b).is_symlink()
    ])
    settings = shell / "common/settings/Settings.qml"
    rep.add("settings-core-import", [] if settings.is_file()
            and "import Vibranium.Common.Core 1.0" in settings.read_text(
                encoding="utf-8", errors="replace")
            else ["shell/common/settings/Settings.qml\tmissing Core module import"])

    # Runtime cross-check in private scratch (never writes to checkout).
    runner = os.environ.get("QMLTESTRUNNER_BIN") or shutil.which("qmltestrunner") \
        or "/usr/lib/qt6/bin/qmltestrunner"
    lint = os.environ.get("QMLLINT_BIN") or shutil.which("qmllint") \
        or "/usr/lib/qt6/bin/qmllint"
    tools_ok = os.path.isfile(runner) and os.access(runner, os.X_OK) and os.path.isfile(lint)
    missing_tools = []
    if not (os.path.isfile(runner) and os.access(runner, os.X_OK)):
        missing_tools.append(f"{runner}\tqmltestrunner not executable")
    if not os.path.isfile(lint):
        missing_tools.append(f"{lint}\tqmllint not executable")
    rep.add("qt-tools-available", missing_tools)
    if not tools_ok:
        return rep

    work = Path(tempfile.mkdtemp(prefix="vb-policy-common-tiers.",
                                 dir=os.environ.get("TMPDIR", "/tmp")))
    try:
        env = dict(os.environ)
        env["QT_QPA_PLATFORM"] = "offscreen"
        env["QML_IMPORT_PATH"] = str(root / "src" / "ui-kit")
        for module in MODULES:
            mdir = common / module
            if not mdir.is_dir() or module not in parsed:
                continue
            js_names = sorted(name for kind, name, _v, rel in parsed[module]
                              if rel.endswith(".js") and kind == "type")
            probe_path = work / f"tst_{module.lower()}.qml"
            probe_path.write_text(_probe_body(module, js_names), encoding="utf-8")
            proc = subprocess.run([runner, "-input", str(probe_path)],
                                  stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                  text=True, errors="replace", env=env, timeout=120)
            fails = [ln for ln in proc.stdout.splitlines()
                     if ln.startswith("FAIL!") or "Uncaught" in ln]
            rep.add(f"{module}-engine-load", [
                f"src/ui-kit/Vibranium/Common/{module}\t{line}" for line in fails
            ] + ([] if "0 failed" in proc.stdout
                 else [f"src/ui-kit/Vibranium/Common/{module}\tqmltestrunner did not report 0 failed"]))
            lint_targets = [str(probe_path)] + [str(p) for p in module_files(mdir)]
            lproc = subprocess.run([lint, "-I", str(root / "src" / "ui-kit")] + lint_targets,
                                   stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                   text=True, errors="replace", env=env, timeout=120)
            errors = [ln for ln in lproc.stdout.splitlines() if "Error:" in ln]
            rep.add(f"{module}-qmllint", [
                f"src/ui-kit/Vibranium/Common/{module}\t{line}" for line in errors[:5]
            ])
            rep.note(f"{module}: {len(js_names)} JS namespaces exercised")
    finally:
        shutil.rmtree(work, ignore_errors=True)
    return rep


def main(argv: list[str] | None = None) -> int:
    ap = root_arg(__doc__)
    ap.add_argument("--probe-only", action="store_true",
                    help="skip qmltestrunner/qmllint runtime cross-check")
    args = ap.parse_args(argv)
    rep = check(repo_root(args.root))
    if args.probe_only:
        rep.violations = [v for v in rep.violations
                          if not v.rule.endswith(("-engine-load", "-qmllint",
                                                 "qt-tools-available"))]
    return rep.summary(as_json=args.json)


if __name__ == "__main__":
    raise SystemExit(main())
