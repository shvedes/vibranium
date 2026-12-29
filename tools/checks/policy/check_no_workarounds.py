#!/usr/bin/env python3
"""Policy check static/no-workarounds: native workaround ratchet.

Scans non-test C++ under src/ (excluding build/, tests/ and moc_*) and app QML
under src/*/*/qml/ for six forbidden workaround classes. Every match must have
one entry in tests/shell/fixtures/no-workarounds.allow (`<path>:<rule>:<tag>`);
a new match or a stale entry fails. The detector's own control fixture runs in
private scratch so a broken scanner cannot pass vacuously.

Blind spot: lexical regexes over source text only; a workaround hidden behind
macros or generated code is not matched.
"""
from __future__ import annotations

import os
import re
import sys
import tempfile
from collections import defaultdict
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from report import Report, repo_root, root_arg  # noqa: E402

CHECK = "static/no-workarounds"
ALLOWLIST = "tests/shell/fixtures/no-workarounds.allow"

RULES = {
    "shell-out": (r'setProgram\(QStringLiteral\("|start(Detached)?\(QStringLiteral\("|'
                  r'posix_spawnp?\(|\bexec(?:v|vp|vpe|ve|l|lp|le)\(|'
                  r'"(hyprctl|gsettings|udisksctl|lsblk|findmnt|gio|xdg-open|awk|git|'
                  r'mediainfo|ffmpeg|systemctl|systemd-run|xrdb|vb-shell|notify-send|wl-copy)"',
                  "C1,C6"),
    "runtime-loading": (r"dlopen\(|dlsym\(|QLibrary(?!Info)", "C2"),
    "checkout-discovery": (r'probeVibraniumHome|(?<!vb::paths::asset\("shell/common/settings/)'
                           r'catalog\.jsonc|shell/assets|\.local/share/vibranium', "C3"),
    "sleep": (r"msleep\(|usleep\(|sleep_for\(|sleepMs\(", "C4"),
    "self-env": (r'qputenv\("VB_|setenv\("VB_', "C7"),
    "qml-vbprocess": (r"VbProcess", "C6"),
}
COMPILED = {k: re.compile(v[0]) for k, v in RULES.items()}
CPP_SUFFIXES = (".c", ".cc", ".cpp", ".cxx", ".h", ".hpp")
TAG_RE = re.compile(r"^(?:W-[0-9]{2}|permanent:[a-z0-9-]+)$")


def cpp_files(root: Path) -> list[str]:
    out = []
    src = root / "src"
    if not src.is_dir():
        return out
    for base, dirs, names in os.walk(src):
        dirs[:] = sorted(d for d in dirs if d != "build")
        for name in sorted(names):
            if not name.endswith(CPP_SUFFIXES) or name.startswith("moc_"):
                continue
            rel = (Path(base) / name).relative_to(root).as_posix()
            if any(part == "tests" for part in rel.split("/")):
                continue
            out.append(rel)
    return sorted(out)


def qml_files(root: Path) -> list[str]:
    out = []
    src = root / "src"
    if not src.is_dir():
        return out
    for base, dirs, names in os.walk(src):
        dirs.sort()
        for name in sorted(names):
            if not name.endswith(".qml"):
                continue
            rel = (Path(base) / name).relative_to(root).as_posix()
            parts = rel.split("/")
            if len(parts) >= 5 and parts[0] == "src" and parts[3] == "qml":
                out.append(rel)
    return sorted(out)


def matches(root: Path) -> list[tuple[str, str, str, str]]:
    """Return (path, rule, policy, detail) for every workaround site."""
    found: list[tuple[str, str, str, str]] = []
    for rel in cpp_files(root):
        text = (root / rel).read_text(encoding="utf-8", errors="replace")
        for rule in ("shell-out", "runtime-loading", "checkout-discovery",
                     "sleep", "self-env"):
            for m in COMPILED[rule].finditer(text):
                line = text.count("\n", 0, m.start()) + 1
                excerpt = text.splitlines()[line - 1].strip()
                found.append((rel, rule, RULES[rule][1],
                              f"{rel}:{line}: [{rule}] policy {RULES[rule][1]}: {excerpt}"))
    for rel in qml_files(root):
        text = (root / rel).read_text(encoding="utf-8", errors="replace")
        m = COMPILED["qml-vbprocess"].search(text)
        if m:
            line = text.count("\n", 0, m.start()) + 1
            excerpt = text.splitlines()[line - 1].strip()
            found.append((rel, "qml-vbprocess", RULES["qml-vbprocess"][1],
                          f"{rel}:{line}: [qml-vbprocess] policy C6: {excerpt}"))
    return found


def parse_allowlist(path: Path) -> tuple[dict[str, list[tuple[int, str]]], list[str]]:
    counts: dict[str, list[tuple[int, str]]] = defaultdict(list)
    invalid: list[str] = []
    if not path.is_file():
        return counts, [f"allowlist is not readable: {path}"]
    for lineno, raw in enumerate(path.read_text(encoding="utf-8", errors="replace").splitlines(), 1):
        s = raw.rstrip("\r")
        if not s or s.startswith("#"):
            continue
        parts = s.split(":", 2)
        if len(parts) != 3:
            invalid.append(f"allowlist line {lineno} is not <path>:<rule>:<tag>: {s}")
            continue
        rel, rule, tag = parts
        if rule not in RULES:
            invalid.append(f"allowlist line {lineno} names an unknown rule: {rule}")
            continue
        if not TAG_RE.match(tag):
            invalid.append(f"allowlist line {lineno} has an invalid tag: {tag}")
            continue
        if not rel.startswith("src/"):
            invalid.append(f"allowlist line {lineno} path is outside src/: {rel}")
            continue
        counts[f"{rel}:{rule}"].append((lineno, tag))
    return counts, invalid


def evaluate(root: Path, allow_path: Path) -> tuple[list[str], list[str], list[str], int]:
    """Return (violations, stale, invalid, total_match_sites)."""
    found = matches(root)
    counts, invalid = parse_allowlist(allow_path)
    by_key: dict[str, list[str]] = defaultdict(list)
    for rel, rule, _policy, detail in found:
        by_key[f"{rel}:{rule}"].append(detail)
    violations = []
    for key in sorted(by_key):
        allowed = len(counts.get(key, []))
        details = by_key[key]
        if allowed < len(details):
            violations.extend(details)
    stale = []
    for key, entries in sorted(counts.items()):
        excess = len(entries) - len(by_key.get(key, []))
        for lineno, tag in entries[:max(0, excess)]:
            stale.append(f"allowlist line {lineno}: {key} has no match [{tag}]")
    return violations, stale, invalid, len(found)


def check(root: Path, allow_path: Path | None = None) -> Report:
    rep = Report(CHECK, "native workaround policy: exact allowlist, no new matches, no stale entries")
    allow = allow_path or (root / ALLOWLIST)
    violations, stale, invalid, sites = evaluate(root, allow)
    rep.add("allowlist-well-formed", [f"{ALLOWLIST}\t{e}" for e in invalid])
    rep.add("no-unallowlisted-workaround", [f"{CHECK}\t{v}" for v in violations])
    rep.add("no-stale-allowlist-entry", [f"{ALLOWLIST}\t{s}" for s in stale])
    rep.add("allowlist-seeded", [] if sites > 0
            else [f"{ALLOWLIST}\tno workaround sites found (vacuous ratchet)"])
    if not invalid:
        counts, _ = parse_allowlist(allow)
        n = sum(len(v) for v in counts.values())
        rep.note(f"scanned {len(cpp_files(root))} C++ and {len(qml_files(root))} QML files; "
                 f"{n} allowlist entries cover {sites} sites")
    run_controls(rep)
    return rep


def run_controls(rep: Report) -> None:
    """Built-in scanner controls on private scratch (proposal-v5 non-vacuity)."""
    tmp = Path(tempfile.mkdtemp(prefix="vb-policy-no-workarounds.",
                                dir=os.environ.get("TMPDIR", "/tmp")))
    try:
        probe = tmp / "probe"
        for sub in ("src/apps/probe/src", "src/apps/probe/qml",
                    "src/apps/probe/tests", "src/apps/probe/build"):
            (probe / sub).mkdir(parents=True)
        (probe / "src/apps/probe/src/main.cpp").write_text(
            "#include <QProcess>\n\nvoid probe()\n{\n"
            '  QProcess p;\n  p.setProgram(QStringLiteral("hyprctl"));\n'
            '  void *handle = dlopen("libfoo.so", RTLD_NOW);\n'
            "  const QString home = probeVibraniumHome();\n"
            "  QThread::msleep(10);\n"
            '  qputenv("VB_PROBE", "1");\n}\n', encoding="utf-8")
        (probe / "src/apps/probe/qml/Probe.qml").write_text(
            "import QtQml\n\nItem {\n  property VbProcess proc: VbProcess {}\n}\n",
            encoding="utf-8")
        (probe / "src/apps/probe/src/ok.cpp").write_text(
            "void run()\n{\n  QGuiApplication::exec();\n"
            "  const QString path = QLibraryInfo::path(QLibraryInfo::BinariesPath);\n}\n",
            encoding="utf-8")
        excluded = ("src/apps/probe/tests/test.cpp",
                    "src/apps/probe/build/gen.cpp",
                    "src/apps/probe/src/moc_probe.cpp")
        for rel in excluded:
            (probe / rel).write_text(
                'void child() { QProcess p; p.setProgram(QStringLiteral("hyprctl")); }\n',
                encoding="utf-8")
        empty = tmp / "empty.allow"
        empty.write_text("", encoding="utf-8")
        viols, stale, invalid, sites = evaluate(probe, empty)
        rep.add("control-unallowlisted-sites", [] if len(viols) == 6
                else [f"{CHECK}\tcontrol expected 6 unallowlisted sites, got {len(viols)}"])
        rep.add("control-excludes-test-build-moc",
                [] if not any(any(ex in v for ex in excluded) for v in viols)
                else [f"{CHECK}\texcluded path matched in control"])
        rep.add("control-no-false-positive",
                [] if not any("ok.cpp" in v for v in viols)
                else [f"{CHECK}\tok.cpp matched (false positive)"])
        allowed = tmp / "probe.allow"
        allowed.write_text(
            "src/apps/probe/src/main.cpp:shell-out:W-10\n"
            "src/apps/probe/src/main.cpp:runtime-loading:W-13\n"
            "src/apps/probe/src/main.cpp:checkout-discovery:W-04\n"
            "src/apps/probe/src/main.cpp:sleep:W-12\n"
            "src/apps/probe/src/main.cpp:self-env:W-21\n"
            "src/apps/probe/qml/Probe.qml:qml-vbprocess:W-07\n", encoding="utf-8")
        v2, s2, i2, _ = evaluate(probe, allowed)
        rep.add("control-seeded-allowlist", [] if not (v2 or s2 or i2)
                else [f"{CHECK}\tseeded allowlist control failed: {v2 + s2 + i2}"])
        (probe / "src/apps/probe/src/main.cpp").write_text(
            (probe / "src/apps/probe/src/main.cpp").read_text(encoding="utf-8")
            + '  p.setProgram(QStringLiteral("hyprctl"));\n', encoding="utf-8")
        v3, _, _, _ = evaluate(probe, allowed)
        rep.add("control-new-match-fails", [] if len(v3) == 2
                and any("main.cpp:12:" in v for v in v3)
                else [f"{CHECK}\tnew match control expected 2 violations incl. line 12, got {len(v3)}"])
        rep.note(f"built-in scanner controls exercised ({sites} synthetic sites)")
    finally:
        import shutil
        shutil.rmtree(tmp, ignore_errors=True)


def main(argv: list[str] | None = None) -> int:
    ap = root_arg(__doc__)
    ap.add_argument("--allowlist", default=None, help="override allowlist path")
    args = ap.parse_args(argv)
    allow = Path(args.allowlist) if args.allowlist else None
    return check(repo_root(args.root), allow).summary(as_json=args.json)


if __name__ == "__main__":
    raise SystemExit(main())
