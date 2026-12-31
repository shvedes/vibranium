#!/usr/bin/env python3
"""Permanent source-coupling policy check (migration backstop).

Behavior tests must not read product source text. During migration legacy
suites still do; this checker inventories those call sites and enforces a
shrink-only exemption ledger:

* the detector is permanent (proposal-v5 sections 2.2 and 2.5);
* only legacy exemptions retire, to zero;
* a new call site, a moved/renamed site, a duplicate exemption, an unknown
  field, or an expired exemption fails the check;
* policy checks under tools/checks are exempt because they execute in the
  policy plane; this module scans test-shaped behavior files only.

The detector is deliberately a governance backstop, not a sandbox: see the
per-adapter guarantee matrix in proposal-v5 section 2.2. It covers the
enumerated patterns for Bash, Node, QML and Python and uses normalized
call-site fingerprints (not line numbers or raw source text) so formatting
churn does not churn the ledger.

Standard library only.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
import tomllib
from dataclasses import dataclass, field
from pathlib import Path
from typing import Iterable

# Product source roots the guard treats as source text. Production data
# (settings catalog, themes, IPP templates, ...) is deliberately separate
# and is expected to be read through declared loaders in behavior tests.
SOURCE_ROOTS = ("src/", "shell/", "qml/", "migrations/")
SOURCE_ROOT_VARS = ("VIBRANIUM_DIR", "SHELL_DIR", "REPO", "ROOT", "ROOT_DIR", "VIBRANIUM")
PRODUCT_PATH_HINT = re.compile(
    r"""["'](?:\./)?(?:src|shell|qml|migrations)/[^"'\n]+["']"""
)

LEDGER_FIELDS = {"target", "file", "kind", "site", "owner", "reason", "expires"}
LEDGER_TOP_FIELDS = {"schema", "exemption"}


@dataclass(frozen=True)
class Finding:
    target: str
    file: str
    kind: str
    site: str
    line: int = 0
    excerpt: str = ""

    def key(self) -> tuple[str, str, str, str]:
        return (self.target, self.file, self.kind, self.site)

    def as_dict(self) -> dict:
        d = {
            "target": self.target,
            "file": self.file,
            "kind": self.kind,
            "site": self.site,
        }
        if self.line:
            d["line"] = self.line
        if self.excerpt:
            d["excerpt"] = self.excerpt
        return d


@dataclass(frozen=True)
class Exemption:
    target: str
    file: str
    kind: str
    site: str
    owner: str
    reason: str
    expires: str

    def key(self) -> tuple[str, str, str, str]:
        return (self.target, self.file, self.kind, self.site)


@dataclass
class Ledger:
    exemptions: list[Exemption] = field(default_factory=list)
    errors: list[str] = field(default_factory=list)


def _repo_root_from_arg(root: str | None) -> Path:
    if root:
        return Path(root).resolve()
    return Path(__file__).resolve().parents[2]


def _targets_from_catalog(root: Path) -> dict[str, list[str]]:
    """Map test file -> manifest/catalog target ids.

    Generated catalog target ids are structured (``module/level/name``) and
    may share one file across several targets; keep them sorted so the
    assigned id is deterministic.
    """
    catalog = root / "tests/shell/catalog.toml"
    mapping: dict[str, list[str]] = {}
    if not catalog.is_file():
        return mapping
    try:
        data = tomllib.loads(catalog.read_text(encoding="utf-8"))
    except (OSError, tomllib.TOMLDecodeError):
        return mapping
    for t in data.get("target", []):
        f = t.get("file", "")
        tid = t.get("id", "")
        if f and tid:
            mapping.setdefault(f, []).append(tid)
    for ids in mapping.values():
        ids.sort()
    return mapping


def _is_test_file(rel: str, root: Path) -> bool:
    p = rel
    if p.startswith("specs/"):
        return False
    test_infra_prefixes = (
        "tools/checks/selftests/",
        "tools/acceptance/",
        "tools/test-runner/selftests/",
        "tools/test-runner/qml-host/tests/",
        "tools/test-runner/adapters/tests/",
        "tools/providers/",
    )
    if any(p.startswith(pref) for pref in test_infra_prefixes):
        return False
    name = p.rsplit("/", 1)[-1]
    suffix_test = (
        name.endswith(("-test.sh", "-test.py", ".test.mjs", ".test.js"))
        or (name.startswith("tst_") and name.endswith(".qml"))
    )
    if p.startswith("tests/shell/fixtures/"):
        if name.endswith(("-test.sh", ".test.mjs", "-test.py")):
            return True
        if "/probes/" in p and name.endswith(".qml"):
            return True
        return False
    if p.startswith("tests/shell/"):
        return False
    if p.startswith("tools/"):
        # Policy/test-infrastructure selftests are exempt above; any other
        # test-shaped file placed under tools/ is a behavior test and scanned.
        return suffix_test
    if "/tests/" not in f"/{p}":
        return False
    return suffix_test


def _walk_tests(root: Path) -> list[str]:
    # Prefer tracked/untracked-non-ignored paths so generated build copies
    # (e.g. src/apps/*/build/qml/...) are never mistaken for test sources.
    try:
        proc = subprocess.run(
            ["git", "-C", str(root), "ls-files", "-z",
             "--cached", "--others", "--exclude-standard"],
            check=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        listed = [p.decode("utf-8") for p in proc.stdout.split(b"\0") if p]
        if listed:
            return sorted(rel for rel in listed if _is_test_file(rel, root))
    except (OSError, subprocess.CalledProcessError):
        # Non-git checkout (or git unavailable): fall back to walking the tree.
        pass
    out = []
    for base, dirs, files in os.walk(root):
        dirs[:] = sorted(d for d in dirs
                         if d not in (".git", "__pycache__", "build", "site", ".work"))
        for name in sorted(files):
            full = Path(base) / name
            rel = full.relative_to(root).as_posix()
            if _is_test_file(rel, root):
                out.append(rel)
    return sorted(out)


def _target_for(rel: str, catalog_map: dict[str, list[str]]) -> str:
    """Choose the first non-legacy catalog target id for a shared suite file."""
    ids = catalog_map.get(rel)
    if ids:
        for tid in ids:
            if not tid.startswith("legacy-tests/"):
                return tid
        return ids[0]
    return rel


def _fingerprint(kind: str, normalized: str, occurrence: int) -> str:
    h = hashlib.sha256(f"{kind}\0{normalized}\0{occurrence}".encode("utf-8")).hexdigest()
    return f"{kind}:{h[:16]}"


def _norm_snippet(s: str) -> str:
    s = re.sub(r"\s+", " ", s.strip())
    return s


def _make_finding(kind: str, target: str, rel: str, line: int, snippet: str,
                  occurrence_map: dict[tuple[str, str], int]) -> Finding:
    normalized = _norm_snippet(snippet)
    occ_key = (rel, kind + "\0" + normalized)
    occurrence = occurrence_map.get(occ_key, 0)
    occurrence_map[occ_key] = occurrence + 1
    return Finding(
        target=target,
        file=rel,
        kind=kind,
        site=_fingerprint(kind, normalized, occurrence),
        line=line,
        excerpt=normalized[:160],
    )


def _shell_source_path_vars(lines: list[str]) -> set[str]:
    """Approximate path variables that point into product source."""
    src_vars = set(SOURCE_ROOT_VARS)
    # A line like WINDOW="$FM/FileManagerWindow.qml" inherits provenance
    # when it references a known source-root/path variable.
    for _ in range(16):
        changed = False
        for line in lines:
            m = re.match(
                r'^\s*(?:local\s+|readonly\s+|export\s+|declare(?:\s+-\w+)*\s+)?'
                r'([A-Za-z_][A-Za-z0-9_]*)=(.*)$',
                line,
            )
            if not m:
                continue
            var, rhs = m.group(1), m.group(2)
            if var in src_vars:
                continue
            refs = set(re.findall(r"\$\{?([A-Za-z_][A-Za-z0-9_]*)", rhs))
            if refs & src_vars:
                src_vars.add(var)
                changed = True
        if not changed:
            break
    return src_vars


_SHELL_READERS = re.compile(
    r"(?:\$\(<|\b(?:cat|sed|awk|grep|egrep|fgrep|head|tail|cut|tr|sort|uniq|wc|jq|python3?|node)\b)"
)
def _shell_findings(rel: str, text: str, target: str,
                    occurrence_map: dict) -> list[Finding]:
    lines = text.splitlines()
    src_vars = _shell_source_path_vars(lines)
    out: list[Finding] = []
    # Join backslash continuations while preserving the first physical line.
    logical: list[tuple[int, str]] = []
    buf = ""
    start = 0
    for i, raw in enumerate(lines, 1):
        if not buf:
            start = i
        if raw.rstrip().endswith("\\"):
            buf += raw.rstrip()[:-1] + " "
        else:
            logical.append((start, buf + raw))
            buf = ""
    if buf:
        logical.append((start, buf))

    for lineno, line in logical:
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        refs = set(re.findall(r"\$\{?([A-Za-z_][A-Za-z0-9_]*)", line))
        product_ref = bool(refs & src_vars) or bool(PRODUCT_PATH_HINT.search(line))
        # file-reading command/substitution with a product source operand
        if product_ref and _SHELL_READERS.search(line):
            # Exclude commands that execute a product program (e.g. "$VB" args)
            # rather than read it; the reader word must be present.
            out.append(_make_finding("shell-source-read", target, rel,
                                     lineno, line, occurrence_map))
            continue
        # harness file assertions take a path argument
        m = re.search(
            r"\bt_(?:file_contains|file_not_contains|file_match|file|no_file)\b", line
        )
        if m and product_ref:
            out.append(_make_finding("shell-source-file-assert", target, rel,
                                     lineno, line, occurrence_map))
            continue
        # direct source read source into a variable used in assertions
        if product_ref and re.search(r"\$\(<", line):
            out.append(_make_finding("shell-source-read", target, rel,
                                     lineno, line, occurrence_map))
    return out


_JS_READ_CALL = re.compile(
    r"(?:\bfs\s*\.\s*)?(?:readFileSync|readFile)\s*\(|\bread\s*\("
)
_JS_INTROSPECT = re.compile(
    r"(?:Function\.prototype\.toString|\.toString\s*\(\s*\)|constructor\s*\.\s*constructor|"
    r"getPrototypeOf\s*\([^)]*\)\s*\.\s*constructor|\.constructor\s*\()"
)


def _js_findings(rel: str, text: str, target: str,
                 occurrence_map: dict) -> list[Finding]:
    lines = text.splitlines()
    out: list[Finding] = []
    # Track const/let/var assignments that derive from source-bearing names
    # or readFileSync; conservative per-file variable set.
    source_vars = {"SHELL_DIR", "SHELL", "ROOT", "ROOT_DIR", "REPO", "LAUNCHER",
                   "PRODUCT", "SRC", "SOURCE", "BAR", "MENU", "PANEL", "WIDGET"}
    for _ in range(3):
        for line in lines:
            m = re.search(
                r"\b(?:const|let|var)\s+([A-Za-z_$][\w$]*)\s*=\s*(.+)$", line
            )
            if not m:
                continue
            var, rhs = m.group(1), m.group(2)
            if var in source_vars:
                continue
            refs = set(re.findall(r"\b([A-Za-z_$][\w$]*)\b", rhs))
            if refs & source_vars:
                source_vars.add(var)
    for i, line in enumerate(lines, 1):
        stripped = line.strip()
        if not stripped or stripped.startswith("//"):
            continue
        refs = set(re.findall(r"\b([A-Za-z_$][\w$]*)\b", line))
        product_ref = bool(refs & source_vars) or bool(PRODUCT_PATH_HINT.search(line))
        if _JS_READ_CALL.search(line) and product_ref:
            out.append(_make_finding("node-source-read", target, rel, i, line, occurrence_map))
            continue
        if _JS_INTROSPECT.search(line):
            out.append(_make_finding("node-introspection", target, rel, i, line, occurrence_map))
    return out


_QML_READ_CALL = re.compile(r"\bread\s*\(\s*[\"']([^\"']+)[\"']")
_QML_READ_VAR_CALL = re.compile(r"\bread\s*\(")
_QML_XHR = re.compile(r"\bXMLHttpRequest\b")
_QML_FILEVIEW = re.compile(r"\b(?:VbFileView|FileView)\b")
_QML_SOURCE_ARG = re.compile(r"[\"'](?:\.\./|(?:features|qml|shell|src|bin)/)")


def _qml_findings(rel: str, text: str, target: str,
                  occurrence_map: dict) -> list[Finding]:
    out: list[Finding] = []
    for i, line in enumerate(text.splitlines(), 1):
        stripped = line.strip()
        if not stripped or stripped.startswith("//"):
            continue
        if _QML_READ_CALL.search(line) and _QML_SOURCE_ARG.search(line):
            out.append(_make_finding("qml-source-read", target, rel, i, line, occurrence_map))
        elif _QML_READ_VAR_CALL.search(line) and _QML_SOURCE_ARG.search(line):
            out.append(_make_finding("qml-source-read", target, rel, i, line, occurrence_map))
        elif _QML_FILEVIEW.search(line) and PRODUCT_PATH_HINT.search(line):
            out.append(_make_finding("qml-source-read", target, rel, i, line, occurrence_map))
    # read() helper definition + calls in same file; flag calls that pass a
    # product-looking path even through cfgDir concatenation.
    for i, line in enumerate(text.splitlines(), 1):
        if _QML_XHR.search(line):
            out.append(_make_finding("qml-source-xhr", target, rel, i, line, occurrence_map))
    return out


_PY_READ = re.compile(
    r"(?:\bopen\s*\(|\b(?:Path|pathlib\.Path)\s*\([^)]*\)\s*\.\s*(?:read_text|read_bytes|open)\s*\(|"
    r"\.read_text\s*\(|\.read_bytes\s*\()"
)
_PY_SOURCE = re.compile(r"[\"'](?:src|shell|qml|bin|migrations)/")


def _python_findings(rel: str, text: str, target: str,
                     occurrence_map: dict) -> list[Finding]:
    out: list[Finding] = []
    source_vars = {"REPO", "ROOT", "SHELL_DIR", "VIBRANIUM_DIR"}
    lines = text.splitlines()
    for _ in range(3):
        for line in lines:
            m = re.match(r"^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.+)$", line)
            if not m:
                m = re.match(r"^\s*([A-Za-z_][A-Za-z0-9_]*)\s*:[^=]+=\s*(.+)$", line)
            if not m:
                continue
            var, rhs = m.group(1), m.group(2)
            if var in source_vars:
                continue
            refs = set(re.findall(r"\b([A-Za-z_][A-Za-z0-9_]*)\b", rhs))
            if refs & source_vars:
                source_vars.add(var)
    for i, line in enumerate(lines, 1):
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        refs = set(re.findall(r"\b([A-Za-z_][A-Za-z0-9_]*)\b", line))
        if _PY_READ.search(line) and (
            refs & source_vars or _PY_SOURCE.search(line) or PRODUCT_PATH_HINT.search(line)
        ):
            out.append(_make_finding("python-source-read", target, rel, i, line, occurrence_map))
    return out


def scan_file(root: Path, rel: str, target: str,
              occurrence_map: dict | None = None) -> list[Finding]:
    if occurrence_map is None:
        occurrence_map = {}
    text = (root / rel).read_text(encoding="utf-8", errors="replace")
    if rel.endswith((".sh",)):
        return _shell_findings(rel, text, target, occurrence_map)
    if rel.endswith((".mjs", ".js")):
        return _js_findings(rel, text, target, occurrence_map)
    if rel.endswith(".qml"):
        return _qml_findings(rel, text, target, occurrence_map)
    if rel.endswith(".py"):
        return _python_findings(rel, text, target, occurrence_map)
    return []


_DELEGATED_SUITE = re.compile(
    r"tools/checks/policy/legacy-suites/[A-Za-z0-9_./-]+\.(?:sh|mjs|js|py|qml)"
)


def _delegated_refs(root: Path, rel: str) -> list[str]:
    try:
        text = (root / rel).read_text(encoding="utf-8", errors="replace")
    except OSError:
        return []
    # Also search with quotes removed so a concatenated delegation such as
    # `bash ".../static/"impl.sh` resolves to the same literal path. The
    # is_file gate keeps accidental joins from matching real suites.
    unquoted = text.replace('"', "").replace("'", "")
    return sorted({
        m.group(0)
        for variant in (text, unquoted)
        for m in _DELEGATED_SUITE.finditer(variant)
        if (root / m.group(0)).is_file()
    })


def _delegated_findings(root: Path, rel: str, target: str) -> list[Finding]:
    """Follow wrapper delegation to legacy-suite implementations.

    The wrapper itself is held to the direct scanner; when it delegates to a
    policy-plane implementation, that implementation is scanned under the
    wrapper's target and represented by one content-addressed finding so any
    new product-source read in the delegated suite changes the site hash.
    Delegation through intermediate in-repo scripts is followed
    transitively (bounded depth) so a wrapper cannot hide the delegated
    suite behind one more hop.
    """
    delegated = _delegated_refs(root, rel)
    out: list[Finding] = []
    for impl in delegated:
        inner = scan_file(root, impl, target, {})
        if not inner:
            continue
        signature = "\0".join(sorted(f.site for f in inner))
        site = _fingerprint("delegated-legacy-suite", f"{impl}\0{signature}", 0)
        out.append(Finding(
            target=target,
            file=rel,
            kind="delegated-legacy-suite",
            site=site,
            line=1,
            excerpt=f"{len(inner)} delegated match(es) in {impl}",
        ))
    seen = set(delegated)
    queue = [(impl, 1) for impl in delegated]
    while queue:
        current, depth = queue.pop(0)
        if depth >= 4:
            continue
        for impl in _delegated_refs(root, current):
            if impl in seen:
                continue
            seen.add(impl)
            queue.append((impl, depth + 1))
            inner = scan_file(root, impl, target, {})
            if not inner:
                continue
            signature = "\0".join(sorted(f.site for f in inner))
            site = _fingerprint(
                "delegated-legacy-suite", f"{impl}\0{signature}", 0)
            out.append(Finding(
                target=target,
                file=rel,
                kind="delegated-legacy-suite",
                site=site,
                line=1,
                excerpt=f"{len(inner)} delegated match(es) in {impl} (transitive)",
            ))
    return out


# Permanent retirement guard: the centralized legacy suite homes must never
# return. Their contents were relocated into module test trees and shared
# runner fixtures under tests/shell/fixtures/ (M16).
RETIRED_TEST_HOMES = (
    "tests/shell/suites/",
    "tools/checks/policy/legacy-suites/",
)


def _retired_home_findings(root: Path) -> list[Finding]:
    out: list[Finding] = []
    for home in RETIRED_TEST_HOMES:
        base = root / home
        if not base.is_dir():
            continue
        for path in sorted(base.rglob("*")):
            if not path.is_file():
                continue
            rel = path.relative_to(root).as_posix()
            out.append(Finding(
                target="policy/retired-test-home",
                file=rel,
                kind="retired-test-home",
                site=_fingerprint("retired-test-home", rel, 0),
                line=1,
                excerpt=f"centralized legacy home {home} is retired; relocate into the owning module test tree",
            ))
    return out


def scan_repo(root: Path) -> list[Finding]:
    catalog_map = _targets_from_catalog(root)
    occurrences: dict[tuple[str, str], int] = {}
    findings: list[Finding] = _retired_home_findings(root)
    for rel in _walk_tests(root):
        target = _target_for(rel, catalog_map)
        findings.extend(scan_file(root, rel, target, occurrences))
        findings.extend(_delegated_findings(root, rel, target))
    findings.sort(key=lambda f: (f.target, f.file, f.kind, f.site))
    return findings


def load_ledger(path: Path, root: Path | None = None) -> Ledger:
    ledger = Ledger()
    if not path.is_file():
        ledger.errors.append(f"ledger missing: {path}")
        return ledger
    gov_owners = set()
    gov_maintainers = set()
    if root is None:
        for candidate in [path.resolve().parent, *path.resolve().parents]:
            if (candidate / "governance.toml").is_file():
                root = candidate
                break
    if root is not None and (root / "governance.toml").is_file():
        try:
            gov = tomllib.loads((root / "governance.toml").read_text(encoding="utf-8"))
            gov_owners = set((gov.get("owners") or {}).keys())
            gov_maintainers = set(gov.get("maintainers") or [])
        except Exception:
            gov_owners = set()
    try:
        data = tomllib.loads(path.read_text(encoding="utf-8"))
    except (OSError, tomllib.TOMLDecodeError) as exc:
        ledger.errors.append(f"ledger cannot be loaded: {exc}")
        return ledger
    for key in data:
        if key not in LEDGER_TOP_FIELDS:
            ledger.errors.append(f"ledger: unknown top-level key {key!r}")
    if data.get("schema") != 1:
        ledger.errors.append("ledger: schema must be 1")
    raw = data.get("exemption", [])
    if not isinstance(raw, list):
        ledger.errors.append("ledger: exemption must be an array of tables")
        return ledger
    seen = set()
    for i, item in enumerate(raw):
        if not isinstance(item, dict):
            ledger.errors.append(f"ledger exemption #{i}: not a table")
            continue
        unknown = set(item) - LEDGER_FIELDS
        if unknown:
            ledger.errors.append(
                f"ledger exemption #{i}: unknown fields {sorted(unknown)}"
            )
        missing = [k for k in LEDGER_FIELDS if not item.get(k)]
        if missing:
            ledger.errors.append(
                f"ledger exemption #{i}: missing {sorted(missing)}"
            )
            continue
        ex = Exemption(
            target=str(item["target"]), file=str(item["file"]),
            kind=str(item["kind"]), site=str(item["site"]),
            owner=str(item["owner"]), reason=str(item["reason"]),
            expires=str(item["expires"]),
        )
        if root is not None and (root / "governance.toml").is_file():
            if ex.owner not in gov_owners and ex.owner not in gov_maintainers:
                ledger.errors.append(
                    f"ledger exemption {ex.key()}: owner {ex.owner!r} is not in governance.toml")
        if ex.key() in seen:
            ledger.errors.append(f"ledger: duplicate exemption {ex.key()}")
            continue
        seen.add(ex.key())
        ledger.exemptions.append(ex)
    return ledger


def check_findings(findings: Iterable[Finding], ledger: Ledger,
                   today: str | None = None) -> list[str]:
    """Return gate errors for current findings against the ledger."""
    import datetime

    errors = list(ledger.errors)
    if today is None:
        today = datetime.date.today().isoformat()
    try:
        today_date = datetime.date.fromisoformat(today)
    except ValueError:
        errors.append(f"invalid today date: {today!r}")
        today_date = None

    ledger_by_key = {ex.key(): ex for ex in ledger.exemptions if ex.key()}
    finding_keys = set()
    for f in findings:
        key = f.key()
        if key in finding_keys:
            errors.append(f"duplicate source-coupling finding: {key}")
            continue
        finding_keys.add(key)
        if key not in ledger_by_key:
            errors.append(
                f"new source-coupling call site: {f.target} {f.file} "
                f"{f.kind} {f.site}"
            )
    for ex in ledger.exemptions:
        if ex.key() not in finding_keys:
            errors.append(
                f"stale source-coupling exemption: {ex.target} {ex.file} "
                f"{ex.kind} {ex.site}"
            )
        if today_date is not None:
            try:
                exp = datetime.date.fromisoformat(ex.expires)
            except ValueError:
                errors.append(f"invalid expiry {ex.expires!r} for {ex.target}")
                continue
            if exp < today_date:
                errors.append(
                    f"expired source-coupling exemption: {ex.target} {ex.file} "
                    f"expired {ex.expires}"
                )
    return errors


def make_ledger_text(findings: Iterable[Finding], root: Path,
                     owner: str, reason: str, expires: str) -> str:
    """Render a baseline ledger for review (requires explicit owner/reason/expiry)."""
    lines = [
        "# Source-coupling exemption ledger (shrink-only historical baseline).",
        "# Generated by tools/checks/source_coupling.py; entries must only retire.",
        "schema = 1",
        "",
    ]
    for f in sorted(findings, key=lambda x: (x.target, x.file, x.kind, x.site)):
        lines += [
            "[[exemption]]",
            f"target = {json.dumps(f.target)}",
            f"file = {json.dumps(f.file)}",
            f"kind = {json.dumps(f.kind)}",
            f"site = {json.dumps(f.site)}",
            f"owner = {json.dumps(owner)}",
            f"reason = {json.dumps(reason)}",
            f"expires = {json.dumps(expires)}",
            "",
        ]
    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(
        description="Inventory and check product-source coupling in behavior tests"
    )
    ap.add_argument("--root", default=None, help="repository root")
    ap.add_argument("--json", action="store_true", help="JSON report of findings")
    ap.add_argument("--ledger", default=None, help="exemption ledger TOML")
    ap.add_argument("--check", action="store_true",
                    help="check findings against ledger; fail on any new/expired/stale entry")
    ap.add_argument("--today", default=None, help="override today's date (YYYY-MM-DD)")
    ap.add_argument("--write-baseline", default=None,
                    help="write a baseline ledger (requires --owner --reason --expires)")
    ap.add_argument("--owner", default="", help="owner for --write-baseline")
    ap.add_argument("--reason", default="", help="reason for --write-baseline")
    ap.add_argument("--expires", default="", help="expiry YYYY-MM-DD for --write-baseline")
    args = ap.parse_args(argv)
    if args.write_baseline and args.check:
        print("--write-baseline and --check are mutually exclusive", file=sys.stderr)
        return 2
    root = _repo_root_from_arg(args.root)
    findings = scan_repo(root)
    if args.json:
        print(json.dumps([f.as_dict() for f in findings], indent=2, sort_keys=True))
    elif not args.check and not args.write_baseline:
        counts: dict[str, int] = {}
        for f in findings:
            counts[f.kind] = counts.get(f.kind, 0) + 1
        print(f"source-coupling findings: {len(findings)}")
        for kind, n in sorted(counts.items()):
            print(f"  {kind}: {n}")
    if args.write_baseline:
        if not (args.owner and args.reason and args.expires):
            print("--write-baseline requires --owner --reason --expires", file=sys.stderr)
            return 2
        Path(args.write_baseline).write_text(
            make_ledger_text(findings, root, args.owner, args.reason, args.expires),
            encoding="utf-8",
        )
        print(f"wrote {len(findings)} exemptions to {args.write_baseline}")
        return 0
    if args.check:
        if not args.ledger:
            print("--check requires --ledger", file=sys.stderr)
            return 2
        ledger = load_ledger(Path(args.ledger), root)
        errors = check_findings(findings, ledger, args.today)
        if errors:
            for e in errors:
                print(e, file=sys.stderr)
            print(f"source-coupling check failed: {len(errors)} error(s)", file=sys.stderr)
            return 1
        if not args.json:
            print(f"source-coupling check OK: {len(findings)} exempted call site(s)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
