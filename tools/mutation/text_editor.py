#!/usr/bin/env python3
"""Sampled mutation verification for the Text Editor pilot module.

This is a named, bounded budget (12 single-point mutants) selected before the
M8 evaluation: six pure-JS projection mutants killed by the node unit suite and
six C++ document/history mutants killed by the compiled te-unit suite. It is
not an exhaustive mutation score. Each mutant is applied to a private scratch
copy, the narrowest fast suite is run, and the source tree is never mutated.
"""
from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile
from dataclasses import asdict, dataclass
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
COMPONENT = ROOT / "src/apps/text-editor"
TIMEOUT_S = 90


@dataclass(frozen=True)
class Mutant:
    id: str
    file: str
    old: str
    new: str
    suite: str
    rationale: str


MUTANTS = [
    Mutant("js-normalize-crlf", "src/apps/text-editor/qml/TextEditor/TextEditorModel.mjs",
           'return text.replace(/\\r\\n?/g, "\\n")',
           'return text.replace(/\\r\\n/g, "\\n")',
           "node-model", "bare CR normalization must remain covered"),
    Mutant("js-line-index", "src/apps/text-editor/qml/TextEditor/TextEditorModel.mjs",
           "  return low + 1\n}", "  return low\n}",
           "node-model", "lineForOffset is 1-based"),
    Mutant("js-offset-line", "src/apps/text-editor/qml/TextEditor/TextEditorModel.mjs",
           "return lineOffset(list, wanted - 1)",
           "return lineOffset(list, wanted)",
           "node-model", "offsetForLineStarts clamps and indexes correctly"),
    Mutant("js-byte-length", "src/apps/text-editor/qml/TextEditor/TextEditorModel.mjs",
           "return isAscii(text) ? text.length : utf8BytesOf(text)",
           "return text.length",
           "node-model", "UTF-8 status bytes must not collapse to UTF-16 units"),
    Mutant("js-font-step", "src/apps/text-editor/qml/TextEditor/TextEditorModel.mjs",
           "if (FONT_STEPS[i] > value) return FONT_STEPS[i]",
           "if (FONT_STEPS[i] >= value) return FONT_STEPS[i]",
           "node-model", "font ladder advances to the next step"),
    Mutant("js-buffer-cache", "src/apps/text-editor/qml/TextEditor/TextEditorBuffer.mjs",
           "    this.reindex()\n    this.cached = null\n  }\n\n  equals(text)",
           "    this.reindex()\n  }\n\n  equals(text)",
           "node-model", "buffer replacement invalidates the cached text"),
    Mutant("cpp-surrogate-bytes", "src/apps/text-editor/src/document.cpp",
           "            bytes += 4;\n            step = 2;",
           "            bytes += 3;\n            step = 2;",
           "cpp-unit", "a surrogate pair counts four bytes"),
    Mutant("cpp-newline-count", "src/apps/text-editor/src/document.cpp",
           "return int(text.count(QLatin1Char('\\n')));",
           "return int(text.count(QLatin1Char('\\n'))) + 1;",
           "cpp-unit", "line counts follow actual newlines"),
    Mutant("cpp-fenwick-prefix", "src/apps/text-editor/src/document.cpp",
           "    for (int i = count; i > 0; i -= i & -i)\n        sum += bit[size_t(i)];\n    return sum;",
           "    for (int i = count; i > 0; i -= i & -i)\n        sum += bit[size_t(i)];\n    return sum + 1;",
           "cpp-unit", "Fenwick prefix sums drive line offsets"),
    Mutant("cpp-slice-block", "src/apps/text-editor/src/document.cpp",
           "            out += blockText.sliced(innerStart, take);",
           "            out += blockText.sliced(0, take);",
           "cpp-unit", "slices start at the requested block offset"),
    Mutant("cpp-history-verify", "src/apps/text-editor/src/history.cpp",
           "        if (at < 0 || at > text.size() || end > text.size() || text.sliced(at, end - at) != oldText(edit))",
           "        if (at < 0 || at > text.size() || end > text.size() || text.sliced(at, end - at) == oldText(edit))",
           "cpp-unit", "replay rejects a stale snapshot"),
    Mutant("cpp-history-valid", "src/apps/text-editor/src/history.cpp",
           "            if (edit.offset < 0 || edit.removed == edit.inserted)",
           "            if (edit.offset < 0 || edit.removed != edit.inserted)",
           "cpp-unit", "a no-op edit is not a valid transaction"),
]


def _js_tree(tmp: Path, mutant: Mutant) -> Path:
    src = COMPONENT / "qml/TextEditor"
    dst = tmp / "src/apps/text-editor/qml/TextEditor"
    shutil.copytree(src, dst, ignore=shutil.ignore_patterns("qmldir"))
    test = tmp / "src/apps/text-editor/tests/unit/text-editor-model.test.mjs"
    test.parent.mkdir(parents=True)
    shutil.copy2(COMPONENT / "tests/unit/text-editor-model.test.mjs", test)
    assertmjs = tmp / "tests/shell/lib/assert.mjs"
    assertmjs.parent.mkdir(parents=True)
    shutil.copy2(ROOT / "tests/shell/lib/assert.mjs", assertmjs)
    target = tmp / mutant.file
    text = target.read_text(encoding="utf-8")
    if text.count(mutant.old) != 1:
        raise RuntimeError(f"{mutant.id}: anchor not unique in {mutant.file}")
    target.write_text(text.replace(mutant.old, mutant.new, 1), encoding="utf-8")
    return test


def _cpp_tree(tmp: Path, mutant: Mutant) -> tuple[Path, Path]:
    shutil.copytree(COMPONENT / "src", tmp / "src")
    (tmp / "tests").mkdir()
    shutil.copy2(COMPONENT / "tests/unit_main.cpp", tmp / "tests/unit_main.cpp")
    target = tmp / Path(mutant.file).relative_to("src/apps/text-editor")
    text = target.read_text(encoding="utf-8")
    if text.count(mutant.old) != 1:
        raise RuntimeError(f"{mutant.id}: anchor not unique in {mutant.file}")
    target.write_text(text.replace(mutant.old, mutant.new, 1), encoding="utf-8")
    binary = tmp / "te-unit-mutant"
    return binary, tmp


def _run_case(mutant: Mutant) -> dict:
    tmp = Path(tempfile.mkdtemp(prefix=f"vb-mutant-{mutant.id}-"))
    try:
        env = dict(os.environ)
        env.pop("SHELL_TEST_RESULTS", None)
        if mutant.suite == "node-model":
            test = _js_tree(tmp, mutant)
            cmd = ["node", str(test)]
            cwd = tmp
        else:
            binary, cwd = _cpp_tree(tmp, mutant)
            flags = subprocess.run(
                [shutil.which("pkg-config") or "pkg-config",
                 "--cflags", "--libs", "Qt6Core", "Qt6Gui"],
                capture_output=True, text=True, check=True).stdout.split()
            compile_cmd = [
                "c++", "-std=c++23", "-O0", "-fPIC",
                "tests/unit_main.cpp", "src/document.cpp", "src/linediff.cpp",
                "src/history.cpp", "src/vim.cpp", *flags, "-o", str(binary),
            ]
            comp = subprocess.run(compile_cmd, cwd=tmp, capture_output=True, text=True,
                                  timeout=TIMEOUT_S)
            if comp.returncode != 0:
                return {**asdict(mutant), "status": "invalid",
                        "detail": (comp.stdout + comp.stderr)[-1200:]}
            cmd = [str(binary)]
        try:
            res = subprocess.run(cmd, cwd=cwd, env=env, capture_output=True,
                                 text=True, timeout=TIMEOUT_S)
        except subprocess.TimeoutExpired:
            return {**asdict(mutant), "status": "killed",
                    "detail": f"timeout after {TIMEOUT_S}s"}
        killed = res.returncode != 0
        tail = (res.stdout + res.stderr)[-800:]
        return {**asdict(mutant), "status": "killed" if killed else "survived",
                "returncode": res.returncode, "detail": tail}
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--only", action="append", default=[],
                    help="run only the named mutant id (repeatable)")
    ap.add_argument("--list", action="store_true")
    ap.add_argument("--json", action="store_true")
    args = ap.parse_args(argv)
    selected = [m for m in MUTANTS if not args.only or m.id in args.only]
    if args.list:
        for m in selected:
            print(f"{m.id}\t{m.suite}\t{m.file}")
        return 0
    results = []
    for m in selected:
        result = _run_case(m)
        results.append(result)
        if not args.json:
            print(f"{result['id']}: {result['status']}")
    killed = sum(r["status"] == "killed" for r in results)
    invalid = sum(r["status"] == "invalid" for r in results)
    summary = {"total": len(results), "killed": killed,
               "survived": sum(r["status"] == "survived" for r in results),
               "invalid": invalid,
               "kill_rate": round(killed / len(results), 3) if results else 0.0,
               "results": results}
    if args.json:
        print(json.dumps(summary, indent=2))
    else:
        print(f"mutants: {summary['killed']}/{summary['total']} killed "
              f"(kill rate {summary['kill_rate']:.3f}; invalid {invalid})")
    return 0 if invalid == 0 and summary["survived"] == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
