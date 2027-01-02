#!/usr/bin/env python3
"""Read the single pinned vibranium-themes commit and materialize its checkout.

The pin lives in packaging/themes.commit; CI, package builds, Update Vibranium
and the checkout installer/updater all call this helper so every route uses the
exact theme version that CI tested. VB_THEMES_DIR / --themes-dir always takes
precedence for explicit local overrides.
"""
from __future__ import annotations

import argparse
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PIN_FILE = ROOT / "packaging/themes.commit"
THEMES_REPO = os.environ.get(
    "VB_THEMES_REPO", "https://github.com/shvedes/vibranium-themes.git")


def pinned_commit(root: Path = ROOT) -> str:
    value = (root / "packaging/themes.commit").read_text(
        encoding="utf-8").strip()
    lines = [line.strip() for line in value.splitlines()
             if line.strip() and not line.lstrip().startswith("#")]
    if len(lines) != 1 or len(lines[0]) != 40 or any(
            c not in "0123456789abcdef" for c in lines[0]):
        raise SystemExit(f"invalid themes commit pin in {root / 'packaging/themes.commit'}")
    return lines[0]


def _git(*args: str) -> None:
    subprocess.run(["git", *args], check=True,
                   stdout=subprocess.PIPE, stderr=subprocess.STDOUT)


def _git_text(*args: str) -> str:
    proc = subprocess.run(["git", *args], check=True,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    return proc.stdout.strip()


def pinned_date(dest: Path, commit: str | None = None) -> str:
    """Return YYYYMMDD for the pinned theme commit when it is available."""
    dest = Path(dest)
    marker = dest / ".vibranium-themes-date"
    marker_commit = dest / ".vibranium-themes-commit"
    recorded = marker_commit.read_text(encoding="utf-8").strip() if marker_commit.is_file() else ""
    if marker.is_file() and (commit is None or recorded == commit):
        value = marker.read_text(encoding="utf-8").strip()
        if len(value) == 8 and value.isdigit():
            return value
    if commit and (dest / ".git").exists():
        try:
            value = _git_text("-C", str(dest), "show", "-s", "--format=%cs", commit)
        except (OSError, subprocess.SubprocessError):
            return ""
        value = value.replace("-", "")
        return value if len(value) == 8 and value.isdigit() else ""
    return ""


def materialize(dest: Path, *, commit: str | None = None,
                repo: str = THEMES_REPO,
                force: bool = False) -> Path:
    """Fetch the pinned themes commit into dest and replace it atomically."""
    sha = commit or pinned_commit()
    dest = dest.resolve()
    if dest.exists():
        if not dest.is_dir():
            raise SystemExit(f"themes destination is not a themes checkout: {dest}")
        marker = dest / ".vibranium-themes-commit"
        current = marker.read_text(encoding="utf-8").strip() if marker.is_file() else ""
        if (not force and current == sha and (dest / "THEME_FORMAT").is_file()
                and pinned_date(dest)):
            return dest
        # A git clone is a working checkout (possibly with uncommitted edits):
        # keep it as-is and warn instead of enforcing the pin or replacing it.
        if (dest / ".git").exists():
            print(
                f"warning: using existing themes git checkout at {dest}; "
                f"pinned commit {sha[:12]} is not enforced",
                file=sys.stderr,
            )
            return dest
        if not (dest / "THEME_FORMAT").is_file() and any(dest.iterdir()):
            raise SystemExit(f"themes destination is not a themes checkout: {dest}")
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = Path(tempfile.mkdtemp(prefix=".vb-themes-", dir=str(dest.parent)))
    old = dest.parent / f".{dest.name}.old.{os.getpid()}"
    try:
        # Fetch only the pinned commit: no full history and no old theme
        # versions accumulate, and nothing is swapped until the new tree is ready.
        _git("init", "-q", str(tmp))
        _git("-C", str(tmp), "fetch", "--quiet", "--depth", "1", "--no-tags",
             repo, sha)
        _git("-C", str(tmp), "checkout", "--quiet", "--detach", "FETCH_HEAD")
        if not (tmp / "THEME_FORMAT").is_file():
            raise SystemExit(f"pinned themes commit {sha} lacks THEME_FORMAT")
        date = _git_text("-C", str(tmp), "show", "-s", "--format=%cs", "FETCH_HEAD")
        date = date.replace("-", "")
        if len(date) != 8 or not date.isdigit():
            raise SystemExit(f"pinned themes commit {sha} has an invalid commit date")
        shutil.rmtree(tmp / ".git")
        (tmp / ".vibranium-themes-commit").write_text(sha + "\n", encoding="utf-8")
        (tmp / ".vibranium-themes-date").write_text(date + "\n", encoding="utf-8")
        if dest.exists():
            if old.exists():
                shutil.rmtree(old)
            dest.rename(old)
        tmp.rename(dest)
        if old.exists():
            shutil.rmtree(old)
    except subprocess.CalledProcessError as exc:
        raise SystemExit(
            f"failed to materialize vibranium-themes@{sha[:12]} from {repo}: "
            f"{exc.stdout.decode(errors='replace')[-2000:]}") from exc
    finally:
        if tmp.exists():
            shutil.rmtree(tmp)
        if old.exists() and not dest.exists():
            old.rename(dest)
    return dest


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--print", action="store_true", help="print the pinned commit")
    ap.add_argument("--dest", default=None,
                    help="materialize the pinned commit into this directory")
    ap.add_argument("--repo", default=THEMES_REPO,
                    help="themes git repository URL (or VB_THEMES_REPO)")
    ap.add_argument("--force", action="store_true",
                    help="replace an existing checkout even if its pin matches")
    args = ap.parse_args(argv)
    if args.dest:
        materialize(Path(args.dest), repo=args.repo, force=args.force)
    print(pinned_commit())
    return 0


if __name__ == "__main__":
    sys.exit(main())
