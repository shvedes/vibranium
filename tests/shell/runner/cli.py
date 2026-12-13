"""Public test CLI.

    tests/shell/run-all.sh [--only PATTERN[,PATTERN]…] [--profile NAME]
                           [--ui] [--jobs N] [--list] [--baseline]
                           [--cache-mode reuse|cold|off]
                           [--results-dir DIR] [--keep-work]
                           [-v] [--quiet] [--no-color]

Exit contract: 0 all required contracts satisfied; 1 assertion
failure or unexpected pass of an expected failure; 2 infrastructure
failure (blocked required target, timeout, malformed/empty result,
invalid plan); 130 SIGINT; 143 SIGTERM.

--list and --baseline are discovery-only: no compilation, no service
startup, no execution. An invalid selection is an error (exit 2)
before anything runs — never a silent full-suite run.
"""
from __future__ import annotations

import argparse
import os
import sys
import time

from . import catalog as catalog_mod
from . import collector as collector_mod
from .scheduler import Scheduler


def repo_root():
    # tests/shell/runner/cli.py -> repo root is three levels up.
    here = os.path.dirname(os.path.abspath(__file__))
    return os.path.normpath(os.path.join(here, "..", "..", ".."))


def default_results_dir(repo):
    base = os.environ.get("XDG_STATE_HOME") or os.path.join(
        os.path.expanduser("~"), ".local", "state")
    stamp = time.strftime("%Y%m%dT%H%M%S")
    return os.path.join(base, "vibranium", "test-runs", f"{stamp}-{os.getpid()}")


def build_parser():
    ap = argparse.ArgumentParser(
        prog="run-all.sh",
        description="Vibranium shell test runner (headless profiles by default)")
    ap.add_argument("--only", default="", metavar="PATTERN[,PATTERN…]",
                    help="select targets: exact id, unique short name, group "
                         "(js, qml, static, cli, architecture, native, compositor), "
                         "group prefix ending in '/', or a unique prefix")
    ap.add_argument("--profile", default=None,
                    help="execution profile: headless (default), compositor, all")
    ap.add_argument("--ui", action="store_true",
                    help="legacy: include compositor-dependent targets "
                         "(profile 'all'); they are BLOCKed rather than run "
                         "against the host desktop — see ARCHITECTURE.md")
    ap.add_argument("--jobs", type=int, default=None,
                    help="max concurrent targets (default: effective CPUs, "
                         "bounded 1..16; weighted resource budget still applies)")
    ap.add_argument("--list", action="store_true",
                    help="list catalog targets and exit (no execution)")
    ap.add_argument("--baseline", action="store_true",
                    help="list the precise expected-failure registry and exit "
                         "(no execution)")
    ap.add_argument("--cache-mode", choices=["reuse", "cold", "off"], default="reuse",
                    help="native artifact cache: reuse (default), cold (always "
                         "build fresh into run-private staging), off (no cache)")
    ap.add_argument("--no-cache", action="store_true",
                    help="shortcut for --cache-mode off")
    ap.add_argument("--results-dir", default=None,
                    help="directory for results.jsonl, logs and work "
                         "(default: ~/.local/state/vibranium/test-runs/<id>)")
    ap.add_argument("--artifact-cache", default=None,
                    help="native artifact cache directory override")
    ap.add_argument("--keep-work", action="store_true",
                    help="retain per-target private work roots under the results dir")
    ap.add_argument("-v", "--verbose", action="store_true",
                    help="accepted for compatibility (logs are always retained)")
    ap.add_argument("--quiet", action="store_true",
                    help="suppress per-target status lines (summary + JSONL remain)")
    ap.add_argument("--no-color", action="store_true", help="disable colored status tokens")
    return ap


def main(argv=None):
    args = build_parser().parse_args(argv)
    repo = repo_root()
    catalog_path = os.path.join(repo, "tests/shell/catalog.toml")
    catalog, errors = catalog_mod.load_catalog(catalog_path, repo)
    if catalog is None:
        for e in errors:
            print(f"catalog error: {e}", file=sys.stderr)
        return 2
    xfails, xerrs = catalog_mod.load_expected_failures(
        os.path.join(repo, "tests/shell/expected-failures.toml"), catalog)
    errors += xerrs
    if errors:
        for e in errors:
            print(f"catalog error: {e}", file=sys.stderr)
        return 2

    color = collector_mod.use_color(False if args.no_color else None, sys.stdout)

    if args.baseline:
        if not xfails:
            print("No expected failures are registered.")
            print("Every selected target is expected to run and pass; "
                  "there is no waiver in force.")
        else:
            print(f"{len(xfails)} precisely-authorized expected failure(s):")
            for xf in xfails:
                print(f"  {xf['target']} :: {xf['assertion']}")
                print(f"    signature: {xf['signature']}")
                print(f"    reason: {xf['reason']}  owner: {xf['owner']}  expires: {xf['expires']}")
        return 0

    profile = args.profile or ("all" if args.ui else "headless")
    if profile not in catalog.profiles:
        print(f"unknown profile {profile!r}; choices: {', '.join(sorted(catalog.profiles))}",
              file=sys.stderr)
        return 2

    if args.list:
        if args.only:
            ids, sel_errs = catalog_mod.resolve_selection(catalog, args.only.split(","))
            if sel_errs:
                for e in sel_errs:
                    print(f"selection error: {e}", file=sys.stderr)
                return 2
            # --only overrides the profile filter, as in a real run.
            targets = [catalog.targets[i] for i in ids]
        else:
            targets = sorted(catalog.profile_targets(profile), key=lambda t: t.id)
        print(f"{len(targets)} target(s), profile={profile}")
        for t in targets:
            prof = ",".join(t.profiles) or "-"
            manual = " [manual]" if t.manual else ""
            print(f"  {t.id:<48} [{t.category}] ({prof}){manual}  {t.description}")
        return 0

    # Selection.
    skip_records = []
    if args.only:
        selected, sel_errs = catalog_mod.resolve_selection(catalog, args.only.split(","))
        if sel_errs:
            for e in sel_errs:
                print(f"selection error: {e}", file=sys.stderr)
            return 2
        if not selected:
            print("selection error: empty selection", file=sys.stderr)
            return 2
    else:
        selected = sorted(t.id for t in catalog.targets.values() if profile in t.profiles)
        if profile == "headless":
            for t in sorted(catalog.targets.values(), key=lambda x: x.id):
                if "compositor" in t.profiles:
                    why = "Excluded by execution profile 'headless' (compositor-dependent)"
                elif t.manual:
                    why = "Excluded by execution profile 'headless' (manual-only)"
                else:
                    continue
                skip_records.append(collector_mod.make_record(
                    t.id, description=t.description, category=t.category,
                    status="SKIP", reason=why, artifacts=list(t.artifacts)))

    if args.jobs is not None and args.jobs < 1:
        print("--jobs wants a positive integer", file=sys.stderr)
        return 2

    results_dir = args.results_dir or default_results_dir(repo)
    os.makedirs(os.path.join(results_dir, "logs"), exist_ok=True)
    cache_mode = "off" if args.no_cache else args.cache_mode
    if profile == "clean-build" and cache_mode == "reuse":
        # The clean-build profile's whole contract is building every
        # declared artifact from source through the normal preparation
        # infrastructure; a cache hit would silently void it.
        print("--profile clean-build requires --cache-mode cold (or off): "
              "cache reuse would not verify compilation", file=sys.stderr)
        return 2

    # The scheduler is the sole owner of resource budgets: the CLI
    # passes jobs_opt through and only reads the computed values back
    # for the header line (never recomputes them here).
    sched = Scheduler(
        catalog, selected, profile=profile, results_dir=results_dir,
        jobs_opt=args.jobs, cache_mode=cache_mode,
        cache_dir=args.artifact_cache, color=color, quiet=args.quiet,
        keep_work=args.keep_work, xfails=xfails, skip_records=skip_records)
    if not args.quiet:
        print(f"shell test suite — profile={profile} selected={len(selected)} "
              f"cpus={sched.cpus} slots={sched.slots} budget={sched.budget} "
              f"results={results_dir}",
              file=sys.stderr)
    return sched.run()


if __name__ == "__main__":
    sys.exit(main())
