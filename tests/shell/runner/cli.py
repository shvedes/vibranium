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
import json
import os
import subprocess
import sys
import time
from pathlib import Path

from . import catalog as catalog_mod
from . import collector as collector_mod
from .scheduler import Scheduler


def repo_root():
    # Explicit root contract (proposal-v5 §3.2); relative derivation is the
    # legacy fallback for an unrelocated checkout.
    env_root = os.environ.get("VB_REPO_ROOT")
    if env_root:
        return os.path.normpath(os.path.abspath(env_root))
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
    ap.add_argument("--cache-mode", choices=["reuse", "reuse-only", "cold", "off"],
                    default="reuse",
                    help="native artifact cache: reuse (default), reuse-only "
                         "(consume cache entries only; never build or mutate), "
                         "cold (always build fresh into run-private staging), "
                         "off (no cache)")
    ap.add_argument("--reuse-only", action="store_true",
                    help="shortcut for --cache-mode reuse-only: fail closed on "
                         "cache miss instead of building")
    ap.add_argument("--no-cache", action="store_true",
                    help="shortcut for --cache-mode off")
    ap.add_argument("--results-dir", default=None,
                    help="directory for results.jsonl, logs and work "
                         "(default: ~/.local/state/vibranium/test-runs/<id>)")
    ap.add_argument("--artifact-cache", default=None,
                    help="native artifact cache directory override")
    ap.add_argument("--keep-work", action="store_true",
                    help="retain per-target private work roots under the results dir")
    ap.add_argument("--prepare-artifacts", action="store_true",
                    help="build declared artifacts only (no target tests)")
    ap.add_argument("-v", "--verbose", action="store_true",
                    help="accepted for compatibility (logs are always retained)")
    ap.add_argument("--quiet", action="store_true",
                    help="suppress per-target status lines (summary + JSONL remain)")
    ap.add_argument("--no-color", action="store_true", help="disable colored status tokens")
    ap.add_argument("--aggregate", action="store_true",
                    help="aggregate frozen plan results across shards (no execution)")
    ap.add_argument("--plan", default=None, help="frozen canonical plan JSON (with --aggregate)")
    ap.add_argument("--result-file", action="append", default=[],
                    help="per-shard results JSONL (repeatable; with --aggregate)")
    ap.add_argument("--aggregate-json", action="store_true",
                    help="print aggregate summary as JSON")
    ap.add_argument("--catalog", default=None,
                    help="catalog TOML override (default: tests/shell/catalog.toml)")
    ap.add_argument("--shard", default=None,
                    help="run shard I/N of the frozen plan (requires --plan)")
    ap.add_argument("--affected", default=None, metavar="BASE..HEAD",
                    help="PR fast path: conservative affected selection from "
                         "changed files (requires frozen --plan and --gate-kind pr)")
    for flag in ("--gate-kind", "--base-sha", "--head-sha", "--merge-sha",
                 "--source-sha", "--image-digest", "--bundle-digest",
                 "--packages-digest", "--manifest-digest", "--dependency-digest"):
        ap.add_argument(flag, default=None)
    return ap


def affected_selection(repo, plan, change_range):
    """Run conservative affected selection over a frozen plan.

    Returns (selected_target_ids, info, changed_paths) or raises ValueError
    on any infrastructure failure (fail closed).
    """
    tools_dir = os.path.join(repo, "tools/test-runner")
    if not os.path.isdir(tools_dir):
        raise ValueError("affected selection requires tools/test-runner manifests")
    if tools_dir not in sys.path:
        sys.path.insert(0, tools_dir)
    try:
        import affected as affected_mod
        import manifest as manifest_mod
    except ImportError as exc:
        raise ValueError(f"cannot load affected selection: {exc}") from exc
    for t in plan.get("targets", []):
        if not (t.get("module") or t.get("modules") or t.get("uses-modules")):
            raise ValueError(
                f"frozen plan target {t.get('id')!r} lacks module metadata "
                "for affected selection")
    modules, _gov, _cur_plan, errs = manifest_mod.validate_repo(Path(repo))
    if errs:
        raise ValueError("manifest validation failed: " + "; ".join(errs[:5]))
    changed = affected_mod.git_changed_files(Path(repo), change_range)
    selected, info = affected_mod.affected_targets(plan, modules, changed)
    return selected, info, changed


def _docs_only_no_tests(provenance, results_dir, profile):
    """Emit run/summary provenance for an explicit NO_TESTS_AFFECTED PR."""
    os.makedirs(os.path.join(results_dir, "logs"), exist_ok=True)
    run_id = f"run-{int(time.time())}-{os.getpid()}"
    col = collector_mod.Collector(
        os.path.join(results_dir, "results.jsonl"), run_id, profile,
        provenance=provenance, quiet=True, stream=sys.stderr)
    col.finish(0.0, 0, extra={
        "verdict": "NO_TESTS_AFFECTED",
        "selection_kind": "affected",
        "selection_reason": provenance.get("selection_reason", ""),
        "affected_non_gate": True,
    })
    print("NO_TESTS_AFFECTED: documentation/governance only; no targets selected")


def main(argv=None):
    args = build_parser().parse_args(argv)
    if args.aggregate and args.affected:
        print("--affected cannot be combined with --aggregate (full gate is unaffected)",
              file=sys.stderr)
        return 2
    if args.aggregate:
        from . import aggregate as agg_mod
        if not args.plan or not args.result_file:
            print("--aggregate requires --plan and at least one --result-file", file=sys.stderr)
            return 2
        plan, errs = agg_mod.load_plan(Path(args.plan))
        if plan is None or errs:
            for e in errs:
                print(e, file=sys.stderr)
            return 2
        code, summary, errs = agg_mod.aggregate(plan, [Path(p) for p in args.result_file])
        if args.aggregate_json:
            print(json.dumps(summary, indent=2, sort_keys=True))
        else:
            print(f"aggregate verdict: {summary['verdict']} "
                  f"({summary['targets_recorded']}/{summary['targets_expected']} targets)")
            print("statuses: " + ", ".join(
                f"{k}={v}" for k, v in sorted(summary["status_counts"].items())))
            for e in errs:
                print(f"  {e}", file=sys.stderr)
        return code
    repo = repo_root()
    catalog_path = args.catalog or os.path.join(repo, "tests/shell/catalog.toml")
    catalog, errors = catalog_mod.load_catalog(catalog_path, repo)
    if catalog is None:
        for e in errors:
            print(f"catalog error: {e}", file=sys.stderr)
        return 2
    xfails, xerrs = catalog_mod.load_expected_failures(
        os.path.join(repo, "tests/shell/expected-failures.toml"), catalog)
    quarantines, qerrs = catalog_mod.load_quarantine(
        os.path.join(repo, "tests/shell/quarantine.toml"), catalog)
    errors += xerrs + qerrs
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
        if quarantines:
            print(f"{len(quarantines)} quarantined target(s):")
            for q in quarantines:
                print(f"  {q['target']} ({q['platform']}/{q['adapter']}/{q['image']})")
                print(f"    owner: {q['owner']}  issue: {q['issue']}  expires: {q['expires']}")
                print(f"    evidence: {q['evidence']}")
        else:
            print("No quarantine entries are registered.")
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
            print(f"  {t.id}")
        return 0

    # Provenance metadata (run-level; trusted workflow supplies SHAs/digests).
    provenance = {
        "gate_kind": args.gate_kind,
        "base_sha": args.base_sha,
        "head_sha": args.head_sha,
        "merge_group_sha": args.merge_sha,
        "source_sha": args.source_sha,
        "image_digest": args.image_digest,
        "bundle_digest": args.bundle_digest,
        "packages_digest": args.packages_digest,
        "manifest_digest": args.manifest_digest,
        "dependency_digest": args.dependency_digest,
    }
    if args.affected and not args.plan:
        print("--affected requires a frozen --plan", file=sys.stderr)
        return 2
    if args.affected and args.gate_kind != "pr":
        print("--affected is a PR fast path only (requires --gate-kind pr)",
              file=sys.stderr)
        return 2
    if args.affected and (args.only or args.shard):
        print("--affected cannot be combined with --only or --shard",
              file=sys.stderr)
        return 2
    if args.shard and not args.plan:
        print("--shard requires --plan", file=sys.stderr)
        return 2

    # Selection.
    skip_records = []
    plan_meta = {}
    if args.plan:
        from . import aggregate as agg_mod
        plan, perrs = agg_mod.load_plan(Path(args.plan))
        if plan is None or perrs:
            for e in perrs:
                print(f"plan error: {e}", file=sys.stderr)
            return 2
        plan_ids = {t["id"] for t in plan["targets"]}
        plan_meta = {t["id"]: t for t in plan["targets"]}
        if not provenance.get("plan_digest"):
            provenance["plan_digest"] = plan.get("digest")
        if args.shard:
            try:
                idx, count = agg_mod.validate_shard_spec(args.shard)
            except ValueError as exc:
                print(str(exc), file=sys.stderr)
                return 2
            for e in agg_mod.validate_shard_coverage(plan, count):
                print(f"shard error: {e}", file=sys.stderr)
                return 2
            selected = agg_mod.shard_targets(plan, count)[idx - 1]
            provenance["shard"] = args.shard
        elif args.affected:
            try:
                selected, info, changed = affected_selection(repo, plan, args.affected)
            except (ValueError, OSError, subprocess.SubprocessError) as exc:
                print(f"affected selection error: {exc}", file=sys.stderr)
                return 2
            provenance.update({
                "selection_kind": "affected",
                "selection_reason": info.get("reason", ""),
                "affected_range": args.affected,
                "affected_all_required": bool(info.get("all_required")),
                "affected_changed": changed,
                "affected_non_gate": True,
            })
            if not selected:
                if "NO_TESTS_AFFECTED" in info.get("reason", ""):
                    results_dir = args.results_dir or default_results_dir(repo)
                    _docs_only_no_tests(provenance, results_dir, profile)
                    return 0
                print("affected selection error: empty code selection "
                      "(infrastructure failure)", file=sys.stderr)
                return 2
        else:
            selected = sorted(plan_ids)
            provenance["selection_kind"] = "frozen-plan"
        unknown = [i for i in selected if i not in catalog.targets]
        if unknown:
            print(f"plan targets not in catalog: {', '.join(unknown[:5])}", file=sys.stderr)
            return 2
        if args.only and not args.affected:
            only_ids, sel_errs = catalog_mod.resolve_selection(catalog, args.only.split(","))
            if sel_errs:
                for e in sel_errs:
                    print(f"selection error: {e}", file=sys.stderr)
                return 2
            selected = [i for i in selected if i in set(only_ids)]
            if not selected:
                print("selection error: empty selection", file=sys.stderr)
                return 2
    elif args.only:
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
                    status="SKIP", reason=why, artifacts=list(t.artifacts),
                    **t.provenance()))

    # Frozen-plan shards still honor the execution profile: a plan target
    # outside the profile gets an explicit SKIP record on the shard it was
    # assigned to rather than running against the host.
    if args.plan and not args.affected:
        runnable = []
        for tid in selected:
            t = catalog.targets.get(tid)
            if t is None:
                runnable.append(tid)
                continue
            if profile in t.profiles and not t.manual:
                runnable.append(tid)
                continue
            if "compositor" in t.profiles:
                why = (f"Excluded by execution profile '{profile}' "
                       "(compositor-dependent)")
            elif t.manual:
                why = f"Excluded by execution profile '{profile}' (manual-only)"
            else:
                why = f"Excluded by execution profile '{profile}'"
            skip_records.append(collector_mod.make_record(
                t.id, description=t.description, category=t.category,
                status="SKIP", reason=why, artifacts=list(t.artifacts),
                **t.provenance()))
        selected = runnable

    if args.jobs is not None and args.jobs < 1:
        print("--jobs wants a positive integer", file=sys.stderr)
        return 2

    results_dir = args.results_dir or default_results_dir(repo)
    os.makedirs(os.path.join(results_dir, "logs"), exist_ok=True)
    if args.reuse_only and (args.no_cache or args.cache_mode != "reuse"):
        print("--reuse-only cannot be combined with --no-cache or "
              "--cache-mode", file=sys.stderr)
        return 2
    cache_mode = "reuse-only" if args.reuse_only else (
        "off" if args.no_cache else args.cache_mode)
    if profile == "clean-build" and cache_mode in ("reuse", "reuse-only"):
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
        keep_work=args.keep_work, xfails=xfails, quarantines=quarantines,
        skip_records=skip_records,
        provenance=provenance, prepare_only=args.prepare_artifacts,
        plan_meta=plan_meta)
    if not args.quiet:
        print(f"shell test suite — profile={profile} selected={len(selected)} "
              f"cpus={sched.cpus} slots={sched.slots} budget={sched.budget} "
              f"results={results_dir}",
              file=sys.stderr)
    return sched.run()


if __name__ == "__main__":
    sys.exit(main())
