#pragma once

// External-edit watching over inotify (resident, non-shadow only).
//
// Each domain declares WatchSpecs: a directory plus the entry names in
// it that matter. Directory watches cover atomic renames and in-place
// writes of their direct children alike, so no per-file watch has to be
// re-added after a rename. Events for unlisted names (including this
// process's own .tmp.<pid> files) are ignored; one read batch adopts
// each affected domain once. Debounced specs (icon roots) coalesce a
// burst into one adoption after the quiet period. Missing directories
// are retried whenever any event arrives and on every adoption.

#include "store/domain.h"
#include "transport/loop.h"

#include <functional>
#include <map>
#include <set>
#include <string>
#include <vector>

namespace vb {

class Watcher {
public:
    using AdoptFn = std::function<void(const std::vector<Domain *> &domains)>;

    Watcher(Loop &loop, AdoptFn adopt);
    ~Watcher();

    bool start(const std::vector<Domain *> &domains);
    void stop();

private:
    struct Interest {
        Domain *domain;
        WatchSpec spec;
    };
    void addMissing();
    void onReadable();
    void flushDebounced();

    Loop &loop_;
    AdoptFn adopt_;
    int fd_ = -1;
    int watchId_ = -1;
    std::vector<Interest> interests_;
    std::map<std::string, int> dirWd_;              // dir -> wd
    std::map<int, std::vector<std::size_t>> byWd_;  // wd -> interest indexes
    std::set<Domain *> pendingDebounced_;
    int debounceTimer_ = -1;
};

} // namespace vb
