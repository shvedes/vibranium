#!/usr/bin/env python3
"""Snapshot legacy assertion identities from a runner results directory.

Proposal-v5 §1.7: legacy bash/python targets have no structured case ids yet,
so their identities are at least ``(target, section, label, occurrence)`` with
cardinality. This tool reads a run's ``results.jsonl`` + ``logs/*.tsv`` and
emits a deterministic TOML/JSON snapshot consumed by retirement/lineage
validation during migration.

Usage:
    python3 tools/test-runner/legacy_snapshot.py --results-dir <dir> --out <file>
    python3 tools/test-runner/legacy_snapshot.py --results-dir <dir> --check <file>
"""
from __future__ import annotations

import argparse
import json
import sys
from collections import Counter
from pathlib import Path


def parse_jsonl(path: Path) -> list[dict]:
    records = []
    if not path.is_file():
        return records
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        if not line.strip():
            continue
        try:
            rec = json.loads(line)
        except ValueError:
            continue
        if isinstance(rec, dict) and rec.get("type") == "result":
            records.append(rec)
    return records


def map_targets(records: list[dict]) -> dict[Path, str]:
    """Map absolute/results-relative log tsv paths -> target id via records."""
    mapping: dict[Path, str] = {}
    for rec in records:
        tid = rec.get("id")
        log = rec.get("log")
        if not tid or not log:
            continue
        p = Path(log)
        # The log field is relative to results dir like 'logs/x.log'; its
        # sibling TSV is '<log>.results.tsv' (or without '.log' variants).
        mapping[p] = tid
    return mapping


def tsv_for_log(results_dir: Path, log_rel: str) -> Path:
    return results_dir / (log_rel + ".results.tsv")


def tsv_entries(path: Path) -> list[tuple[str, str, str]]:
    """Return [(section, label, detail)] in file order; malformed rows skipped."""
    rows = []
    if not path.is_file():
        return rows
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        if not line:
            continue
        parts = line.split("\t")
        if len(parts) < 4:
            continue
        # status, section, label, detail; only count assertion rows
        status, section, label, detail = parts[0], parts[1], parts[2], parts[3]
        if status not in ("PASS", "FAIL", "SKIP", "NOTE"):
            continue
        rows.append((section, label, detail))
    return rows


def snapshot(results_dir: Path) -> list[dict]:
    results_dir = results_dir.resolve()
    records = parse_jsonl(results_dir / "results.jsonl")
    targets: dict[str, list[tuple[str, str]]] = {}
    seen_logs = set()
    for rec in records:
        tid = rec.get("id")
        log = rec.get("log")
        if not tid or not log:
            continue
        tsv = tsv_for_log(results_dir, log)
        if tsv in seen_logs:
            continue
        seen_logs.add(tsv)
        entries = tsv_entries(tsv)
        if not entries:
            # Fallback: some results may name logs without .log suffix
            alt = results_dir / log
            if alt.is_file() and alt.name.endswith(".tsv"):
                entries = tsv_entries(alt)
        if entries:
            targets.setdefault(tid, []).extend((s, l) for s, l, _d in entries)
    # Also scan any TSV not referenced by results (e.g. legacy artifact)
    for tsv in sorted((results_dir / "logs").glob("*.tsv")):
        if tsv in seen_logs:
            continue
        stem = tsv.name
        for suffix in (".results.tsv", ".tsv"):
            if stem.endswith(suffix):
                stem = stem[: -len(suffix)]
                break
        if stem.endswith(".log"):
            stem = stem[:-4]
        tid = stem.replace("__", "/")
        entries = tsv_entries(tsv)
        if entries:
            targets.setdefault(tid, []).extend((s, l) for s, l, _d in entries)

    out = []
    for tid in sorted(targets):
        pairs = targets[tid]
        totals = Counter(pairs)
        seen_occ: Counter = Counter()
        assertions = []
        for section, label in pairs:
            seen_occ[(section, label)] += 1
            assertions.append({
                "section": section,
                "label": label,
                "occurrence": seen_occ[(section, label)],
                "cardinality": totals[(section, label)],
            })
        out.append({"id": tid, "assertions": assertions})
    return out


def _toml_str(s: str) -> str:
    return json.dumps(s)


def to_toml(entries: list[dict]) -> str:
    lines = [
        "# Legacy assertion identity snapshot (proposal-v5 §1.7).",
        "# Identity: (target, section, label, occurrence) with cardinality.",
        "schema = 1",
        "",
    ]
    for t in entries:
        lines.append("[[target]]")
        lines.append(f"id = {_toml_str(t['id'])}")
        lines.append(f"assertion_count = {len(t['assertions'])}")
        for a in t["assertions"]:
            lines.append("[[target.assertion]]")
            lines.append(f"section = {_toml_str(a['section'])}")
            lines.append(f"label = {_toml_str(a['label'])}")
            lines.append(f"occurrence = {a['occurrence']}")
            lines.append(f"cardinality = {a['cardinality']}")
        lines.append("")
    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--results-dir", required=True)
    ap.add_argument("--out", default=None)
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--check", default=None, help="fail if snapshot differs from file")
    args = ap.parse_args(argv)
    entries = snapshot(Path(args.results_dir))
    if args.json:
        print(json.dumps(entries, indent=2, sort_keys=True))
    text = to_toml(entries)
    if args.out:
        Path(args.out).write_text(text, encoding="utf-8")
        print(f"wrote {len(entries)} target snapshot(s) to {args.out}")
    if args.check:
        try:
            actual = Path(args.check).read_text(encoding="utf-8")
        except OSError as exc:
            print(f"snapshot check failed: {exc}", file=sys.stderr)
            return 1
        if actual != text:
            print(f"legacy assertion snapshot drift: {args.check}", file=sys.stderr)
            return 1
        print(f"legacy assertion snapshot check OK: {args.check}")
    if not args.out and not args.json and not args.check:
        print(f"targets: {len(entries)} assertions: {sum(len(e['assertions']) for e in entries)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
