"""Small test helpers shared by adapter selftests."""
from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ADAPTERS = Path(__file__).resolve().parents[1]


def adapter_script(name: str) -> Path:
    return ADAPTERS / name


def run_adapter(name: str, argv: list[str], *, env: dict | None = None,
                timeout: float = 60) -> subprocess.CompletedProcess:
    full_env = dict(os.environ)
    full_env["NO_COLOR"] = "1"
    if env:
        full_env.update(env)
    return subprocess.run(
        [sys.executable, str(adapter_script(name))] + argv,
        capture_output=True, text=True, env=full_env, timeout=timeout)


def kv_of(stdout: str) -> dict[str, str]:
    return dict(ln.split("=", 1) for ln in stdout.splitlines()
                if "=" in ln and not ln.startswith("##"))


class AdapterCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="vb-adapter-test-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.tsv = self.root / "results.tsv"
        self.manifest = self.root / "results.json"

    def write(self, rel: str, content: str, *, executable: bool = False) -> Path:
        p = self.root / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(content, encoding="utf-8")
        if executable:
            p.chmod(0o755)
        return p

    def results(self):
        with open(self.manifest, encoding="utf-8") as fh:
            return json.load(fh)

    def tsv_rows(self):
        text = self.tsv.read_text(encoding="utf-8") if self.tsv.exists() else ""
        return [ln.split("\t") for ln in text.splitlines() if ln]
