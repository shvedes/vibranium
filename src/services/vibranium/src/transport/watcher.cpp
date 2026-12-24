#include "transport/watcher.h"

#include "core/env.h"
#include "core/fs.h"

#include <algorithm>
#include <poll.h>
#include <sys/stat.h>
#include <sys/inotify.h>
#include <unistd.h>

namespace vb {
namespace {

constexpr uint32_t kMask = IN_CREATE | IN_DELETE | IN_MOVED_FROM | IN_MOVED_TO | IN_CLOSE_WRITE | IN_MODIFY
    | IN_ATTRIB | IN_DELETE_SELF | IN_MOVE_SELF | IN_ONLYDIR;

} // namespace

Watcher::Watcher(Loop &loop, AdoptFn adopt)
    : loop_(loop)
    , adopt_(std::move(adopt))
{
}

Watcher::~Watcher()
{
    stop();
}

bool Watcher::start(const std::vector<Domain *> &domains)
{
    fd_ = ::inotify_init1(IN_NONBLOCK | IN_CLOEXEC);
    if (fd_ < 0)
        return false;
    for (Domain *domain : domains) {
        for (WatchSpec &spec : domain->watches())
            interests_.push_back(Interest{domain, std::move(spec)});
    }
    addMissing();
    watchAncestors();
    watchId_ = loop_.watch(fd_, POLLIN, [this](short) { onReadable(); });
    env::debug("watching " + std::to_string(dirWd_.size()) + " dirs");
    return true;
}

void Watcher::stop()
{
    if (debounceTimer_ >= 0) {
        loop_.cancel(debounceTimer_);
        debounceTimer_ = -1;
    }
    if (watchId_ >= 0) {
        loop_.unwatch(watchId_);
        watchId_ = -1;
    }
    if (fd_ >= 0) {
        ::close(fd_);
        fd_ = -1;
    }
    dirWd_.clear();
    byWd_.clear();
    ancestors_.clear();
    ancestorWd_.clear();
}

void Watcher::addMissing()
{
    for (std::size_t i = 0; i < interests_.size(); i++) {
        const std::string &dir = interests_[i].spec.dir;
        if (dirWd_.contains(dir) || !fs::isDir(dir))
            continue;
        const int wd = ::inotify_add_watch(fd_, dir.c_str(), kMask);
        if (wd < 0)
            continue;
        dirWd_[dir] = wd;
        // inotify hands out one wd per inode: two dirs naming the same
        // directory share it.
        std::vector<std::size_t> &list = byWd_[wd];
        for (std::size_t j = 0; j < interests_.size(); j++) {
            if (interests_[j].spec.dir == dir && std::find(list.begin(), list.end(), j) == list.end())
                list.push_back(j);
        }
    }
}

std::string Watcher::nearestAncestor(const std::string &dir) const
{
    std::string parent = fs::parentDir(dir);
    while (!parent.empty() && parent != dir) {
        if (fs::isDir(parent))
            return parent;
        const std::string next = fs::parentDir(parent);
        if (next == parent)
            break;
        parent = next;
    }
    return {};
}

void Watcher::watchAncestors()
{
    // Missing watched directories: watch the nearest existing ancestor
    // so the creation of the directory (or of a parent component on the
    // way to it) is seen. The ancestor watch is an ordinary directory
    // watch; syncWatches() re-evaluates every interest afterwards.
    std::map<std::string, int> wanted; // ancestor -> interest index
    ancestors_.clear();
    for (std::size_t i = 0; i < interests_.size(); i++) {
        const std::string &dir = interests_[i].spec.dir;
        if (dir.empty() || dirWd_.contains(dir) || fs::isDir(dir))
            continue;
        const std::string ancestor = nearestAncestor(dir);
        if (ancestor.empty())
            continue;
        ancestors_[i] = ancestor;
        wanted.emplace(ancestor, i);
    }
    for (auto it = ancestorWd_.begin(); it != ancestorWd_.end();) {
        if (wanted.contains(it->first)) {
            ++it;
            continue;
        }
        const int wd = it->second;
        it = ancestorWd_.erase(it);
        bool shared = false;
        for (const auto &[dir, other] : dirWd_)
            shared = shared || other == wd;
        for (const auto &[dir, other] : ancestorWd_)
            shared = shared || other == wd;
        if (!shared)
            ::inotify_rm_watch(fd_, wd);
    }
    for (const auto &[ancestor, index] : wanted) {
        if (ancestorWd_.contains(ancestor))
            continue;
        const int wd = ::inotify_add_watch(fd_, ancestor.c_str(), kMask);
        if (wd >= 0)
            ancestorWd_[ancestor] = wd;
    }
}

std::vector<Watcher::Presence> Watcher::presence() const
{
    std::vector<Presence> out(interests_.size());
    for (std::size_t i = 0; i < interests_.size(); i++) {
        const auto it = dirWd_.find(interests_[i].spec.dir);
        if (it == dirWd_.end())
            continue;
        out[i].watched = true;
        out[i].wd = it->second;
        struct stat st {};
        if (::stat(interests_[i].spec.dir.c_str(), &st) == 0) {
            out[i].dev = static_cast<std::uint64_t>(st.st_dev);
            out[i].ino = static_cast<std::uint64_t>(st.st_ino);
        }
    }
    return out;
}

void Watcher::syncWatches(const std::vector<Presence> &before, std::set<Domain *> &now, bool &debounced)
{
    addMissing();
    watchAncestors();
    const std::vector<Presence> after = presence();
    // A watched directory that appeared, disappeared or was replaced
    // (deleted and recreated) changes what its domain reads, even when
    // no event inside the directory itself was delivered.
    for (std::size_t i = 0; i < interests_.size(); i++) {
        const Presence &a = before[i];
        const Presence &b = after[i];
        if (a.watched == b.watched && (!a.watched || (a.dev == b.dev && a.ino == b.ino)))
            continue;
        const Interest &interest = interests_[i];
        if (interest.spec.debounceMs > 0) {
            pendingDebounced_.insert(interest.domain);
            debounced = true;
        } else {
            now.insert(interest.domain);
        }
    }
}

void Watcher::onReadable()
{
    std::set<Domain *> now;
    bool debounced = false;
    // Taken before the events are read: a deleted directory's watch is
    // dropped while they are processed.
    const std::vector<Presence> before = presence();
    alignas(inotify_event) char buf[16384];
    for (;;) {
        const ssize_t n = ::read(fd_, buf, sizeof(buf));
        if (n <= 0)
            break;
        std::size_t off = 0;
        while (off + sizeof(inotify_event) <= static_cast<std::size_t>(n)) {
            const auto *ev = reinterpret_cast<const inotify_event *>(buf + off);
            off += sizeof(inotify_event) + ev->len;
            if ((ev->mask & (IN_IGNORED | IN_DELETE_SELF | IN_MOVE_SELF)) != 0) {
                // The directory itself went away: forget it so a later
                // recreation is watched again.
                for (auto it = dirWd_.begin(); it != dirWd_.end(); ++it) {
                    if (it->second == ev->wd) {
                        dirWd_.erase(it);
                        break;
                    }
                }
                if ((ev->mask & IN_IGNORED) != 0)
                    byWd_.erase(ev->wd);
            }
            const auto it = byWd_.find(ev->wd);
            if (it == byWd_.end())
                continue;
            const std::string name = ev->len > 0 ? std::string(ev->name) : std::string();
            for (const std::size_t index : it->second) {
                const Interest &interest = interests_[index];
                const auto &names = interest.spec.names;
                if (!names.empty() && std::find(names.begin(), names.end(), name) == names.end())
                    continue;
                if (interest.spec.debounceMs > 0) {
                    pendingDebounced_.insert(interest.domain);
                    debounced = true;
                } else {
                    now.insert(interest.domain);
                }
            }
        }
    }
    syncWatches(before, now, debounced);
    if (debounced) {
        int delay = 0;
        for (const Interest &interest : interests_)
            delay = std::max(delay, interest.spec.debounceMs);
        if (debounceTimer_ >= 0)
            loop_.cancel(debounceTimer_);
        debounceTimer_ = loop_.after(delay, [this] {
            debounceTimer_ = -1;
            flushDebounced();
        });
    }
    if (!now.empty())
        adopt_(std::vector<Domain *>(now.begin(), now.end()));
}

void Watcher::flushDebounced()
{
    if (pendingDebounced_.empty())
        return;
    const std::vector<Domain *> domains(pendingDebounced_.begin(), pendingDebounced_.end());
    pendingDebounced_.clear();
    const std::vector<Presence> before = presence();
    std::set<Domain *> now;
    bool debounced = false;
    syncWatches(before, now, debounced);
    std::set<Domain *> all(domains.begin(), domains.end());
    all.insert(now.begin(), now.end());
    adopt_(std::vector<Domain *>(all.begin(), all.end()));
}

} // namespace vb
