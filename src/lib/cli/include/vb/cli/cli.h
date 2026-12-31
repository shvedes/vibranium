#pragma once

// Shared command-line parsing and usage rendering for one-shot Vibranium
// tools, in the conventional GNU coreutils shape: short and long flags,
// "--help" text in the house style of the src/commands/vb-* tools, usage errors on
// stderr with exit status 2, and the customary
// "Try '<name> --help' for more information." trailer.
//
// This library targets one-shot tools that capture, convert, or query and
// then exit. Resident services and daemons keep their existing conventions
// (for example vibranium verb words) and must not adopt this parser merely
// for uniformity: their argv is a control protocol, not a human interface.
//
// Decisions future tools inherit (change here, not per tool):
//
// - No Qt dependency. Parsing and rendering are pure string work; pulling
// QtCore into every consumer (and into this library's unit test) would
// couple unrelated one-shot tools to the GUI stack for no benefit. See
// ARCHITECTURE.md in this directory.
// - Long options accept unambiguous-prefix abbreviations, like GNU
// getopt_long: "--out" matches "--output" when no other long option
// starts the same way. An exact match always wins. An ambiguous prefix
// is a usage error naming the candidates. Rationale: coreutils users do
// abbreviate, and rejecting abbreviations would be visibly un-GNU.
// - An optional-argument long option takes its value only attached with
// "=" ("--region=200x150+40+30"); the following word is never consumed.
// An optional-argument short option likewise takes only attached text
// ("-r200x150+40+30"). This is exact getopt_long semantics and is what
// makes "--region 200x150+40+30" a bare --region plus an operand.
// - No permutation: words are processed in argv order and never
// reordered. When the spec allows operands they are collected in place
// and option recognition continues after them; when it does not, the
// first operand is a usage error. "--" makes every later word an
// operand verbatim either way. A lone "-" is an operand.
// - "-h"/"--help" and "-V"/"--version" are terminal when encountered, in
// argv order: an error earlier in argv wins, anything after them is
// ignored. "--probe", when registered, is stricter (see below).
// - Repeated options: the last occurrence wins for value. A spec may
// mark multi=true to declare that repeats accumulate; values then is
// the intended accessor. The parser itself treats both the same way.
// - Specs are plain data owned by the tool (usually a static const). The
// parser keeps no global state; a Result borrows its Spec, so the Spec
// must outlive every Result parsed from it.
// - All width math assumes ASCII text (byte length == cell count). Keep
// descriptions ASCII; the src/commands/vb-* house style is ASCII.

#include <cstddef>
#include <optional>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace vb::cli {

enum class ArgKind {
    None,     // flag: present or absent, never a value
    Required, // value mandatory when the option appears
    Optional, // value only when attached ("--opt=val" / "-oval")
};

struct OptionSpec {
    char shortName = 0;      // 0 when the option has no short form
    std::string_view longName; // empty only for short-only options
    ArgKind argKind = ArgKind::None;
    std::string_view metavar;    // value placeholder, e.g. "NAME"
    std::string_view description;
    std::string_view defaultValue; // shown in help when non-empty
    bool multi = false;            // repeats accumulate (see values)
};

struct ExitStatusLine {
    int code = 0;
    std::string_view text;
};

struct Spec {
    std::string_view program;  // display name, e.g. "vb-core-screenshot"
    std::string_view version;  // printed by --version as "<program> <version>"
    std::string_view description; // one paragraph, wrapped at 80 columns
    // Extra usage lines after the automatic "Usage: <program> [OPTIONS]"
    // line, printed verbatim content after a 7-space indent (aligned under
    // the program name). Supply e.g. "<program> --probe" when that form is
    // not covered by [OPTIONS].
    std::vector<std::string_view> synopsis;
    std::vector<OptionSpec> options;
    std::vector<std::string_view> notes; // rendered under "Notes:"
    std::vector<ExitStatusLine> exitStatus; // rendered under "Exit status:"
    bool probe = false;      // register the --probe handshake option
    int probeProtocol = 1;   // protocol number printed by --probe
    bool allowOperands = false; // false: any operand is a usage error
};

// Exit statuses owned by this library. Usage errors map to 2 (GNU); the
// terminal successes map to 0.
inline constexpr int kExitOk = 0;
inline constexpr int kExitUsageError = 2;

enum class Status {
    Ok,         // parsed; the tool reads Result and runs
    Help,       // -h/--help seen; print usage to stdout, exit 0
    Version,    // -V/--version seen; print "<program> <version>", exit 0
    Probe,      // standalone --probe seen; print the ready line, exit 0
    UsageError, // print formatUsageError(program, error) to stderr, exit 2
};

struct Occurrence {
    std::string value;
    bool hasValue = false; // distinguishes "--opt" from "--opt=" (empty)
};

// The outcome of a parse. Lookup ids are long names; a short-only option
// is keyed by its one-character name. Results borrow the Spec they were
// parsed with (for defaultValue), which must outlive the Result.
class Result {
public:
    Result() = default;
    explicit Result(const Spec *spec) : _spec(spec) {}

    bool present(std::string_view id) const;
    // Short-name forms resolve through the Spec to the option's id.
    bool present(char shortName) const;

    // Value of the last occurrence, when that occurrence carries one.
    // Nullopt when the option is absent or its last occurrence has no
    // value (a bare optional-argument option).
    std::optional<std::string> value(std::string_view id) const;
    std::optional<std::string> value(char shortName) const;

    std::string valueOr(std::string_view id, std::string_view fallback) const
    {
        return value(id).value_or(std::string(fallback));
    }

    // The occurrence value when present with one, the spec defaultValue
    // when absent entirely, nullopt when present without a value.
    std::optional<std::string> valueOrDefault(std::string_view id) const;

    // Every occurrence value, in argv order (the multi=true accessor).
    std::vector<std::string> values(std::string_view id) const;

    std::size_t count(std::string_view id) const;

    const std::vector<std::string> &operands() const { return _operands; }

    // Parser-facing mutators (not for tools).
    void record(std::string id, Occurrence occurrence);
    void addOperand(std::string operand) { _operands.push_back(std::move(operand)); }

private:
    std::string resolveId(char shortName) const;
    const std::vector<Occurrence> *find(std::string_view id) const;

    const Spec *_spec = nullptr;
    std::vector<std::pair<std::string, std::vector<Occurrence>>> _entries;
    std::vector<std::string> _operands;
};

struct Outcome {
    Status status = Status::Ok;
    Result result;
    std::string error; // UsageError detail, without the program prefix
};

// Parses args (argv without argv[0]) against spec. Never prints and never
// throws on malformed input; the Outcome carries everything. Errors are
// reported in argv order at the first offending word.
Outcome parse(const Spec &spec, const std::vector<std::string> &args);

// House-style usage text: "Usage: <program> [OPTIONS]" plus the spec
// synopsis lines, the description paragraph, an "Options:" table (two
// space indent, description column aligned past the longest label,
// wrapped at 80 columns; labels too long for that column go on their own
// line with 4-space-indented descriptions), optional "Notes:" and
// "Exit status:" sections, and automatic -h/--help and -V/--version
// entries appended after the tool's options (and after --probe when
// registered).
std::string renderUsage(const Spec &spec);

// "<program>: <detail>\nTry '<program> --help' for more information.\n"
std::string formatUsageError(std::string_view program, std::string_view detail);

// Prints a usage error to stderr and returns kExitUsageError. Tools use
// this for their own validation failures (bad values, conflicting
// options) so that every usage error has the same shape and exit status.
int printUsageError(const Spec &spec, std::string_view detail);

// The ready handshake line for a probe-enabled spec, without newline:
// {"event": "ready", "protocol": 1}
std::string probeLine(const Spec &spec);

// Handles a terminal Outcome (Help/Version/Probe/UsageError) exactly as
// documented on Status, printing to stdout or stderr, and returns the
// exit status. Returns nullopt for Status::Ok so the tool proceeds.
std::optional<int> emitIfTerminal(const Spec &spec, const Outcome &outcome);

} // namespace vb::cli
