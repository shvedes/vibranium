#!/usr/bin/env python3
"""Policy check architecture/harness: the shell assertion kit fails faithfully.

Wraps the throwaway-fixture harness self-test as a named policy check over
test-infrastructure. Each case in harness-test.sh runs its own private temp
suite; the only scratch used by this wrapper is a private results file.
"""
from __future__ import annotations

import os
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from report import Report, repo_root, root_arg  # noqa: E402

CHECK = "architecture/harness"
SUITE = "tools/checks/selftests/harness_kit_suite.sh"


def check(root: Path) -> Report:
    rep = Report(CHECK, "the assertion kit fails when it should, and reports it faithfully")
    suite = root / SUITE
    if not suite.is_file():
        rep.add("harness-suite-exists", [f"{SUITE}\tmissing"])
        return rep
    fd, results = tempfile.mkstemp(prefix="vb-policy-harness.",
                                   dir=os.environ.get("TMPDIR", "/tmp"))
    os.close(fd)
    try:
        env = dict(os.environ)
        env["SHELL_TEST_RESULTS"] = results
        env["TESTS_SHELL_DIR"] = str(root / "tests" / "shell")
        proc = subprocess.run(["bash", str(suite)], cwd=str(root), env=env,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                              text=True, errors="replace", timeout=300)
        rows = Path(results).read_text(encoding="utf-8", errors="replace").splitlines()
        fails = [line for line in rows if line.startswith("FAIL\t")]
        offs = [f"{SUITE}\t{line.split(chr(9))[2] if len(line.split(chr(9))) > 2 else line}"
                for line in fails]
        if proc.returncode != 0 and not offs:
            offs = [f"{SUITE}\texit {proc.returncode}: "
                    + " | ".join(proc.stdout.strip().splitlines()[-5:])]
        rep.add("harness-kit-failures", offs)
        rep.note(f"{len([r for r in rows if r.startswith('PASS\t')])} "
                 "kit self-assertions passed")
    finally:
        if os.path.exists(results):
            os.unlink(results)
    return rep


def main(argv: list[str] | None = None) -> int:
    ap = root_arg(__doc__)
    args = ap.parse_args(argv)
    return check(repo_root(args.root)).summary(as_json=args.json)


if __name__ == "__main__":
    raise SystemExit(main())
