#!/usr/bin/env python3
"""node-vm adapter (executable prototype, proposal-v5 §2.2 / §3.2).

Loads declared product JS modules through a **trusted host-side loader**,
then evaluates a ``*.test.mjs`` file in a restricted Node ``vm`` context:

* no ``process``, ``require``, ``fs``, ``child_process``, ``Buffer`` or
  dynamic ``import()``; disallowed imports fail at link time;
* ``codeGeneration: { strings: false, wasm: false }`` and a null-prototype
  sandbox object, so neither ``Function('...')`` nor
  ``this.constructor.constructor('...')`` reaches host capabilities;
* fixtures are delivered as pre-loaded primitive strings keyed by name
  (capability-based), never as paths or file handles;
* assertion/fixture API is installed from inside the VM realm.

**Honest boundary**: this is a convenience/reproducibility boundary, NOT a
security sandbox. Product source bytes are compiled inside the VM, so
``Function.prototype.toString`` can leak source text; if a host-realm object
were ever introduced into the context, host-realm prototypes could escape.
The permanent source-coupling policy check + governance is the guarantee;
adversarial self-tests pin down the current capability boundary.
"""
from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
from adapters import protocol  # noqa: E402

HOST = HERE / "node_vm" / "node_vm_host.mjs"
RESULT_PREFIX = "VB_RESULT="


def _resolve(path: str, *, root: str | None = None) -> Path:
    """Resolve a declared path without symlink/base escapes."""
    p = Path(path)
    if not p.is_absolute():
        base = root or os.environ.get("VB_TEST_BUNDLE") or os.environ.get("VB_REPO_ROOT") or os.getcwd()
        p = Path(base) / p
    p = p.resolve()
    if root is not None:
        base = Path(root).resolve()
        try:
            p.relative_to(base)
        except ValueError as exc:
            raise ValueError(f"path escapes declared root {root}: {path}") from exc
    return p


def _parse_kv(items: list[str]) -> dict[str, str]:
    out = {}
    for item in items:
        if "=" not in item:
            raise ValueError(f"invalid --{item} mapping")
        key, value = item.split("=", 1)
        out[key] = value
    return out


def _load_fixtures(args) -> dict[str, str]:
    fixtures: dict[str, str] = {}
    for item in args.fixture:
        name, path = item.split("=", 1)
        root = None
        if args.fixture_dir:
            root = str(Path(args.fixture_dir).resolve())
        p = _resolve(path, root=root)
        if not p.is_file():
            raise ValueError(f"fixture file missing: {path}")
        fixtures[name] = p.read_text(encoding="utf-8")
    if args.fixture_dir:
        root = Path(args.fixture_dir).resolve()
        if root.is_dir():
            for p in sorted(root.rglob("*")):
                if p.is_symlink() or not p.is_file():
                    continue
                fixtures.setdefault(p.relative_to(root).as_posix(),
                                    p.read_text(encoding="utf-8"))
    return fixtures


def _product_modules(args) -> dict[str, str]:
    modules = {}
    for item in args.product_map:
        spec, path = item.split("=", 1)
        modules[spec] = str(_resolve(path))
    if args.product_dir:
        root = Path(args.product_dir).resolve()
        if root.is_dir():
            for p in sorted(root.rglob("*.mjs")):
                if p.is_symlink() or not p.is_file() or p.name.endswith(".test.mjs"):
                    continue
                modules.setdefault("@product/" + p.relative_to(root).as_posix(), str(p))
    return modules


def build_config(args) -> dict:
    return {
        "testFile": str(_resolve(args.file)),
        "productModules": _product_modules(args),
        "fixtures": _load_fixtures(args),
        "allowStringCodegen": bool(args.allow_string_codegen),
        "listOnly": bool(args.list),
    }


def run_host(config: dict, node: str) -> dict:
    fd, cfg_path = tempfile.mkstemp(prefix="vb-node-vm-", suffix=".json")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(config, fh, sort_keys=True)
        env = dict(os.environ)
        env["VB_NODE_VM_CONFIG"] = cfg_path
        proc = subprocess.run(
            [node, "--experimental-vm-modules", "--no-warnings", str(HOST)],
            capture_output=True, text=True, env=env, timeout=30)
    except subprocess.TimeoutExpired:
        return {"status": "ERROR", "exit_code": 2,
                "reason": "node-vm host timed out", "rows": [], "cases": []}
    finally:
        try:
            os.unlink(cfg_path)
        except OSError:
            # Best-effort removal of the private adapter config.
            pass
    line = next((ln for ln in proc.stdout.splitlines() if ln.startswith(RESULT_PREFIX)), "")
    if line:
        try:
            return json.loads(line[len(RESULT_PREFIX):])
        except json.JSONDecodeError as exc:
            return {"status": "ERROR", "exit_code": 2,
                    "reason": f"malformed host result: {exc}", "rows": [], "cases": []}
    return {"status": "ERROR", "exit_code": 2,
            "reason": (proc.stderr.strip() or "node-vm host produced no result "
                       f"(exit {proc.returncode})"),
            "rows": [], "cases": []}


def build_parser():
    ap = argparse.ArgumentParser(description="node-vm restricted test adapter")
    protocol.add_common_args(ap)
    ap.add_argument("--product-map", action="append", default=[], metavar="SPEC=PATH",
                    help="trusted product module mapping (repeatable)")
    ap.add_argument("--product-dir", default="",
                    help="directory of trusted product ES modules (mapped as @product/<rel>)")
    ap.add_argument("--fixture", action="append", default=[], metavar="NAME=PATH",
                    help="declared fixture loaded by the host as a string (repeatable)")
    ap.add_argument("--fixture-dir", default="",
                    help="allowlisted fixture root (relative names are fixture ids)")
    ap.add_argument("--allow-string-codegen", action="store_true",
                    help="adversarial boundary probe only: enable vm string codegen")
    ap.add_argument("--node", default=os.environ.get("VB_NODE", "node"))
    return ap


def main(argv=None):
    ap = build_parser()
    args = ap.parse_args(argv)
    if not args.file:
        print("node-vm requires --file", file=sys.stderr)
        return 2
    try:
        tsv, expected = protocol.resolve_args(args)
        config = build_config(args)
    except (ValueError, OSError, json.JSONDecodeError) as exc:
        print(f"node-vm config error: {exc}", file=sys.stderr)
        return 2

    result = run_host(config, args.node)
    if args.list:
        if result.get("status") != "OK":
            print(result.get("reason", "discovery failed"), file=sys.stderr)
            return 2
        protocol.emit_list("node-vm", args.target_id, result["cases"])
        return 0

    writer = protocol.ResultWriter(
        adapter="node-vm", target_id=args.target_id, tsv_path=tsv,
        manifest_path=args.result_manifest, expected_cases=expected)
    for row in result.get("rows", []):
        writer.record(row["status"], row["label"], row.get("detail", ""),
                      case=row.get("section", ""))
    cases = result.get("cases", [])
    status = result.get("status", "ERROR")
    reason = result.get("reason", "")
    if status == "ERROR" and not reason:
        reason = "node-vm evaluation error"
    return writer.finish(status=status, reason=reason, emitted_cases=cases,
                         extra={"fixtures": sorted(config["fixtures"]),
                                "product_modules": sorted(config["productModules"]),
                                "code_generation_strings": bool(config["allowStringCodegen"])})


if __name__ == "__main__":
    sys.exit(main())
