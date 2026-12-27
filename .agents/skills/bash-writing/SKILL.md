---
name: bash-writing
description: Use when writing, editing, reviewing, or explaining Bash scripts and shell code. This skill covers Bash authoring only; it does not govern general project development.
---

# Bash writing

Write Bash that is correct, readable, maintainable, and explicit about its effects. Keep changes scoped to the shell code requested. Do not turn a Bash task into a broader project audit or redesign.

## Style reference

Use [Google's Shell Style Guide](https://google.github.io/styleguide/shellguide.html) as the primary style reference. Follow it for naming, formatting, quoting, function structure, error handling, and maintainability unless the task or an established local convention explicitly requires otherwise.

The guide is a style baseline, not a substitute for understanding the script's runtime contract. Preserve the target script's supported Bash version, environment assumptions, input/output behavior, exit statuses, and compatibility requirements.

## Core conventions

- Use `#!/bin/bash` when the script is specifically Bash. Do not claim POSIX `sh` compatibility for Bash syntax.
- Use 2-space indentation; do not use tabs for indentation.
- Quote variable expansions and paths by default: `"$path"`, `"${value}"`. Leave them unquoted only when intentional word splitting or pathname expansion is required.
- Use `[[ ... ]]` for conditional tests and `(( ... ))` for arithmetic conditions and operations.
- Prefer `$(...)` for command substitution. Use Bash builtins and parameter expansion instead of external processes when they are clearer and reliable.
- Use `$(<"$file")` for reading a whole file when appropriate; use `while IFS= read -r` for line-oriented input. Preserve the final unterminated line when the input contract requires it.
- Use arrays for argument lists and other collections. Do not build command lines as strings and then re-parse them.
- Use `printf` rather than `echo` when output must be predictable or contain escapes, format specifiers, or leading hyphens.
- Use `case` for multi-way dispatch. Choose `while`/`case` or `getopts` for option parsing based on the script's interface and existing conventions; do not introduce a parser solely for a trivial interface.
- Prefer named functions for coherent operations. Keep functions focused and make input/output behavior clear.
- Use `local` for function-local variables. Use namerefs when they make data flow clearer and avoid unnecessary subshells; do not trade clarity for a micro-optimization.
- Use process substitution or redirections when they simplify data flow without obscuring error handling.
- Avoid `eval`. Do not use `set --` or positional-parameter tricks as a substitute for arrays when arrays are suitable.
- Avoid unnecessary external commands, pipelines, forks, and subshells, but do not contort readable code to eliminate a process.
- Use ASCII in comments and diagnostics. Prefer `->` over Unicode arrows; do not use em dashes.
- Keep comments technical and close to the code they explain. Document non-obvious mechanisms, invariants, edge cases, and consequences; do not narrate the code or its history.

## Correctness and safety

- Understand the script's inputs, outputs, side effects, and failure modes before changing it.
- Check every expansion in a command context for correct quoting and argument boundaries.
- Handle filenames safely, including whitespace, glob characters, and leading hyphens.
- Use `--` with external commands when supported and when operands may begin with `-`.
- Do not parse `ls` output. Use globs, arrays, `find` with a safe interface, or NUL-delimited input as appropriate.
- For line-oriented reads, use `IFS= read -r`; choose delimiters and NUL handling according to the data format.
- Treat `set -e` as a control-flow feature with exceptions, not as comprehensive error handling. Understand its behavior in conditionals, pipelines, functions, and command substitutions before using it.
- Use `set -o pipefail` when pipeline failure semantics require it. Do not add blanket strict-mode settings to existing scripts without checking their consequences.
- Check command failures where they matter. Preserve meaningful exit statuses and avoid masking an earlier failure with cleanup or logging commands.
- Use traps for cleanup when resources or temporary state must be released. Make cleanup safe if partially initialized and preserve the original exit status.
- Create temporary files securely with `mktemp`; avoid predictable temporary paths.
- Do not delete, overwrite, move, or modify user data unless that behavior is required and its target is constrained.
- Avoid unbounded recursion, unsafe glob assumptions, and implicit dependence on the caller's working directory.
- Keep stdout for the script's intended output and stderr for diagnostics unless its established interface says otherwise.

## Interface and usability

- Make arguments and options unambiguous. Validate required arguments and reject invalid combinations with a useful diagnostic.
- Provide a `usage()` function and a `--help`/`-h` path for scripts with a user-facing command-line interface.
- Add `--verbose`/`-v` and logging helpers only when useful for the script's operational needs; do not add boilerplate to tiny helpers.
- Keep diagnostics concise, actionable, and specific. Include the relevant path or operation when it helps identify the failure.
- Use stable exit-status conventions. Return nonzero on failure and avoid reporting success after a failed operation.
- Avoid changing a script's CLI, output format, or exit behavior unless the task requires it.

## Performance

- Prefer event-driven behavior over polling when the surrounding system provides a reliable event mechanism.
- Avoid repeated external command invocations in loops when Bash builtins or a single invocation can do the job clearly.
- Avoid needless subshells in hot paths. Consider namerefs or caller-provided output variables when they materially reduce process creation and keep the interface understandable.
- Do not optimize speculatively. Measure or identify a meaningful cost before making code harder to read.

## Editing and review workflow

1. Inspect the target script and the directly relevant callers or helpers when needed to understand its contract.
2. Check the existing Bash version and local conventions before using newer features.
3. Make the smallest change that satisfies the request. Do not reformat unrelated sections.
4. Review the diff for quoting, word splitting, glob expansion, argument boundaries, exit-status handling, and unintended side effects.
5. Run `bash -n` on every changed Bash script.
6. Run ShellCheck when available and relevant. Resolve actionable findings or explain why a finding is intentionally suppressed.
7. Run focused tests or a safe runtime check when the change affects behavior. Do not execute destructive operations merely to test them.
8. Report the files changed, checks run and their outcomes, and anything that remains unverified.

## Scope boundary

This skill governs Bash source code and Bash-specific documentation examples only. It does not define project architecture, delegation policy, repository workflows, commit policy, application/UI conventions, or general development procedures. Follow the relevant project instructions for those matters.
