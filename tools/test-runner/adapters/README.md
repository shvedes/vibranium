# Adapter prototypes/wrappers (`proposal-v5` §2.2, §3.2)

Executable adapter prototypes under `tools/test-runner/adapters/**`. They are
self-contained (Python stdlib; Node 20+ with `--experimental-vm-modules` for
`node-vm`) and do not modify the existing runner, catalog, checks, or product
source.

| Executable | Adapter id | Role |
| --- | --- | --- |
| `node_vm.py` | `node-vm` | Trusted host loader + restricted `vm` execution of `*.test.mjs` |
| `bash_contract.py` | `bash-contract` | Invokes an existing `*-test.sh` suite |
| `python_contract.py` | `python-contract` | Invokes an existing `*-test.py` suite |
| `native_unit.py` | `native-unit` / `native-contract` | Invokes a declared native test binary |
| `qml_component.py` | `qml-component` | Delegates to `tools/test-runner/qml-adapter.sh` / `qml-host`, fails closed |

All adapters share `protocol.py` (single TSV/KV/manifest writer) and
`contract/base.py` (child invocation, env, internal-counts forwarding).

## Invocation contract

### Common arguments

| Argument | Meaning |
| --- | --- |
| `--target-id ID` | Stable target id (defaults to `VB_TARGET_ID`) |
| `--file PATH` | Test entry file / executable; relative paths resolve against `VB_TEST_BUNDLE`, else `VB_REPO_ROOT`, else cwd (no arbitrary checkout assumptions) |
| `--result-tsv PATH` | TSV transport (defaults to `SHELL_TEST_RESULTS`; a private temp file if unset) |
| `--result-manifest PATH` | JSON result manifest (defaults to `VB_RESULT_MANIFEST`, optional) |
| `--expected-cases ID` | Stable case id required by the frozen plan (repeatable) |
| `--expected-cases-file PATH` | JSON list/object or newline list of expected case ids |
| `--list` | Discovery only: emit the case manifest JSON on stdout, execute no tests |
| `--timeout SECONDS` | Execution deadline (0 = none); expiry → `TIMEOUT` / 124 |

Case ids match `[A-Za-z0-9][A-Za-z0-9._/-]*`, must be unique, and the runtime
executed case set must equal the expected set exactly (missing, unexpected or
duplicate cases → `ERROR` / exit 2, even if assertions passed). Discovery is
never the authority for whether a test file exists (static phase decides that).

### Environment

| Variable | Meaning |
| --- | --- |
| `SHELL_TEST_RESULTS` | Default TSV transport path; child suites receive their own private path |
| `VB_TARGET_ID` | Default target id |
| `VB_RESULT_MANIFEST` | Default JSON result manifest path |
| `VB_TEST_BUNDLE` | Canonical test bundle root (preferred base for relative paths) |
| `VB_REPO_ROOT` | Repo root fallback for relative paths and default `tools/test-runner/qml-adapter.sh` |
| `VB_TEST_ROOT` | Per-target private root; child cwd is `$VB_TEST_ROOT/work` |
| `VB_NODE` | Node executable for `node-vm` (default `node`) |
| `VB_NODE_VM_CONFIG` | Internal: JSON config file passed to `node_vm_host.mjs` |
| `VB_QML_HOST` | Default path to `qml-host` for `qml-component` |
| `VB_ADAPTER_DISCOVERY` | `1` in `--list` child invocations, `0` otherwise |

Adapters do not read `.git` or implicit checkout layouts; interpreted child
suites get a mediated env (private `SHELL_TEST_RESULTS`, `NO_COLOR=1`) and a
private cwd.

### stdout / TSV / JSON manifest

* **TSV** (`--result-tsv`, compatible with `tests/shell/runner/collector.py:parse_tsv`):

  ```
  STATUS<TAB>CASE_ID<TAB>ASSERTION_ID<TAB>DETAIL
  ```

  `STATUS` ∈ `PASS|FAIL|SKIP|NOTE|BLOCKED`; backslashes, newlines, CR and tabs
  are escaped and detail is bounded (20 lines / 4096 bytes), so one assertion
  is exactly one row. `BLOCKED` (or exit 77) maps to runner status `BLOCK`.
* **KV stdout** (human/legacy reader, ending with the `##DONE##` marker):

  ```
  ADAPTER=<id>
  TARGET=<target-id>
  PASS=<n> FAIL=<n> SKIP=<n> NOTE=<n> BLOCKED=<n> CASES=<n>
  STATUS=OK|FAIL|BLOCK|ERROR|TIMEOUT
  REASON=<escaped explanation, when non-empty>
  ##DONE##
  ```

  Child stdout/stderr is forwarded before the KV block; in `--list` mode stdout
  carries **only** the case manifest JSON.
* **JSON result manifest** (`--result-manifest`):
  `schema`, `adapter`, `target_id`, `status`, `exit_code`, `reason`, `counts`,
  `cases` (`expected`, `executed`, `missing`, `unexpected`, `duplicates`, `ok`),
  `duration_ms`, `tsv`, `rows`, `internal_counts` (when present), plus adapter
  specific fields.
* **Internal counts sidecar** (`<tsv>.internal.json`): collector-compatible
  `{"kind": "native", "checks", "failed", "skipped", "wrapper_rows",
  "wrapper_failed_rows"}`. Wrapper-generated summary rows are declared as
  `wrapper_rows` so the collector's
  `assertions - wrapper_rows + internal_checks` never double-counts. Contract
  wrappers forward an existing child sidecar unchanged.

**Exit codes**: `0` OK, `1` assertion failure / unexpected expected-failure
pass, `2` infrastructure/plan error (missing host, malformed rows, case-set
mismatch, unsupported discovery), `77` BLOCKED, `124` TIMEOUT.

### `--list` discovery by adapter

* `node-vm`: static parse of `case_('id', ...)` / `test('id', ...)` calls; no
  product or test code is evaluated.
* `bash-contract` / `python-contract`: `--case-manifest FILE` (static phase), or
  `<suite> --list` with `VB_ADAPTER_DISCOVERY=1` returning a JSON case list or
  newline-separated ids. Fails closed if neither is provided/supported.
* `native-unit`: binary `--list`, `--gtest_list_tests` or `--list-tests`, or
  `--case-manifest FILE`. Fails closed if the binary cannot enumerate cases.
* `qml-component`: `--case-manifest FILE` or delegation to
  `qml-adapter.sh --list ...`. Fails closed if the host is missing.

## Adapter-specific arguments and behavior

### `node_vm.py`

```
python3 tools/test-runner/adapters/node_vm.py \
  --file <test>.test.mjs --product-dir <trusted-js-root> \
  --fixture-dir <fixtures-root> --result-tsv <file> \
  --expected-cases case/one
```

* `--product-map SPEC=PATH` (repeatable) or `--product-dir DIR` (maps
  `*.mjs` to `@product/<rel>`, excluding `*.test.mjs`): only these declared
  product modules are read by the **trusted host loader** (`node_vm_host.mjs`)
  and linked into the VM; `node:fs`, `node:child_process`, `node_modules` and
  any other specifier are rejected at link time.
* `--fixture NAME=PATH` / `--fixture-dir DIR`: host pre-loads declared fixture
  files as primitive strings (symlink/path escape rejected). Test code uses
  `fixtures.names()`, `fixtures.has(name)`, `fixtures.get(name)`,
  `fixtures.json(name)` — no paths or file handles are exposed.
* Test files import the assertion/fixture API explicitly from
  `vibranium:test-api`: `suite`, `section`, `case_` (alias `test`, `group`),
  `ok`, `no`, `eq`, `ne`, `is`, `match`, `notMatch`, `contains`, `notContains`,
  `throws`, `noThrow`, `approx`, `skip`, `note`, `blocked`, `deepEqual`, `show`,
  `fixtures`. The API is bootstrapped **inside** the VM realm (no host objects
  in the sandbox).
* VM restrictions: null-prototype sandbox (`Object.create(null)`),
  `codeGeneration: { strings: false, wasm: false }`, no `process`/`require`/
  `Buffer`/dynamic `import()`, `importModuleDynamically` always throws.
  `--allow-string-codegen` exists only for adversarial boundary probes.
* **Honest boundary (proposal-v5 §2.2)**: this is a convenience/reproducibility
  boundary, **not a security sandbox**. Product bytes are compiled inside the
  VM, so `Function.prototype.toString` leaks product source; host-realm
  prototypes could escape if a host object were introduced into the context.
  The permanent source-coupling policy check + governance is the guarantee;
  `tests/test_node_vm.py` contains adversarial probes pinning these properties.

### `bash_contract.py` / `python_contract.py`

```
python3 tools/test-runner/adapters/bash_contract.py --file path/to/*-test.sh ...
python3 tools/test-runner/adapters/python_contract.py --file path/to/*-test.py ...
```

`--runner BIN` overrides `bash` / `python3`; `--suite-arg ARG` forwards extra
arguments. Child TSV rows are normalized (`CASE_ID` = child section if present,
otherwise assertion label, sanitized) and re-emitted; `BLOCKED`/exit 77 →
`BLOCK`; malformed rows → `ERROR`.

### `native_unit.py`

`--bin-env ENV` (compatible with existing `args = ["--bin-env", "VB_..._BIN"]`)
or `--file PATH`; `--label` sets the summary label. Understands
`<n> checks, <m> failed` summaries, `FAIL ...` detail lines, and TAP
`1..N` / `ok` / `not ok` case lines. Exits 0 with neither a positive check
summary nor TAP results → `FAIL` (non-vacuity). Writes the `kind="native"`
internal counts sidecar.

### `qml_component.py`

```
python3 tools/test-runner/adapters/qml_component.py \
  --file tst_*.qml --qml-adapter tools/test-runner/qml-adapter.sh \
  --qml-host tools/test-runner/qml-host --result-tsv <file>
```

Delegates to `qml-adapter.sh` with `--file`, `--result-tsv`, `--list`,
`--expected-cases`, `--qml-host`; host path is also passed via `VB_QML_HOST`.
Reads TSV from the child file (or `PASS/FAIL/SKIP/NOTE/BLOCKED` TSV lines on
stdout) and requires the final `##DONE##` marker from the host
(proposal-v5 §4.1). **Fail closed**: if `qml-adapter.sh` or an executable
`qml-host` is absent, emits one `BLOCKED` row and exits 77 (`BLOCK`), never
`OK` or `SKIP`. Tests in `tests/test_qml_component.py` use a fake
`qml-adapter.sh`/`qml-host` pair.

## Self-tests

```sh
python3 -m unittest discover -s tools/test-runner/adapters/tests -v
```
