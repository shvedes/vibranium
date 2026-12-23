#include "cli/cli.h"

#include "core/env.h"
#include "core/lock.h"
#include "core/text.h"
#include "store/store.h"
#include "transport/socket_server.h"

#include <algorithm>
#include <cstdio>
#include <unistd.h>

namespace vb::cli {

Invocation::Invocation(Paths paths, std::vector<std::string> args, bool jsonMode, std::string group,
                       std::string verb)
    : paths_(std::move(paths))
    , args_(std::move(args))
    , jsonMode_(jsonMode)
    , group_(std::move(group))
    , verb_(std::move(verb))
{
}

Invocation::~Invocation() = default;

std::string Invocation::arg(std::size_t index) const
{
    return index < args_.size() ? args_[index] : std::string();
}

bool Invocation::hasFlag(const std::string &flag) const
{
    for (const std::string &a : args_) {
        if (a == flag)
            return true;
    }
    return false;
}

bool Invocation::readStdin(json::Value *value, std::string *error)
{
    std::string bytes;
    char buf[8192];
    for (;;) {
        const ssize_t n = ::read(STDIN_FILENO, buf, sizeof(buf));
        if (n <= 0)
            break;
        bytes.append(buf, static_cast<std::size_t>(n));
    }
    const std::string trimmedBytes = text::trimmed(bytes);
    if (!json::parse(trimmedBytes.empty() ? std::string_view("null") : std::string_view(trimmedBytes), value)) {
        *error = "stdin is not valid JSON";
        return false;
    }
    return true;
}

bool Invocation::ask(const std::string &group, const std::string &verb, const json::Value &body, Reply *reply)
{
    json::Value frame = json::Value::object();
    frame.set("id", 1);
    frame.set("group", group);
    frame.set("verb", verb);
    frame.set("body", body);
    std::string answer;
    const int waitMs = static_cast<int>(env::getInt({"VB_VIBRANIUM_SOCKET_WAIT_MS"}, 5000));
    if (!socketRequest(paths_.socketFile, json::dump(frame), &answer, waitMs))
        return false;
    json::Value parsed;
    if (!json::parse(answer, &parsed) || !parsed.isObject())
        return false;
    *reply = replyFromFrame(parsed);
    return true;
}

// The cold-start writer: a resident answers over the socket; otherwise
// this process takes the lifetime lock and dispatches itself; while a
// daemon is starting (it holds the lock before binding), poll both
// edges until one wins or the deadline passes.
Reply Invocation::send(const std::string &group, const std::string &verb, const json::Value &body)
{
    Reply reply;
    if (ask(group, verb, body, &reply))
        return reply;
    if (store_ == nullptr)
        store_ = std::make_unique<Store>(paths_);
    LockHandle lock;
    const auto oneShot = [&] {
        store_->cleanupStaleTempsLocked();
        Reply out = store_->dispatchLocked(group, verb, body);
        lock.release();
        return out;
    };
    if (lock.tryAcquire(paths_.lockFile))
        return oneShot();
    const int64_t deadline =
        env::nowMs() + env::getInt({"VB_VIBRANIUM_WAIT_MS"}, 5000);
    while (env::nowMs() < deadline) {
        if (socketReachable(paths_.socketFile, 200) && ask(group, verb, body, &reply))
            return reply;
        if (lock.tryAcquire(paths_.lockFile))
            return oneShot();
        env::sleepMs(20);
    }
    reply = makeReply(false, "unavailable", "timed out waiting for the daemon lock");
    reply.revision = store_->revision();
    return reply;
}

namespace {

std::string scalarText(const json::Value &value)
{
    if (value.isString())
        return value.toString();
    if (value.isBool())
        return value.toBool() ? "true" : "false";
    if (value.isNull())
        return "null";
    return json::dump(value); // numbers and leaf containers
}

// vb-shell record rendering: `key: value` lines, nested containers
// under their key at +2, list items as `- item`, `(empty)`/`No
// entries.` for empty containers.
void printNested(const json::Value &value, int indent, bool sortKeys)
{
    const std::string pad(static_cast<std::size_t>(indent), ' ');
    if (value.isObject()) {
        const std::vector<json::Value::Member> &members = value.members();
        if (members.empty()) {
            std::printf("%s(empty)\n", pad.c_str());
            return;
        }
        std::vector<const json::Value::Member *> order;
        for (const auto &member : members)
            order.push_back(&member);
        if (sortKeys) {
            std::sort(order.begin(), order.end(),
                      [](const json::Value::Member *a, const json::Value::Member *b) { return a->first < b->first; });
        }
        for (const json::Value::Member *member : order) {
            const json::Value &child = member->second;
            const bool nested = (child.isObject() || child.isArray())
                && !(child.isObject() ? child.members().empty() : child.items().empty());
            if (nested) {
                std::printf("%s%s:\n", pad.c_str(), member->first.c_str());
                printNested(child, indent + 2, sortKeys);
            } else {
                std::printf("%s%s: %s\n", pad.c_str(), member->first.c_str(), scalarText(child).c_str());
            }
        }
        return;
    }
    if (value.isArray()) {
        if (value.items().empty()) {
            std::printf("%sNo entries.\n", pad.c_str());
            return;
        }
        for (const json::Value &item : value.items()) {
            const bool nested = (item.isObject() || item.isArray())
                && !(item.isObject() ? item.members().empty() : item.items().empty());
            if (nested) {
                std::printf("%s-\n", pad.c_str());
                printNested(item, indent + 2, sortKeys);
            } else {
                std::printf("%s- %s\n", pad.c_str(), scalarText(item).c_str());
            }
        }
        return;
    }
    std::printf("%s%s\n", pad.c_str(), scalarText(value).c_str());
}

std::string fieldText(const json::Value &object, const char *key)
{
    const json::Value *value = object.find(key);
    return value != nullptr && value->isString() ? value->toString() : std::string();
}

// Prints `key: value` for each changed key (settings/hypr writes).
bool printChanged(const json::Value &result, std::initializer_list<const char *> valueFields)
{
    const json::Value *changed = result.find("changed");
    if (changed == nullptr || !changed->isArray() || changed->items().empty())
        return false;
    const json::Value *values = nullptr;
    for (const char *field : valueFields) {
        values = result.find(field);
        if (values != nullptr && values->isObject())
            break;
        values = nullptr;
    }
    bool printed = false;
    for (const json::Value &entry : changed->items()) {
        // Entries are {key, value} / {key, hook} objects (settings and
        // hypr write results); tolerate bare key strings too.
        const std::string key = entry.isString() ? entry.toString() : fieldText(entry, "key");
        if (key.empty())
            continue;
        const json::Value *value = entry.isObject() ? entry.find("value") : nullptr;
        if (value == nullptr && values != nullptr)
            value = values->find(key);
        std::printf("%s: %s\n", key.c_str(), value != nullptr ? scalarText(*value).c_str() : "");
        printed = true;
    }
    return printed;
}

void printCursorPair(const json::Value &cursor)
{
    const std::string theme = fieldText(cursor, "theme");
    const std::string source = fieldText(cursor, "source");
    const json::Value *size = cursor.find("size");
    std::printf("%s %d", theme.c_str(), size != nullptr ? size->toInt(0) : 0);
    if (!source.empty())
        std::printf(" (%s)", source.c_str());
}

void printHumanOk(const std::string &group, const std::string &verb, const json::Value &result)
{
    if (!result.isObject() || result.members().empty())
        return;
    // Commands with a natural short form are handled one by one. The rest end
    // up in the generic printer at the bottom.
    if (group == "settings" && verb == "get") {
        if (const json::Value *value = result.find("value"); value != nullptr && !value->isObject()
            && !value->isArray())
            std::printf("%s\n", scalarText(*value).c_str());
        else if (value != nullptr)
            printNested(*value, 0, false);
        return;
    }
    if (group == "settings" && verb == "dump") {
        printNested(result, 0, true);
        return;
    }
    // Changes print only what changed, or everything if that is not known.
    if (group == "settings" && (verb == "set" || verb == "toggle" || verb == "reset" || verb == "transact")) {
        if (!printChanged(result, {"values"}))
            printNested(result, 0, false);
        return;
    }
    if (group == "env" && verb == "ensure") {
        const std::string path = fieldText(result, "path");
        const bool ensured = result.find("ensured") != nullptr && result.find("ensured")->toBool();
        std::printf(ensured ? "rendered %s\n" : "%s already present\n", path.c_str());
        return;
    }
    if (group == "env" && verb == "render") {
        std::printf("rendered %s\n", fieldText(result, "path").c_str());
        return;
    }
    if (group == "daemon" && verb == "ping") {
        std::printf("pong\n");
        return;
    }
    if (group == "cursor" && verb == "get") {
        if (const json::Value *cursor = result.find("cursor"); cursor != nullptr && cursor->isObject())
            printCursorPair(*cursor);
        std::printf("\n");
        if (const json::Value *pairs = result.find("cursorPairs"); pairs != nullptr && pairs->isArray()
            && !pairs->items().empty()) {
            std::printf("themes:\n");
            for (const json::Value &pair : pairs->items()) {
                const std::string folder = fieldText(pair, "folder");
                const std::string display = fieldText(pair, "display");
                std::string label = folder;
                // The display name is shown only when it adds something.
                if (!display.empty() && display != folder)
                    label += " (" + display + ")";
                std::printf("  %s", label.c_str());
                if (const json::Value *sizes = pair.find("sizes"); sizes != nullptr && sizes->isArray()
                    && !sizes->items().empty()) {
                    std::printf(":");
                    for (const json::Value &size : sizes->items())
                        std::printf(" %s", scalarText(size).c_str());
                }
                std::printf("\n");
            }
        }
        return;
    }
    if (group == "cursor" && verb == "set") {
        if (const json::Value *cursor = result.find("cursor"); cursor != nullptr && cursor->isObject())
            printCursorPair(*cursor);
        if (result.find("adjusted") != nullptr && result.find("adjusted")->toBool())
            std::printf(" (adjusted to nearest available size)");
        std::printf("\n");
        return;
    }
    if (group == "cursor" && verb == "apply") {
        if (const json::Value *cursor = result.find("cursor"); cursor != nullptr && cursor->isObject())
            printCursorPair(*cursor);
        std::printf("\n");
        return;
    }
    if (group == "font" && (verb == "get" || verb == "observe")) {
        if (const json::Value *font = result.find("font"); font != nullptr && font->isObject()) {
            const std::string raw = fieldText(*font, "raw");
            std::printf("%s\n", raw.empty() ? fieldText(*font, "family").c_str() : raw.c_str());
        }
        if (const json::Value *fonts = result.find("fonts"); fonts != nullptr && fonts->isArray()
            && !fonts->items().empty()) {
            std::printf("fonts:\n");
            for (const json::Value &face : fonts->items()) {
                std::string line = fieldText(face, "family");
                const std::string style = fieldText(face, "style");
                if (!style.empty())
                    line += " " + style;
                std::printf("  %s\n", line.c_str());
            }
        }
        return;
    }
    if (group == "hypr" && verb == "reload") {
        std::printf("reloaded\n");
        return;
    }
    // One key prints its value. No key prints every desired value, followed by
    // what Hyprland reports.
    if (group == "hypr" && verb == "get") {
        if (result.contains("value")) {
            const json::Value &value = *result.find("value");
            if (!value.isObject() && !value.isArray())
                std::printf("%s\n", scalarText(value).c_str());
            else
                printNested(value, 0, true);
            if (const json::Value *seen = result.find("observed"); seen != nullptr)
                std::printf("observed: %s\n", scalarText(*seen).c_str());
            return;
        }
        if (const json::Value *desired = result.find("desired"); desired != nullptr && desired->isObject()) {
            printNested(*desired, 0, true);
            if (const json::Value *seen = result.find("observed");
                seen != nullptr && seen->isObject() && !seen->members().empty()) {
                std::printf("observed:\n");
                printNested(*seen, 2, true);
            }
        }
        return;
    }
    if (group == "hypr" && (verb == "set" || verb == "preset" || verb == "smartgaps")) {
        if (!printChanged(result, {"values", "desired"}))
            printNested(result, 0, false);
        return;
    }
    if (group == "theme" && verb == "list") {
        if (const json::Value *themes = result.find("themes"); themes != nullptr && themes->isArray()
            && !themes->items().empty()) {
            std::printf("themes:\n");
            for (const json::Value &theme : themes->items()) {
                const std::string folder = fieldText(theme, "folder");
                const std::string display = fieldText(theme, "display");
                std::printf("  %s", folder.c_str());
                if (!display.empty() && display != folder)
                    std::printf("  %s", display.c_str());
                std::printf("\n");
            }
        }
        const std::string folder = fieldText(result, "folder");
        const std::string generation = fieldText(result, "current");
        if (!folder.empty())
            std::printf("current: %s (%s)\n", folder.c_str(), generation.c_str());
        else
            std::printf("current: none\n");
        return;
    }
    if (group == "theme" && verb == "commit") {
        const std::string folder = fieldText(result, "folder");
        const std::string generation = fieldText(result, "generation");
        const bool light = result.find("isLight") != nullptr && result.find("isLight")->toBool();
        if (generation.empty())
            std::printf("%s\n", folder.c_str());
        else
            std::printf("%s (%s, %s)\n", folder.c_str(), generation.c_str(), light ? "light" : "dark");
        return;
    }
    if (group == "theme" && verb == "current") {
        if (fieldText(result, "folder").empty() && fieldText(result, "generation").empty())
            std::printf("none\n");
        else
            printNested(result, 0, false);
        return;
    }
    printNested(result, 0, false);
}

void printHumanError(const Reply &reply)
{
    const std::string &prog = env::programName();
    std::fprintf(stderr, "%s: %s", prog.c_str(), reply.code.c_str());
    if (!reply.error.empty())
        std::fprintf(stderr, ": %s", reply.error.c_str());
    if (!reply.key.empty())
        std::fprintf(stderr, " '%s'", reply.key.c_str());
    if (reply.code == "conflict") {
        const json::Value *expected = reply.result.find("expectedRevision");
        if (expected != nullptr)
            std::fprintf(stderr, " (expected revision %s, current revision %llu)", scalarText(*expected).c_str(),
                         static_cast<unsigned long long>(reply.revision));
    }
    std::fprintf(stderr, "\n");
    std::fflush(stderr);
}

} // namespace

int Invocation::print(const Reply &reply) const
{
    if (jsonMode_) {
        std::printf("%s\n", json::dump(replyToCli(reply)).c_str());
    } else if (!reply.ok) {
        printHumanError(reply);
        return reply.exitCode;
    } else {
        printHumanOk(group_, verb_, reply.result);
    }
    std::fflush(stdout);
    return reply.exitCode;
}

int Invocation::invalid(const std::string &error, const std::string &key) const
{
    return print(invalidReply(error, key));
}

int Invocation::sendAndPrint(const std::string &group, const std::string &verb, const json::Value &body)
{
    return print(send(group, verb, body));
}

namespace {

const Group *findGroup(const std::string &name)
{
    for (const Group &group : groups()) {
        if (group.name == name)
            return &group;
    }
    return nullptr;
}

std::string padded(std::string text, std::size_t width)
{
    if (text.size() < width)
        text.append(width - text.size(), ' ');
    return text;
}

} // namespace

namespace {

// Help text wraps at this width: every emitted line stays within
// the 70-80 column band, descriptions and command summaries alike.
constexpr std::size_t kHelpWidth = 78;

// Word-wraps text (explicit newlines honored) so each emitted line,
// indent included, fits kHelpWidth. The first line uses firstIndent;
// wrapped continuations use contIndent.
void printWrapped(const std::string &text, const std::string &firstIndent, const std::string &contIndent)
{
    std::string line = firstIndent;
    bool lineHasWord = false;
    const auto flush = [&]() {
        if (lineHasWord)
            std::printf("%s\n", line.c_str());
        else
            std::printf("\n");
        line = contIndent;
        lineHasWord = false;
    };
    std::size_t start = 0;
    while (start <= text.size()) {
        const std::size_t nl = text.find('\n', start);
        const std::string segment = text.substr(start, nl == std::string::npos ? nl : nl - start);
        std::size_t i = 0;
        while (i < segment.size()) {
            while (i < segment.size() && segment[i] == ' ')
                i++;
            if (i >= segment.size())
                break;
            std::size_t end = segment.find(' ', i);
            if (end == std::string::npos)
                end = segment.size();
            const std::string word = segment.substr(i, end - i);
            if (lineHasWord && line.size() + 1 + word.size() > kHelpWidth)
                flush();
            if (lineHasWord)
                line += ' ';
            line += word;
            lineHasWord = true;
            i = end;
        }
        if (nl == std::string::npos)
            break;
        flush();
        start = nl + 1;
    }
    if (lineHasWord)
        std::printf("%s\n", line.c_str());
}

// (head, summary) rows with the summary column aligned; summaries
// that would cross the width wrap onto the hanging indent.
void printRows(const std::vector<std::pair<std::string, std::string>> &rows)
{
    std::size_t width = 0;
    for (const auto &row : rows)
        width = std::max(width, row.first.size());
    for (const auto &row : rows) {
        if (row.second.empty()) {
            std::printf("  %s\n", padded(row.first, width).c_str());
            continue;
        }
        const std::string first = "  " + padded(row.first, width) + "  ";
        printWrapped(row.second, first, std::string(first.size(), ' '));
    }
}

void printCommandRows(const std::vector<const Command *> &rows, std::size_t skipWords)
{
    std::vector<std::pair<std::string, std::string>> styled;
    for (const Command *command : rows) {
        std::vector<std::string> words(command->words.begin() + static_cast<long>(skipWords), command->words.end());
        std::string head = text::join(words, " ");
        if (!command->usage.empty())
            head += " " + command->usage;
        styled.emplace_back(std::move(head), command->summary);
    }
    printRows(styled);
}

void printHelpOptions()
{
    std::printf("\nOptions:\n");
    std::printf("  -h, --help  Show this help and exit\n");
}

} // namespace

void printHelp()
{
    const char *prog = env::programName().c_str();
    std::printf("Usage: %s <group> <verb> [arguments]\n", prog);
    std::printf("       %s --daemon [--shadow]\n", prog);
    std::printf("       %s --help\n\n", prog);
    std::printf("Vibranium daemon & client.\n\n");
    std::printf("Groups:\n");
    std::vector<std::pair<std::string, std::string>> groupRows;
    for (const Group &group : groups())
        groupRows.emplace_back(group.name, group.synopsis);
    printRows(groupRows);
    std::printf("\nTry '%s <group> --help' for a group's commands and options.\n\n", prog);
    std::printf("Options:\n");
    std::printf("  -h, --help        Show this help and exit\n");
    std::printf("  -j, --json        Emit the JSON reply instead of human-readable text\n");
    std::printf("      --version     Print version and exit\n");
    std::printf("      --daemon      Run the resident daemon\n");
    std::printf("      --shadow      Use the pub-shadow sandbox tree, never durable files\n");
}

bool printGroupHelp(const std::string &name)
{
    const Group *group = findGroup(name);
    if (group == nullptr)
        return false;
    const char *prog = env::programName().c_str();
    std::printf("Usage: %s %s <verb> [arguments]\n", prog, group->name.c_str());
    std::printf("       %s %s --help\n\n", prog, group->name.c_str());
    printWrapped(group->description, "", "");
    std::printf("\nCommands:\n");
    std::vector<const Command *> rows;
    for (const Command &command : group->commands)
        rows.push_back(&command);
    printCommandRows(rows, 0);
    printHelpOptions();
    return true;
}

int run(const std::vector<std::string> &args, bool shadow, bool jsonMode)
{
    Paths paths = resolvePaths(shadow);
    if (args.empty())
        return Invocation(paths, {}, jsonMode).invalid("usage: vibranium <group> <verb> [args]");
    const Group *group = findGroup(args[0]);
    if (group == nullptr)
        return Invocation(paths, {}, jsonMode).invalid("unknown group or verb");
    // Longest verb-word prefix wins ("cursor get" over "cursor").
    const Command *match = nullptr;
    for (const Command &command : group->commands) {
        if (command.words.size() + 1 > args.size())
            continue;
        bool same = true;
        for (std::size_t i = 0; i < command.words.size(); i++)
            same = same && args[i + 1] == command.words[i];
        if (same && (match == nullptr || command.words.size() > match->words.size()))
            match = &command;
    }
    if (match == nullptr)
        return Invocation(paths, {}, jsonMode).invalid("unknown " + group->name + " verb");
    Invocation invocation(std::move(paths),
                          std::vector<std::string>(args.begin() + static_cast<long>(match->words.size() + 1), args.end()),
                          jsonMode, group->name, text::join(match->words, " "));
    return match->run(invocation);
}

} // namespace vb::cli
