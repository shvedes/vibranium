#!/usr/bin/env python3
"""Policy-plane harness: run named repository checks from registry.toml.

Policy checks are the only plane allowed to inspect repository source text
(proposal-v5 §2.3). Each check has an id, owner key (resolved in
governance.toml [owners]), scope, entrypoint, args, description and a
non-vacuity fixture/test path. The harness runs checks from the repository
root, collects structured violations emitted as ``VB_POLICY_VIOLATION <json>``
lines, and fails on any failing check, unknown/duplicate/expired schema
entries, missing entrypoints or missing non-vacuity fixtures.

Standard library only.
"""
from __future__ import annotations

import argparse
import importlib
import json
import re
import subprocess
import sys
from pathlib import Path

try:
    import manifest as manifest_mod
except ImportError:  # pragma: no cover - package import path
    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "test-runner"))
    manifest_mod = importlib.import_module("manifest")

CHECK_FIELDS = {"id", "owner", "scope", "entrypoint", "args", "description", "non_vacuity"}
CHECK_ID_RE = re.compile(r"^[a-z0-9][a-z0-9._/-]*$")
VIOLATION_PREFIX = "VB_POLICY_VIOLATION "


def _load_toml(path: Path):
    import tomllib
    return tomllib.loads(path.read_text(encoding="utf-8"))


def _validate_scope(root: Path, cid: str, scope: list[str]) -> list[str]:
    errors = []
    for s in scope:
        if s.startswith("/") or ".." in Path(s).parts:
            errors.append(f"registry check {cid!r}: invalid scope path {s!r}")
        elif "*" not in s and not (root / s).exists():
            errors.append(f"registry check {cid!r}: scope path missing: {s}")
    return errors


def load_registry(root: Path, path: Path | None = None) -> tuple[list[dict], list[str]]:
    errors: list[str] = []
    reg_path = path or (root / "tools/checks/registry.toml")
    if not reg_path.is_file():
        return [], [f"registry missing: {reg_path}"]
    try:
        data = _load_toml(reg_path)
    except Exception as exc:  # noqa: BLE001
        return [], [f"registry cannot be loaded: {exc}"]
    if not isinstance(data, dict):
        return [], ["registry must be a table"]
    for key in set(data) - {"schema", "check"}:
        errors.append(f"registry: unknown top-level key {key!r}")
    if data.get("schema") != 1:
        errors.append("registry: schema must be 1")
    gov, gerrs = manifest_mod.load_governance(root)
    errors.extend(gerrs)
    raw = data.get("check", [])
    if not isinstance(raw, list):
        return [], errors + ["registry: check must be an array of tables"]
    out = []
    seen = set()
    for i, item in enumerate(raw):
        if not isinstance(item, dict):
            errors.append(f"registry check #{i}: not a table")
            continue
        unknown = set(item) - CHECK_FIELDS
        if unknown:
            errors.append(f"registry check #{i}: unknown fields {sorted(unknown)}")
        missing = [k for k in ("id", "owner", "scope", "entrypoint", "description", "non_vacuity")
                   if not item.get(k)]
        if missing:
            errors.append(f"registry check #{i}: missing {sorted(missing)}")
            continue
        cid = str(item["id"])
        if not CHECK_ID_RE.match(cid):
            errors.append(f"registry check #{i}: invalid check id {cid!r}")
        if cid in seen:
            errors.append(f"registry: duplicate check id {cid!r}")
        seen.add(cid)
        if not gov.resolve(str(item["owner"])):
            errors.append(f"registry check {cid!r}: owner {item['owner']!r} not in governance")
        scope = item["scope"]
        if not isinstance(scope, list) or not all(isinstance(s, str) and s for s in scope):
            errors.append(f"registry check {cid!r}: scope must be a nonempty string list")
            scope = []
        else:
            errors.extend(_validate_scope(root, cid, scope))
        entry = str(item["entrypoint"])
        if entry.startswith("/") or ".." in Path(entry).parts:
            errors.append(f"registry check {cid!r}: invalid entrypoint {entry!r}")
        elif not (root / entry).is_file():
            errors.append(f"registry check {cid!r}: entrypoint missing: {entry}")
        nv = str(item["non_vacuity"])
        if nv.startswith("/") or ".." in Path(nv).parts or not (root / nv).exists():
            errors.append(f"registry check {cid!r}: non_vacuity fixture missing: {nv}")
        args = item.get("args", [])
        if not isinstance(args, list) or not all(isinstance(a, str) for a in args):
            errors.append(f"registry check {cid!r}: args must be string list")
            args = []
        out.append({
            "id": cid, "owner": str(item["owner"]), "scope": list(scope),
            "entrypoint": entry, "args": list(args),
            "description": str(item["description"]),
            "non_vacuity": nv,
        })
    return out, errors


def parse_violations(output: str, check_id: str) -> list[dict]:
    """Collect structured violation rows emitted by a policy check."""
    rows = []
    for line in output.splitlines():
        if not line.startswith(VIOLATION_PREFIX):
            continue
        try:
            row = json.loads(line[len(VIOLATION_PREFIX):])
        except ValueError:
            continue
        if isinstance(row, dict):
            row.setdefault("check", check_id)
            rows.append(row)
    return rows


def run_checks(root: Path, checks: list[dict], *, only: set[str] | None = None) -> list[dict]:
    results = []
    for c in checks:
        if only and c["id"] not in only:
            continue
        cmd = [sys.executable, str(root / c["entrypoint"]), *c["args"]]
        try:
            proc = subprocess.run(cmd, cwd=str(root), capture_output=True, text=True,
                                  timeout=300)
            status = "PASS" if proc.returncode == 0 else "FAIL"
            results.append({
                "id": c["id"], "owner": c["owner"], "status": status,
                "exit_code": proc.returncode,
                "violations": parse_violations(proc.stdout, c["id"]),
                "stdout": proc.stdout[-4000:], "stderr": proc.stderr[-4000:],
            })
        except Exception as exc:  # noqa: BLE001
            results.append({
                "id": c["id"], "owner": c["owner"], "status": "ERROR",
                "exit_code": None, "violations": [], "stdout": "", "stderr": str(exc),
            })
    return results


def run_non_vacuity(root: Path, checks: list[dict], *, only: set[str] | None = None) -> int:
    """Run the registered non-vacuity selftest file of each selected check."""
    seen: set[str] = set()
    failures = 0
    for c in checks:
        if only and c["id"] not in only:
            continue
        nv = c["non_vacuity"]
        if nv in seen:
            continue
        seen.add(nv)
        path = root / nv
        if path.is_file() and path.suffix == ".py":
            cmd = [sys.executable, "-m", "unittest", "discover",
                   "-s", str(path.parent), "-p", path.name, "-v"]
        else:
            cmd = [str(path)]
        proc = subprocess.run(cmd, cwd=str(root), capture_output=True, text=True, timeout=600)
        status = "PASS" if proc.returncode == 0 else "FAIL"
        print(f"[{status}] non-vacuity {nv} (for {c['id']})")
        if proc.returncode != 0:
            failures += 1
            print(proc.stdout[-4000:], file=sys.stderr)
            print(proc.stderr[-4000:], file=sys.stderr)
    return 0 if failures == 0 else 1


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Run repository policy checks")
    ap.add_argument("--root", default=".")
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--only", default="", help="comma-separated check ids")
    ap.add_argument("--list", action="store_true", help="list registered checks and exit")
    ap.add_argument("--selftest", action="store_true",
                    help="run the registered non-vacuity fixtures instead of checks")
    args = ap.parse_args(argv)
    root = Path(args.root).resolve()
    checks, errors = load_registry(root)
    if errors:
        for e in errors:
            print(e, file=sys.stderr)
        return 2
    only = {x.strip() for x in args.only.split(",") if x.strip()} or None
    if only:
        unknown = only - {c["id"] for c in checks}
        if unknown:
            print(f"unknown check(s): {', '.join(sorted(unknown))}", file=sys.stderr)
            return 2
    selected = [c for c in checks if not only or c["id"] in only]
    if args.list:
        if args.json:
            print(json.dumps(selected, indent=2, sort_keys=True))
        else:
            for c in selected:
                print(f"{c['id']}\t{c['owner']}\t{','.join(c['scope'])}\t{c['description']}")
        return 0
    if args.selftest:
        return run_non_vacuity(root, selected, only=only)
    results = run_checks(root, checks, only=only)
    if args.json:
        print(json.dumps(results, indent=2, sort_keys=True))
    else:
        for r in results:
            print(f"[{r['status']}] {r['id']} ({r['owner']})"
                  + (f" - {len(r['violations'])} violation(s)" if r["violations"] else ""))
            for v in r["violations"]:
                print(f"  {v.get('file', '')}: {v.get('rule', '')}: "
                      f"{v.get('detail', '')}")
            if r["status"] != "PASS" and r["stderr"]:
                print(r["stderr"].rstrip())
    return 0 if all(r["status"] == "PASS" for r in results) else 1


if __name__ == "__main__":
    raise SystemExit(main())
