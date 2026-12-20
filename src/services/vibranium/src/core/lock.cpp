#include "core/lock.h"

#include "core/env.h"
#include "core/fs.h"
#include "core/hooks.h"

#include <fcntl.h>
#include <sys/file.h>
#include <unistd.h>

namespace vb {
namespace {

int openLockFd(const std::string &lockFile)
{
    fs::makePath(fs::parentDir(fs::absolute(lockFile)));
    return ::open(lockFile.c_str(), O_CREAT | O_RDWR | O_CLOEXEC, 0600);
}

} // namespace

bool LockHandle::tryAcquire(const std::string &lockFile)
{
    release();
    fd_ = openLockFd(lockFile);
    if (fd_ < 0)
        return false;
    if (::flock(fd_, LOCK_EX | LOCK_NB) != 0) {
        ::close(fd_);
        fd_ = -1;
        return false;
    }
    hooks::lockAcquired();
    return true;
}

bool LockHandle::acquireWithin(const std::string &lockFile, int deadlineMs)
{
    release();
    fd_ = openLockFd(lockFile);
    if (fd_ < 0)
        return false;
    const int64_t deadline = env::nowMs() + deadlineMs;
    do {
        if (::flock(fd_, LOCK_EX | LOCK_NB) == 0) {
            hooks::lockAcquired();
            return true;
        }
        env::sleepMs(10);
    } while (env::nowMs() < deadline);
    ::close(fd_);
    fd_ = -1;
    return false;
}

void LockHandle::release()
{
    if (fd_ < 0)
        return;
    hooks::lockReleased();
    ::flock(fd_, LOCK_UN);
    ::close(fd_);
    fd_ = -1;
}

} // namespace vb
