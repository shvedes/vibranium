#!/usr/bin/env python3
"""Policy check: declared module dependencies and published APIs (Rule 1).

Scope v1 is static C++ ``#include``, QML/JS imports and Bash ``source``.
A module may only reference another module declared in its ``uses`` list, and
a referenced file must be covered by that module's ``api``. QML module URI
imports resolve through the owning manifest and require the target module's
``qmldir`` to be published in its API.

Legacy modules whose ``uses``/``api`` are not populated yet are listed in
``tools/checks/dependency-exemptions.toml`` with an owner, reason and
retirement condition; the entry becomes stale (a failure) once the module
starts declaring dependencies. Dynamic loads and other indirect references
need an explicit exemption entry. The scanner follows one level of macro or
variable indirection and decodes percent-encoded paths so simple evasions do
not silently pass.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import sys
import tomllib
import urllib.parse
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "test-runner"))
import manifest as mf  # noqa: E402

CHECK = "dependency/contract"
DEFAULT_LEDGER = "tools/checks/dependency-exemptions.toml"
LEDGER_FIELDS = {"schema", "legacy_module", "exemption"}
LEGACY_FIELDS = {"module", "owner", "reason", "retires_when"}
EXEMPTION_FIELDS = {"module", "kind", "scope", "owner", "reason", "retires_when"}

CPP_INCLUDE = re.compile(r'^\s*#\s*include\s*[<"]([^>"]+)[>"]')
CPP_INCLUDE_IDENT = re.compile(r'^\s*#\s*include\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?://.*|/\*.*)?$')
CPP_DEFINE = re.compile(r'^\s*#\s*define\s+([A-Za-z_][A-Za-z0-9_]*)\s+[<"]([^>"]+)[>"]')
QML_URI_IMPORT = re.compile(
    r'^\s*import\s+([A-Za-z_][A-Za-z0-9_.]*)(?:\s+[0-9]+(?:\.[0-9]+)?)?(?:\s+as\s+\w+)?\s*;?\s*(?://.*|/\*.*)?$'
)
QML_REL_IMPORT = re.compile(r'^\s*import\s+["\']([^"\']+)["\'](?:\s+as\s+\w+)?\s*;?\s*(?://.*|/\*.*)?$')
QML_JS_IMPORT = re.compile(r'^\s*\.import\s+["\']([^"\']+)["\'](?:\s+as\s+\w+)?\s*;?\s*(?://.*|/\*.*)?$')
JS_IMPORT = re.compile(r'\bimport\s+(?:[^"\']*?\s+from\s+)?["\']([^"\']+)["\']')
JS_EXPORT_FROM = re.compile(r'\bexport\s+(?:[^"\']*?\s+from\s+)["\']([^"\']+)["\']')
JS_DYNAMIC_LITERAL = re.compile(r'\bimport\s*\(\s*["\']([^"\']+)["\']\s*\)')
JS_REQUIRE = re.compile(r'\brequire\s*\(\s*["\']([^"\']+)["\']\s*\)')
DYNAMIC_RESOLVED = re.compile(r'Qt\.resolvedUrl\s*\(\s*["\']([^"\']+)["\']')
DYNAMIC_LITERAL_CALL = re.compile(
    r'Qt\.(?:resolvedUrl|createComponent|createQmlObject)\s*\(\s*["\']([^"\']+)["\']'
)
DYNAMIC_NONLITERAL = re.compile(
    r'Qt\.(?:resolvedUrl|createComponent|createQmlObject)\s*\(\s*(?!["\']|Qt\.resolvedUrl\s*\(\s*["\'])'
)
DYNAMIC_IMPORT = re.compile(r'\bimport\s*\(\s*(?!["\'])')
BASH_SOURCE = re.compile(
    r'(?:^|[;&|()]|\bthen\b|\bdo\b|\bif\b|\bwhile\b|\buntil\b|!)\s*(?:source|\.)\s+([^\s;#]+)')
BASH_ASSIGN = re.compile(r'^\s*(?:local\s+|readonly\s+|export\s+)?([A-Za-z_][A-Za-z0-9_]*)=(.+?)\s*$')
BASH_VAR_REF = re.compile(r'\$\{([A-Za-z_][A-Za-z0-9_]*)\}|\$([A-Za-z_][A-Za-z0-9_]*)')


def _load_ledger(path: Path, modules: dict[str, Any], gov: mf.Governance) -> tuple[dict, dict, list[str]]:
    errors: list[str] = []
    legacy: dict[str, dict] = {}
    exemptions: list[dict] = []
    if not path.is_file():
        return legacy, {"items": exemptions}, [f"{CHECK}: ledger missing: {path}"]
    try:
        data = tomllib.loads(path.read_text(encoding="utf-8"))
    except (OSError, tomllib.TOMLDecodeError) as exc:
        return legacy, {"items": exemptions}, [f"{CHECK}: ledger cannot be loaded: {exc}"]
    if not isinstance(data, dict):
        return legacy, {"items": exemptions}, [f"{CHECK}: ledger must be a table"]
    unknown = set(data) - LEDGER_FIELDS
    if unknown:
        errors.append(f"{CHECK}: ledger unknown fields {sorted(unknown)}")
    if not isinstance(data.get("schema"), int) or isinstance(data.get("schema"), bool) or data.get("schema") != 1:
        errors.append(f"{CHECK}: ledger schema must be 1")
    for i, item in enumerate(data.get("legacy_module", [])):
        if not isinstance(item, dict):
            errors.append(f"{CHECK}: legacy_module #{i} not a table")
            continue
        unknown = set(item) - LEGACY_FIELDS
        if unknown:
            errors.append(f"{CHECK}: legacy_module #{i}: unknown fields {sorted(unknown)}")
        missing = [k for k in LEGACY_FIELDS if not item.get(k)]
        if missing:
            errors.append(f"{CHECK}: legacy_module #{i}: missing {sorted(missing)}")
            continue
        mid = item["module"]
        if mid not in modules:
            errors.append(f"{CHECK}: legacy_module #{i}: unknown module {mid!r}")
            continue
        if not gov.resolve(str(item["owner"])):
            errors.append(f"{CHECK}: legacy_module {mid!r}: unknown owner {item['owner']!r}")
        if mid in legacy:
            errors.append(f"{CHECK}: legacy_module {mid!r}: duplicate entry")
        legacy[mid] = dict(item)
    for i, item in enumerate(data.get("exemption", [])):
        if not isinstance(item, dict):
            errors.append(f"{CHECK}: exemption #{i} not a table")
            continue
        unknown = set(item) - EXEMPTION_FIELDS
        if unknown:
            errors.append(f"{CHECK}: exemption #{i}: unknown fields {sorted(unknown)}")
        missing = [k for k in EXEMPTION_FIELDS if not item.get(k)]
        if missing:
            errors.append(f"{CHECK}: exemption #{i}: missing {sorted(missing)}")
            continue
        if item["module"] not in modules:
            errors.append(f"{CHECK}: exemption #{i}: unknown module {item['module']!r}")
        if not gov.resolve(str(item["owner"])):
            errors.append(f"{CHECK}: exemption #{i}: unknown owner {item['owner']!r}")
        entry = dict(item)
        entry["_used"] = False
        exemptions.append(entry)
    return legacy, {"items": exemptions}, errors


def _module_for_file(path: str, modules: list[mf.ModuleSpec]) -> mf.ModuleSpec | None:
    for m in modules:
        if mf._matches(path, m.source):
            return m
    return None


def _qmldir_for(m: mf.ModuleSpec, all_files: list[str]) -> str | None:
    for f in all_files:
        if not mf._matches(f, m.source):
            continue
        if f == "qmldir" or f.endswith("/qmldir"):
            # Prefer the shallowest qmldir in the module root.
            if f == m.root + "/qmldir" or f == "qmldir":
                return f
    for f in all_files:
        if mf._matches(f, m.source) and (f == "qmldir" or f.endswith("/qmldir")):
            return f
    return None


def _normalize_ref(ref: str) -> str:
    ref = urllib.parse.unquote(ref)
    ref = ref.replace("\\", "/")
    return ref


class Scanner:
    def __init__(self, root: Path, modules: list[mf.ModuleSpec], all_files: list[str],
                 legacy: dict[str, dict], exemptions: list[dict]):
        self.root = root
        self.modules = modules
        self.by_id = {m.id: m for m in modules}
        self.all_files = all_files
        self.file_module = {f: _module_for_file(f, modules) for f in all_files}
        self.legacy = legacy
        self.exemptions = exemptions
        self.findings: list[dict] = []
        self.used_modules: set[str] = set()
        self.include_by_suffix = {}
        for f in all_files:
            if "/include/" in f:
                self.include_by_suffix[f.split("/include/", 1)[1]] = f
        # One level of macro indirection also reaches macros defined in a
        # same-module header (the common `#include "cfg.h"` + `#include MAC`
        # shape), not only macros defined earlier in the same file.
        self.module_macros: dict[str, dict[str, str]] = {}
        for f in all_files:
            if not f.endswith((".h", ".hh", ".hpp", ".hxx")):
                continue
            owner = self.file_module.get(f)
            if owner is None:
                continue
            try:
                text = (root / f).read_text(encoding="utf-8", errors="replace")
            except OSError:
                continue
            table = self.module_macros.setdefault(owner.id, {})
            for line in text.splitlines():
                md = CPP_DEFINE.match(line)
                if md:
                    table[md.group(1)] = md.group(2)

    def _api_file_ok(self, target: mf.ModuleSpec, file_rel: str) -> bool:
        return any(mf._matches(file_rel, [ap]) for ap in target.api)

    def _add(self, m: mf.ModuleSpec, file: str, kind: str, detail: str) -> None:
        self.findings.append({
            "module": m.id,
            "file": file,
            "kind": kind,
            "detail": detail,
        })

    def _target_file_ref(self, m: mf.ModuleSpec, file: str, target_file: str,
                         kind: str, detail: str) -> None:
        target = self.file_module.get(target_file)
        if target is m:
            return
        if target is None:
            # A resolved repository file no module claims as source (test,
            # fixture or unclaimed tree) is not a published API surface.
            self._add(m, file, kind,
                      f"reference to file owned by no module source: "
                      f"{target_file} ({detail})")
            return
        self._target_module(m, target, file, kind, detail, target_file=target_file)

    def _target_module(self, m: mf.ModuleSpec, target: mf.ModuleSpec, file: str,
                       kind: str, detail: str, *, target_file: str | None = None,
                       uri: str | None = None) -> None:
        if target.id == m.id:
            return
        if target.id not in m.uses:
            self._add(m, file, kind,
                      f"undeclared dependency on {target.id}: {detail} (add to uses)")
        if target_file is not None:
            if not self._api_file_ok(target, target_file):
                self._add(m, file, kind,
                          f"reaches past {target.id} api: {target_file} ({detail})")
        else:
            qmldir = _qmldir_for(target, self.all_files)
            if qmldir is None or not self._api_file_ok(target, qmldir):
                self._add(m, file, kind,
                          f"module {target.id} does not publish a QML API for {uri or detail}")

    def _resolve_relative(self, file: str, target: str, kind: str) -> str | None:
        target = _normalize_ref(target)
        joined = os.path.normpath(os.path.join(os.path.dirname(file), target)).replace("\\", "/")
        if joined in self.file_module:
            return joined
        # App QML bundles carry Vibranium/Common beside the app QML directory;
        # the source tree keeps it under src/ui-kit/.
        if target.startswith("../Vibranium/Common/"):
            cand = "src/ui-kit/" + target[len("../"):]
            if cand in self.file_module:
                return cand
        if target.startswith("Vibranium/Common/"):
            cand = "src/ui-kit/" + target
            if cand in self.file_module:
                return cand
        if joined.endswith("/qmldir") and joined in self.file_module:
            return joined
        # Directory import resolves its qmldir.
        if joined + "/qmldir" in self.file_module:
            return joined + "/qmldir"
        return None

    def _map_uri(self, uri: str) -> tuple[mf.ModuleSpec | None, bool]:
        if uri.startswith(("Qt", "Quickshell")):
            return None, True
        if uri.startswith("Vibranium.Common."):
            tier = uri.rsplit(".", 1)[-1].lower()
            return self.by_id.get(f"qml-common/{tier}"), False
        if uri == "Vibranium.Host":
            return self.by_id.get("lib/host"), False
        if uri == "qs.common":
            return self.by_id.get("shell-common"), False
        if uri == "qs.services":
            return self.by_id.get("shell-common"), False
        if uri.startswith("qs.features."):
            parts = uri.split(".")
            name = parts[2].lower() if len(parts) > 2 else ""
            return self.by_id.get(f"shell-feature/{name}"), False
        return None, False

    def scan(self) -> None:
        for m in self.modules:
            if m.id in self.legacy:
                if m.uses or m.api:
                    self._add(m, m.path, "ledger",
                              "legacy_module entry is stale: module now declares uses/api")
                else:
                    self.used_modules.add(m.id)
                    continue
            for file in sorted(self.all_files):
                if not mf._matches(file, m.source):
                    continue
                if file.endswith((".cpp", ".cc", ".cxx", ".h", ".hh", ".hpp")):
                    self._scan_cpp(m, file)
                elif file.endswith(".qml"):
                    self._scan_qml(m, file)
                elif file.endswith((".js", ".mjs")):
                    self._scan_js(m, file)
                elif file.endswith(".sh"):
                    self._scan_bash(m, file)

    def _scan_cpp(self, m: mf.ModuleSpec, file: str) -> None:
        try:
            text = (self.root / file).read_text(encoding="utf-8", errors="replace")
        except OSError:
            return
        macros: dict[str, str] = dict(self.module_macros.get(m.id, {}))
        for line in text.splitlines():
            md = CPP_DEFINE.match(line)
            if md:
                macros[md.group(1)] = md.group(2)
        for line in text.splitlines():
            mm = CPP_INCLUDE.match(line)
            if mm:
                raw = mm.group(1)
            else:
                mi = CPP_INCLUDE_IDENT.match(line)
                if not mi or mi.group(1) not in macros:
                    continue
                raw = mi.group(1)
            inc = macros.get(raw, raw)
            inc = _normalize_ref(inc)
            target: str | None = None
            if inc.startswith("vb/"):
                target = self.include_by_suffix.get(inc)
                if target is None:
                    self._add(m, file, "include",
                              f"unresolved Vibranium include {inc!r}")
                    continue
            else:
                target = self._resolve_relative(file, inc, "include")
                if target is None and inc in self.file_module:
                    # Root-relative angle include naming a repository file
                    # (e.g. <src/lib/y/include/y.h>) is a repo reference,
                    # not a system header.
                    target = inc
                if target is None:
                    # Remaining angle includes are system/generated headers,
                    # which are not repository files.
                    if "<" in line and not inc.startswith(("vb/", ".")):
                        continue
                    if inc.startswith(("vb/", "../", "./")) or inc.endswith((".h", ".hpp")) and "/" in inc:
                        self._add(m, file, "include", f"unresolved include {inc!r}")
                    continue
            if target is not None:
                self._target_file_ref(m, file, target, "include", inc)

    def _scan_qml(self, m: mf.ModuleSpec, file: str) -> None:
        try:
            text = (self.root / file).read_text(encoding="utf-8", errors="replace")
        except OSError:
            return
        for line in text.splitlines():
            mm = QML_URI_IMPORT.match(line)
            if mm:
                uri = mm.group(1)
                target, external = self._map_uri(uri)
                if external:
                    continue
                if target is None:
                    self._add(m, file, "qml-uri", f"unresolved module URI {uri!r}")
                    continue
                self._target_module(m, target, file, "qml-uri", uri, uri=uri)
                continue
            mm = QML_REL_IMPORT.match(line)
            if mm:
                target = self._resolve_relative(file, mm.group(1), "qml-relative")
                if target is None:
                    self._add(m, file, "qml-relative",
                              f"unresolved relative QML import {mm.group(1)!r}")
                    continue
                self._target_file_ref(m, file, target, "qml-relative", mm.group(1))
                continue
            for mm in DYNAMIC_LITERAL_CALL.finditer(line):
                target = self._resolve_relative(file, mm.group(1), "dynamic-load")
                if target is None:
                    self._add(m, file, "dynamic-load",
                              f"unresolved dynamic load {mm.group(1)!r}")
                    continue
                self._target_file_ref(m, file, target, "dynamic-load", mm.group(1))
            if DYNAMIC_NONLITERAL.search(line):
                self._add(m, file, "dynamic-load",
                          "dynamic QML load with non-literal target requires an exemption")
            for mm in JS_DYNAMIC_LITERAL.finditer(line):
                target = self._resolve_relative(file, mm.group(1), "dynamic-load")
                if target is None:
                    self._add(m, file, "dynamic-load",
                              f"unresolved dynamic import {mm.group(1)!r}")
                else:
                    self._target_file_ref(m, file, target, "dynamic-load", mm.group(1))
            if DYNAMIC_IMPORT.search(line):
                self._add(m, file, "dynamic-load",
                          "dynamic import() expression requires an exemption")
            for mm in re.finditer(r'\bsource\s*:\s*["\']([^"\']+)["\']', line):
                target = self._resolve_relative(file, mm.group(1), "dynamic-load")
                if target is None:
                    self._add(m, file, "dynamic-load",
                              f"unresolved Loader source {mm.group(1)!r}")
                else:
                    self._target_file_ref(m, file, target, "dynamic-load", mm.group(1))

    def _scan_js(self, m: mf.ModuleSpec, file: str) -> None:
        try:
            text = (self.root / file).read_text(encoding="utf-8", errors="replace")
        except OSError:
            return
        for line in text.splitlines():
            stripped = line.strip()
            if not stripped or stripped.startswith(("//", "/*", "*")):
                continue
            mm = QML_JS_IMPORT.match(line)
            if mm:
                ref = mm.group(1)
                target = self._resolve_relative(file, ref, "js-import")
                if target is None:
                    self._add(m, file, "js-import", f"unresolved JS import {ref!r}")
                else:
                    self._target_file_ref(m, file, target, "js-import", ref)
                continue
            refs = (list(JS_IMPORT.finditer(line)) + list(JS_EXPORT_FROM.finditer(line))
                    + list(JS_DYNAMIC_LITERAL.finditer(line))
                    + list(JS_REQUIRE.finditer(line)))
            for mm in refs:
                ref = mm.group(1)
                if not ref.startswith((".", "/")):
                    self._add(m, file, "js-import", f"bare JS import {ref!r}")
                    continue
                target = self._resolve_relative(file, ref, "js-import")
                if target is None:
                    self._add(m, file, "js-import", f"unresolved JS import {ref!r}")
                    continue
                self._target_file_ref(m, file, target, "js-import", ref)
            if DYNAMIC_IMPORT.search(line):
                self._add(m, file, "dynamic-load",
                          "dynamic import() expression requires an exemption")

    def _scan_bash(self, m: mf.ModuleSpec, file: str) -> None:
        try:
            text = (self.root / file).read_text(encoding="utf-8", errors="replace")
        except OSError:
            return

        def expand(value: str, variables: dict[str, str]) -> str:
            def repl(match: re.Match) -> str:
                name = match.group(1) or match.group(2)
                return variables.get(name, match.group(0))
            return BASH_VAR_REF.sub(repl, value)

        # Record literal assignments, expanding references to known
        # variables transitively (`Y="$D/y.sh"` with `D=...` known earlier
        # resolves too). A second pass resolves forward references
        # (`Y="$D/y.sh"` before `D=...`), which bash also expands at the
        # source site. References to unknown variables stay $-marked and
        # are findings at the source site below.
        variables: dict[str, str] = {}
        assignments: list[tuple[str, str]] = []
        for line in text.splitlines():
            if line.strip().startswith("#"):
                continue
            ma = BASH_ASSIGN.match(line)
            if ma:
                assignments.append(
                    (ma.group(1), ma.group(2).strip().strip('"\'').strip()))
        for _pass in range(2):
            for name, raw_value in assignments:
                val = expand(raw_value, variables)
                if val:
                    variables[name] = val
        for line in text.splitlines():
            if line.strip().startswith("#"):
                continue
            ms = BASH_SOURCE.search(line)
            if not ms:
                continue
            raw = ms.group(1).strip('"\'')
            arg = expand(raw, variables)
            if arg.startswith("vb-lib-"):
                self._add(m, file, "bash-source",
                          f"bare {arg} source requires resolution or an exemption")
                continue
            if "$" in arg:
                self._add(m, file, "bash-source",
                          f"indirect bash source {raw!r} requires an exemption")
                continue
            target = self._resolve_relative(file, arg, "bash-source")
            if target is None:
                if arg.startswith("/"):
                    continue  # absolute system/staged path, not a repo file
                self._add(m, file, "bash-source",
                          f"unresolved bash source {arg!r}")
                continue
            self._target_file_ref(m, file, target, "bash-source", arg)

    def resolve_findings(self) -> list[dict]:
        remaining = []
        for f in self.findings:
            matched = None
            for ex in self.exemptions:
                if (ex.get("module") == f["module"] and ex.get("kind") == f["kind"]
                        and mf._matches(f["file"], [str(ex.get("scope", ""))])):
                    ex["_used"] = True
                    matched = ex
                    break
            if matched is not None:
                continue
            remaining.append(f)
        return remaining


def check(root: Path, ledger_path: Path, *, as_json: bool = False) -> int:
    modules, gov, _plan, errors = mf.validate_repo(root)
    by_id = {m.id: m for m in modules}
    all_files = mf._files(root)
    legacy, ledger, ledger_errors = _load_ledger(ledger_path, by_id, gov)
    scanner = Scanner(root, modules, all_files, legacy, ledger["items"])
    scanner.scan()
    remaining = scanner.resolve_findings()
    violations: list[dict] = []
    for msg in ledger_errors + errors:
        violations.append({"check": CHECK, "rule": "ledger", "file": str(ledger_path), "detail": msg})
    for mid in sorted(set(legacy) - scanner.used_modules):
        m = by_id.get(mid)
        if m and (m.uses or m.api):
            violations.append({
                "check": CHECK, "rule": "ledger", "file": m.path, "module": mid,
                "detail": "legacy_module entry is stale: remove it once uses/api are populated",
            })
    for ex in ledger["items"]:
        if not ex.get("_used"):
            violations.append({
                "check": CHECK, "rule": "ledger", "file": str(ledger_path),
                "module": ex.get("module", ""),
                "detail": f"stale exemption for {ex.get('module')} {ex.get('kind')} {ex.get('scope')}",
            })
    for f in remaining:
        violations.append({
            "check": CHECK, "rule": f"dependency/{f['kind']}", "file": f["file"],
            "module": f["module"], "detail": f["detail"],
        })
    if not as_json:
        for v in violations:
            print("VB_POLICY_VIOLATION " + json.dumps(v, sort_keys=True))
    if as_json:
        print(json.dumps({"check": CHECK, "violations": violations}, indent=2, sort_keys=True))
    else:
        print(f"{CHECK} - declared dependencies and published APIs")
        print(f"modules scanned: {len(modules)}; legacy exemptions: {len(legacy)}; "
              f"violations: {len(violations)}")
        for v in violations:
            print(f"  VIOLATION [{v['rule']}] {v['file']}: {v['detail']}")
    return 1 if violations else 0


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="declared module dependencies and API contracts")
    ap.add_argument("--root", default=".")
    ap.add_argument("--ledger", default=None)
    ap.add_argument("--json", action="store_true")
    args = ap.parse_args(argv)
    root = Path(args.root).resolve()
    ledger = Path(args.ledger) if args.ledger else root / DEFAULT_LEDGER
    if not ledger.is_absolute():
        ledger = root / ledger
    return check(root, ledger, as_json=args.json)


if __name__ == "__main__":
    raise SystemExit(main())
