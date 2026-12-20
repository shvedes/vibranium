#pragma once

// The lifetime flock. The resident daemon holds it for life, a one-shot
// writer for exactly one dispatch; it is the single-writer guarantee
// every durable file relies on. Acquisition never blocks indefinitely.

#include <string>

namespace vb {

class LockHandle {
public:
    LockHandle() = default;
    LockHandle(const LockHandle &) = delete;
    LockHandle &operator=(const LockHandle &) = delete;
    ~LockHandle() { release(); }

    bool tryAcquire(const std::string &lockFile);
    // Polls LOCK_NB every 10 ms until the deadline.
    bool acquireWithin(const std::string &lockFile, int deadlineMs);
    void release();
    bool held() const { return fd_ >= 0; }

private:
    int fd_ = -1;
};

} // namespace vb
