---
name: bash-writing
description: >-
  Write or review Vibranium Bash outside tests: src/commands/vb-* commands and vb-lib-*
  libraries, data/system/install/ phases, migrations/, ci/, and tools/ shell helpers. Use
  for shell scripts in those locations. Don't use for ./tests, shared test
  fixtures under tests/shell/fixtures/, or Python files in src/commands/.
---

# Bash

Read the target script, its sourced libraries, and a sibling script before editing. Preserve its CLI, stdout/stderr split, exit statuses, and terminal behavior.

## Core rules

- Shebang is `#!/bin/bash`. Commands start with `source vb-lib-cli`; source `vb-lib-core` only when needed. Both are idempotently guarded with an unexported `_VB_LIB_*_LOADED` marker.
- Libraries never change caller shell options, traps, or cwd. Standalone commands own strict mode and normally set `set -euo pipefail` after sourcing and option parsing (`vb-update`, `vb-native`, `vb-network-bssid`). Migrations are an exception: the migration prefill starts without `set -u` (some existing migrations add it plus explicit `|| exit 1`); the runner keys off exit status.
- `VERBOSE=${VERBOSE:-false}`; `-v` does `export VERBOSE=true`. `SELF="${0##*/}"`.
- Commands: `vb-<group>-<name>` (`cmd`, `core`, `hw`, `network`, `pkg`, `setup`, `theme`, `update`, `util`, `launch`).
- Functions: namespaced `vb::`, `term::`, `operation::`, `network::`, `helpers::`; private helpers use a leading `_` (`_vb::...`, `_to_int100`).
- Globals are `UPPER_SNAKE`, locals lowercase. In shared libraries prefix locals with `_` (`_fd`, `_out`, `_route_line`): Bash locals are dynamically scoped and can shadow a caller variable or nameref target. `vb-lib-network` documents this trap.
- Return data through a nameref out-parameter, not stdout capture:

```bash
network::wifi_interface() {
  local -n _wifi_interface_out=$1
  local found=""
  # ...
  _wifi_interface_out="$found"
  [[ -n "$found" ]]
}
```

Use `printf -v "$out" '%s' "$value"` for computed names. Use `eval` only for descriptor operations such as closing a lock fd. Use arrays, not re-parsed command strings.

## Formatting

- Use 2 spaces for new `src/commands/`/`ci/` scripts and all `tools/` Bash (the `.editorconfig` default). Many `migrations/` and several complex `src/commands/` files (`vb-native`, `vb-update`, `vb-lib-network`, `vb-pkg-*`) use tabs. Match the file; never reindent unrelated code. LF, final newline, no trailing whitespace.
- Use `[[ ... ]]`, `(( ... ))`, `$(...)`, `printf`. Redirects have a space after the operator: `> /dev/null 2>&1`, `2> /dev/null`, `> /dev/tty`.
- `case` arms use `-v | --verbose)`. Help goes through `shcat << EOF` with `Usage: $SELF ...`; unknown options print `log Error` plus `Try '$SELF --help' for more information` and exit nonzero.
- Quote expansions and use `--` before path operands unless splitting/globbing is intentional. Do not parse `ls` or localized output; use `LC_ALL=C`, machine fields (`nmcli -t`/`--get-values`, `--json`, `jq -e`), and `find -print0`/globs.
- Comments explain contracts, invariants, traps, and consequences; keep them close to code. ASCII in code and diagnostics; non-ASCII only for literal UI text required by the interface.

## Shared helpers (reuse, don't reimplement)

| Helper | Contract |
| --- | --- |
| `log Error/Info/Warn` | `Error` always writes `[script] Error: ...` to stderr; `Info`/`Warn` print only when `VERBOSE` is true. |
| `shcat` | Prints heredoc/line text without depending on external `cat`. |
| `operation::result` | Terminal outcome presenter for `success|noop|canceled|error|warning`; handles `NO_COLOR`, redirected stdout, tty mirroring, terminal restore. Valid calls return 0; return your own status separately. |
| `vb::print` + `$G $Y $R ...` | Colored status lines from `vb-lib-core`. |
| `term::*` | `tty_available`, `tty_print`, `disable_input`, `enable_input`, `wait_key`, `prompt_line`, `ask_yes_no`, `spinner`. Reads keypresses from `/dev/tty`, never stdin; pair disable/enable on every path. |
| `vb::lock_fd/native/update/release` | Shared locking; caller owns the `EXIT`/signal trap. Do not invent lock directories. |
| `vb::*_busy` | App status checks via `busctl --user --auto-start=no`; 0 busy, 1 no owner, unexpected D-Bus error fails closed as `busy: unknown`. |
| `data/system/install/helpers/*` | `helpers::log::*`, `backup_path`, `write_file`, `copy`, `symlink`, `sed`, `append_once`, `remove`, `run_phase`, `run_step`. |

`vb-lib-core` supplies path/env defaults, colors, terminal state, locking, and portal helpers. `vb-lib-network` pins locale and returns nonzero with an empty out-parameter when there is no answer.

## Errors, terminal, and data

- Check fallible commands (`if ! cmd; then ...; return/exit 1; fi`). Use `|| true` only for intentional best effort. Do not treat `set -e` as complete error handling; enable `pipefail` when a pipeline's failure matters.
- Temp state: `mktemp` or `/tmp/vb-<name>-$$` with an `EXIT` trap; cleanup must be safe after partial setup and must not mask the original status.
- Terminal state belongs to the caller. Do not write raw cursor/echo escapes when `term::*` exists; restore on errors and traps. When headless, use exit codes, stderr, or `notify-send -a "Vibranium" ...` instead of blocking prompts.
- Use `VIBRANIUM`, `VIBRANIUM_STATE`, `VIBRANIUM_RUNTIME`, `VIBRANIUM_CACHE`, `VIBRANIUM_NATIVE_*`, and `XDG_*` as provided by `vb-lib-core`/the session. Never hardcode the checkout or `~/.local/share/vibranium` at runtime.
- Keep stdout for intended output, diagnostics on stderr. Never delete or overwrite user data unless required; guard existence/content and use install helpers for backups.

## Script categories

### `src/commands/vb-*`
Keybinding/menu/IPC helpers: assume no terminal, keep startup light, and return useful exit codes. `vb-native` resolves libraries relative to its script; other installed scripts rely on the generation's `scripts/` directory being on `PATH`.

### `data/system/install/`
`data/system/install/install` exports helpers and runs `NN-description.sh` files in glob order with `helpers::run_phase` → `helpers::run_step` (`bash -e "$script"` with retry/skip/abort). Call `helpers::log::*`; use `helpers::backup_path`/`write_file`/`copy`/`symlink`; return nonzero on failure so the runner can prompt. Keep root-only operations inside the helpers.

### `migrations/`
`src/commands/vb-update-add-migration` is the interactive human helper (opens `$EDITOR`, nvim at line 8 in insert mode, using a `/dev/shm` buffer). Do not run it from an agent. Create the file directly with the same naming and prefill:

1. Timestamp from HEAD's commit time: `timestamp="$(git log -1 --format=%cd --date=unix)"`; write `migrations/${timestamp}.sh`. Fixed-width Unix seconds keep lexical order chronological.
2. Start from this exact prefill:

```bash
#!/bin/bash

GREEN=$'\e[0;32m'
RESET=$'\e[0m'
SELF="${0##*/}"
SELF="${SELF/.sh/}"


# Remove if needed.
echo "${GREEN}[MIGRATION|$SELF]${RESET} Message"
```

3. Keep the prefix lines; replace `# Remove if needed.` (line 9) and the message `echo` with the migration. The prefill intentionally has no `set -u`, `note`/`fail` helpers, section `case`, or `exit 0`; add only what the migration needs (larger existing migrations often add a header comment, `set -u`, and explicit `|| exit 1`).

The human helper writes the repo file only if the buffer changed, then touches `$VIBRANIUM_STATE/migrations/<timestamp>.sh` as a handled marker (not proof it ran; delete that marker to run it locally with `vb-update-migrate`).

Runner contract (`src/commands/vb-update-migrate` / `src/commands/vb-update`): each script runs in child Bash and gets its success marker only on exit 0. A crash between side effects and marker creation retries the whole script, so migrations must be idempotent and safe to re-run. Identity is the basename; replacing a script under a recorded name does not invalidate its marker. Guard interactive `sudo -v` with a real controlling terminal (`: 2> /dev/null <> /dev/tty`) and restore its state; use `sudo -n` afterward. Fail with a manual command when a step cannot run.

### `ci/`
Standalone shell may use `set -euo pipefail` at the top (`ci/setup_github.sh`). Be idempotent, fail loudly, and name the external action.

## Format

Run `shfmt -w <changed files>` after edits. It reads `.editorconfig` (`indent_style`, `indent_size`, `case_indent`, `space_redirects`) when called without parser/printer flags; do not pass `-i`, `-sr`, or other formatting flags, which disable EditorConfig. It rewrites the whole file, so skip legacy tab-indented scripts (`vb-native`, `vb-update`, `migrations/*`) unless a whole-file normalization is intended. Then check with `shfmt -d <files>` or `shfmt -l <files>`. `unfk fix <files>` (if installed) can also normalize EditorConfig whitespace/EOL/encoding repo-wide, but it is not a shell syntax formatter.

## Verify

1. `bash -n <files>` for every changed Bash file.
2. `shellcheck <files>` (repo config disables `SC1091,SC1090,SC2329,SC2181`). Prefer fixes; use `# shellcheck source=/dev/null` for dynamic sources and narrowly scoped disables with a reason.
3. Run `./<script> --help` and a safe focused invocation. For migrations use an isolated tree/env; never run destructive live operations just to test. Grep all callers when changing a shared helper's signature/output/status.
4. When adding files, run `python3 tools/checks/harness.py --root . --only manifest-validation,ownership-partition`; report changed files, commands run, and anything unverified.
