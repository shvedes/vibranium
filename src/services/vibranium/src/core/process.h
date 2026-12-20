#pragma once

// Generic child-process runner: posix_spawnp with stdin/stderr on
// /dev/null, every inherited fd above 2 closed, stdout either discarded
// or captured up to a cap, a wall-clock deadline after which the child
// is SIGKILLed, and default signal dispositions. Used synchronously for
// short-lived helper programs; the daemon's domains do not spawn tools.

#include <string>
#include <vector>

namespace vb::process {

struct Options {
    int timeoutMs = 5000;
    std::string *output = nullptr;       // capture stdout when set
    std::size_t outputCap = 1 << 20;     // bytes kept from stdout
    const std::vector<std::string> *environment = nullptr; // replaces environ
};

// True when the child ran and exited 0 before the deadline.
bool run(const std::vector<std::string> &argv, const Options &options = {});

} // namespace vb::process
