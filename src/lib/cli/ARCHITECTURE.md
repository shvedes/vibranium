# vb-cli

Shared command-line parsing and usage rendering for one-shot Vibranium
tools (`src/lib/cli`), in the GNU coreutils shape: short and long flags,
house-style `--help`, usage errors on stderr with exit status 2 and the
`Try '<name> --help' for more information.` trailer. Resident services
and daemons keep their existing conventions (for example vibranium
verb words); this library is only for tools that run once and exit.

The library has no dependency beyond the C++ standard library. Parsing
and fixed-width rendering are pure string work, so QtCore would only
couple every consumer (and this library's unit test) to the GUI stack.
That keeps future one-shot tools (a portal chooser, a clip tool, ...)
linkable without Qt and testable with a bare clang invocation.

## API

A tool declares a `vb::cli::Spec`: program name, version string, one
paragraph of description, optional extra synopsis lines, an option
table, optional notes and exit-status lines, and whether the `--probe`
handshake is registered. Each `OptionSpec` is short char (0 for none),
long name, argument kind (none / required / optional), metavalue,
description, optional default value, and a multi flag.

`vb::cli::parse` turns argv (without argv[0]) into an `Outcome`: either
Ok with a `Result` the tool reads (`present`, `value`, `valueOrDefault`,
`values`, `operands`), a terminal Help / Version / Probe status, or a
UsageError carrying the detail line. `vb::cli::emitIfTerminal` prints
terminal outcomes exactly as specified and returns their exit status
(0, or 2 for usage errors); it returns nothing for Ok. Tools validate
values and combinations themselves and report failures through
`vb::cli::printUsageError`, which returns the same exit status 2 with
the same rendering, so every usage error looks identical. Runtime
failures keep each tool's own error contract.

## Parsing semantics

- `-abc` bundles no-argument shorts. A required-argument short takes
  the rest of its word (`-oVAL`) or the next argv word (`-o VAL`).
- Long options take `--opt VAL` or `--opt=VAL`. An empty `=` value is a
  present empty value, distinct from absent.
- Optional-argument options (GNU `optional_argument`) take a value only
  attached: `--region=WxH+X+Y` or `-rWxH+X+Y`. The following word is
  never consumed, for long and short forms alike.
- Long options accept unambiguous-prefix abbreviations (`--out` for
  `--output`), like GNU getopt_long. An exact match always wins; an
  ambiguous prefix is a usage error listing the candidates. The
  library-owned `-h/--help`, `-V/--version`, and `--probe` participate
  in prefix matching like any other long option.
- `--` ends option recognition; everything after it is an operand. A
  lone `-` is an operand. There is no permutation: words are processed
  in argv order, and when the spec disallows operands (the default)
  the first operand is a usage error.
- Repeated options: the last occurrence wins for `value()`. Options
  declared `multi` are read through `values()` in argv order.
- `-h/--help` and `-V/--version` act when encountered: an earlier
  error wins, later words are ignored. `--probe` is stricter because
  the vb-native handshake contract is byte-exact: it is a usage error
  unless it is the only argument, in which case it prints
  `{"event": "ready", "protocol": 1}` (protocol from the spec).
- Error details use GNU wording: `unrecognized option '--foo'`,
  `invalid option -- 'x'`, `option '--foo' requires an argument`,
  `option '--foo' doesn't allow an argument`, `unexpected operand
  'word'`, and the ambiguous-prefix form. The printed line is
  `<program>: <detail>` plus the Try trailer, on stderr, exit 2.

## Usage rendering

Fixed 80-column budget (never terminal width), matching the house
renderers in `src/commands/vb-shell` and `src/commands/vb-native`:

```text
Usage: <program> [OPTIONS]
       <synopsis lines, verbatim after a 7-space indent>

<description paragraph, wrapped>

Options:
  -c, --clipboard     <description aligned past the longest label>
  -o, --output NAME   ...
      --region[=WxH]  ...   (long-only labels align under "-x, ")
  -h, --help          Display this help and exit.
  -V, --version       Display version and exit.

Notes:
  <wrapped notes>

Exit status:
  0  ...
```

Descriptions wrap at 80 columns with continuation lines aligned to the
description column; words are never split. When the longest label
would leave under 24 columns for descriptions, labels go on their own
line and descriptions are indented by four, wrapped at 80. A non-empty
spec default value is appended to the option description as
`(default X)`. Widths are byte lengths: descriptions are ASCII.

## Build integration

Follow `src/lib/ipc`: the component Makefile includes
`src/lib/cli/build.mk` (after `src/build/component.mk`), links
`$(VB_CLI_LIBRARY)`, and adds `../../lib/cli` to
`COMPONENT_SOURCE_PATHS` so the fingerprint covers the library sources.
The archive is built under the component OBJ_DIR and never staged.
