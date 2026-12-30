#!/usr/bin/env python3
"""python-contract adapter wrapper: invokes an existing *-test.py suite."""
from __future__ import annotations

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from adapters.contract.suite import main  # noqa: E402

if __name__ == "__main__":
    sys.exit(main(adapter="python-contract", default_runner="python3"))
