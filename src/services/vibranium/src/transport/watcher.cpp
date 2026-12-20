#include "transport/watcher.h"

#include "core/env.h"
#include "core/fs.h"

#include <algorithm>
#include <poll.h>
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

void Watcher::onReadable()
{
    std::set<Domain *> now;
    bool debounced = false;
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
    addMissing();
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
    addMissing();
    adopt_(domains);
}

} // namespace vb
