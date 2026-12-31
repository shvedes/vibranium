#!/usr/bin/env python3
"""Policy check: move-stable file size ratchet.

Rules (proposal-v5 section 2 Rule 2, docs/decisions/0003-manifest-schema-delta):
* tracked source files start under 800 lines;
* existing large files are recorded in the baseline and are shrink-only;
* a move keeps the root baseline through the file lineage in
  tests/retirement.toml ``[[moved]]`` records;
* split descendants share their root baseline cap collectively.

The baseline records exact current totals. A shrink must lower the baseline
in the same change; a move keeps the same root entry. The check is
snapshot-exact against the committed baseline and pins `new_file_limit`
to the code constant, so the limit cannot be raised from the baseline
file alone. When `GITHUB_BASE_SHA` is set (the CI policy job passes it
through), entries are also compared with the base revision's baseline:
raising a cap, or adding an entry for a file that was absent or smaller
in the base, fails. A base with no baseline file yet (the introducing
change) is snapshot mode. Without `GITHUB_BASE_SHA` (local runs) only
the snapshot rules apply, so entry additions remain review-visible
diffs locally. The `--update` tool itself refuses to raise any cap.

Coverage is by extension or shebang: extensionless scripts (`src/commands/vb-*`)
are source files too and must not escape the ratchet by lacking `.sh`.
"""
from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
import tomllib
from collections import defaultdict
from pathlib import Path

CHECK = "static/size-ratchet"
NEW_FILE_LIMIT = 800
SOURCE_EXTS = (".qml", ".cpp", ".cc", ".cxx", ".c", ".h", ".hh", ".hpp",
               ".hxx", ".inl", ".js", ".mjs", ".py", ".sh")
BASELINE_FIELDS = {"schema", "new_file_limit", "file"}
FILE_FIELDS = {"path", "lines"}


def _files(root: Path) -> list[str]:
    try:
        out = subprocess.run(
            ["git", "-C", str(root), "ls-files", "-z", "--cached",
             "--others", "--exclude-standard"],
            check=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
        ).stdout
        if out:
            return [p.decode("utf-8") for p in out.split(b"\0") if p]
    except (OSError, subprocess.CalledProcessError):
        # Not a git checkout: fall back to walking the working tree.
        pass
    found: list[str] = []
    for base, dirs, names in os.walk(root):
        dirs[:] = sorted(d for d in dirs
                         if d not in (".git", "__pycache__", "build", "site", ".work"))
        for name in sorted(names):
            found.append((Path(base) / name).relative_to(root).as_posix())
    return found


def _line_count(path: Path) -> int:
    try:
        return len(path.read_text(encoding="utf-8", errors="replace").splitlines())
    except OSError:
        return 0


def _is_source_file(root: Path, rel: str) -> bool:
    if rel.endswith(SOURCE_EXTS):
        return True
    # Extensionless scripts (src/commands/vb-*) carry a shebang; sniff only the
    # first bytes so binaries are never mistaken for scripts.
    try:
        with (root / rel).open("rb") as fh:
            first = fh.readline(256)
    except OSError:
        return False
    return first.startswith(b"#!") and b"\0" not in first


def _source_files(root: Path) -> list[str]:
    return [f for f in _files(root) if _is_source_file(root, f)]


def _git_show(root: Path, spec: str) -> str | None:
    try:
        proc = subprocess.run(
            ["git", "-C", str(root), "show", spec],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    except OSError:
        return None
    return proc.stdout if proc.returncode == 0 else None


def _base_baseline(root: Path) -> tuple[dict[str, int] | None, str, list[str]]:
    """Return (base entries, base sha, errors) for GITHUB_BASE_SHA mode.

    Entries None means snapshot mode: no base sha in the environment, or
    the base revision predates the baseline file (introduction). A base
    sha whose commit is missing from the checkout fails closed.
    """
    sha = os.environ.get("GITHUB_BASE_SHA", "")
    if not sha or set(sha) == {"0"}:
        # Unset or all-zero (branch creation / force-push `before`) means
        # there is no base revision to compare against: snapshot mode.
        return None, "", []
    probe = subprocess.run(
        ["git", "-C", str(root), "cat-file", "-e", f"{sha}^{{commit}}"],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    if probe.returncode != 0:
        return None, sha, [
            f"{CHECK}: GITHUB_BASE_SHA {sha} is not present in this "
            "checkout; fetch full history so the baseline can be "
            "compared with the base revision"]
    text = _git_show(root, f"{sha}:tools/checks/size-baseline.toml")
    if text is None:
        return None, sha, []
    try:
        data = tomllib.loads(text)
    except tomllib.TOMLDecodeError as exc:
        return None, sha, [f"{CHECK}: base baseline cannot be loaded: {exc}"]
    entries: dict[str, int] = {}
    rows = data.get("file", []) if isinstance(data, dict) else []
    if isinstance(rows, list):
        for row in rows:
            if (isinstance(row, dict) and isinstance(row.get("path"), str)
                    and isinstance(row.get("lines"), int)):
                entries[row["path"]] = row["lines"]
    return entries, sha, []


def _base_violations(root: Path, entries: dict[str, int]) -> list[str]:
    base_entries, sha, errors = _base_baseline(root)
    if errors:
        return [f"{CHECK}: {e}" if not e.startswith(CHECK) else e for e in errors]
    if base_entries is None:
        return []
    violations: list[str] = []
    for path in sorted(entries):
        lines = entries[path]
        if path in base_entries:
            if lines > base_entries[path]:
                violations.append(
                    f"{CHECK}: baseline cap for {path} rises "
                    f"{base_entries[path]} -> {lines} vs base {sha[:12]}")
        else:
            base_text = _git_show(root, f"{sha}:{path}")
            if base_text is None:
                violations.append(
                    f"{CHECK}: baseline entry for {path} has no file in "
                    f"base {sha[:12]}")
            elif lines > len(base_text.splitlines()):
                violations.append(
                    f"{CHECK}: baseline entry for {path} ({lines}) exceeds "
                    f"its base size ({len(base_text.splitlines())})")
    return violations


def _load_moved(root: Path) -> tuple[dict[str, str], dict[str, int], list[str]]:
    errors: list[str] = []
    parents: dict[str, str] = {}
    moved_at: dict[str, int] = {}
    path = root / "tests/retirement.toml"
    if not path.is_file():
        return parents, moved_at, errors
    try:
        data = tomllib.loads(path.read_text(encoding="utf-8"))
    except (OSError, tomllib.TOMLDecodeError) as exc:
        return {}, {}, [f"{CHECK}: tests/retirement.toml cannot be loaded: {exc}"]
    rows = data.get("moved", [])
    if not isinstance(rows, list):
        return {}, {}, [f"{CHECK}: tests/retirement.toml moved must be an array of tables"]
    for i, row in enumerate(rows):
        if not isinstance(row, dict) or row.get("kind") != "file":
            continue
        src = row.get("from")
        dests = row.get("to")
        if not isinstance(src, str) or not src:
            errors.append(f"{CHECK}: moved #{i}: invalid file from")
            continue
        if not isinstance(dests, list) or not dests or not all(isinstance(d, str) for d in dests):
            errors.append(f"{CHECK}: moved #{i}: invalid file to")
            continue
        for dest in dests:
            if dest in parents and parents[dest] != src:
                errors.append(
                    f"{CHECK}: moved file {dest!r} has conflicting lineage parents "
                    f"({parents[dest]!r} and {src!r})"
                )
            parents[dest] = src
    # Detect cycles in the reverse (child -> parent) map.
    for node in sorted(parents):
        seen: set[str] = set()
        cur = node
        while cur in parents:
            if cur in seen:
                errors.append(f"{CHECK}: moved file lineage cycle at {cur!r}")
                break
            seen.add(cur)
            cur = parents[cur]
    return parents, moved_at, errors


def _resolve_root(path: str, parents: dict[str, str]) -> str:
    seen: set[str] = set()
    cur = path
    while cur in parents and cur not in seen:
        seen.add(cur)
        cur = parents[cur]
    return cur


def _load_baseline(path: Path) -> tuple[dict[str, int], int, list[str]]:
    errors: list[str] = []
    if not path.is_file():
        return {}, NEW_FILE_LIMIT, [f"{CHECK}: baseline missing: {path}"]
    try:
        data = tomllib.loads(path.read_text(encoding="utf-8"))
    except (OSError, tomllib.TOMLDecodeError) as exc:
        return {}, NEW_FILE_LIMIT, [f"{CHECK}: baseline cannot be loaded: {exc}"]
    if not isinstance(data, dict):
        return {}, NEW_FILE_LIMIT, [f"{CHECK}: baseline must be a table"]
    unknown = set(data) - BASELINE_FIELDS
    if unknown:
        errors.append(f"{CHECK}: baseline unknown fields {sorted(unknown)}")
    schema = data.get("schema")
    if not isinstance(schema, int) or isinstance(schema, bool) or schema != 1:
        errors.append(f"{CHECK}: baseline schema must be 1")
    limit = data.get("new_file_limit", NEW_FILE_LIMIT)
    if not isinstance(limit, int) or isinstance(limit, bool) or limit < 1:
        errors.append(f"{CHECK}: baseline new_file_limit must be a positive integer")
        limit = NEW_FILE_LIMIT
    elif limit != NEW_FILE_LIMIT:
        # The limit is policy pinned in code; the baseline file records it
        # but cannot raise (or lower) it on its own.
        errors.append(
            f"{CHECK}: baseline new_file_limit must be {NEW_FILE_LIMIT} "
            f"(pinned in check_size_ratchet.py), got {limit}")
        limit = NEW_FILE_LIMIT
    entries: dict[str, int] = {}
    rows = data.get("file", [])
    if not isinstance(rows, list):
        errors.append(f"{CHECK}: baseline file must be an array of tables")
        rows = []
    for i, row in enumerate(rows):
        if not isinstance(row, dict):
            errors.append(f"{CHECK}: baseline file #{i} not a table")
            continue
        unknown = set(row) - FILE_FIELDS
        if unknown:
            errors.append(f"{CHECK}: baseline file #{i}: unknown fields {sorted(unknown)}")
        p = row.get("path")
        n = row.get("lines")
        if not isinstance(p, str) or not p:
            errors.append(f"{CHECK}: baseline file #{i}: invalid path")
            continue
        if not isinstance(n, int) or isinstance(n, bool) or n < 1:
            errors.append(f"{CHECK}: baseline file #{i}: invalid lines")
            continue
        if p in entries:
            errors.append(f"{CHECK}: baseline duplicate path {p!r}")
        entries[p] = n
    return entries, limit, errors


def _baseline_text(entries: dict[str, int], limit: int) -> str:
    lines = [
        "# Move-stable source-file size baseline (policy check static/size-ratchet).",
        "# Existing large files are shrink-only; moves keep the root entry via",
        "# tests/retirement.toml [[moved]] file lineage; split descendants share",
        "# the root cap. Regenerate with check_size_ratchet.py --update.",
        f"schema = 1",
        f"new_file_limit = {limit}",
        "",
    ]
    for p in sorted(entries):
        lines.extend([
            "[[file]]",
            # JSON string syntax is valid TOML basic-string syntax for the
            # escapes involved (quote, backslash, control characters).
            f"path = {json.dumps(p, ensure_ascii=False)}",
            f"lines = {entries[p]}",
            "",
        ])
    return "\n".join(lines)


def evaluate(root: Path, baseline_path: Path) -> tuple[list[str], dict[str, int], dict[str, int]]:
    entries, limit, errors = _load_baseline(baseline_path)
    parents, _moved_at, moved_errors = _load_moved(root)
    errors.extend(moved_errors)
    files = _source_files(root)
    groups: dict[str, list[tuple[str, int]]] = defaultdict(list)
    for rel in sorted(files):
        groups[_resolve_root(rel, parents)].append((rel, _line_count(root / rel)))
    violations: list[str] = []
    for root_path, members in sorted(groups.items()):
        total = sum(n for _, n in members)
        cap = entries.get(root_path)
        if cap is not None:
            if total > cap:
                violations.append(
                    f"{CHECK}: {root_path} (with lineage: {', '.join(p for p, _ in members)}) "
                    f"is {total} lines, over baseline {cap}"
                )
            elif total < cap:
                violations.append(
                    f"{CHECK}: {root_path} is {total} lines, below baseline {cap}; "
                    f"tighten the baseline to {total}"
                )
        else:
            for rel, n in members:
                if n > limit:
                    violations.append(
                        f"{CHECK}: new file {rel} is {n} lines (limit {limit})"
                    )
    for root_path in sorted(set(entries) - set(groups)):
        violations.append(
            f"{CHECK}: baseline entry {root_path} has no live descendants; remove it"
        )
    return errors + violations + _base_violations(root, entries), entries, groups


def update_baseline(root: Path, baseline_path: Path) -> tuple[int, list[str]]:
    entries, limit, errors = _load_baseline(baseline_path)
    parents, _moved_at, moved_errors = _load_moved(root)
    errors.extend(moved_errors)
    files = _source_files(root)
    groups: dict[str, list[tuple[str, int]]] = defaultdict(list)
    for rel in sorted(files):
        groups[_resolve_root(rel, parents)].append((rel, _line_count(root / rel)))
    updated: dict[str, int] = {}
    for root_path, members in sorted(groups.items()):
        total = sum(n for _, n in members)
        if root_path in entries:
            if total > entries[root_path]:
                errors.append(
                    f"{CHECK}: refusing to increase baseline for {root_path} "
                    f"({entries[root_path]} -> {total})"
                )
            else:
                updated[root_path] = total
        else:
            for rel, n in members:
                if n > limit:
                    errors.append(
                        f"{CHECK}: new file {rel} is {n} lines (limit {limit}); "
                        "split it instead of baselining"
                    )
    errors.extend(_base_violations(root, updated))
    if errors:
        return 2, errors
    baseline_path.write_text(_baseline_text(updated, limit), encoding="utf-8")
    return 0, []


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="move-stable file size ratchet")
    ap.add_argument("--root", default=".", help="repository root")
    ap.add_argument("--baseline", default="tools/checks/size-baseline.toml")
    ap.add_argument("--check", action="store_true", help="check against baseline (default)")
    ap.add_argument("--update", action="store_true",
                    help="tighten existing baseline entries after a shrink")
    args = ap.parse_args(argv)
    root = Path(args.root).resolve()
    baseline = Path(args.baseline)
    if not baseline.is_absolute():
        baseline = root / baseline
    if args.update:
        code, errors = update_baseline(root, baseline)
        for e in errors:
            print(e, file=sys.stderr)
        if code == 0:
            print(f"updated {baseline}")
        return code
    violations, _entries, _groups = evaluate(root, baseline)
    for v in violations:
        print("VB_POLICY_VIOLATION " + json.dumps(
            {"check": CHECK, "rule": "size-ratchet", "detail": v}, sort_keys=True))
        print(v)
    return 1 if violations else 0


if __name__ == "__main__":
    raise SystemExit(main())
