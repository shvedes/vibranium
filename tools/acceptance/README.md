# tools/acceptance — end-to-end architecture acceptance harness

Stdlib-Python acceptance tests for the contracts in
`specs/test-architecture/proposal-v5.md`. Exercises the **real repository**
and **synthetic git-tracked fixtures** via subprocess CLIs and direct module
contracts. Nothing outside `tools/acceptance/**` is modified; all fixtures live
in temporary directories.

## Single entry command

```sh
python3 tools/acceptance/run.py           # all tests, concise PASS/FAIL
python3 tools/acceptance/run.py --quiet   # summary only
python3 tools/acceptance/run.py --list-gaps
```

Exit status: `0` all acceptance tests pass, `1` any failure.

`unittest` discovery also works directly:

```sh
python3 -m unittest discover -s tools/acceptance/tests -t tools/acceptance -v
```

## Suites

| Module | Contract exercised |
| --- | --- |
| `tests/test_01_manifest_scaffold.py` | Synthetic git repo (governance, two modules with `uses`/`data`/`build`/`target`, retirement ledger, global bucket); `manifest.py --check/--json/--digest/--catalog/--check-catalog/--codeowners/--check-codeowners`; generated catalog loaded by `tests/shell/runner/catalog.py`; plan digest stability and deterministic derivation; real-repo manifest/ownership validation. |
| `tests/test_02_shard_aggregate.py` | Frozen canonical plan digest agreement between `manifest.py` and `runner/aggregate.py`; deterministic exact-once `shard_targets`; runner subprocess CLI `python3 -m runner.cli --aggregate --plan ... --result-file ... --aggregate-json` verifying `OK`, `FAIL`, `XPASS`, `SKIP`, `XFAIL`, all `INFRA_STATUSES`, infra-over-fail precedence, missing/duplicate/unexpected/unknown status/tampered digest/empty plan; `affected.py` rules (reverse `uses` closure, coarse QML/JS buckets, global/unknown/docs-only, base-plan conservatism, removed base target) plus real `affected.py --range BASE..HEAD --json` over a synthetic git history. |
| `tests/test_03_policy_harness.py` | Real-repo `tools/checks/harness.py` registry validation and the four foundation checks (`ownership-partition`, `source-coupling`, `manifest-validation`, `codeowners-drift`); a self-contained temp fixture copy of the policy wiring where a clean baseline passes and four deliberately introduced synthetic violations (new source-coupling call site, CODEOWNERS drift, undeclared test-shaped file, unmapped ownership path) are rejected by the corresponding check. |
| `tests/test_04_adversarial.py` | Source-coupling fingerprint stability, ledger expiry boundaries/duplicates/schema/owner validation, `--check` CLI; rejection of enumerated detector evasions (QML relative paths, shell variable chains/`declare -r`, annotated Python assignments, Node constructor introspection) and manifest escapes (test-shaped in source, untracked files, unsafe `build.produces`, symlinked `target.file`); plus `test_gap_*` tests characterizing the remaining deviations in `GAPS`. |

## Fixtures and helpers

- `lib/fixtures.py` — `SyntheticRepo`: git-initialized, staged repo satisfying
  both `ownership.py` and `manifest.py`; `link_tooling()` for `affected.py` CLI.
- `lib/helpers.py` — `Scratch`, `run_cli`, `run_runner_cli`,
  `write_result`, `write_summary`.

All paths are repository-relative; synthetic repos are `git add`-ed so
`git ls-files`-based validation sees their files.

## Known gaps found by adversarial tests

All previously documented gaps are closed; `GAPS` is empty. The adversarial tests now assert rejection of all enumerated detector and manifest escapes (policy shelter, ledger owner API validation, build.make_targets path, data allowed_args types, data symlink escape).
