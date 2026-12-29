# tools/test-runner

Test-architecture tooling (proposal-v5). All 294 behavior targets are
declared by their owning `module.toml` manifests with structured
`<module>/<level>/<name>` ids; `tests/shell/catalog.toml` and
`.github/CODEOWNERS` are generated outputs. Legacy target id migration and
retirement records are complete; obsolete one-shot migration helpers were
removed in Phase 6 cleanup.

## Files

- `ownership.py` — validates ownership partition of `git ls-files` over
  modules + global buckets (no overlaps, no unmapped paths).
- `manifest.py` — strict governance/module/target/retirement validation and
  deterministic plan generation; emits legacy-compatible catalog and
  CODEOWNERS with `--check` drift modes.
- `legacy_snapshot.py` — snapshots legacy assertion identities
  `(target, section, label, occurrence)` + cardinality from a results dir.
- `selftests/` — ownership, manifest, xfail, legacy snapshot and aggregate
  regressions.

## Commands

```sh
python3 tools/test-runner/ownership.py --root .
python3 tools/test-runner/manifest.py --root . --check
python3 tools/test-runner/manifest.py --root . --json
python3 tools/test-runner/manifest.py --root . --digest
python3 tools/test-runner/manifest.py --root . --catalog <catalog.toml>
python3 tools/test-runner/manifest.py --root . --check-catalog <catalog.toml>
python3 tools/test-runner/manifest.py --root . --codeowners <CODEOWNERS>
python3 tools/test-runner/manifest.py --root . --check-codeowners <CODEOWNERS>
python3 tools/test-runner/legacy_snapshot.py --results-dir <dir> --out <snapshot.toml>
python3 tools/test-runner/legacy_snapshot.py --results-dir <dir> --check <snapshot.toml>
python3 -m unittest discover -s tools/test-runner/selftests -v
```

Runner integration added in `tests/shell/runner/`:

- `aggregate.py` — canonical plan digest validation, deterministic LPT shard
  assignment, exact-once result-set aggregation with exit precedence.
- `cli.main(["--aggregate", "--plan", plan, "--result-file", file, ...])`.
- `catalog.py` accepts structured multi-segment target ids.
- `catalog.py` `/ `collector.py` hardened expected-failure registry and
  exact-one/stale matching.
