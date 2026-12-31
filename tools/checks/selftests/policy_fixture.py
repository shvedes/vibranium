#!/usr/bin/env python3
"""Private scratch fixtures for policy-check mutation selftests.

Copies only the input subtrees a policy check reads into a temporary root so
each test can mutate one file without touching the checkout. The detector and
checks themselves come from the real repository; product files are never
modified.
"""
from __future__ import annotations

import shutil
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[3]
SUBTREES = ("shell", "src/ui-kit/Vibranium/Common", "tests/shell/lib",
            "tools/checks/selftests/harness_kit_suite.sh")


class PolicyFixture:
    def __init__(self, subtrees: tuple[str, ...] = SUBTREES):
        self.tmp = tempfile.TemporaryDirectory(prefix="vb-policy-mutation-")
        self.root = Path(self.tmp.name)
        for rel in subtrees:
            src = REPO / rel
            dst = self.root / rel
            dst.parent.mkdir(parents=True, exist_ok=True)
            if src.is_dir():
                shutil.copytree(src, dst, symlinks=True)
            elif src.is_file():
                shutil.copy2(src, dst)

    def read(self, rel: str) -> str:
        return (self.root / rel).read_text(encoding="utf-8", errors="replace")

    def write(self, rel: str, text: str) -> None:
        path = self.root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")

    def mutate(self, rel: str, old: str, new: str) -> None:
        text = self.read(rel)
        assert old in text, f"mutation anchor missing in {rel}: {old!r}"
        self.write(rel, text.replace(old, new, 1))

    def restore(self, rel: str) -> None:
        src = REPO / rel
        dst = self.root / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        if src.is_dir():
            shutil.rmtree(dst, ignore_errors=True)
            shutil.copytree(src, dst, symlinks=True)
        else:
            shutil.copy2(src, dst)

    def close(self) -> None:
        self.tmp.cleanup()
