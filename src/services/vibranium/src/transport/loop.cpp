#include "transport/loop.h"

#include "core/env.h"

#include <algorithm>
#include <cerrno>
#include <poll.h>
#include <vector>

namespace vb {

int Loop::watch(int fd, short events, FdCallback callback)
{
    const int id = nextId_++;
    watches_[id] = Watch{fd, events, std::move(callback)};
    return id;
}

void Loop::setEvents(int id, short events)
{
    if (const auto it = watches_.find(id); it != watches_.end())
        it->second.events = events;
}

void Loop::unwatch(int id)
{
    watches_.erase(id);
}

int Loop::at(int64_t deadlineMs, Callback callback)
{
    const int id = nextId_++;
    timers_[id] = Timer{deadlineMs, std::move(callback)};
    return id;
}

int Loop::after(int delayMs, Callback callback)
{
    return at(env::nowMs() + delayMs, std::move(callback));
}

void Loop::cancel(int timerId)
{
    timers_.erase(timerId);
}

void Loop::run()
{
    std::vector<pollfd> pfds;
    std::vector<int> ids;
    while (!quit_) {
        pfds.clear();
        ids.clear();
        for (const auto &[id, w] : watches_) {
            if (w.events == 0)
                continue;
            pfds.push_back(pollfd{w.fd, w.events, 0});
            ids.push_back(id);
        }
        if (pfds.empty() && timers_.empty())
            break;
        int timeout = -1; // no timers: block until a descriptor is ready
        if (!timers_.empty()) {
            const auto next = std::min_element(timers_.begin(), timers_.end(), [](const auto &a, const auto &b) {
                return a.second.deadline < b.second.deadline;
            });
            timeout = static_cast<int>(std::clamp<int64_t>(next->second.deadline - env::nowMs(), 0, 3600000));
        }
        const int ready = ::poll(pfds.data(), pfds.size(), timeout);
        if (ready < 0 && errno != EINTR)
            break;
        for (std::size_t i = 0; ready > 0 && i < pfds.size() && !quit_; i++) {
            if (pfds[i].revents == 0)
                continue;
            const auto it = watches_.find(ids[i]);
            if (it == watches_.end())
                continue;
            const FdCallback callback = it->second.callback;
            callback(pfds[i].revents);
        }
        const int64_t after = env::nowMs();
        std::vector<int> due;
        for (const auto &[id, t] : timers_) {
            if (t.deadline <= after)
                due.push_back(id);
        }
        for (const int id : due) {
            if (quit_)
                break;
            const auto it = timers_.find(id);
            if (it == timers_.end())
                continue;
            const Callback callback = std::move(it->second.callback);
            timers_.erase(it);
            callback();
        }
    }
}

} // namespace vb
