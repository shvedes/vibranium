#!/usr/bin/env python3
"""Manifest schema, validation and deterministic plan generation.

Phase 1 core contract from specs/test-architecture/proposal-v5.md:

* ``governance.toml`` maps owner keys to real GitHub handles/teams and
  lists maintainers; no personal handle is hardcoded here.
* each module owns ``module.toml`` with module facts, roles, build/artifact
  declaration and minimal explicit ``[[target]]`` declarations;
* validation is strict: unknown fields, invalid ids, absolute/escaping
  paths, role overlaps, fixtures overlapping source, undeclared test-shaped
  files, missing files, unknown/cyclic uses/needs, bad target/plane/adapter
  combinations and retired-id reuse all fail before selection;
* generator output is deterministic and contains no timestamp/ordering
  nondeterminism.

Standard library only. No product test code executes during validation.
"""
from __future__ import annotations

import argparse
import datetime
import functools
import hashlib
import json
import math
import os
import re
import subprocess
import sys
from dataclasses import dataclass, field

try:
    from buildspec import BuildSpec
    import ownership as ownership_mod
except ImportError:  # pragma: no cover - package import path
    from .buildspec import BuildSpec
    from . import ownership as ownership_mod
from pathlib import Path, PurePosixPath
from typing import Any

GOVERNANCE_FIELDS = {"schema", "maintainers", "owners"}
MODULE_FIELDS = {
    "schema", "id", "kind", "root", "paths", "summary", "owner", "api",
    "uses", "source", "data", "tests", "fixtures", "build", "target",
}
BUILD_FIELDS = {
    "builder", "component", "env_var", "entry_env_var", "produces",
    "make_targets", "make_vars", "cmake_targets", "output_env", "description",
}
DATA_FIELDS = {"id", "paths", "loader", "allowed_args"}
TARGET_FIELDS = {
    "id", "file", "level", "plane", "adapter", "owner",
    "modules", "uses-modules", "artifacts", "needs", "exclusive", "weight",
    "args", "env", "services", "capabilities", "profiles", "deadline_s",
    "initial_estimate_s", "manual", "scenario", "vm_profile", "scope",
    "non_vacuity", "discovery",
}
RETIREMENT_FIELDS = {"schema", "retired", "moved"}
RETIRED_FIELDS = {
    "kind", "id", "owner", "reason", "successors", "no_successor_reason",
    "removed_at",
}
MOVED_FIELDS = {"kind", "from", "to", "owner", "reason", "moved_at"}

MODULE_KINDS = {
    "app", "service", "tool", "lib", "qml-module", "shell-feature",
    "shell-service", "composition", "bucket", "policy",
}
LEVELS = {
    "unit", "component", "contract", "integration", "package", "session",
    "policy", "runner", "benchmark",
}
PLANES = {"behavior", "policy"}
ADAPTERS = {
    "node-vm", "qml-component", "qmltestrunner", "native-unit",
    "native-contract", "native-integration", "cli", "bash-contract",
    "python-contract", "package", "session", "policy",
}
PROFILES = {"headless", "checks", "package", "compositor", "session", "all", "benchmark", "clean-build"}
GITHUB_HANDLE_RE = re.compile(r"^@[A-Za-z0-9][A-Za-z0-9-]*(/[A-Za-z0-9._-]+)?$")
MODULE_ID_RE = re.compile(r"^[a-z0-9][a-z0-9._-]*(?:/[a-z0-9][a-z0-9._-]*)*$")
TARGET_ID_RE = re.compile(r"^[a-z0-9][a-z0-9._-]*(?:/[a-z0-9][a-z0-9._-]*)+$")
SIMPLE_ID_RE = re.compile(r"^[a-z0-9][a-z0-9._-]*$")
ENV_VAR_RE = re.compile(r"^[A-Z_][A-Z0-9_]*$")
# Extensions the dependency scanner reads; a file with one of these under a
# module root must be claimed by a role (tests/ trees are exempt: test
# binaries and scenarios are claimed by Makefiles, not manifest roles).
SCAN_SOURCE_EXTS = (".cpp", ".cc", ".cxx", ".h", ".hh", ".hpp", ".hxx",
                    ".qml", ".js", ".mjs", ".sh")
LOADER_RE = re.compile(r"^[a-z0-9][a-z0-9._-]*(?:/[a-z0-9][a-z0-9._-]*)*:[A-Za-z_][A-Za-z0-9_.-]*$")
FROZEN_ENV_WORDS = {
    "PATH", "QT_QPA_PLATFORM", "LANG", "LC_ALL", "TZ", "TERM", "NO_COLOR",
    "VIBRANIUM", "VIBRANIUM_STATE", "VIBRANIUM_CACHE", "VIBRANIUM_RUNTIME",
    "SHELL_TEST_RESULTS", "SHELL_TEST_CACHE_DIR", "PYTHONPATH",
    "VB_TEST_RUN_ID", "VB_TARGET_ID", "VB_TEST_TOKEN", "VB_TEST_ROOT",
}
FROZEN_ENV_PREFIXES = ("LD_", "DBUS_", "VB_TEST_ARTIFACT_")


@dataclass
class Governance:
    maintainers: list[str] = field(default_factory=list)
    owners: dict[str, list[str]] = field(default_factory=dict)

    def resolve(self, key: str) -> list[str]:
        return self.owners.get(key, [])


@dataclass
class DataSpec:
    id: str
    paths: list[str]
    loader: str
    allowed_args: list[Any] = field(default_factory=list)


@dataclass
class TargetSpec:
    id: str
    file: str
    level: str
    plane: str
    adapter: str
    raw: dict[str, Any] = field(default_factory=dict)


@dataclass
class ModuleSpec:
    path: str
    root: str
    id: str
    kind: str
    paths: list[str]
    summary: str
    owner: str
    api: list[str]
    uses: list[str]
    source: list[str]
    data: list[DataSpec]
    tests: list[str]
    fixtures: list[str]
    build: BuildSpec | None
    targets: list[TargetSpec]
    description: str = ""


# --- path/glob helpers -----------------------------------------------------

def _norm_rel(value: Any) -> str | None:
    if not isinstance(value, str) or not value:
        return None
    if value.startswith("/") or "\\" in value:
        return None
    parts = PurePosixPath(value).parts
    if any(p == ".." for p in parts):
        return None
    norm = "/".join(p for p in parts if p != ".")
    return norm or None


@functools.lru_cache(maxsize=None)
def _glob_re(pattern: str) -> re.Pattern[str]:
    """Translate a repository glob with ** support to a full-match regex."""
    out = ["^"]
    i = 0
    n = len(pattern)
    while i < n:
        c = pattern[i]
        if c == "*":
            if i + 1 < n and pattern[i + 1] == "*":
                i += 2
                if i < n and pattern[i] == "/":
                    i += 1
                    out.append("(?:.*/)?")
                else:
                    out.append(".*")
                continue
            out.append("[^/]*")
        elif c == "?":
            out.append("[^/]")
        else:
            out.append(re.escape(c))
        i += 1
    out.append("$")
    return re.compile("".join(out))


def _matches(path: str, globs: list[str]) -> bool:
    for pattern in globs:
        if pattern == path:
            return True
        # A plain directory path owns its descendants (tests/fixtures roots).
        if not any(ch in pattern for ch in "*?[") and path.startswith(pattern.rstrip("/") + "/"):
            return True
        if _glob_re(pattern).match(path):
            return True
    return False


def _under_path(path: str, prefix: str) -> bool:
    prefix = prefix.rstrip("/")
    return path == prefix or path.startswith(prefix + "/")


def _produces_overlap(a: str, b: str) -> bool:
    """Conservative overlap test for two build.produces patterns.

    Exact equality, a literal path matched by the other side's glob
    (including ``?``), and literal-prefix compatibility between two
    globs (``build/*/out`` vs ``build/**/out`` share the ``build/``
    prefix both must match) all count as overlap. Glob-vs-glob
    intersection is undecidable in general; prefix compatibility is
    the conservative over-approximation.
    """
    if a == b:
        return True
    a_glob = any(ch in a for ch in "*?[")
    b_glob = any(ch in b for ch in "*?[")
    if not a_glob and _matches(a, [b]):
        return True
    if not b_glob and _matches(b, [a]):
        return True
    if a_glob and b_glob:
        def literal_prefix(p: str) -> str:
            cut = len(p)
            for ch in "*?[":
                idx = p.find(ch)
                if idx != -1:
                    cut = min(cut, idx)
            return p[:cut]

        def literal_final_segment(p: str) -> str:
            last = p.rsplit("/", 1)[-1]
            return "" if any(ch in last for ch in "*?[") else last

        pa, pb = literal_prefix(a), literal_prefix(b)
        if not (pa.startswith(pb) or pb.startswith(pa)):
            return False
        # Same-prefix globs with disjoint literal final segments
        # (build/*/out vs build/*/other) cannot collide.
        fa, fb = literal_final_segment(a), literal_final_segment(b)
        if fa and fb and fa != fb:
            return False
        return True
    return False


def _is_int(value: Any) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)


def _is_number(value: Any) -> bool:
    return isinstance(value, (int, float)) and not isinstance(value, bool)


def _contained(root: Path, rel: str, root_res: Path) -> bool:
    try:
        (root / rel).resolve().relative_to(root_res)
    except (OSError, ValueError):
        return False
    return True


def _files(root: Path) -> list[str]:
    try:
        out = subprocess.run(
            ["git", "-C", str(root), "ls-files", "-z",
             "--cached", "--others", "--exclude-standard"],
            check=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
        ).stdout
        if out:
            return [p.decode("utf-8") for p in out.split(b"\0") if p]
    except (OSError, subprocess.CalledProcessError):
        # Not a git checkout: fall back to walking the working tree.
        pass
    found = []
    for base, dirs, names in os.walk(root):
        dirs[:] = sorted(d for d in dirs if d not in (".git", "__pycache__"))
        for name in sorted(names):
            found.append((Path(base) / name).relative_to(root).as_posix())
    return found


def _is_test_shaped(path: str) -> bool:
    name = path.rsplit("/", 1)[-1]
    if name.endswith(("-test.sh", "-test.py", ".test.mjs", ".test.js")):
        return True
    if name.startswith("tst_") and name.endswith(".qml"):
        return True
    if re.search(r"(?:_test|-test)\.(?:c|cc|cpp|cxx|h|hh|hpp)$", name):
        return True
    return False


# --- loaders/validators ----------------------------------------------------

def load_governance(root: Path) -> tuple[Governance, list[str]]:
    errors: list[str] = []
    path = root / "governance.toml"
    gov = Governance()
    if not path.is_file():
        return gov, ["governance.toml missing"]
    try:
        raw = _load_toml(path)
    except Exception as exc:  # noqa: BLE001
        return gov, [f"governance.toml cannot be loaded: {exc}"]
    if not isinstance(raw, dict):
        return gov, ["governance.toml must be a table"]
    unknown = set(raw) - GOVERNANCE_FIELDS
    if unknown:
        errors.append(f"governance.toml: unknown fields {sorted(unknown)}")
    if not _is_int(raw.get("schema")) or raw.get("schema") != 1:
        errors.append("governance.toml: schema must be 1")
    maintainers = raw.get("maintainers", [])
    if not isinstance(maintainers, list) or not maintainers:
        errors.append("governance.toml: maintainers must be a nonempty list")
        maintainers = []
    seen = set()
    for h in maintainers:
        if not isinstance(h, str) or not GITHUB_HANDLE_RE.match(h):
            errors.append(f"governance.toml: invalid maintainer handle {h!r}")
            continue
        if h in seen:
            errors.append(f"governance.toml: duplicate maintainer {h}")
        seen.add(h)
    gov.maintainers = list(maintainers)
    owners = raw.get("owners", {})
    if not isinstance(owners, dict):
        errors.append("governance.toml: owners must be a table")
        owners = {}
    for key, value in owners.items():
        if not isinstance(key, str) or not key:
            errors.append(f"governance.toml: invalid owner key {key!r}")
            continue
        vals = value if isinstance(value, list) else [value]
        if not vals:
            errors.append(f"governance.toml: owner {key!r} has no handles")
            continue
        clean = []
        for v in vals:
            if not isinstance(v, str) or not GITHUB_HANDLE_RE.match(v):
                errors.append(f"governance.toml: owner {key!r}: invalid handle {v!r}")
                continue
            clean.append(v)
        if len(clean) != len(set(clean)):
            errors.append(f"governance.toml: owner {key!r} has duplicate handles")
        gov.owners[key] = clean
    return gov, errors


def _load_toml(path: Path) -> dict:
    import tomllib

    return tomllib.loads(path.read_text(encoding="utf-8"))


def _as_str_list(value: Any, field_name: str, errors: list[str],
                 where: str, *, allow_empty: bool = True) -> list[str]:
    if value is None:
        if allow_empty:
            return []
        errors.append(f"{where}: {field_name} is required")
        return []
    if not isinstance(value, list) or not all(isinstance(v, str) for v in value):
        errors.append(f"{where}: {field_name} must be a list of strings")
        return []
    if not allow_empty and not value:
        errors.append(f"{where}: {field_name} must not be empty")
    return list(value)


def _validate_paths(value: Any, field_name: str, where: str, errors: list[str],
                    *, allow_empty: bool = True) -> list[str]:
    raw = _as_str_list(value, field_name, errors, where, allow_empty=allow_empty)
    out = []
    for item in raw:
        norm = _norm_rel(item)
        if norm is None:
            errors.append(f"{where}: invalid path in {field_name}: {item!r}")
        else:
            out.append(norm)
    return out


def load_module(root: Path, manifest_path: Path, governance: Governance,
                errors: list[str], all_files: list[str]) -> ModuleSpec | None:
    where = manifest_path.relative_to(root).as_posix()
    try:
        raw = _load_toml(manifest_path)
    except Exception as exc:  # noqa: BLE001
        errors.append(f"{where}: cannot be loaded: {exc}")
        return None
    if not isinstance(raw, dict):
        errors.append(f"{where}: manifest must be a table")
        return None
    for key in raw:
        if key not in MODULE_FIELDS:
            errors.append(f"{where}: unknown field {key!r}")
    for req in ("schema", "id", "kind", "summary", "owner", "source", "tests"):
        if req not in raw:
            errors.append(f"{where}: missing required field {req!r}")
    if not _is_int(raw.get("schema")) or raw.get("schema") != 1:
        errors.append(f"{where}: schema must be 1")
    mid = raw.get("id", "")
    if not isinstance(mid, str) or not MODULE_ID_RE.match(mid):
        errors.append(f"{where}: invalid module id {mid!r}")
        mid = ""
    kind = raw.get("kind", "")
    if kind not in MODULE_KINDS:
        errors.append(f"{where}: invalid kind {kind!r}")
    summary = raw.get("summary", "")
    if not isinstance(summary, str) or not summary.strip():
        errors.append(f"{where}: summary must be a nonempty string")
    owner = raw.get("owner", "")
    if not isinstance(owner, str) or not owner:
        errors.append(f"{where}: owner must be a governance owner key")
        owner = ""
    elif not governance.resolve(owner):
        errors.append(f"{where}: owner {owner!r} is not defined in governance.toml [owners]")

    roots = []
    if "root" in raw:
        r = _norm_rel(raw["root"])
        if r is None:
            errors.append(f"{where}: invalid root {raw['root']!r}")
        else:
            roots.append(r)
    if "paths" in raw:
        roots.extend(_validate_paths(raw["paths"], "paths", where, errors, allow_empty=False))
    if roots and "root" in raw and "paths" in raw:
        errors.append(f"{where}: specify root or paths, not both")
    if not roots:
        errors.append(f"{where}: root or paths is required")
        roots = [""]
    for r in roots:
        full = root / r
        if not (full.is_dir() or full.is_file()):
            errors.append(f"{where}: module root does not exist: {r}")
        elif not _contained(root, r, root.resolve()):
            errors.append(f"{where}: module root escapes repository via symlink: {r}")

    api = _validate_paths(raw.get("api", []), "api", where, errors)
    uses = _as_str_list(raw.get("uses", []), "uses", where, errors)
    source = _validate_paths(raw.get("source", []), "source", where, errors, allow_empty=False)
    tests = _validate_paths(raw.get("tests", []), "tests", where, errors)
    fixtures = _validate_paths(raw.get("fixtures", []), "fixtures", where, errors)

    data_specs: list[DataSpec] = []
    raw_data = raw.get("data", [])
    if raw_data and not isinstance(raw_data, list):
        errors.append(f"{where}: data must be an array of tables")
        raw_data = []
    seen_data_ids = set()
    for i, item in enumerate(raw_data):
        if not isinstance(item, dict):
            errors.append(f"{where}: data #{i} is not a table")
            continue
        unknown = set(item) - DATA_FIELDS
        if unknown:
            errors.append(f"{where}: data #{i}: unknown fields {sorted(unknown)}")
        for req in ("id", "paths", "loader"):
            if req not in item:
                errors.append(f"{where}: data #{i}: missing {req!r}")
        did = item.get("id", "")
        if not isinstance(did, str) or not SIMPLE_ID_RE.match(did):
            errors.append(f"{where}: data #{i}: invalid id {did!r}")
            did = ""
        if did in seen_data_ids:
            errors.append(f"{where}: duplicate data id {did!r}")
        seen_data_ids.add(did)
        paths = _validate_paths(item.get("paths"), f"data.{did}.paths", where, errors,
                                allow_empty=False)
        loader = item.get("loader", "")
        if not isinstance(loader, str) or not LOADER_RE.match(loader):
            errors.append(f"{where}: data {did!r}: invalid loader {loader!r}")
            loader = ""
        allowed = item.get("allowed_args", [])
        if not isinstance(allowed, list) or not all(isinstance(a, str) for a in allowed):
            errors.append(f"{where}: data {did!r}: allowed_args must be a list of strings")
            allowed = []
        data_specs.append(DataSpec(did, paths, loader, list(allowed)))

    build: BuildSpec | None = None
    raw_build = raw.get("build")
    if raw_build is not None:
        if not isinstance(raw_build, dict):
            errors.append(f"{where}: build must be a table")
        else:
            unknown = set(raw_build) - BUILD_FIELDS
            if unknown:
                errors.append(f"{where}: build: unknown fields {sorted(unknown)}")
            builder = raw_build.get("builder", "make")
            if builder not in ("make", "cmake"):
                errors.append(f"{where}: unsupported builder {builder!r} (make or cmake)")
            comp = _norm_rel(raw_build.get("component", ""))
            if comp is None:
                errors.append(f"{where}: build.component must be a repository-relative path")
                comp = ""
            elif not (root / comp).is_dir():
                errors.append(f"{where}: build.component does not exist: {comp}")
            elif builder == "make" and not (root / comp / "Makefile").is_file():
                errors.append(f"{where}: build.component has no Makefile: {comp}")
            elif builder == "cmake" and not (root / comp / "CMakeLists.txt").is_file():
                errors.append(f"{where}: build.component has no CMakeLists.txt: {comp}")
            env_var = raw_build.get("env_var", "")
            if env_var and (not isinstance(env_var, str) or not ENV_VAR_RE.match(env_var)):
                errors.append(f"{where}: build.env_var invalid {env_var!r}")
            entry = raw_build.get("entry_env_var", "")
            if entry and (not isinstance(entry, str) or not ENV_VAR_RE.match(entry)):
                errors.append(f"{where}: build.entry_env_var invalid {entry!r}")
            produces = _as_str_list(raw_build.get("produces", []), "build.produces", where, errors)
            for prod in produces:
                if (prod.startswith("/") or "\\" in prod
                        or any(part == ".." for part in PurePosixPath(prod).parts)):
                    errors.append(f"{where}: build.produces has unsafe path {prod!r}")
            make_targets = _as_str_list(raw_build.get("make_targets", []),
                                        "build.make_targets", where, errors)
            for mt in make_targets:
                if (mt.startswith("/") or "\\" in mt
                        or any(part == ".." for part in PurePosixPath(mt).parts)):
                    errors.append(f"{where}: build.make_targets has unsafe path {mt!r}")
            make_vars_raw = raw_build.get("make_vars", {})
            if not isinstance(make_vars_raw, dict):
                errors.append(f"{where}: build.make_vars must be a table")
                make_vars_raw = {}
            make_vars: dict[str, str] = {}
            for k, v in make_vars_raw.items():
                if not isinstance(k, str) or not isinstance(v, str):
                    errors.append(f"{where}: build.make_vars must map strings to strings")
                    continue
                make_vars[k] = v
            cmake_targets = _as_str_list(raw_build.get("cmake_targets", []),
                                         "build.cmake_targets", where, errors)
            if builder == "cmake" and (make_targets or make_vars): errors.append(f"{where}: build.make_targets/make_vars are invalid with builder cmake")
            if builder == "make" and cmake_targets:
                errors.append(f"{where}: build.cmake_targets is invalid with builder make")
            output_env_raw = raw_build.get("output_env", {})
            if not isinstance(output_env_raw, dict):
                errors.append(f"{where}: build.output_env must be a table")
                output_env_raw = {}
            output_env: dict[str, str] = {}
            for k, v in output_env_raw.items():
                if not isinstance(k, str) or not ENV_VAR_RE.match(k):
                    errors.append(f"{where}: build.output_env invalid key {k!r}")
                # Exact entry or glob match only: _matches' directory-prefix
                # rule would let a value naming a subpath of a produces
                # directory pass as "in produces".
                if not isinstance(v, str) or not any(
                    v == prod or _glob_re(prod).match(v) for prod in produces
                ):
                    errors.append(
                        f"{where}: build.output_env {k!r} names {v!r}, not in produces"
                    )
                output_env[str(k)] = str(v)
            build = BuildSpec(
                builder=builder, component=comp, env_var=env_var,
                entry_env_var=entry, produces=produces,
                make_targets=make_targets, make_vars=make_vars,
                cmake_targets=cmake_targets,
                output_env=output_env,
                description=str(raw_build.get("description", "")),
            )

    targets: list[TargetSpec] = []
    raw_targets = raw.get("target", [])
    if raw_targets and not isinstance(raw_targets, list):
        errors.append(f"{where}: target must be an array of tables")
        raw_targets = []
    for i, item in enumerate(raw_targets):
        if not isinstance(item, dict):
            errors.append(f"{where}: target #{i} is not a table")
            continue
        unknown = set(item) - TARGET_FIELDS
        if unknown:
            errors.append(f"{where}: target #{i}: unknown fields {sorted(unknown)}")
        tid = item.get("id", "")
        if not isinstance(tid, str) or not TARGET_ID_RE.match(tid):
            errors.append(f"{where}: target #{i}: missing/invalid id {tid!r}")
            continue
        file_rel = _norm_rel(item.get("file", ""))
        if file_rel is None:
            errors.append(f"{where}: target {tid!r}: missing/invalid file")
            file_rel = ""
        level = item.get("level", "")
        plane = item.get("plane", "")
        adapter = item.get("adapter", "")
        if level not in LEVELS:
            errors.append(f"{where}: target {tid!r}: invalid level {level!r}")
        if plane not in PLANES:
            errors.append(f"{where}: target {tid!r}: invalid plane {plane!r}")
        if adapter not in ADAPTERS:
            errors.append(f"{where}: target {tid!r}: invalid adapter {adapter!r}")
        if plane == "policy" and level != "policy":
            errors.append(f"{where}: target {tid!r}: policy plane requires level 'policy'")
        if level == "policy" and plane != "policy":
            errors.append(f"{where}: target {tid!r}: level 'policy' requires plane 'policy'")
        if level == "policy" and (not item.get("scope") or not item.get("non_vacuity")):
            errors.append(f"{where}: target {tid!r}: policy target requires scope and non_vacuity")
        if level == "integration" and not (item.get("modules") or item.get("uses-modules")):
            errors.append(f"{where}: target {tid!r}: integration requires modules/uses-modules")
        if level == "package" and not item.get("scenario"):
            errors.append(f"{where}: target {tid!r}: package requires scenario")
        if level == "session" and not item.get("vm_profile"):
            errors.append(f"{where}: target {tid!r}: session requires vm_profile")
        # target id: module-id prefix + level + name
        prefix = f"{mid}/" if mid else ""
        expected = f"{prefix}{level}/" if level else prefix
        if tid and (not tid.startswith(expected) or len(tid) <= len(expected)):
            errors.append(
                f"{where}: target id {tid!r} must start with {expected!r} plus a name"
            )
        # target owner override resolves in governance
        if "owner" in item:
            t_owner = item.get("owner", "")
            if not isinstance(t_owner, str) or not t_owner or not governance.resolve(t_owner):
                errors.append(
                    f"{where}: target {tid!r}: owner {t_owner!r} is not defined in governance.toml [owners]"
                )
        # env key validation
        env_raw = item.get("env", {})
        if env_raw is not None:
            if not isinstance(env_raw, dict):
                errors.append(f"{where}: target {tid!r}: env must be a table")
            else:
                for k in env_raw:
                    if not isinstance(k, str) or not k:
                        errors.append(f"{where}: target {tid!r}: invalid env key {k!r}")
                    elif k in FROZEN_ENV_WORDS or k.startswith(FROZEN_ENV_PREFIXES):
                        errors.append(f"{where}: target {tid!r}: forbidden env key {k!r}")
        # types for optional scalar/list fields
        for lf in ("modules", "uses-modules", "artifacts", "needs", "args", "services",
                   "capabilities", "profiles"):
            if lf in item:
                _as_str_list(item[lf], lf, errors, f"{where}: target {tid!r}")
        for nf in ("exclusive", "manual"):
            if nf in item and not isinstance(item[nf], bool):
                errors.append(f"{where}: target {tid!r}: {nf} must be bool")
        if "weight" in item and (not _is_int(item["weight"]) or item["weight"] < 1):
            errors.append(f"{where}: target {tid!r}: weight must be a positive integer")
        for nf in ("deadline_s", "initial_estimate_s"):
            if nf in item and (not _is_number(item[nf])
                              or not math.isfinite(item[nf]) or item[nf] <= 0):
                errors.append(f"{where}: target {tid!r}: {nf} must be a positive number")
        if "profiles" in item:
            plist = item.get("profiles", [])
            if isinstance(plist, list) and not plist:
                errors.append(f"{where}: target {tid!r}: profiles must not be empty")
            elif isinstance(plist, list):
                for p in plist:
                    if p not in PROFILES:
                        errors.append(f"{where}: target {tid!r}: unknown profile {p!r}")
        targets.append(TargetSpec(tid, file_rel, level, plane, adapter, dict(item)))

    return ModuleSpec(
        path=where, root=roots[0], id=mid, kind=kind, paths=roots,
        summary=summary, owner=owner, api=api, uses=uses, source=source,
        data=data_specs, tests=tests, fixtures=fixtures, build=build,
        targets=targets, description=str(raw.get("description", "")),
    )


def validate_repo(root: Path) -> tuple[list[ModuleSpec], Governance, dict, list[str]]:
    errors: list[str] = []
    governance, gerrs = load_governance(root)
    errors.extend(gerrs)
    all_files = _files(root)
    manifest_paths = sorted(root / rel for rel in all_files
                            if rel == "module.toml" or rel.endswith("/module.toml"))
    modules: list[ModuleSpec] = []
    seen_ids: dict[str, str] = {}
    for mp in manifest_paths:
        mod = load_module(root, mp, governance, errors, all_files)
        if mod is None:
            continue
        if mod.id in seen_ids:
            errors.append(f"duplicate module id {mod.id!r}: {seen_ids[mod.id]} and {mod.path}")
        seen_ids[mod.id] = mod.path
        modules.append(mod)

    # module root overlap
    for i, a in enumerate(modules):
        for b in modules[i + 1:]:
            for ra in a.paths:
                for rb in b.paths:
                    if ra == rb or ra.startswith(rb + "/") or rb.startswith(ra + "/"):
                        errors.append(
                            f"overlapping module roots: {a.id} {ra} and {b.id} {rb}"
                        )

    by_id = {m.id: m for m in modules if m.id}
    # uses references + cycles
    for m in modules:
        for u in m.uses:
            if u not in by_id:
                errors.append(f"{m.path}: unknown uses module {u!r}")
        if m.id and m.id in m.uses:
            errors.append(f"{m.path}: module uses itself")

    def cycle(nid: str, trail: list[str]) -> None:
        if nid in trail:
            errors.append("module uses cycle: " + " -> ".join(trail + [nid]))
            return
        mod = by_id.get(nid)
        if not mod:
            return
        for u in mod.uses:
            if u in by_id:
                cycle(u, trail + [nid])

    for m in modules:
        if m.id:
            cycle(m.id, [])

    # targets globally unique; role/test discovery validation per module
    target_ids: dict[str, str] = {}
    for m in modules:
        for t in m.targets:
            if t.id in target_ids:
                errors.append(f"duplicate target id {t.id!r}: {target_ids[t.id]} and {m.path}")
            target_ids[t.id] = m.path

    # artifact ids are module ids with a build declaration
    artifact_ids = {m.id for m in modules if m.build}
    # target needs references and dependency cycles
    needs_graph = {}
    for m in modules:
        for t in m.targets:
            needs = t.raw.get("needs", [])
            if isinstance(needs, list):
                needs_graph[t.id] = list(needs)
            for dep in needs_graph.get(t.id, []):
                if dep not in target_ids:
                    errors.append(f"{m.path}: target {t.id!r}: unknown needs target {dep!r}")
            arts = t.raw.get("artifacts", [])
            if isinstance(arts, list):
                for a in arts:
                    if a not in artifact_ids:
                        errors.append(f"{m.path}: target {t.id!r}: unknown artifact {a!r}")
    state = {}
    def dep_cycle(nid, trail):
        if state.get(nid) == 2:
            return
        if state.get(nid) == 1:
            errors.append("target needs cycle: " + " -> ".join(trail + [nid]))
            return
        state[nid] = 1
        for dep in needs_graph.get(nid, []):
            if dep in needs_graph:
                dep_cycle(dep, trail + [nid])
        state[nid] = 2
    for tid in needs_graph:
        dep_cycle(tid, [])

    # file roles and test discovery
    governance_owner = governance
    root_res = root.resolve()
    role_claims: dict[str, list[tuple[str, str]]] = {}
    for m in modules:
        where = m.path
        if m.kind != "bucket":
            for role_name, entries in (("source", m.source), ("api", m.api),
                                       ("fixtures", m.fixtures),
                                       ("data", [p for d in m.data for p in d.paths])):
                for entry in entries:
                    if not any(_under_path(entry, r) for r in m.paths):
                        errors.append(
                            f"{where}: {role_name} path {entry!r} is outside module roots"
                        )
        # api subset of source: every published path is within the module
        # roots and every matched file is claimed as source.
        for ap in m.api:
            if not any(_under_path(ap, r) for r in m.paths):
                errors.append(f"{where}: api {ap!r} is outside module roots")
            api_files = [f for f in all_files if _matches(f, [ap])]
            if not api_files:
                errors.append(f"{where}: api {ap!r} matches no tracked files")
            uncovered = [f for f in api_files if not _matches(f, m.source)]
            if uncovered:
                errors.append(
                    f"{where}: api {ap!r} is not covered by source globs: {uncovered[0]}"
                )
        # fixture/source/data/tests role overlap and symlink containment
        declared_target_files = {t.file for t in m.targets if t.file}
        for f in all_files:
            src = _matches(f, m.source)
            fixture = _matches(f, m.fixtures)
            data = any(_matches(f, d.paths) for d in m.data)
            tests = _matches(f, m.tests)
            api_hit = _matches(f, m.api)
            if (src or fixture or data or tests or api_hit) and not _contained(root, f, root_res):
                errors.append(f"{where}: path escapes repository via symlink: {f}")
            for role_name, hit in (("source", src), ("api", api_hit),
                                   ("fixtures", fixture), ("data", data)):
                if hit:
                    role_claims.setdefault(f, []).append((m.id, role_name))
            if fixture and (src or data or tests):
                errors.append(f"{where}: fixture overlaps source/data/tests role: {f}")
            if src and (data or tests):
                errors.append(f"{where}: source overlaps data/tests role: {f}")
            if data and tests:
                errors.append(f"{where}: data overlaps tests role: {f}")
            # Completeness: an unclaimed scannable file under the module
            # roots would escape both role validation and the dependency
            # scanner (which only reads source-claimed files).
            if (m.kind != "bucket" and f.endswith(SCAN_SOURCE_EXTS)
                    and "/tests/" not in f and not f.startswith("tests/")
                    and not (src or fixture or data or tests or api_hit)
                    and f not in declared_target_files
                    and any(_under_path(f, r) for r in m.paths)):
                errors.append(
                    f"{where}: scannable file under module roots is not "
                    f"claimed by any role: {f}")
        # test-shaped discovery under module tests roots
        declared_files = {t.file for t in m.targets if t.file}
        for t in m.targets:
            if not t.file:
                continue
            tpath = root / t.file
            if not tpath.is_file():
                errors.append(f"{where}: target {t.id!r}: file does not exist: {t.file}")
            else:
                try:
                    tpath.resolve().relative_to(root.resolve())
                except ValueError:
                    errors.append(f"{where}: target {t.id!r}: file escapes repository: {t.file}")
            if m.tests and not _matches(t.file, m.tests):
                errors.append(f"{where}: target {t.id!r}: file {t.file} is outside module tests globs")
        module_files = [f for f in all_files if _matches(f, m.source)]
        test_shape_candidates = set(f for f in all_files if _matches(f, m.tests))
        test_shape_candidates.update(module_files)
        for f in sorted(test_shape_candidates):
            if _matches(f, m.fixtures):
                continue
            if _is_test_shaped(f):
                if f not in declared_files:
                    errors.append(f"{where}: undeclared test-shaped file: {f}")
        # data paths must have real files and loader module known
        for d in m.data:
            matched = [f for f in all_files if _matches(f, d.paths)]
            if not matched:
                errors.append(f"{where}: data {d.id!r}: paths match no files")
            root_res = root.resolve()
            for f in matched:
                try:
                    (root / f).resolve().relative_to(root_res)
                except ValueError:
                    errors.append(f"{where}: data {d.id!r}: path escapes repository via symlink: {f}")
            if d.loader:
                loader_mod = d.loader.split(":", 1)[0]
                if loader_mod not in by_id and loader_mod != m.id:
                    errors.append(
                        f"{where}: data {d.id!r}: loader module {loader_mod!r} unknown"
                    )
                elif loader_mod != m.id and loader_mod not in m.uses:
                    errors.append(
                        f"{where}: data {d.id!r}: loader module {loader_mod!r} not in uses"
                    )

    # cross-module role disjointness: one tracked file cannot be claimed by
    # two modules in source/api/fixtures/data roles (shared test wrappers in
    # the tests role are allowed).
    for f, claims in sorted(role_claims.items()):
        owners = sorted({mid for mid, _ in claims})
        if len(owners) > 1:
            errors.append(
                f"cross-module role overlap: {f}: "
                + ", ".join(f"{mid}({role})" for mid, role in sorted(claims))
            )

    # build produces: glob syntax, no overlap with another module's
    # source/data/produces, and valid output_env coverage.
    produces_by_mod: list[tuple[str, str]] = []
    for m in modules:
        if not m.build:
            continue
        for prod in m.build.produces:
            norm = _norm_rel(prod)
            if norm is None or "[" in prod or "]" in prod or "{" in prod:
                errors.append(f"{m.path}: build.produces has invalid path/glob {prod!r}")
                continue
            if norm != prod:
                errors.append(f"{m.path}: build.produces must be repository-relative: {prod!r}")
        for prod in m.build.produces:
            for other in modules:
                if other.id == m.id:
                    continue
                hits = [f for f in all_files
                        if _matches(f, [prod])
                        and (_matches(f, other.source)
                             or any(_matches(f, d.paths) for d in other.data))]
                if hits:
                    errors.append(
                        f"{m.path}: build.produces {prod!r} overlaps {other.id} "
                        f"source/data ({hits[0]})"
                    )
                    break
        for prod in m.build.produces:
            produces_by_mod.append((m.id, prod))
    for i, (mid, prod) in enumerate(produces_by_mod):
        for oid, oprod in produces_by_mod[i + 1:]:
            if mid == oid:
                continue
            overlap = _produces_overlap(prod, oprod)
            if overlap:
                errors.append(
                    f"build.produces overlap between {mid} ({prod!r}) and "
                    f"{oid} ({oprod!r})"
                )

    # duplicate build env vars across modules, output env collisions
    env_vars: dict[str, str] = {}
    for m in modules:
        if not m.build:
            continue
        for var in (m.build.env_var, m.build.entry_env_var):
            if not var:
                continue
            if var in env_vars:
                errors.append(f"duplicate build env var {var!r}: {env_vars[var]} and {m.id}")
            env_vars[var] = m.id
        for var in m.build.output_env:
            if var in env_vars:
                errors.append(f"duplicate build env var {var!r}: {env_vars[var]} and {m.id}")
            env_vars[var] = m.id

    # retirement and move lineage ledger
    retired_ids: set[tuple[str, str]] = set()
    retired_successors: dict[str, list[str]] = {}
    policy_ids: set[str] = set()
    registry_path = root / "tools/checks/registry.toml"
    if registry_path.is_file():
        try:
            registry = _load_toml(registry_path)
            for entry in registry.get("check", []) if isinstance(registry, dict) else []:
                if isinstance(entry, dict) and isinstance(entry.get("id"), str):
                    policy_ids.add(entry["id"])
        except Exception:  # noqa: BLE001 - registry validation belongs to harness
            policy_ids = set()
    retirement_path = root / "tests/retirement.toml"
    if retirement_path.is_file():
        try:
            ret = _load_toml(retirement_path)
        except Exception as exc:  # noqa: BLE001
            errors.append(f"tests/retirement.toml cannot be loaded: {exc}")
            ret = {}
        if not isinstance(ret, dict):
            errors.append("tests/retirement.toml must be a table")
            ret = {}
        unknown = set(ret) - RETIREMENT_FIELDS
        if unknown:
            errors.append(f"tests/retirement.toml: unknown fields {sorted(unknown)}")
        if not _is_int(ret.get("schema")) or ret.get("schema") != 1:
            errors.append("tests/retirement.toml: schema must be 1")
        raw_retired = ret.get("retired", [])
        if not isinstance(raw_retired, list):
            errors.append("tests/retirement.toml: retired must be an array of tables")
            raw_retired = []
        seen_ret = set()
        for i, item in enumerate(raw_retired):
            if not isinstance(item, dict):
                errors.append(f"tests/retirement.toml: retired #{i} not a table")
                continue
            unknown = set(item) - RETIRED_FIELDS
            if unknown:
                errors.append(f"tests/retirement.toml: retired #{i}: unknown fields {sorted(unknown)}")
            missing = [k for k in ("kind", "id", "owner", "reason", "successors", "removed_at")
                       if k not in item]
            if missing:
                errors.append(f"tests/retirement.toml: retired #{i}: missing {sorted(missing)}")
                continue
            kind = item.get("kind")
            if kind not in ("target", "case"):
                errors.append(f"tests/retirement.toml: retired #{i}: invalid kind {kind!r}")
            rid = item.get("id")
            if not isinstance(rid, str) or not TARGET_ID_RE.match(rid):
                errors.append(f"tests/retirement.toml: retired #{i}: invalid id {rid!r}")
                continue
            key = (str(kind), rid)
            if key in seen_ret:
                errors.append(f"tests/retirement.toml: duplicate retired id {key}")
            seen_ret.add(key)
            retired_ids.add(key)
            owner = item.get("owner")
            if not isinstance(owner, str) or not (
                governance_owner.resolve(owner) or owner in governance_owner.maintainers
            ):
                errors.append(f"tests/retirement.toml: retired {rid!r}: unknown owner {owner!r}")
            successors = item.get("successors", [])
            if not isinstance(successors, list) or not all(isinstance(s, str) for s in successors):
                errors.append(f"tests/retirement.toml: retired {rid!r}: successors must be string list")
                successors = []
            if not successors and not item.get("no_successor_reason"):
                errors.append(
                    f"tests/retirement.toml: retired {rid!r}: empty successors requires no_successor_reason"
                )
            for s in successors:
                if not TARGET_ID_RE.match(s) and s not in policy_ids:
                    errors.append(
                        f"tests/retirement.toml: retired {rid!r}: invalid successor id {s!r}"
                    )
            if kind == "target":
                retired_successors[rid] = list(successors)
            try:
                moved_date = datetime.date.fromisoformat(str(item.get("removed_at")))
                if moved_date > datetime.date.today():
                    errors.append(f"tests/retirement.toml: retired {rid!r}: removed_at is in the future")
            except ValueError:
                errors.append(f"tests/retirement.toml: retired {rid!r}: invalid removed_at date")

        # Successor references must resolve to a live target, a registered
        # policy check, or another retired entry whose chain terminates.
        if retired_successors:
            resolved: dict[str, str] = {}

            def resolve_successor(sid: str) -> str:
                # Iterative DFS: a long successor chain must produce a
                # validation error, not a RecursionError traceback.
                if sid in target_ids or sid in policy_ids:
                    return "ok"
                if sid not in retired_successors:
                    return f"unknown successor {sid!r}"
                if sid in resolved:
                    return resolved[sid]
                stack = [sid]
                visiting = {sid}
                iterators = [iter(retired_successors.get(sid, []))]
                result = "ok"
                while stack and result == "ok":
                    advanced = False
                    for nxt in iterators[-1]:
                        if nxt in target_ids or nxt in policy_ids:
                            continue
                        if nxt not in retired_successors:
                            result = f"unknown successor {nxt!r}"
                            break
                        if nxt in visiting:
                            result = f"successor cycle at {nxt!r}"
                            break
                        if nxt in resolved:
                            if resolved[nxt] != "ok":
                                result = resolved[nxt]
                                break
                            continue
                        stack.append(nxt)
                        visiting.add(nxt)
                        iterators.append(iter(retired_successors.get(nxt, [])))
                        advanced = True
                        break
                    if result != "ok":
                        break
                    if not advanced:
                        finished = stack.pop()
                        iterators.pop()
                        visiting.discard(finished)
                        resolved[finished] = "ok"
                if result != "ok":
                    for node in stack:
                        resolved[node] = result
                return result

            for rid, successors in sorted(retired_successors.items()):
                for s in successors:
                    outcome = resolve_successor(s)
                    if outcome != "ok":
                        errors.append(
                            f"tests/retirement.toml: retired {rid!r}: {outcome}"
                        )

        raw_moved = ret.get("moved", [])
        if not isinstance(raw_moved, list):
            errors.append("tests/retirement.toml: moved must be an array of tables")
            raw_moved = []
        seen_moved: set[tuple[str, str]] = set()
        moved_edges: list[tuple[str, str, list[str]]] = []
        moved_target_sources: set[str] = set()
        moved_module_sources: set[str] = set()
        for i, item in enumerate(raw_moved):
            if not isinstance(item, dict):
                errors.append(f"tests/retirement.toml: moved #{i} not a table")
                continue
            unknown = set(item) - MOVED_FIELDS
            if unknown:
                errors.append(f"tests/retirement.toml: moved #{i}: unknown fields {sorted(unknown)}")
            missing = [k for k in ("kind", "from", "to", "owner", "reason", "moved_at")
                       if k not in item]
            if missing:
                errors.append(f"tests/retirement.toml: moved #{i}: missing {sorted(missing)}")
                continue
            kind = item.get("kind")
            if kind not in ("module", "target", "file"):
                errors.append(f"tests/retirement.toml: moved #{i}: invalid kind {kind!r}")
                continue
            src = item.get("from")
            if kind == "file":
                src_norm = _norm_rel(src)
                if src_norm is None:
                    errors.append(f"tests/retirement.toml: moved #{i}: invalid from {src!r}")
                    continue
            else:
                src_norm = src if isinstance(src, str) else ""
                id_re = MODULE_ID_RE if kind == "module" else TARGET_ID_RE
                if not id_re.match(src_norm):
                    errors.append(f"tests/retirement.toml: moved #{i}: invalid from {src!r}")
                    continue
            dests = item.get("to")
            if not isinstance(dests, list) or not dests or not all(isinstance(d, str) for d in dests):
                errors.append(f"tests/retirement.toml: moved #{i}: to must be a nonempty string list")
                continue
            if kind in ("module", "target") and len(dests) != 1:
                errors.append(f"tests/retirement.toml: moved #{i}: {kind} move needs one destination")
                continue
            dest_norms: list[str] = []
            bad_dest = False
            dest_re = MODULE_ID_RE if kind == "module" else TARGET_ID_RE
            for dest in dests:
                dn = _norm_rel(dest) if kind == "file" else dest
                if dn is None or (kind != "file" and not dest_re.match(dn)):
                    errors.append(f"tests/retirement.toml: moved #{i}: invalid to {dest!r}")
                    bad_dest = True
                    break
                dest_norms.append(dn)
            if bad_dest:
                continue
            key = (kind, src_norm)
            if key in seen_moved:
                errors.append(f"tests/retirement.toml: duplicate moved {key}")
            seen_moved.add(key)
            if kind == "target":
                moved_target_sources.add(src_norm)
            elif kind == "module":
                moved_module_sources.add(src_norm)
            owner = item.get("owner")
            if not isinstance(owner, str) or not (
                governance_owner.resolve(owner) or owner in governance_owner.maintainers
            ):
                errors.append(f"tests/retirement.toml: moved {src_norm!r}: unknown owner {owner!r}")
            if not isinstance(item.get("reason"), str) or not item["reason"].strip():
                errors.append(f"tests/retirement.toml: moved {src_norm!r}: reason must be nonempty")
            try:
                moved_on = datetime.date.fromisoformat(str(item.get("moved_at")))
                if moved_on > datetime.date.today():
                    errors.append(f"tests/retirement.toml: moved {src_norm!r}: moved_at is in the future")
            except ValueError:
                errors.append(f"tests/retirement.toml: moved {src_norm!r}: invalid moved_at date")
            moved_edges.append((kind, src_norm, dest_norms))

        # Moved lineage: from must be gone, destinations must exist and (for
        # files) be source-owned; chains and cycles are validated per kind.
        for kind, src_norm, dest_norms in moved_edges:
            if kind == "file":
                if src_norm in all_files:
                    errors.append(f"tests/retirement.toml: moved file source still exists: {src_norm}")
                for dest in dest_norms:
                    if dest == src_norm:
                        errors.append(f"tests/retirement.toml: moved file {src_norm!r} maps to itself")
                    elif dest not in all_files and (kind, dest) not in seen_moved:
                        errors.append(
                            f"tests/retirement.toml: moved file destination missing: {dest}"
                        )
                    elif dest in all_files and not any(_matches(dest, m.source) for m in modules):
                        errors.append(
                            f"tests/retirement.toml: moved file destination not source-owned: {dest}"
                        )
            elif kind == "module":
                if src_norm in by_id:
                    errors.append(f"tests/retirement.toml: moved module still exists: {src_norm}")
                for dest in dest_norms:
                    if dest not in by_id and (kind, dest) not in seen_moved:
                        errors.append(f"tests/retirement.toml: moved module destination missing: {dest}")
            elif kind == "target":
                if src_norm in target_ids:
                    errors.append(f"tests/retirement.toml: moved target still exists: {src_norm}")
                for dest in dest_norms:
                    if dest not in target_ids and (kind, dest) not in seen_moved:
                        errors.append(f"tests/retirement.toml: moved target destination missing: {dest}")
            if src_norm in dest_norms:
                errors.append(f"tests/retirement.toml: moved {kind} {src_norm!r} maps to itself")
        for kind in ("module", "target", "file"):
            graph = {src: [d for d in dests] for k, src, dests in moved_edges if k == kind}
            state: dict[str, int] = {}

            def walk(start: str) -> None:
                # Iterative DFS with the same gray/black cycle reporting
                # as the recursive form, without recursion-depth limits.
                if state.get(start) == 2:
                    return
                stack = [start]
                trail = [start]
                positions = {start: 0}
                state[start] = 1
                while stack:
                    node = stack[-1]
                    idx = positions[node]
                    children = graph.get(node, [])
                    if idx >= len(children):
                        state[node] = 2
                        stack.pop()
                        trail.pop()
                        continue
                    positions[node] = idx + 1
                    nxt = children[idx]
                    if state.get(nxt) == 2:
                        continue
                    if state.get(nxt) == 1:
                        errors.append(
                            "tests/retirement.toml: moved cycle: "
                            + " -> ".join(trail + [nxt]))
                        continue
                    state[nxt] = 1
                    stack.append(nxt)
                    trail.append(nxt)
                    positions[nxt] = 0

            for node in sorted(graph):
                walk(node)

    for tid in target_ids:
        if ("target", tid) in retired_ids:
            errors.append(f"target id {tid!r} is retired and cannot be reused")
        if tid in moved_target_sources:
            errors.append(f"target id {tid!r} was moved and cannot be reused")
    for mid in by_id:
        if mid in moved_module_sources:
            errors.append(f"module id {mid!r} was moved and cannot be reused")
    for old_mod in sorted(moved_module_sources):
        prefix = old_mod + "/"
        stale = sorted(tid for tid in target_ids if tid.startswith(prefix))
        if stale:
            errors.append(
                f"moved module {old_mod!r} still has live target ids: {stale[0]}"
            )

    plan = _make_plan(modules, governance)
    return modules, governance, plan, errors


def _derive_profiles(level: str, plane: str, adapter: str) -> list[str]:
    if plane == "policy":
        return ["checks", "all"]
    if level == "package":
        return ["package", "all"]
    if level == "session":
        return ["session", "compositor", "all"]
    if level == "benchmark":
        return ["benchmark"]
    if level == "runner":
        return ["headless", "all"]
    return ["headless", "all"]


def _derive_category(level: str, plane: str, adapter: str) -> str:
    if plane == "policy":
        return "policy"
    if level == "unit":
        return {
            "node-vm": "js-unit",
            "native-unit": "native-unit",
            "qml-component": "qml-headless",
            "qmltestrunner": "qml-headless",
        }.get(adapter, "unit")
    if level == "component":
        return "qml-headless"
    if level == "contract":
        return "native-integration" if adapter in (
            "native-contract", "native-integration", "qml-component"
        ) else "cli"
    if level == "integration":
        return "integration"
    if level == "package":
        return "package"
    if level == "session":
        return "compositor"
    if level == "runner":
        return "runner"
    if level == "benchmark":
        return "benchmark"
    return level


def _make_plan(modules: list[ModuleSpec], governance: Governance) -> dict:
    targets = []
    for m in modules:
        for t in m.targets:
            overrides = t.raw
            level = t.level
            plane = t.plane
            explicit_profiles = overrides.get("profiles")
            profiles = (explicit_profiles
                        if isinstance(explicit_profiles, list) and explicit_profiles
                        else _derive_profiles(level, plane, t.adapter))
            owner_key = overrides.get("owner", m.owner)
            targets.append({
                "id": t.id,
                "file": t.file,
                "module": m.id,
                "level": level,
                "plane": plane,
                "adapter": t.adapter,
                "category": _derive_category(level, plane, t.adapter),
                "profiles": profiles,
                "owner": owner_key,
                "owner_handles": governance.resolve(owner_key),
                "artifacts": overrides.get("artifacts", []),
                "needs": overrides.get("needs", []),
                "modules": overrides.get("modules", []),
                "uses-modules": overrides.get("uses-modules", []),
                "args": overrides.get("args", []),
                "services": overrides.get("services", []),
                "capabilities": overrides.get("capabilities", []),
                "exclusive": bool(overrides.get("exclusive", False)),
                "weight": int(overrides.get("weight", 1)),
                "manual": bool(overrides.get("manual", False)),
                "deadline_s": overrides.get("deadline_s"),
                "initial_estimate_s": overrides.get("initial_estimate_s"),
                "env": overrides.get("env", {}),
                "scope": overrides.get("scope"),
                "non_vacuity": overrides.get("non_vacuity"),
                "scenario": overrides.get("scenario"),
                "vm_profile": overrides.get("vm_profile"),
                "discovery": overrides.get("discovery"),
            })
    targets.sort(key=lambda x: x["id"])
    plan = {
        "schema": 1,
        "interface_version": 1,
        "governance": {
            "maintainers": governance.maintainers,
            "owners": governance.owners,
        },
        "module_targets": [
            {
                "id": m.id, "path": m.path, "root": m.root, "paths": m.paths,
                "kind": m.kind, "owner": m.owner, "uses": m.uses, "api": m.api,
                "build": None if not m.build else {
                    "builder": m.build.builder,
                    "component": m.build.component,
                    "produces": m.build.produces,
                    "env_var": m.build.env_var,
                    "entry_env_var": m.build.entry_env_var,
                    "make_targets": m.build.make_targets,
                    "make_vars": m.build.make_vars,
                    "cmake_targets": m.build.cmake_targets,
                    "output_env": m.build.output_env,
                },
            }
            for m in sorted(modules, key=lambda x: x.id)
        ],
        "targets": targets,
    }
    canonical = json.dumps(plan, sort_keys=True, separators=(",", ":"))
    plan["digest"] = hashlib.sha256(canonical.encode("utf-8")).hexdigest()
    return plan


# --- CODEOWNERS generation -------------------------------------------------

_P = ownership_mod.PATHS
_BUCKET_CODEOWNERS = {
    "repo-build": ["/Makefile", "/*.mk", "/src/build/"],
    "ci": ["/.github/", "/ci/"],
    "docs": ["/docs/", "/mkdocs.yml", "/src/ARCHITECTURE.md",
             "/AGENTS.md", "/.agents/"],
    "governance-docs": ["/specs/"],
    "packaging": ["/install.sh", "/packaging/",
                  *[f"/{_P['DATA_SYSTEM']}/{s}" for s in ("extras/", "install/")], f"/{_P['DATA_SKEL']}/applications/"],
    "data-defaults": ["/migrations/", *[f"/{_P[k]}/" for k in ("DATA_HYPR", "DATA_TEMPLATES")],
                      f"/{_P['DATA_SKEL']}/config/",
                      *[f"/{_P['DATA_SYSTEM']}/{s}" for s in ("uwsm/", "hooks/", "systemd/", "banner.txt")]],
    "commands-legacy": [f"/{_P['COMMANDS_LEGACY']}/", f"/{_P['DATA_SYSTEM']}/awk/"],
    "themes": [f"/{_P['THEMES']}/"],
    "top-tests": ["/tests/integration/", "/tests/package/", "/tests/session/"],
    "test-infrastructure": [
        "/tools/", "/tests/shell/", "/tests/benchmarks/",
        "/tests/shell/runner/", "/tests/shell/selftests/",
        "/tests/shell/lib/", "/tests/shell/wrappers/",
        "/tests/template-engine.sh", "/tests/retirement.toml", "/governance.toml",
    ],
    # root-files are emitted as explicit tracked paths (see below)
    "root-files": [],
}
# Last matching pattern wins in CODEOWNERS. Emit broader buckets first and
# the specific test-infrastructure patterns after /tests/shell/.
_BUCKET_ORDER = ["repo-build", "ci", "docs", "governance-docs", "data-defaults",
                 "packaging", "commands-legacy", "themes", "top-tests",
                 "test-infrastructure", "root-files"]


def generate_codeowners(root: Path, modules: list[ModuleSpec],
                        governance: Governance) -> tuple[str | None, list[str]]:
    """Generate deterministic CODEOWNERS; return (text, errors).

    Every module root and every global bucket containing tracked files must
    resolve to a governance owner key (bucket keys are ``bucket/<name>``).
    """
    errors: list[str] = []
    files = ownership_mod.tracked_files(str(root)) if (root / ".git").exists() else _files(root)
    result = ownership_mod.validate_paths(files)
    if result.errors:
        errors.extend(f"ownership: {e}" for e in result.errors)
        return None, errors
    lines = [
        "# Generated by tools/test-runner/manifest.py from module manifests",
        "# and governance.toml. Do not edit; CI checks generation drift.",
        "",
    ]
    # CODEOWNERS uses last-match-wins: broad buckets first, specific module
    # roots after them, so a broad bucket can never shadow a module.
    bucket_lines: list[str] = []
    present_buckets = set()
    root_files = []
    for rel, owner in result.owners.items():
        if owner.kind != "bucket":
            continue
        present_buckets.add(owner.id)
        if owner.id == "root-files":
            root_files.append(rel)
    for bucket in _BUCKET_ORDER:
        if bucket not in present_buckets:
            continue
        key = f"bucket/{bucket}"
        handles = governance.resolve(key)
        if not handles:
            errors.append(f"CODEOWNERS: bucket {bucket}: owner key {key!r} unresolved")
            continue
        joined = " ".join(handles)
        if bucket == "root-files":
            for rel in sorted(root_files):
                bucket_lines.append(f"/{rel} {joined}")
        else:
            for pattern in _BUCKET_CODEOWNERS.get(bucket, []):
                bucket_lines.append(f"{pattern} {joined}")
    module_lines: list[str] = []
    for m in sorted(modules, key=lambda x: x.id):
        handles = governance.resolve(m.owner)
        if not handles:
            errors.append(f"CODEOWNERS: module {m.id}: owner {m.owner!r} unresolved")
            continue
        joined = " ".join(handles)
        for path in sorted(m.paths):
            if (root / path).is_dir():
                pattern = f"/{path.rstrip('/')}/"
            else:
                pattern = f"/{path}"
            module_lines.append(f"{pattern} {joined}")
    lines.extend(bucket_lines)
    lines.extend(module_lines)
    if errors:
        return None, errors
    lines.append("")
    return "\n".join(lines), []


# --- root AGENTS.md module map --------------------------------------------

AGENTS_MAP_BEGIN = "<!-- BEGIN GENERATED MODULE MAP -->"
AGENTS_MAP_END = "<!-- END GENERATED MODULE MAP -->"


def generate_module_map(modules: list[ModuleSpec], governance: Governance,
                        plan: dict) -> str:
    """Render the deterministic module map embedded in root ``AGENTS.md``."""
    counts: dict[str, int] = {}
    for target in plan.get("targets", []):
        mid = target.get("module", "")
        counts[mid] = counts.get(mid, 0) + 1
    lines = [
        AGENTS_MAP_BEGIN,
        "<!-- Generated by tools/test-runner/manifest.py from module manifests and",
        "     governance.toml. Run with --agents to refresh; --check-agents checks drift. -->",
        "",
        "| Module | Kind | Owner | Root | Targets | Uses | API | Summary |",
        "| --- | --- | --- | --- | ---: | --- | --- | --- |",
    ]
    for m in sorted(modules, key=lambda item: item.id):
        handles = ", ".join(governance.resolve(m.owner)) or m.owner
        uses = ", ".join(f"`{u}`" for u in m.uses) or "—"
        api = ", ".join(f"`{a}`" for a in m.api) or "—"
        summary = m.summary.replace("|", "\\|").replace("\n", " ")
        lines.append(
            f"| `{m.id}` | {m.kind} | {handles} | `{m.root}` | "
            f"{counts.get(m.id, 0)} | {uses} | {api} | {summary} |"
        )
    lines.append(AGENTS_MAP_END)
    return "\n".join(lines)


def generate_agents(root: Path, modules: list[ModuleSpec],
                    governance: Governance, plan: dict,
                    path: Path | None = None) -> tuple[str | None, list[str]]:
    """Refresh the generated module-map section of root ``AGENTS.md``."""
    target = path if path is not None else root / "AGENTS.md"
    try:
        content = target.read_text(encoding="utf-8")
    except OSError as exc:
        return None, [f"AGENTS.md cannot be read: {exc}"]
    starts = content.count(AGENTS_MAP_BEGIN)
    ends = content.count(AGENTS_MAP_END)
    if starts != 1 or ends != 1:
        return None, [f"AGENTS.md must contain exactly one {AGENTS_MAP_BEGIN} "
                      f"and one {AGENTS_MAP_END} marker"]
    begin = content.index(AGENTS_MAP_BEGIN)
    end = content.index(AGENTS_MAP_END) + len(AGENTS_MAP_END)
    if end <= begin:
        return None, ["AGENTS.md module-map markers are out of order"]
    replacement = generate_module_map(modules, governance, plan)
    return content[:begin] + replacement + content[end:], []


# --- legacy catalog emission ------------------------------------------------

_CATALOG_PROFILES = {
    "headless": "Default automated headless regression gate",
    "compositor": "Compositor-dependent suites (deferred private automation)",
    "all": "Headless plus compositor-dependent suites",
    "benchmark": "Manual benchmarks and demonstrations",
    "clean-build": "Native compilation verification (cold build)",
    "checks": "Repository policy checks in tools/checks",
    "package": "Package lifecycle tests (systemd container provider)",
    "session": "VM session/compositor tests (QEMU provider)",
}


def _adapter_catalog_defaults(adapter: str, level: str) -> tuple[list[str], list[str], list[str], str]:
    """Return (mechanisms, capabilities, services, isolation) for catalog output."""
    if adapter == "node-vm":
        return ["node"], ["filesystem", "node"], ["private-home", "private-dbus"], "target"
    if adapter in ("qml-component", "qmltestrunner"):
        return ["qml-probe"], ["filesystem", "offscreen", "quickshell"], ["private-home", "private-dbus"], "probe"
    if adapter == "native-unit":
        return ["native-unit"], ["filesystem", "cpp-toolchain"], ["private-home", "private-dbus"], "target"
    if adapter in ("native-contract", "native-integration"):
        return ["native-proc"], ["filesystem", "cpp-toolchain"], ["private-home", "private-dbus"], "target"
    if adapter == "cli":
        return ["bash", "node-cli"], ["filesystem"], ["private-home", "private-dbus"], "target"
    if adapter == "bash-contract":
        return ["bash"], ["filesystem"], ["private-home", "private-dbus"], "target"
    if adapter == "python-contract":
        return ["python"], ["filesystem", "python3"], ["private-home", "private-dbus"], "target"
    if adapter == "package":
        return ["native-proc"], ["filesystem", "systemd-user"], ["private-home"], "target"
    if adapter == "session":
        return ["native-proc"], ["filesystem", "compositor", "gpu"], ["private-home"], "live"
    return ["python"], ["filesystem"], ["private-home"], "target"


def _toml_value(value: Any) -> str:
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, (int, float)):
        return str(value)
    if isinstance(value, list):
        return "[" + ", ".join(_toml_value(v) for v in value) + "]"
    if isinstance(value, dict):
        return "{ " + ", ".join(f"{_toml_key(k)} = {_toml_value(v)}" for k, v in sorted(value.items())) + " }"
    if isinstance(value, str):
        return json.dumps(value)
    if value is None:
        return '""'
    return json.dumps(str(value))


def _toml_key(key: str) -> str:
    if re.match(r"^[A-Za-z0-9_-]+$", key):
        return key
    return json.dumps(key)


def plan_to_catalog_toml(plan: dict) -> str:
    """Emit a legacy-compatible catalog.toml from a manifest plan.

    Policy-plane targets are not part of the legacy catalog; they run in
    tools/checks. Use the old runner catalog parser on the result for dual-mode
    equivalence checks during migration.
    """
    lines: list[str] = [
        "# Generated from module manifests by tools/test-runner/manifest.py.",
        "# Do not edit by hand; run the generator with --check in CI.",
        "",
        "[meta]",
        'description = "Vibranium test catalog (manifest-generated)"',
        "",
    ]
    # include all standard profiles plus any custom ones referenced by targets
    profiles = dict(_CATALOG_PROFILES)
    for t in plan.get("targets", []):
        for p in t.get("profiles", []):
            profiles.setdefault(p, p)
    for name, desc in sorted(profiles.items()):
        lines += [f"[profiles.{_toml_key(name)}]", f"description = {_toml_value(desc)}", ""]
    # artifacts from module builds
    for m in plan.get("module_targets", []):
        b = m.get("build")
        if not b:
            continue
        aid = m.get("id", "")
        lines.append(f"[artifacts.{_toml_key(aid)}]")
        if b.get("component"):
            lines.append(f"component = {_toml_value(b['component'])}")
        for k in ("builder", "env_var", "entry_env_var", "description"):
            if b.get(k):
                lines.append(f"{k} = {_toml_value(b[k])}")
        for k in ("produces", "make_targets", "cmake_targets"):
            if b.get(k):
                lines.append(f"{k} = {_toml_value(b[k])}")
        if b.get("make_vars"):
            lines.append(f"make_vars = {_toml_value(b['make_vars'])}")
        if b.get("output_env"):
            lines.append(f"output_env = {_toml_value(b['output_env'])}")
        lines.append("")
    for t in plan.get("targets", []):
        if t.get("plane") == "policy":
            continue
        mech, caps, services, iso = _adapter_catalog_defaults(t["adapter"], t["level"])
        lines += [
            "[[target]]",
            f"id = {_toml_value(t['id'])}",
            f"file = {_toml_value(t['file'])}",
            f"category = {_toml_value(t['category'])}",
            f"mechanisms = {_toml_value(mech)}",
            f"capabilities = {_toml_value(caps)}",
            f"services = {_toml_value(t.get('services') or services)}",
            f"artifacts = {_toml_value(t.get('artifacts') or [])}",
            f"isolation = {_toml_value(iso)}",
            f"deadline_s = {_toml_value(t.get('deadline_s') if t.get('deadline_s') is not None else 120)}",
            f"estimate_s = {_toml_value(t.get('initial_estimate_s') if t.get('initial_estimate_s') is not None else 5)}",
            f"profiles = {_toml_value(t.get('profiles') or ['headless', 'all'])}",
        ]
        for key in ("module", "level", "plane", "adapter", "owner"):
            if t.get(key):
                lines.append(f"{key} = {_toml_value(t[key])}")
        if t.get("manual"):
            lines.append("manual = true")
        if t.get("weight", 1) != 1:
            lines.append(f"weight = {int(t['weight'])}")
        if t.get("exclusive"):
            lines.append("exclusive = true")
        if t.get("needs"):
            lines.append(f"needs = {_toml_value(t['needs'])}")
        if t.get("args"):
            lines.append(f"args = {_toml_value(t['args'])}")
        if t.get("env"):
            lines.append(f"env = {_toml_value(t['env'])}")
        lines.append("")
    return "\n".join(lines)

def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Validate manifests and generate deterministic plan")
    ap.add_argument("--root", default=".", help="repository root")
    ap.add_argument("--json", action="store_true", help="print plan JSON")
    ap.add_argument("--check", action="store_true", help="fail if validation errors exist")
    ap.add_argument("--digest", action="store_true", help="print plan digest only")
    ap.add_argument("--catalog", default=None, help="write legacy-compatible catalog TOML")
    ap.add_argument("--check-catalog", default=None, help="fail if generated catalog differs from file")
    ap.add_argument("--codeowners", default=None, help="write generated CODEOWNERS")
    ap.add_argument("--check-codeowners", default=None, help="fail if generated CODEOWNERS differs from file")
    agents_args = ap.add_mutually_exclusive_group()
    agents_args.add_argument("--agents", default=None, help="write root AGENTS.md with the generated module map")
    agents_args.add_argument("--check-agents", default=None, help="fail if AGENTS.md module map differs from generated output")
    args = ap.parse_args(argv)
    root = Path(args.root).resolve()
    modules, gov, plan, errors = validate_repo(root)
    if args.check and errors:
        for e in errors:
            print(e, file=sys.stderr)
        print(f"manifest validation failed: {len(errors)} error(s)", file=sys.stderr)
        return 1
    if args.json:
        print(json.dumps(plan, indent=2, sort_keys=True))
    elif args.digest:
        print(plan["digest"])
    elif not args.catalog and not args.check_catalog and not args.agents and not args.check_agents:
        print(f"modules: {len(modules)} targets: {len(plan['targets'])} "
              f"digest: {plan['digest'][:16]}... errors: {len(errors)}")
        for e in errors:
            print(f"  {e}")
    if args.catalog:
        if errors:
            print("catalog not written: validation errors exist", file=sys.stderr)
            return 1
        text = plan_to_catalog_toml(plan)
        Path(args.catalog).write_text(text, encoding="utf-8")
        print(f"wrote catalog {args.catalog}")
    if args.check_catalog:
        if errors:
            return 1
        expected = plan_to_catalog_toml(plan)
        try:
            actual = Path(args.check_catalog).read_text(encoding="utf-8")
        except OSError as exc:
            print(f"catalog check failed: {exc}", file=sys.stderr)
            return 1
        if actual != expected:
            print(f"catalog drift: {args.check_catalog} is not generated output", file=sys.stderr)
            return 1
        print(f"catalog check OK: {args.check_catalog}")
    if args.codeowners or args.check_codeowners:
        if errors:
            return 1
        text, cerrs = generate_codeowners(root, modules, gov)
        if cerrs:
            for e in cerrs:
                print(e, file=sys.stderr)
            return 1
        if args.codeowners:
            Path(args.codeowners).write_text(text, encoding="utf-8")
            print(f"wrote CODEOWNERS {args.codeowners}")
        if args.check_codeowners:
            try:
                actual = Path(args.check_codeowners).read_text(encoding="utf-8")
            except OSError as exc:
                print(f"CODEOWNERS check failed: {exc}", file=sys.stderr)
                return 1
            if actual != text:
                print(f"CODEOWNERS drift: {args.check_codeowners} is not generated output",
                      file=sys.stderr)
                return 1
            print(f"CODEOWNERS check OK: {args.check_codeowners}")
    if args.agents or args.check_agents:
        if errors:
            return 1
        agents_path = Path(args.agents or args.check_agents)
        if not agents_path.is_absolute():
            agents_path = root / agents_path
        text, aerrs = generate_agents(root, modules, gov, plan, agents_path)
        if aerrs:
            for e in aerrs:
                print(e, file=sys.stderr)
            return 1
        if args.agents:
            agents_path.write_text(text, encoding="utf-8")
            print(f"wrote AGENTS.md map {agents_path}")
        if args.check_agents:
            try:
                actual = agents_path.read_text(encoding="utf-8")
            except OSError as exc:
                print(f"AGENTS.md check failed: {exc}", file=sys.stderr)
                return 1
            if actual != text:
                print(f"AGENTS.md drift: {agents_path} module map is not generated output",
                      file=sys.stderr)
                return 1
            print(f"AGENTS.md check OK: {agents_path}")
    return 0 if not errors else 1


if __name__ == "__main__":
    raise SystemExit(main())
