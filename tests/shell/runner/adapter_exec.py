"""Frozen-plan adapter dispatch for target execution (proposal-v5 pilot).

A frozen plan may declare ``adapter`` and ``cases`` for a target. When both are
present, the scheduler invokes the matching adapter executable from
``tools/test-runner/adapters/`` instead of the suite directly, hands it the
plan's frozen case ids via ``--expected-cases``, and verifies the adapter's JSON
result manifest (case-set equality, adapter identity, status and counts) after
the collector classifies the TSV transport.

Targets without plan-level adapter/case declarations keep the historical
suffix-based invocation unchanged, so no existing target output changes.
"""
from __future__ import annotations

import json
import os
import shutil
import sys

# Pilot scope: only the contract wrappers that execute an existing suite via
# --file are wired. Other declared adapters fail closed rather than silently
# falling back to legacy suffix dispatch.
ADAPTER_SCRIPTS = {
    "bash-contract": "bash_contract.py",
    "python-contract": "python_contract.py",
}
MANIFEST_STATUS = {"OK": "OK", "FAIL": "FAIL", "BLOCK": "BLOCK",
                   "ERROR": "ERROR", "TIMEOUT": "TIMEOUT"}


def target_argv(sched, target, task, tsv_path):
    """Return the worker argv for one target, using the plan's adapter if declared."""
    plan = sched.plan_target(target.id)
    adapter = plan.get("adapter") or ""
    cases = plan.get("cases") or []
    if not cases:
        return sched._target_argv(target)
    if adapter not in ADAPTER_SCRIPTS:
        raise ValueError(
            f"frozen plan declares unsupported adapter {adapter!r} with cases "
            f"for {target.id}")
    if adapter != target.adapter:
        raise ValueError(
            f"plan adapter {adapter!r} disagrees with catalog adapter "
            f"{target.adapter!r} for {target.id}")
    if not target.file or target.args:
        raise ValueError(
            f"adapter {adapter!r} requires a declared file and no extra args "
            f"for {target.id}")
    script = os.path.join(
        sched.repo, "tools/test-runner/adapters", ADAPTER_SCRIPTS[adapter])
    if not os.path.isfile(script):
        raise ValueError(f"adapter executable not found: {script}")
    manifest = os.path.join(task.private_root, "adapter-result.json")
    task.adapter_manifest = manifest
    task.adapter_id = adapter
    task.adapter_cases = list(cases)
    argv = [sys.executable, script,
            "--target-id", target.id,
            "--file", os.path.join(sched.repo, target.file),
            "--result-tsv", tsv_path,
            "--result-manifest", manifest]
    for cid in cases:
        argv += ["--expected-cases", cid]
    return argv


def _case_error(cases, expected):
    """Return a reason string when the executed set differs from the frozen plan."""
    if not isinstance(cases, dict):
        return "adapter manifest lacks case accounting"
    expected_sorted = sorted(expected)
    for key in ("expected", "executed"):
        actual = cases.get(key)
        if not isinstance(actual, list) or sorted(actual) != expected_sorted:
            return (f"adapter {key} case set does not match frozen plan: "
                    f"{actual!r} != {expected_sorted!r}")
    if cases.get("ok") is not True:
        return "adapter reported case set mismatch: " + json.dumps({
            k: cases.get(k) for k in ("missing", "unexpected", "duplicates")},
            sort_keys=True)
    return ""


def _count_error(counts, info, manifest_status="OK"):
    """Return a reason string when TSV counts disagree with the adapter manifest."""
    if not isinstance(counts, dict):
        return "adapter manifest lacks counts"
    for key, field in (("PASS", "passed"), ("FAIL", "failed"),
                       ("SKIP", "skipped"), ("NOTE", "notes")):
        if counts.get(key) != info.get(field, 0):
            return (f"adapter {key} count {counts.get(key)!r} does not match "
                    f"TSV {info.get(field, 0)!r}")
    if counts.get("BLOCKED", 0) and manifest_status != "BLOCK":
        return "adapter reported BLOCKED rows without a BLOCK status"
    return ""


def verify(task, status, info, log_path):
    """Bind the adapter's manifest to the collector's TSV classification."""
    if not getattr(task, "adapter_manifest", ""):
        return status, info
    try:
        with open(task.adapter_manifest, encoding="utf-8") as fh:
            manifest = json.load(fh)
    except (OSError, ValueError) as exc:
        if status not in ("TIMEOUT", "CANCELLED"):
            status = "MALFORMED"
            info = {**info, "reason": f"adapter result manifest unavailable: {exc}"}
        return status, info
    # Preserve the manifest alongside the run's TSV and log for inspection.
    try:
        shutil.copyfile(task.adapter_manifest, log_path + ".adapter.json")
    except OSError:
        pass
    if status in ("TIMEOUT", "CANCELLED"):
        return status, info
    astatus = MANIFEST_STATUS.get(manifest.get("status"), "ERROR")
    reason = ""
    if manifest.get("schema") != 1 or manifest.get("target_id") != task.id \
            or manifest.get("adapter") != getattr(task, "adapter_id", ""):
        reason = "adapter manifest identity does not match target"
    elif status == "BLOCK" and astatus == "BLOCK":
        # A blocked suite stops at its first missing dependency, so only the
        # executed prefix of its case list exists. Keep the block after the
        # identity check rather than turning it into an infra error.
        return "BLOCK", {**info,
                         "reason": info.get("reason") or manifest.get("reason")
                         or "adapter reported BLOCK"}
    else:
        reason = _case_error(manifest.get("cases"), getattr(task, "adapter_cases", []))
        if not reason:
            reason = _count_error(manifest.get("counts"), info, astatus)
    if reason:
        return "ERROR", {**info, "reason": reason}
    if astatus != "OK" and status == "OK":
        return astatus, {**info, "reason": manifest.get("reason") or
                         f"adapter reported {astatus}"}
    if astatus == "ERROR" and status != "ERROR":
        return "ERROR", {**info, "reason": manifest.get("reason") or
                         "adapter reported ERROR"}
    if status == "ERROR" and manifest.get("reason") and not info.get("reason"):
        info = {**info, "reason": manifest["reason"]}
    return status, info
