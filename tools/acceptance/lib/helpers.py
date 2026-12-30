"""Subprocess/CLI and fixture helpers (stdlib only)."""
from __future__ import annotations

import json
import subprocess
import sys
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[3]
TOOLS = REPO / "tools"
RUNNER = REPO / "tests/shell/runner"


class Scratch:
    """Temporary directory with automatic cleanup."""

    def __init__(self, prefix: str = "vb-acceptance-"):
        self._tmp = tempfile.TemporaryDirectory(prefix=prefix)
        self.root = Path(self._tmp.name)

    def write(self, rel: str, content: str) -> Path:
        p = self.root / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(content, encoding="utf-8")
        return p

    def close(self) -> None:
        self._tmp.cleanup()


def run_cli(argv: list[str], *, cwd: Path | None = None,
            env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
    """Run a Python CLI with deterministic environment (no global PYTHONPATH)."""
    return subprocess.run(
        [sys.executable, *[str(a) for a in argv]],
        cwd=str(cwd or REPO),
        env=env,
        capture_output=True,
        text=True,
        timeout=180,
        check=False,
    )


def run_runner_cli(*args: str, cwd: Path | None = None) -> subprocess.CompletedProcess[str]:
    """Invoke the real runner CLI (`python3 -m runner.cli`) as a subprocess."""
    return subprocess.run(
        [sys.executable, "-B", "-m", "runner.cli", *[str(a) for a in args]],
        cwd=str(cwd or (RUNNER.parent)),
        env={"PYTHONPATH": str(RUNNER.parent), "PYTHONDONTWRITEBYTECODE": "1",
             "PATH": "/usr/bin:/bin"},
        capture_output=True,
        text=True,
        timeout=180,
        check=False,
    )


def run_json(argv: list[str], *, cwd: Path | None = None) -> tuple[int, dict | list | None, str, str]:
    """Run a CLI that emits a JSON document on stdout."""
    proc = run_cli(argv, cwd=cwd)
    try:
        data = json.loads(proc.stdout)
    except ValueError:
        data = None
    return proc.returncode, data, proc.stdout, proc.stderr


def write_result(path: Path, target_id: str, status: str, **extra) -> None:
    """Append one runner-compatible JSONL result record (type='result')."""
    rec = {"type": "result", "id": target_id, "status": status, "passed": 1,
           "failed": 0, "assertions": 1, "duration_ms": 1}
    rec.update(extra)
    with path.open("a", encoding="utf-8") as fh:
        fh.write(json.dumps(rec, sort_keys=True) + "\n")


def write_summary(path: Path, run_id: str, exit_code: int, counts: dict[str, int]) -> None:
    rec = {"type": "summary", "schema": 2, "run_id": run_id, "profile": "headless",
           "exit_code": exit_code, "elapsed_s": 0.01, "counts": counts}
    with path.open("a", encoding="utf-8") as fh:
        fh.write(json.dumps(rec, sort_keys=True) + "\n")
