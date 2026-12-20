// vb-cli unit tests: parser semantics, error shapes, and a byte-exact
// snapshot of the house usage layout for a fixture spec.

#include <vb/cli/cli.h>

#include <cstdio>
#include <string>
#include <vector>

namespace {

int g_failures = 0;
int g_checks = 0;

void check(bool condition, const char *label, int line)
{
    ++g_checks;
    if (!condition) {
        ++g_failures;
        std::fprintf(stderr, "FAIL line %d: %s\n", line, label);
    }
}

#define CHECK(condition) check((condition), #condition, __LINE__)

using vb::cli::ArgKind;
using vb::cli::Outcome;
using vb::cli::Spec;
using vb::cli::Status;

Spec parseSpec(bool allowOperands)
{
    Spec spec;
    spec.program = "fixture";
    spec.version = "2.5";
    spec.probe = true;
    spec.allowOperands = allowOperands;
    spec.options = {
        {'c', "clipboard", ArgKind::None, {}, "Copy it.", {}, false},
        {'a', "annotate", ArgKind::None, {}, "Mark it.", {}, false},
        {'o', "output", ArgKind::Required, "NAME", "Named output.", {}, false},
        {'r', "region", ArgKind::Optional, "WxH+X+Y", "A rectangle.", {}, false},
        {0, "window", ArgKind::Optional, "MODE", "A window.", {}, false},
        {0, "save", ArgKind::None, {}, "Save it.", {}, false},
        {0, "sandbox", ArgKind::None, {}, "Sandbox it.", {}, false},
        {0, "delay", ArgKind::Required, "N", "Wait.", "5", false},
        {0, "tag", ArgKind::Required, "T", "A tag.", {}, true},
        {'j', "json", ArgKind::None, {}, "JSON output.", {}, false},
    };
    return spec;
}

Outcome parseArgs(const Spec &spec, const std::vector<std::string> &args)
{
    return vb::cli::parse(spec, args);
}

bool valueIs(const Outcome &outcome, const char *id, const char *expected)
{
    const auto value = outcome.result.value(id);
    return value.has_value() && *value == expected;
}

bool errorIs(const Outcome &outcome, const char *expected)
{
    return outcome.status == Status::UsageError && outcome.error == expected;
}

const char *kExpectedUsage = R"USAGE(Usage: fixture [OPTIONS]
       fixture --probe

Fixture tool used by the vb-cli unit tests to pin the house usage layout and the
GNU parsing rules in executable form today.

Options:
  -c, --clipboard         Copy the capture to the clipboard instead of writing a
                          file.
  -o, --output NAME       Capture the named output in full.
      --region[=WxH+X+Y]  Capture a rectangle, fixed with =WxH+X+Y or
                          interactive when bare.
      --delay N           Wait before capturing. (default 5)
      --timeout SEC       Limit capture and portal waits, in seconds. (default
                          120)
      --probe             Print the ready handshake and exit (takes no other
                          arguments).
  -h, --help              Display this help and exit.
  -V, --version           Display version and exit.

Notes:
  The portal path cannot select an output; --output is ignored there.

Exit status:
  0  success
  2  unsupported capability or usage error
  3  capture failure
)USAGE";

void testUsageSnapshot()
{
    Spec spec;
    spec.program = "fixture";
    spec.version = "2.5";
    spec.description =
        "Fixture tool used by the vb-cli unit tests to pin the house usage layout "
        "and the GNU parsing rules in executable form today.";
    spec.synopsis = {"fixture --probe"};
    spec.options = {
        {'c', "clipboard", ArgKind::None, {},
         "Copy the capture to the clipboard instead of writing a file.", {}, false},
        {'o', "output", ArgKind::Required, "NAME", "Capture the named output in full.", {}, false},
        {0, "region", ArgKind::Optional, "WxH+X+Y",
         "Capture a rectangle, fixed with =WxH+X+Y or interactive when bare.", {}, false},
        {0, "delay", ArgKind::Required, "N", "Wait before capturing.", "5", false},
        {0, "timeout", ArgKind::Required, "SEC",
         "Limit capture and portal waits, in seconds.", "120", false},
    };
    spec.probe = true;
    spec.notes = {"The portal path cannot select an output; --output is ignored there."};
    spec.exitStatus = {
        {0, "success"},
        {2, "unsupported capability or usage error"},
        {3, "capture failure"},
    };

    const std::string rendered = vb::cli::renderUsage(spec);
    if (rendered != kExpectedUsage) {
        ++g_checks;
        ++g_failures;
        std::fprintf(stderr, "FAIL usage snapshot\n--- expected ---\n%s--- actual ---\n%s--- end ---\n",
                     kExpectedUsage, rendered.c_str());
    } else {
        ++g_checks;
    }
    CHECK(vb::cli::probeLine(spec) == "{\"event\": \"ready\", \"protocol\": 1}");
}

void testWideLabelOverflow()
{
    Spec spec;
    spec.program = "wide";
    spec.version = "1";
    spec.options = {
        {0, "aaaaaaaaaabbbbbbbbbbccccccccccddddddddddeeeeeeeeee", ArgKind::Required, "VALUE",
         "Description for the wide option that keeps going with enough words to force a "
         "wrapped continuation line in overflow form.", {}, false},
    };
    const std::string rendered = vb::cli::renderUsage(spec);
    const std::string expected =
        "      --aaaaaaaaaabbbbbbbbbbccccccccccddddddddddeeeeeeeeee VALUE\n"
        "    Description for the wide option that keeps going with enough words to force\n"
        "    a wrapped continuation line in overflow form.\n";
    CHECK(rendered.find(expected) != std::string::npos);
}

void testBundlingAndForms()
{
    const Spec spec = parseSpec(false);

    Outcome outcome = parseArgs(spec, {"-ca"});
    CHECK(outcome.status == Status::Ok);
    CHECK(outcome.result.present("clipboard"));
    CHECK(outcome.result.present('a'));

    outcome = parseArgs(spec, {"-oVAL"});
    CHECK(outcome.status == Status::Ok && valueIs(outcome, "output", "VAL"));

    outcome = parseArgs(spec, {"-o", "VAL"});
    CHECK(outcome.status == Status::Ok && valueIs(outcome, "output", "VAL"));

    outcome = parseArgs(spec, {"--output=VAL"});
    CHECK(outcome.status == Status::Ok && valueIs(outcome, "output", "VAL"));

    outcome = parseArgs(spec, {"--output", "VAL"});
    CHECK(outcome.status == Status::Ok && valueIs(outcome, "output", "VAL"));

    // Required short at the end of a bundle still takes the next word.
    outcome = parseArgs(spec, {"-co", "VAL"});
    CHECK(outcome.status == Status::Ok && outcome.result.present("clipboard")
          && valueIs(outcome, "output", "VAL"));

    // Repeated: last wins for value; values keeps argv order.
    outcome = parseArgs(spec, {"--tag", "one", "--tag=two"});
    CHECK(outcome.status == Status::Ok && valueIs(outcome, "tag", "two"));
    CHECK((outcome.result.values("tag") == std::vector<std::string>{"one", "two"}));
    CHECK(outcome.result.count("tag") == 2);

    // Empty "=value" is present with an empty value.
    outcome = parseArgs(spec, {"--output="});
    CHECK(outcome.status == Status::Ok && outcome.result.present("output")
          && valueIs(outcome, "output", ""));
}

void testOptionalArguments()
{
    const Spec strict = parseSpec(false);
    const Spec lenient = parseSpec(true);

    // Long optional: bare is present-without-value.
    Outcome outcome = parseArgs(lenient, {"--window"});
    CHECK(outcome.status == Status::Ok && outcome.result.present("window")
          && !outcome.result.value("window").has_value());

    // Long optional: "=value" carries the value.
    outcome = parseArgs(lenient, {"--window=pick"});
    CHECK(outcome.status == Status::Ok && valueIs(outcome, "window", "pick"));

    // Long optional never consumes the next word: it stays an operand.
    outcome = parseArgs(lenient, {"--window", "pick"});
    CHECK(outcome.status == Status::Ok && outcome.result.present("window")
          && (outcome.result.operands() == std::vector<std::string>{"pick"}));

    // With operands disallowed, that leftover word is the usage error.
    outcome = parseArgs(strict, {"--region", "10x10+0+0"});
    CHECK(errorIs(outcome, "unexpected operand '10x10+0+0'"));

    // Short optional: attached text is the value, bare is valueless and
    // the next word is not consumed.
    outcome = parseArgs(lenient, {"-r10x10+0+0"});
    CHECK(outcome.status == Status::Ok && valueIs(outcome, "region", "10x10+0+0"));
    outcome = parseArgs(lenient, {"-r", "10x10+0+0"});
    CHECK(outcome.status == Status::Ok && outcome.result.present("region")
          && !outcome.result.value("region").has_value()
          && (outcome.result.operands() == std::vector<std::string>{"10x10+0+0"}));
}

void testPrefixes()
{
    const Spec spec = parseSpec(false);

    Outcome outcome = parseArgs(spec, {"--out", "VAL"});
    CHECK(outcome.status == Status::Ok && valueIs(outcome, "output", "VAL"));

    // Exact match wins even when it prefixes a longer option.
    outcome = parseArgs(spec, {"--save"});
    CHECK(outcome.status == Status::Ok && outcome.result.present("save")
          && !outcome.result.present("sandbox"));

    outcome = parseArgs(spec, {"--sa"});
    CHECK(errorIs(outcome, "option '--sa' is ambiguous; possibilities: '--save' '--sandbox'"));

    outcome = parseArgs(spec, {"--he"});
    CHECK(outcome.status == Status::Help);

    outcome = parseArgs(spec, {"--vers"});
    CHECK(outcome.status == Status::Version);

    // The probe option participates in prefix matching too.
    outcome = parseArgs(spec, {"--pro"});
    CHECK(outcome.status == Status::Probe);
}

void testTerminatorAndOperands()
{
    const Spec lenient = parseSpec(true);
    const Spec strict = parseSpec(false);

    Outcome outcome = parseArgs(lenient, {"--clipboard", "--", "--save", "-", ""});
    CHECK(outcome.status == Status::Ok && outcome.result.present("clipboard")
          && !outcome.result.present("save")
          && (outcome.result.operands() == std::vector<std::string>{"--save", "-", ""}));

    outcome = parseArgs(strict, {"--", "word"});
    CHECK(errorIs(outcome, "unexpected operand 'word'"));

    outcome = parseArgs(lenient, {"-"});
    CHECK(outcome.status == Status::Ok
          && (outcome.result.operands() == std::vector<std::string>{"-"}));

    // Options after a collected operand are still recognized.
    outcome = parseArgs(lenient, {"word", "--save"});
    CHECK(outcome.status == Status::Ok && outcome.result.present("save")
          && (outcome.result.operands() == std::vector<std::string>{"word"}));
}

void testErrors()
{
    const Spec spec = parseSpec(false);

    Outcome outcome = parseArgs(spec, {"--bogus"});
    CHECK(errorIs(outcome, "unrecognized option '--bogus'"));

    outcome = parseArgs(spec, {"--bogus=1"});
    CHECK(errorIs(outcome, "unrecognized option '--bogus'"));

    outcome = parseArgs(spec, {"--=x"});
    CHECK(errorIs(outcome, "unrecognized option '--'"));

    outcome = parseArgs(spec, {"-z"});
    CHECK(errorIs(outcome, "invalid option -- 'z'"));

    outcome = parseArgs(spec, {"--output"});
    CHECK(errorIs(outcome, "option '--output' requires an argument"));

    outcome = parseArgs(spec, {"-o"});
    CHECK(errorIs(outcome, "option requires an argument -- 'o'"));

    outcome = parseArgs(spec, {"--save=x"});
    CHECK(errorIs(outcome, "option '--save' doesn't allow an argument"));

    outcome = parseArgs(spec, {"word"});
    CHECK(errorIs(outcome, "unexpected operand 'word'"));

    // The first error in argv order wins.
    outcome = parseArgs(spec, {"--save", "--bogus", "--alsono"});
    CHECK(errorIs(outcome, "unrecognized option '--bogus'"));

    CHECK(vb::cli::formatUsageError("fixture", "unrecognized option '--bogus'")
          == "fixture: unrecognized option '--bogus'\n"
             "Try 'fixture --help' for more information.\n");
    CHECK(vb::cli::kExitUsageError == 2);
}

void testTerminals()
{
    const Spec spec = parseSpec(false);

    Outcome outcome = parseArgs(spec, {"-h"});
    CHECK(outcome.status == Status::Help && !vb::cli::emitIfTerminal(spec, parseArgs(spec, {})).has_value());

    outcome = parseArgs(spec, {"-V"});
    CHECK(outcome.status == Status::Version);

    outcome = parseArgs(spec, {"--help", "--bogus"});
    CHECK(outcome.status == Status::Help); // later words ignored

    outcome = parseArgs(spec, {"--bogus", "--help"});
    CHECK(errorIs(outcome, "unrecognized option '--bogus'")); // earlier error wins

    outcome = parseArgs(spec, {"--probe"});
    CHECK(outcome.status == Status::Probe);

    outcome = parseArgs(spec, {"--probe", "--json"});
    CHECK(errorIs(outcome, "--probe takes no other arguments"));

    outcome = parseArgs(spec, {"--json", "--probe"});
    CHECK(errorIs(outcome, "--probe takes no other arguments"));

    outcome = parseArgs(spec, {"--probe=x"});
    CHECK(errorIs(outcome, "option '--probe' doesn't allow an argument"));

    // Terminal emitters return the documented exit statuses. (These two
    // calls print one probe line and one error pair to the test output.)
    const Outcome probe = parseArgs(spec, {"--probe"});
    CHECK(vb::cli::emitIfTerminal(spec, probe) == std::optional<int>(0));
    const Outcome bad = parseArgs(spec, {"--bogus"});
    CHECK(vb::cli::emitIfTerminal(spec, bad) == std::optional<int>(2));
}

void testDefaults()
{
    const Spec spec = parseSpec(false);

    Outcome outcome = parseArgs(spec, {});
    CHECK(outcome.status == Status::Ok);
    CHECK(outcome.result.valueOrDefault("delay") == std::optional<std::string>("5"));
    CHECK(outcome.result.valueOr("output", "fallback") == "fallback");

    outcome = parseArgs(spec, {"--delay", "9"});
    CHECK(outcome.result.valueOrDefault("delay") == std::optional<std::string>("9"));

    // Present without a value beats the default.
    outcome = parseArgs(spec, {"--region"});
    CHECK(!outcome.result.valueOrDefault("region").has_value());
}

} // namespace

int main()
{
    testUsageSnapshot();
    testWideLabelOverflow();
    testBundlingAndForms();
    testOptionalArguments();
    testPrefixes();
    testTerminatorAndOperands();
    testErrors();
    testTerminals();
    testDefaults();

    std::printf("cli tests: %d checks, %d failures\n", g_checks, g_failures);
    return g_failures == 0 ? 0 : 1;
}
