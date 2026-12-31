#!/usr/bin/env python3
"""Ownership inventory and validation for the test architecture.

Implements the Phase 0/1 ownership partition from
specs/test-architecture/proposal-v5.md §1.1-1.2:

* every tracked path belongs to exactly one module or one named bucket;
* module roots follow the decided granularity (apps/services/tools/libs,
  shared QML tiers, shell features/services/common/composition);
* bucket patterns are disjoint (no precedence rules);
* root files not claimed by a specific rule fall into ``root-files``;
* any other unmapped path is an error (never silently owned).

Standard library only. The module is intentionally usable before the
manifest generator exists: it answers "who owns this file?" for `git
ls-files` and is the seed for module discovery.
"""
from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
from dataclasses import dataclass, field
from pathlib import Path, PurePosixPath

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import path_constants  # noqa: E402

PATHS = path_constants.load(Path(__file__).resolve().parents[2])

MODULE_ROOT_SEGMENTS = {
    "src/apps": "app",
    "src/services": "service",
    "src/tools": "tool",
    "src/lib": "lib",
    PATHS["COMMON_QML"]: "qml-common",
    PATHS["SHELL_FEATURES"]: "shell-feature",
    PATHS["SHELL_SERVICES"]: "shell-service",
}

SHELL_COMMON_BUCKETS = {
    PATHS["SHELL_COMMON"]: "shell-common",
    PATHS["SHELL_ASSETS"]: "shell-common",
    PATHS["SHELL_SCRIPTS"]: "shell-common",
}

_COMMON_QML_PARTS = tuple(PurePosixPath(PATHS["COMMON_QML"]).parts)
_SHELL_SERVICES_QMLDIR = tuple(PurePosixPath(PATHS["SHELL_SERVICES"]).parts) + ("qmldir",)
_SHELL_BOOT_PARTS = tuple(PurePosixPath(PATHS["SHELL_BOOT"]).parts)
_COMMANDS_LEGACY_PREFIX = PATHS["COMMANDS_LEGACY"] + "/"
_THEMES_TOP = PurePosixPath(PATHS["THEMES"]).parts[0]

DOC_PATHS = {
    "AGENTS.md",
    "mkdocs.yml",
    "src/ARCHITECTURE.md",
}

ROOT_SPECIFIC = {
    "install.sh": "packaging",
    "mkdocs.yml": "docs",
    "governance.toml": "test-infrastructure",
}


@dataclass(frozen=True)
class Owner:
    kind: str  # "module" | "bucket"
    id: str

    def as_str(self) -> str:
        return f"{self.kind}:{self.id}"


@dataclass
class OwnershipResult:
    owners: dict[str, Owner] = field(default_factory=dict)
    errors: list[str] = field(default_factory=list)

    @property
    def ok(self) -> bool:
        return not self.errors


def _parts(path: str) -> tuple[str, ...]:
    return tuple(PurePosixPath(path).parts)


def _module_owner(path: str) -> Owner | None:
    parts = _parts(path)
    if len(parts) >= 3 and parts != _SHELL_SERVICES_QMLDIR:
        prefix = "/".join(parts[:2])
        if prefix in MODULE_ROOT_SEGMENTS and parts[2]:
            return Owner("module", f"{MODULE_ROOT_SEGMENTS[prefix]}/{parts[2].lower()}")
    if len(parts) >= 2 and parts[:2] == ("src", "ui-kit"):
        # src/ui-kit/Vibranium/Common/<tier>/... ; only the tier is a module.
        n = len(_COMMON_QML_PARTS)
        if len(parts) >= n + 1 and parts[:n] == _COMMON_QML_PARTS and parts[n]:
            if len(parts) == n + 1:
                return None  # directory itself is not a tracked file
            return Owner("module", f"qml-common/{parts[n].lower()}")
        return None
    # shell modules
    if len(parts) >= 3 and parts[0] == "shell":
        for prefix, module in SHELL_COMMON_BUCKETS.items():
            pp = _parts(prefix)
            if parts[: len(pp)] == pp:
                return Owner("module", module)
    if parts == _SHELL_SERVICES_QMLDIR:
        return Owner("module", "shell-common")
    if len(parts) >= 1 and parts[0] == "shell":
        if parts[: len(_SHELL_BOOT_PARTS)] == _SHELL_BOOT_PARTS:
            return Owner("module", "shell-composition")
        if parts == ("shell", "shell.qml"):
            return Owner("module", "shell-composition")
    return None


def _specific_bucket(path: str) -> Owner | None:
    parts = _parts(path)
    if not parts:
        return None
    top = parts[0]
    # exact root files claimed by a specific bucket
    if path in ROOT_SPECIFIC:
        return Owner("bucket", ROOT_SPECIFIC[path])
    if path in DOC_PATHS:
        return Owner("bucket", "docs")
    if top == "docs":
        return Owner("bucket", "docs")
    if top == ".agents":
        return Owner("bucket", "docs")
    if top == "specs":
        return Owner("bucket", "governance-docs")
    if top == "packaging":
        return Owner("bucket", "packaging")
    data_top = PurePosixPath(PATHS["DATA_HYPR"]).parts[0]
    if top == data_top:
        if (path.startswith(PATHS["DATA_SYSTEM"] + "/extras/")
                or path.startswith(PATHS["DATA_SYSTEM"] + "/install/")
                or path.startswith(PATHS["DATA_SKEL"] + "/applications/")):
            return Owner("bucket", "packaging")
        if path.startswith(PATHS["DATA_SYSTEM"] + "/awk/"):
            return Owner("bucket", "commands-legacy")
        if (path.startswith(PATHS["DATA_HYPR"] + "/")
                or path.startswith(PATHS["DATA_TEMPLATES"] + "/")
                or path.startswith(PATHS["DATA_SKEL"] + "/")
                or path.startswith(PATHS["DATA_SYSTEM"] + "/")):
            return Owner("bucket", "data-defaults")
    if top == "migrations":
        return Owner("bucket", "data-defaults")
    if path.startswith(_COMMANDS_LEGACY_PREFIX):
        return Owner("bucket", "commands-legacy")
    if top == _THEMES_TOP:
        return Owner("bucket", "themes")
    if top in ("ci",) or top == ".github":
        return Owner("bucket", "ci")
    if top == "src" and len(parts) >= 2 and parts[1] == "build":
        return Owner("bucket", "repo-build")
    # root build files
    if top in ("Makefile",) or (len(parts) == 1 and (top.endswith(".mk"))):
        return Owner("bucket", "repo-build")
    # top-level test buckets
    if top == "tests":
        if len(parts) >= 2 and parts[1] in ("integration", "package", "session"):
            return Owner("bucket", "top-tests")
        if path == "tests/template-engine.sh" or path == "tests/retirement.toml":
            return Owner("bucket", "test-infrastructure")
        if len(parts) >= 3 and parts[1] == "shell" and parts[2] in (
            "runner", "selftests", "lib", "wrappers",
        ):
            return Owner("bucket", "test-infrastructure")
        if len(parts) >= 2 and parts[1] == "benchmarks":
            return Owner("bucket", "test-infrastructure")
        if len(parts) >= 2 and parts[1] == "shell":
            # Remaining shared fixtures, probes, runner and catalog support
            # live under test-infrastructure; module-owned tests moved next
            # to their modules and are classified by the module-root rules.
            return Owner("bucket", "test-infrastructure")
        if len(parts) == 2 and parts[1] == "retirement.toml":
            return Owner("bucket", "test-infrastructure")
        return None
    if top == "tools":
        return Owner("bucket", "test-infrastructure")
    return None


def classified_owners(path: str) -> list[Owner]:
    """Return every owner rule matching *path* (for overlap validation)."""
    matches: list[Owner] = []
    mod = _module_owner(path)
    if mod is not None:
        matches.append(mod)
    bucket = _specific_bucket(path)
    if bucket is not None:
        matches.append(bucket)
    return matches


def classify(path: str) -> tuple[Owner | None, str | None]:
    """Return (owner, error) for one repository-relative path.

    No precedence: more than one matching rule is an overlap error.
    A single-segment root path with no specific rule belongs to root-files.
    """
    if not path or path.startswith("/") or any(p == ".." for p in _parts(path)):
        return None, f"invalid repository path: {path!r}"
    matches = classified_owners(path)
    # root-files is residual and must not overlap a specific rule. We
    # validate that by checking whether any specific rule already matched
    # before applying the residual rule.
    if len(matches) > 1:
        return None, (
            f"overlapping ownership for {path}: "
            + ", ".join(sorted(m.as_str() for m in matches))
        )
    if len(matches) == 1:
        return matches[0], None
    if "/" not in path:
        return Owner("bucket", "root-files"), None
    return None, f"unmapped path: {path}"


def validate_paths(paths: list[str]) -> OwnershipResult:
    res = OwnershipResult()
    for path in paths:
        owner, err = classify(path)
        if err:
            res.errors.append(err)
        if owner is not None:
            res.owners[path] = owner
    return res


def tracked_files(root: str) -> list[str]:
    out = subprocess.run(
        ["git", "-C", root, "ls-files", "-z"],
        check=True,
        stdout=subprocess.PIPE,
    ).stdout
    return [p.decode("utf-8") for p in out.split(b"\0") if p]


def build_report(paths: list[str]) -> dict:
    res = validate_paths(paths)
    by_owner: dict[str, list[str]] = {}
    for path, owner in res.owners.items():
        by_owner.setdefault(owner.as_str(), []).append(path)
    modules = {k: v for k, v in by_owner.items() if k.startswith("module:")}
    buckets = {k: v for k, v in by_owner.items() if k.startswith("bucket:")}
    return {
        "schema": 1,
        "tracked": len(paths),
        "modules": {k: len(v) for k, v in sorted(modules.items())},
        "buckets": {k: len(v) for k, v in sorted(buckets.items())},
        "errors": res.errors,
        "ok": res.ok,
    }


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Validate ownership partition over git ls-files")
    ap.add_argument("--root", default=os.getcwd(), help="repository root (default: cwd)")
    ap.add_argument("--json", action="store_true", help="emit JSON report")
    ap.add_argument("--list", action="store_true", help="list every path -> owner")
    args = ap.parse_args(argv)
    paths = tracked_files(args.root)
    report = build_report(paths)
    if args.list:
        res = validate_paths(paths)
        for path in paths:
            owner = res.owners.get(path)
            print(f"{path}\t{owner.as_str() if owner else 'UNOWNED'}")
    if args.json:
        print(json.dumps(report, indent=2, sort_keys=True))
    else:
        print(f"tracked files: {report['tracked']}")
        print(f"modules: {len(report['modules'])}  buckets: {len(report['buckets'])}")
        if report["errors"]:
            print("ownership errors:", file=sys.stderr)
            for e in report["errors"]:
                print(f"  {e}", file=sys.stderr)
        else:
            print("ownership partition OK")
    return 0 if report["ok"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
