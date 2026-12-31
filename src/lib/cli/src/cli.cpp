#include <vb/cli/cli.h>

#include <algorithm>
#include <cstdio>
#include <utility>

namespace vb::cli {

namespace {

// Fixed prose budget, matching the house renderers in src/commands/vb-shell and
// src/commands/vb-native: rendering never consults terminal width or COLUMNS.
constexpr std::size_t kWidth = 80;

std::string idOf(const OptionSpec &option)
{
    if (!option.longName.empty())
        return std::string(option.longName);
    return std::string(1, option.shortName);
}

bool startsWith(std::string_view text, std::string_view prefix)
{
    return text.size() >= prefix.size() && text.substr(0, prefix.size()) == prefix;
}

std::vector<std::string> splitWords(std::string_view text)
{
    std::vector<std::string> words;
    std::size_t i = 0;
    while (i < text.size()) {
        while (i < text.size() && (text[i] == ' ' || text[i] == '\t' || text[i] == '\n'
                                   || text[i] == '\r'))
            ++i;
        const std::size_t start = i;
        while (i < text.size() && text[i] != ' ' && text[i] != '\t' && text[i] != '\n'
               && text[i] != '\r')
            ++i;
        if (i > start)
            words.push_back(std::string(text.substr(start, i - start)));
    }
    return words;
}

// Wraps text to kWidth columns after the given prefix. The first line
// carries `first`, continuation lines carry `later`. Words are never
// split; a word wider than the remaining budget occupies its own line.
std::vector<std::string> wrapText(std::string_view text, const std::string &first,
                                  const std::string &later)
{
    std::vector<std::string> lines;
    std::string current = first;
    std::size_t used = 0; // description cells used on the current line
    for (const std::string &word : splitWords(text)) {
        const std::size_t budget = kWidth > (lines.empty() ? first.size() : later.size())
                                       ? kWidth
                                           - (lines.empty() ? first.size() : later.size())
                                       : 0;
        if (used > 0 && used + 1 + word.size() > budget) {
            lines.push_back(current);
            current = later + word;
            used = word.size();
        } else if (used > 0) {
            current += ' ';
            current += word;
            used += 1 + word.size();
        } else {
            current += word;
            used = word.size();
        }
    }
    if (used > 0 || lines.empty())
        lines.push_back(current);
    for (std::string &line : lines) {
        while (!line.empty() && line.back() == ' ')
            line.pop_back();
    }
    return lines;
}

std::string optionLabel(const OptionSpec &option)
{
    std::string label;
    if (option.shortName != 0 && !option.longName.empty()) {
        label += '-';
        label += option.shortName;
        label += ", --";
        label.append(option.longName);
    } else if (option.shortName != 0) {
        label += '-';
        label += option.shortName;
    } else {
        label += "    --"; // align long names under the "-x, " column
        label.append(option.longName);
    }
    const std::string_view metavar = option.metavar.empty() ? std::string_view("ARG") : option.metavar;
    if (option.argKind == ArgKind::Required) {
        label += ' ';
        label.append(metavar);
    } else if (option.argKind == ArgKind::Optional) {
        label += "[=";
        label.append(metavar);
        label += ']';
    }
    return label;
}

std::string optionDescription(const OptionSpec &option)
{
    std::string text(option.description);
    if (!option.defaultValue.empty() && option.argKind != ArgKind::None) {
        text += " (default ";
        text.append(option.defaultValue);
        text += ')';
    }
    return text;
}

void appendSection(std::string *out, const std::vector<std::string> &lines)
{
    for (const std::string &line : lines) {
        *out += line;
        *out += '\n';
    }
}

enum class Special { None, Help, Version, Probe };

struct PoolEntry {
    const OptionSpec *option; // points into a pool-owned list, see parse
    Special special = Special::None;
};

} // namespace

// --- Result ---------------------------------------------------------------

const std::vector<Occurrence> *Result::find(std::string_view id) const
{
    for (const auto &entry : _entries) {
        if (entry.first == id)
            return &entry.second;
    }
    return nullptr;
}

std::string Result::resolveId(char shortName) const
{
    if (_spec != nullptr) {
        for (const OptionSpec &option : _spec->options) {
            if (option.shortName == shortName)
                return idOf(option);
        }
    }
    return std::string(1, shortName);
}

bool Result::present(std::string_view id) const
{
    return find(id) != nullptr;
}

bool Result::present(char shortName) const
{
    return present(resolveId(shortName));
}

std::optional<std::string> Result::value(std::string_view id) const
{
    const std::vector<Occurrence> *occurrences = find(id);
    if (occurrences == nullptr || occurrences->empty())
        return std::nullopt;
    const Occurrence &last = occurrences->back();
    if (!last.hasValue)
        return std::nullopt;
    return last.value;
}

std::optional<std::string> Result::value(char shortName) const
{
    return value(resolveId(shortName));
}

std::optional<std::string> Result::valueOrDefault(std::string_view id) const
{
    if (const auto found = value(id))
        return found;
    if (present(id))
        return std::nullopt; // present without a value beats the default
    if (_spec != nullptr) {
        for (const OptionSpec &option : _spec->options) {
            if (idOf(option) == id && !option.defaultValue.empty())
                return std::string(option.defaultValue);
        }
    }
    return std::nullopt;
}

std::vector<std::string> Result::values(std::string_view id) const
{
    std::vector<std::string> out;
    if (const std::vector<Occurrence> *occurrences = find(id)) {
        for (const Occurrence &occurrence : *occurrences) {
            if (occurrence.hasValue)
                out.push_back(occurrence.value);
        }
    }
    return out;
}

std::size_t Result::count(std::string_view id) const
{
    const std::vector<Occurrence> *occurrences = find(id);
    return occurrences == nullptr ? 0 : occurrences->size();
}

void Result::record(std::string id, Occurrence occurrence)
{
    for (auto &entry : _entries) {
        if (entry.first == id) {
            entry.second.push_back(std::move(occurrence));
            return;
        }
    }
    _entries.emplace_back(std::move(id),
                           std::vector<Occurrence>{std::move(occurrence)});
}

// --- Parsing ---------------------------------------------------------------

Outcome parse(const Spec &spec, const std::vector<std::string> &args)
{
    Outcome outcome;
    outcome.result = Result(&spec);

    const auto fail = [&outcome](std::string detail) {
        outcome.status = Status::UsageError;
        outcome.error = std::move(detail);
        return outcome;
    };

    // Pool entries borrow spec.options plus three synthetic specs that
    // outlive this call as locals.
    const OptionSpec helpOption{'h', "help", ArgKind::None, {}, "Display this help and exit.", {}};
    const OptionSpec versionOption{'V', "version", ArgKind::None, {}, "Display version and exit.", {}};
    const OptionSpec probeOption{0, "probe", ArgKind::None, {}, "", {}};
    std::vector<PoolEntry> pool;
    pool.reserve(spec.options.size() + 3);
    for (const OptionSpec &option : spec.options)
        pool.push_back(PoolEntry{&option, Special::None});
    if (spec.probe)
        pool.push_back(PoolEntry{&probeOption, Special::Probe});
    pool.push_back(PoolEntry{&helpOption, Special::Help});
    pool.push_back(PoolEntry{&versionOption, Special::Version});

    bool operandsOnly = false;
    std::size_t next = 0;
    while (next < args.size()) {
        const std::string &token = args[next++];

        if (operandsOnly) {
            if (!spec.allowOperands)
                return fail("unexpected operand '" + token + "'");
            outcome.result.addOperand(token);
            continue;
        }
        if (token == "--") {
            operandsOnly = true;
            continue;
        }

        if (token.size() > 2 && token[0] == '-' && token[1] == '-') {
            // Long option, possibly abbreviated, possibly with "=value".
            const std::size_t eq = token.find('=');
            const std::string typed =
                token.substr(2, eq == std::string::npos ? std::string::npos : eq - 2);
            const bool hasInline = eq != std::string::npos;
            const std::string inlineValue = hasInline ? token.substr(eq + 1) : std::string();

            const PoolEntry *match = nullptr;
            std::vector<const PoolEntry *> prefixMatches;
            for (const PoolEntry &entry : pool) {
                if (entry.option->longName.empty())
                    continue;
                if (entry.option->longName == typed) {
                    match = &entry;
                    prefixMatches.clear();
                    break;
                }
                if (!typed.empty() && startsWith(entry.option->longName, typed))
                    prefixMatches.push_back(&entry);
            }
            if (match == nullptr && prefixMatches.size() == 1)
                match = prefixMatches.front();
            if (match == nullptr) {
                if (prefixMatches.size() > 1) {
                    std::string detail = "option '--" + typed + "' is ambiguous; possibilities:";
                    for (const PoolEntry *entry : prefixMatches)
                        detail += " '--" + std::string(entry->option->longName) + "'";
                    return fail(std::move(detail));
                }
                return fail("unrecognized option '--" + typed + "'");
            }

            const OptionSpec &option = *match->option;
            if (match->special != Special::None) {
                if (hasInline)
                    return fail("option '--" + typed + "' doesn't allow an argument");
                if (match->special == Special::Probe) {
                    if (args.size() != 1)
                        return fail("--probe takes no other arguments");
                    outcome.status = Status::Probe;
                    return outcome;
                }
                outcome.status = match->special == Special::Help ? Status::Help : Status::Version;
                return outcome;
            }

            if (option.argKind == ArgKind::None) {
                if (hasInline)
                    return fail("option '--" + typed + "' doesn't allow an argument");
                outcome.result.record(idOf(option), Occurrence{});
            } else if (option.argKind == ArgKind::Required) {
                if (hasInline) {
                    outcome.result.record(idOf(option), Occurrence{inlineValue, true});
                } else if (next < args.size()) {
                    outcome.result.record(idOf(option), Occurrence{args[next++], true});
                } else {
                    return fail("option '--" + typed + "' requires an argument");
                }
            } else { // Optional: value only attached with '='
                if (hasInline)
                    outcome.result.record(idOf(option), Occurrence{inlineValue, true});
                else
                    outcome.result.record(idOf(option), Occurrence{});
            }
            continue;
        }

        if (token.size() > 1 && token[0] == '-' && token != "-") {
            // Short option bundle.
            bool consumedRest = false;
            for (std::size_t pos = 1; pos < token.size() && !consumedRest; ++pos) {
                const char c = token[pos];
                const PoolEntry *match = nullptr;
                for (const PoolEntry &entry : pool) {
                    if (entry.option->shortName == c) {
                        match = &entry;
                        break;
                    }
                }
                if (match == nullptr)
                    return fail(std::string("invalid option -- '") + c + "'");
                if (match->special == Special::Help) {
                    outcome.status = Status::Help;
                    return outcome;
                }
                if (match->special == Special::Version) {
                    outcome.status = Status::Version;
                    return outcome;
                }
                const OptionSpec &option = *match->option;
                const std::string rest = token.substr(pos + 1);
                if (option.argKind == ArgKind::None) {
                    outcome.result.record(idOf(option), Occurrence{});
                } else if (option.argKind == ArgKind::Required) {
                    if (!rest.empty()) {
                        outcome.result.record(idOf(option), Occurrence{rest, true});
                    } else if (next < args.size()) {
                        outcome.result.record(idOf(option), Occurrence{args[next++], true});
                    } else {
                        return fail(std::string("option requires an argument -- '") + c + "'");
                    }
                    consumedRest = true;
                } else { // Optional: attached text only
                    if (!rest.empty())
                        outcome.result.record(idOf(option), Occurrence{rest, true});
                    else
                        outcome.result.record(idOf(option), Occurrence{});
                    consumedRest = true;
                }
            }
            continue;
        }

        // Operand (including a lone "-" and the empty word).
        if (!spec.allowOperands)
            return fail("unexpected operand '" + token + "'");
        outcome.result.addOperand(token);
    }

    outcome.status = Status::Ok;
    return outcome;
}

// --- Rendering -------------------------------------------------------------

std::string renderUsage(const Spec &spec)
{
    std::string out;
    out += "Usage: ";
    out.append(spec.program);
    out += " [OPTIONS]\n";
    for (const std::string_view line : spec.synopsis) {
        out += "       ";
        out.append(line);
        out += '\n';
    }

    if (!spec.description.empty()) {
        out += '\n';
        appendSection(&out, wrapText(spec.description, "", ""));
    }

    // Options table: the tool's options in spec order, then --probe when
    // registered, then the automatic -h/--help and -V/--version entries.
    std::vector<OptionSpec> table = spec.options;
    if (spec.probe) {
        table.push_back(OptionSpec{0, "probe", ArgKind::None, {},
                                   "Print the ready handshake and exit (takes no other arguments).", {}});
    }
    table.push_back(OptionSpec{'h', "help", ArgKind::None, {}, "Display this help and exit.", {}});
    table.push_back(OptionSpec{'V', "version", ArgKind::None, {}, "Display version and exit.", {}});

    out += "\nOptions:\n";
    std::vector<std::pair<std::string, std::string>> rows;
    std::size_t longest = 0;
    for (const OptionSpec &option : table) {
        std::string label = optionLabel(option);
        longest = std::max(longest, label.size());
        rows.emplace_back(std::move(label), optionDescription(option));
    }
    const std::size_t descCol = 2 + longest + 2;
    std::vector<std::string> lines;
    if (kWidth - descCol < 24) {
        // The label column would starve descriptions: labels stand alone
        // and descriptions indent by four.
        for (const auto &row : rows) {
            lines.push_back("  " + row.first);
            if (!row.second.empty()) {
                const std::vector<std::string> wrapped = wrapText(row.second, "    ", "    ");
                lines.insert(lines.end(), wrapped.begin(), wrapped.end());
            }
        }
    } else {
        const std::string later(descCol, ' ');
        for (const auto &row : rows) {
            std::string head = "  " + row.first;
            head.append(descCol - head.size(), ' ');
            if (row.second.empty()) {
                lines.push_back(head);
                continue;
            }
            const std::vector<std::string> wrapped = wrapText(row.second, head, later);
            lines.insert(lines.end(), wrapped.begin(), wrapped.end());
        }
    }
    appendSection(&out, lines);

    if (!spec.notes.empty()) {
        out += "\nNotes:\n";
        for (const std::string_view note : spec.notes)
            appendSection(&out, wrapText(note, "  ", "  "));
    }

    if (!spec.exitStatus.empty()) {
        std::size_t digits = 1;
        for (const ExitStatusLine &line : spec.exitStatus)
            digits = std::max(digits, std::to_string(line.code).size());
        const std::size_t codeCol = 2 + digits + 2;
        out += "\nExit status:\n";
        std::vector<std::string> statusLines;
        for (const ExitStatusLine &line : spec.exitStatus) {
            std::string head = "  " + std::to_string(line.code);
            head.append(codeCol - head.size(), ' ');
            const std::vector<std::string> wrapped =
                wrapText(line.text, head, std::string(codeCol, ' '));
            statusLines.insert(statusLines.end(), wrapped.begin(), wrapped.end());
        }
        appendSection(&out, statusLines);
    }

    return out;
}

std::string formatUsageError(std::string_view program, std::string_view detail)
{
    std::string out(program);
    out += ": ";
    out.append(detail);
    out += "\nTry '";
    out.append(program);
    out += " --help' for more information.\n";
    return out;
}

int printUsageError(const Spec &spec, std::string_view detail)
{
    const std::string text = formatUsageError(spec.program, detail);
    std::fputs(text.c_str(), stderr);
    std::fflush(stderr);
    return kExitUsageError;
}

std::string probeLine(const Spec &spec)
{
    return "{\"event\": \"ready\", \"protocol\": " + std::to_string(spec.probeProtocol) + "}";
}

std::optional<int> emitIfTerminal(const Spec &spec, const Outcome &outcome)
{
    switch (outcome.status) {
    case Status::Ok:
        return std::nullopt;
    case Status::Help: {
        const std::string usage = renderUsage(spec);
        std::fputs(usage.c_str(), stdout);
        std::fflush(stdout);
        return kExitOk;
    }
    case Status::Version:
        std::printf("%s %s\n", std::string(spec.program).c_str(), std::string(spec.version).c_str());
        std::fflush(stdout);
        return kExitOk;
    case Status::Probe: {
        const std::string line = probeLine(spec);
        std::fputs(line.c_str(), stdout);
        std::fputc('\n', stdout);
        std::fflush(stdout);
        return kExitOk;
    }
    case Status::UsageError:
        return printUsageError(spec, outcome.error);
    }
    return std::nullopt;
}

} // namespace vb::cli
