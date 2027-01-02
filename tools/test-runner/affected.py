#!/usr/bin/env python3
"""Conservative affected-target selection (proposal-v5 §1.6).

PR fast-path only; the merge gate always runs the full required suite. Rules:
* module paths map changed files to modules; reverse ``uses`` closure;
* initial coarse buckets: any changed .qml adds all QML component targets,
  any changed .js adds all node-vm targets;
* shared/global/unknown/unmapped paths select all targets;
* docs/governance-docs-only changes select nothing with an explicit reason;
* union of head metadata and optional base metadata handles removed uses;
* policy checks are conservative: any non-doc change includes policy targets
  when their scope cannot be resolved here.

Standard library only. No product code executes.
"""
from __future__ import annotations

import argparse
import json
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path, PurePosixPath

try:
    import ownership as ownership_mod
except ImportError:  # pragma: no cover
    from . import ownership as ownership_mod

DOC_BUCKETS = {"docs", "governance-docs"}
GLOBAL_BUCKETS = {
    "repo-build", "ci", "test-infrastructure", "packaging", "data-defaults",
    "themes", "root-files", "commands-legacy", "top-tests",
}
COARSE_ALL_QML = True
COARSE_ALL_JS = True
COARSE_ALL_NATIVE_HEADERS = True


@dataclass(frozen=True)
class PlanModule:
    id: str
    paths: tuple[str, ...]
    uses: tuple[str, ...]


def modules_from_plan(plan: dict) -> list[PlanModule]:
    """Reconstruct base module metadata from a frozen plan for PR selection."""
    out: list[PlanModule] = []
    for item in plan.get("module_targets", []):
        if not isinstance(item, dict):
            continue
        mid = item.get("id")
        if not isinstance(mid, str) or not mid:
            continue
        paths = item.get("paths")
        if not isinstance(paths, list) or not paths:
            root = item.get("root")
            paths = [root] if isinstance(root, str) and root else []
        uses = item.get("uses")
        out.append(PlanModule(
            mid,
            tuple(str(p) for p in paths if isinstance(p, str) and p),
            tuple(str(u) for u in (uses if isinstance(uses, list) else [])),
        ))
    return out


def _under(path: str, prefix: str) -> bool:
    prefix = prefix.rstrip("/")
    return path == prefix or path.startswith(prefix + "/")


def module_for_path(modules, path: str) -> str | None:
    best = None
    best_len = -1
    for m in modules:
        for root in m.paths:
            if _under(path, root) and len(root) > best_len:
                best = m.id
                best_len = len(root)
    return best


def reverse_closure(modules, seeds: set[str]) -> set[str]:
    """All modules that transitively use any seed module."""
    rev = {m.id: set() for m in modules}
    known = {m.id for m in modules}
    for m in modules:
        for u in m.uses:
            if u in known:
                rev.setdefault(u, set()).add(m.id)
    seen = set(seeds) & known
    stack = list(seen)
    while stack:
        cur = stack.pop()
        for dependent in rev.get(cur, ()):
            if dependent not in seen:
                seen.add(dependent)
                stack.append(dependent)
    return seen


def classify_changes(modules, changed_paths: list[str]) -> tuple[set[str], bool, bool]:
    """Return (affected module ids, all_required, docs_only)."""
    all_required = False
    doc_changes = 0
    seeds = set()
    other = 0
    for path in changed_paths:
        mod_id = module_for_path(modules, path)
        if mod_id is not None:
            seeds.add(mod_id)
            other += 1
            continue
        owner, err = ownership_mod.classify(path)
        if owner is None:
            all_required = True
            continue
        if owner.kind == "bucket":
            if owner.id in DOC_BUCKETS:
                doc_changes += 1
                continue
            if owner.id in GLOBAL_BUCKETS:
                all_required = True
            else:
                all_required = True
            continue
        # module owner discovered by ownership but not in manifests -> unknown
        all_required = True
    docs_only = bool(changed_paths) and doc_changes == len(changed_paths) and other == 0
    return reverse_closure(modules, seeds), all_required, docs_only


def affected_targets(plan: dict, modules, changed_paths: list[str], *,
                     base_plan: dict | None = None, base_modules=None) -> tuple[list[str], dict]:
    """Select target ids from plan (and optional base plan/metadata)."""
    all_ids = {t["id"] for t in plan.get("targets", [])}
    if base_plan is not None:
        all_ids |= {t["id"] for t in base_plan.get("targets", [])}
    if not changed_paths:
        return [], {"reason": "no changed files", "all_required": False}
    affected_mods, all_req, docs_only = classify_changes(modules, changed_paths)
    if base_plan is not None and base_modules is None:
        base_modules = modules_from_plan(base_plan)
    base_affected = set()
    if base_modules:
        bm, b_all, b_docs = classify_changes(base_modules, changed_paths)
        base_affected = bm
        all_req = all_req or b_all
        docs_only = docs_only and b_docs
    elif base_plan is not None:
        # Cannot verify base edges -> conservative full selection.
        all_req = True
    if docs_only and not all_req:
        return [], {"reason": "NO_TESTS_AFFECTED: documentation/governance only",
                    "all_required": False}
    if all_req:
        return sorted(all_ids), {"reason": "global/shared/unknown change selects all",
                                 "all_required": True}
    affected_mods = set(affected_mods) | set(base_affected)
    changed_qml = any(p.endswith(".qml") for p in changed_paths)
    changed_js = any(p.endswith((".js", ".mjs")) for p in changed_paths)
    changed_native_header = any(
        p.endswith((".h", ".hh", ".hpp", ".hxx")) for p in changed_paths
    )
    selected = set()
    for t in list(plan.get("targets", [])) + list((base_plan or {}).get("targets", [])):
        tid = t["id"]
        mod = t.get("module")
        mods = set(t.get("modules", []) or []) | set(t.get("uses-modules", []) or [])
        if (mod and mod in affected_mods) or (mods & affected_mods):
            selected.add(tid)
        elif t.get("plane") == "policy":
            # Policy scope checked later; be conservative on any code change.
            selected.add(tid)
        elif changed_qml and t.get("adapter") in ("qml-component", "qmltestrunner") and COARSE_ALL_QML:
            selected.add(tid)
        elif changed_js and t.get("adapter") == "node-vm" and COARSE_ALL_JS:
            selected.add(tid)
        elif (changed_native_header
              and t.get("adapter") in ("native-unit", "native-contract", "native-integration")
              and COARSE_ALL_NATIVE_HEADERS):
            selected.add(tid)
    return sorted(selected), {
        "reason": "module reverse-dependency closure + coarse language buckets",
        "affected_modules": sorted(affected_mods),
        "all_required": False,
    }


def git_changed_files(root: Path, spec: str) -> list[str]:
    """Return changed paths for BASE..HEAD / BASE...HEAD (clean tree expected)."""
    parts = spec.split("...")
    if len(parts) == 2:
        rng = f"{parts[0]}...{parts[1]}"
    else:
        parts = spec.split("..")
        if len(parts) != 2:
            raise ValueError(f"invalid change range: {spec!r}")
        rng = f"{parts[0]}..{parts[1]}"
    out = subprocess.run(
        ["git", "-C", str(root), "diff", "--name-only", "--diff-filter=ACMRD", rng],
        check=True, stdout=subprocess.PIPE, text=True,
    ).stdout
    return sorted(p for p in out.splitlines() if p)


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Conservative affected target selection")
    ap.add_argument("--root", default=".")
    ap.add_argument("--plan", required=True)
    ap.add_argument("--base-plan", default=None)
    ap.add_argument("--range", required=True, help="BASE..HEAD or BASE...HEAD")
    ap.add_argument("--json", action="store_true")
    args = ap.parse_args(argv)
    root = Path(args.root).resolve()
    sys.path.insert(0, str(root / "tools/test-runner"))
    import manifest as mf
    try:
        plan = json.loads(Path(args.plan).read_text(encoding="utf-8"))
        base_plan = (json.loads(Path(args.base_plan).read_text(encoding="utf-8"))
                     if args.base_plan else None)
    except (OSError, ValueError) as exc:
        print(f"plan cannot be loaded: {exc}", file=sys.stderr)
        return 2
    # Load head manifests; base module metadata comes from the frozen base
    # plan's module_targets when supplied.
    modules, gov, computed, errors = mf.validate_repo(root)
    if errors:
        for e in errors:
            print(e, file=sys.stderr)
        return 2
    base_modules = modules_from_plan(base_plan) if base_plan else None
    try:
        changed = git_changed_files(root, args.range)
    except (OSError, subprocess.CalledProcessError, ValueError) as exc:
        print(f"cannot diff range: {exc}", file=sys.stderr)
        return 2
    selected, info = affected_targets(plan, modules, changed, base_plan=base_plan,
                                      base_modules=base_modules)
    out = {"selected": selected, "info": info, "changed": changed}
    if args.json:
        print(json.dumps(out, indent=2, sort_keys=True))
    else:
        print(f"selected {len(selected)} target(s): {info['reason']}")
        for tid in selected:
            print(tid)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
