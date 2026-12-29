#!/usr/bin/env python3
"""Structured violation reporting for policy checks.

Every policy check emits machine-readable violation rows prefixed with
``VB_POLICY_VIOLATION `` (one JSON object per row) so the harness can collect
violations without scraping human-readable text. Rows carry the rule id,
offending path, optional module/owner and a short detail. Checks never mutate
the repository; mutation fixtures live in private scratch roots passed via
``--root``.
"""
from __future__ import annotations

import argparse
import json
import sys
from dataclasses import dataclass, field
from pathlib import Path

PREFIX = "VB_POLICY_VIOLATION "


@dataclass
class Violation:
    rule: str
    file: str
    detail: str = ""
    module: str = ""
    owner: str = ""

    def as_dict(self, check: str = "") -> dict:
        d = {"check": check, "rule": self.rule, "file": self.file}
        if self.detail:
            d["detail"] = self.detail
        if self.module:
            d["module"] = self.module
        if self.owner:
            d["owner"] = self.owner
        return d


@dataclass
class Report:
    check: str
    description: str = ""
    violations: list[Violation] = field(default_factory=list)
    notes: list[str] = field(default_factory=list)
    passed_rules: int = 0

    def add(self, rule: str, offenders: list[str] | list[Violation], *,
            module: str = "", owner: str = "") -> bool:
        """Record a rule: pass when *offenders* is empty, otherwise one row per offender."""
        if not offenders:
            self.passed_rules += 1
            return True
        for item in offenders:
            if isinstance(item, Violation):
                v = item
            else:
                text = str(item)
                if "\t" in text:
                    file, _, detail = text.partition("\t")
                elif ":" in text:
                    file, _, detail = text.partition(":")
                else:
                    file, detail = "", text
                v = Violation(rule, file, detail.strip(), module, owner)
            self.violations.append(v)
            print(PREFIX + json.dumps(v.as_dict(self.check), sort_keys=True))
        return False

    def note(self, text: str) -> None:
        self.notes.append(text)

    def summary(self, *, as_json: bool = False) -> int:
        if as_json:
            print(json.dumps({
                "check": self.check,
                "status": "PASS" if not self.violations else "FAIL",
                "passed_rules": self.passed_rules,
                "violations": [v.as_dict(self.check) for v in self.violations],
                "notes": self.notes,
            }, indent=2, sort_keys=True))
        else:
            print(f"{self.check} - {self.description}")
            print(f"rules passed: {self.passed_rules}; violations: {len(self.violations)}")
            for n in self.notes:
                print(f"  note: {n}")
            for v in self.violations:
                loc = f" {v.file}" if v.file else ""
                det = f": {v.detail}" if v.detail else ""
                print(f"  VIOLATION [{v.rule}]{loc}{det}")
        return 0 if not self.violations else 1


def root_arg(description: str) -> argparse.ArgumentParser:
    ap = argparse.ArgumentParser(description=description)
    ap.add_argument("--root", default=".", help="repository root (read-only)")
    ap.add_argument("--json", action="store_true", help="emit a JSON summary")
    return ap


def repo_root(path: str) -> Path:
    return Path(path).resolve()
