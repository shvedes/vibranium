#pragma once

// The plain-word CLI client: `vibranium <group> <verb...> [args]`.
//
// User-first like vb-shell: working commands print human-readable
// output by default; `-j`/`--json` switches to the one-line JSON
// reply. Exit codes either way: 0 ok, 2 invalid, 3 conflict,
// 4 unavailable/fault/io. Reads answer from the verified
// publications when they can (no daemon, no lock); everything else
// goes socket-first to a resident daemon, else runs in-process
// under the lifetime lock (the one-shot writer), racing a
// cold-starting daemon on one deadline. Socket, D-Bus and
// publication payloads stay JSON regardless of mode.
//
// Commands are rows in a table (src/cli/commands.cpp): adding a verb is
// one row plus, when it reaches the store, one VerbTable handler in its
// domain. Help text is generated from the same rows.

#include "core/json.h"
#include "store/paths.h"
#include "store/reply.h"

#include <functional>
#include <memory>
#include <string>
#include <vector>

namespace vb {
class Store;
}

namespace vb::cli {

class Invocation;

struct Command {
    std::vector<std::string> words; // verb words after the group
    std::string usage;              // shown after the verb words
    std::string summary;
    std::function<int(Invocation &)> run;
};

struct Group {
    std::string name;
    std::string synopsis;    // short label in the top-level Groups list
    std::string description; // the paragraph in the group help
    std::vector<Command> commands;
};

const std::vector<Group> &groups();

// One parsed invocation: the words after the matched verb plus the
// helpers commands are built from.
class Invocation {
public:
    Invocation(Paths paths, std::vector<std::string> args, bool jsonMode = false, std::string group = "",
               std::string verb = "");
    ~Invocation();

    const Paths &paths() const { return paths_; }
    // Positional argument after the verb words ("" when absent).
    std::string arg(std::size_t index) const;
    std::size_t argCount() const { return args_.size(); }
    bool hasFlag(const std::string &flag) const;

    // Reads stdin as one JSON value (empty stdin is null).
    bool readStdin(json::Value *value, std::string *error);

    // socket -> one-shot under the lock -> unavailable after the wait.
    Reply send(const std::string &group, const std::string &verb, const json::Value &body);
    // Socket only; false when no resident answered.
    bool ask(const std::string &group, const std::string &verb, const json::Value &body, Reply *reply);

    // Print the reply line and return its exit code.
    int print(const Reply &reply) const;
    int invalid(const std::string &error, const std::string &key = "") const;
    int sendAndPrint(const std::string &group, const std::string &verb, const json::Value &body);

private:
    Paths paths_;
    std::vector<std::string> args_;
    bool jsonMode_ = false;
    std::string group_; // matched group word, for human rendering
    std::string verb_;  // matched verb words, space-joined
    std::unique_ptr<Store> store_;
};

// Entry for CLI mode; argv excludes the program name and --shadow.
int run(const std::vector<std::string> &args, bool shadow, bool jsonMode = false);

// Help hierarchy: printHelp lists groups only; printGroupHelp lists
// that group's commands.
void printHelp();
bool printGroupHelp(const std::string &group);

} // namespace vb::cli
