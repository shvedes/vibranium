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


def materialize(dest: Path, *, commit: str | None = None,
                repo: str = THEMES_REPO,
                force: bool = False) -> Path:
    """Clone the pinned themes commit into dest (detached, no .git history)."""
    sha = commit or pinned_commit()
    dest = dest.resolve()
    if dest.is_dir() and (dest / "THEME_FORMAT").is_file():
        if not force:
            current = (dest / ".vibranium-themes-commit").read_text(
                encoding="utf-8").strip() if (dest / ".vibranium-themes-commit").is_file() else ""
            if current == sha:
                return dest
        shutil.rmtree(dest)
    elif dest.exists():
        raise SystemExit(f"themes destination is not a themes checkout: {dest}")
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = Path(tempfile.mkdtemp(prefix="vb-themes-", dir=str(dest.parent)))
    try:
        subprocess.run(["git", "clone", "--no-checkout", repo, str(tmp)],
                       check=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        subprocess.run(["git", "-C", str(tmp), "checkout", "--detach", sha],
                       check=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        if not (tmp / "THEME_FORMAT").is_file():
            raise SystemExit(f"pinned themes commit {sha} lacks THEME_FORMAT")
        shutil.rmtree(tmp / ".git")
        (tmp / ".vibranium-themes-commit").write_text(sha + "\n", encoding="utf-8")
        tmp.rename(dest)
    except subprocess.CalledProcessError as exc:
        raise SystemExit(
            f"failed to materialize vibranium-themes@{sha[:12]} from {repo}: "
            f"{exc.stdout.decode(errors='replace')[-2000:]}") from exc
    finally:
        if tmp.exists():
            shutil.rmtree(tmp)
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
