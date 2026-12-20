#pragma once

// A single-threaded poll(2) reactor: fd watches and one-shot timers.
// Callbacks run between polls, never re-entrantly; a callback may add
// or remove watches and timers freely (removal takes effect at once).

#include <cstdint>
#include <functional>
#include <map>

namespace vb {

class Loop {
public:
    using FdCallback = std::function<void(short revents)>;
    using Callback = std::function<void()>;

    int watch(int fd, short events, FdCallback callback);
    void setEvents(int id, short events);
    void unwatch(int id);

    // One-shot timer at an absolute deadline (env::nowMs clock).
    int at(int64_t deadlineMs, Callback callback);
    int after(int delayMs, Callback callback);
    void cancel(int timerId);

    void quit() { quit_ = true; }
    bool quitting() const { return quit_; }
    void run();

private:
    struct Watch {
        int fd;
        short events;
        FdCallback callback;
    };
    struct Timer {
        int64_t deadline;
        Callback callback;
    };
    std::map<int, Watch> watches_;
    std::map<int, Timer> timers_;
    int nextId_ = 1;
    bool quit_ = false;
};

} // namespace vb
