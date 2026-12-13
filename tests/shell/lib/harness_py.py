"""Python assertion harness with the tests/shell/lib/harness.sh contract.

Same TSV result file (status, section, label, detail; newline, carriage
return and tab escaped), the same bounded failure detail (20 lines, 4096
bytes, omitted count stated), the same SHELL_TEST_RESULTS ownership rule
(runner-provided file is kept, a private file is removed on exit), and the
same exit codes: summary() returns 0 when nothing failed, 1 otherwise;
block() records BLOCKED and exits 77.
"""
from __future__ import annotations

import atexit
import os
import sys
import tempfile

DETAIL_LINES = 20
DETAIL_BYTES = 4096


def _head(text):
    lines = str(text).splitlines()
    out = []
    nbytes = 0
    for line in lines:
        if len(out) >= DETAIL_LINES or nbytes + len(line) + 1 > DETAIL_BYTES:
            break
        out.append(line)
        nbytes += len(line) + 1
    s = "\n".join(out)
    if len(lines) > len(out):
        omitted = f"... ({len(lines) - len(out)}) more line(s) omitted"
        s = s + "\n" + omitted if out else omitted
    return s


def _esc(value):
    return str(value).replace("\n", "\\n").replace("\r", "\\r").replace("\t", "\\t")


class Harness:
    def __init__(self, name, desc=""):
        self.name = name
        self.desc = desc
        self.section_name = ""
        self.tpass = 0
        self.tfail = 0
        self.ttotal = 0
        self.tnotes = 0
        path = os.environ.get("SHELL_TEST_RESULTS")
        if not path:
            fd, path = tempfile.mkstemp(
                prefix="vb-shell-results.", dir=os.environ.get("TMPDIR", "/tmp"))
            os.close(fd)
            atexit.register(lambda p=path: os.path.exists(p) and os.unlink(p))
        self.results = path
        colored = sys.stdout.isatty() and not os.environ.get("NO_COLOR")
        self.c_green = "\033[0;32m" if colored else ""
        self.c_red = "\033[0;31m" if colored else ""
        self.c_cyan = "\033[0;36m" if colored else ""
        self.c_yellow = "\033[0;33m" if colored else ""
        self.c_dim = "\033[0;90m" if colored else ""
        self.c_bold = "\033[1m" if colored else ""
        self.c_reset = "\033[0m" if colored else ""
        print(f"{self.c_bold}{name}{self.c_reset}", end="")
        if desc:
            print(f" {self.c_dim}- {desc}{self.c_reset}", end="")
        print()

    def _record(self, status, label, detail=""):
        detail = _esc(_head(detail))
        with open(self.results, "a", encoding="utf-8") as fh:
            fh.write(f"{status}\t{_esc(self.section_name)}\t{_esc(label)}\t{detail}\n")

    def section(self, name):
        self.section_name = name
        print(f"\n{self.c_cyan}--- {name} ---{self.c_reset}")

    def note(self, text):
        self.tnotes += 1
        print(f"  {self.c_yellow}note{self.c_reset} {text}")
        self._record("NOTE", text)

    def skip(self, label, reason="no reason given"):
        print(f"  {self.c_dim}[{self.ttotal + 1:02d}]{self.c_reset} "
              f"{self.c_yellow}SKIP{self.c_reset} {label} "
              f"{self.c_dim}({reason}){self.c_reset}")
        self._record("SKIP", label, reason)
        self.ttotal += 1

    def block(self, reason):
        print(f"\n{self.c_cyan}BLOCKED{self.c_reset} {reason}")
        self._record("BLOCKED", self.name, reason)
        raise SystemExit(77)

    def ok(self, label, detail=""):
        self.tpass += 1
        self.ttotal += 1
        self._record("PASS", label, detail)
        print(f"  {self.c_dim}[{self.ttotal:02d}]{self.c_reset} "
              f"{self.c_green}PASS{self.c_reset} {label}")

    def no(self, label, detail=""):
        self.tfail += 1
        self.ttotal += 1
        detail = _head(detail)
        self._record("FAIL", label, detail)
        print(f"  {self.c_dim}[{self.ttotal:02d}]{self.c_reset} "
              f"{self.c_red}FAIL{self.c_reset} {label}")
        for line in detail.splitlines():
            print(f"        {self.c_dim}{line}{self.c_reset}")

    def eq(self, label, expected, actual):
        if str(expected) == str(actual):
            self.ok(label)
        else:
            self.no(label, f"expect: {expected}\ngot:    {actual}")

    def count(self, label, expected, actual):
        if str(expected) == str(actual):
            self.ok(label)
        else:
            self.no(label, f"expect count: {expected}, got: {actual}")

    def ne(self, label, unexpected, actual):
        if str(unexpected) != str(actual):
            self.ok(label)
        else:
            self.no(label, f"must not be: {unexpected}")

    def contains(self, label, needle, haystack):
        if str(needle) in str(haystack):
            self.ok(label)
        else:
            self.no(label, f"must contain: {needle}\ngot:           {haystack}")

    def not_contains(self, label, needle, haystack):
        if str(needle) not in str(haystack):
            self.ok(label)
        else:
            self.no(label, f"must not contain: {needle}\ngot:              {haystack}")

    def match(self, label, pattern, actual):
        import re

        if re.search(pattern, str(actual)):
            self.ok(label)
        else:
            self.no(label, f"must match: {pattern}\ngot:        {actual}")

    def not_match(self, label, pattern, actual):
        import re

        if not re.search(pattern, str(actual)):
            self.ok(label)
        else:
            self.no(label, f"must not match: {pattern}\ngot:            {actual}")

    def empty(self, label, value):
        if not value:
            self.ok(label)
        else:
            self.no(label, f"must be empty, got: {value}")

    def not_empty(self, label, value):
        if value:
            self.ok(label)
        else:
            self.no(label, "must not be empty")

    def true(self, label, cond):
        if cond:
            self.ok(label)
        else:
            self.no(label, "expected true")

    def false(self, label, cond):
        if not cond:
            self.ok(label)
        else:
            self.no(label, "expected false")

    def file(self, label, path):
        if os.path.isfile(path) and os.access(path, os.R_OK):
            self.ok(label)
        else:
            self.no(label, f"not a readable file: {path}")

    def no_file(self, label, path):
        if not os.path.exists(path):
            self.ok(label)
        else:
            self.no(label, f"must not exist: {path}")

    def summary(self):
        rule = "=" * 62
        print(f"\n{rule}")
        if self.tfail == 0:
            text = f"  {self.c_green}{self.tpass} passed{self.c_reset}"
        else:
            text = (f"  {self.c_green}{self.tpass} passed{self.c_reset}  "
                    f"{self.c_red}{self.tfail} failed{self.c_reset}  {self.ttotal} total")
        if self.tnotes > 0:
            text += f"  {self.c_yellow}{self.tnotes} note{self.c_reset}"
        text += f"  {self.c_dim}({self.name}){self.c_reset}"
        print(text)
        print(f"{rule}\n")
        return 0 if self.tfail == 0 else 1
