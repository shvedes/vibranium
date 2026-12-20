#include "filestat.h"

#include <cerrno>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

namespace {

qint64 toMilliseconds(const struct timespec &time)
{
    return qint64(time.tv_sec) * 1000 + time.tv_nsec / 1000000;
}

// struct statx is Linux 4.11+. The fallback keeps the backend building and
// running on older kernels; only the birth time is lost.
bool statAtFallback(int directoryFd, const char *name, int flags, FileStat *out, int *error)
{
    struct stat status;
    if (::fstatat(directoryFd, name, &status, flags) != 0) {
        if (error)
            *error = errno;
        return false;
    }
    out->mode = quint32(status.st_mode);
    out->uid = quint32(status.st_uid);
    out->gid = quint32(status.st_gid);
    out->size = quint64(status.st_size);
    out->device = quint64(status.st_dev);
    out->inode = quint64(status.st_ino);
    out->links = quint64(status.st_nlink);
    out->modifiedMs = toMilliseconds(status.st_mtim);
    out->accessedMs = toMilliseconds(status.st_atim);
    out->createdMs = 0;
    out->hasCreated = false;
    return true;
}

bool statWithFlags(int directoryFd, const char *name, int flags, FileStat *out, int *error)
{
    struct statx status;
    const unsigned int mask = STATX_BASIC_STATS | STATX_BTIME;
    if (::statx(directoryFd, name, flags, mask, &status) != 0) {
        if (errno == ENOSYS)
            return statAtFallback(directoryFd, name, flags, out, error);
        if (error)
            *error = errno;
        return false;
    }

    out->mode = status.stx_mode;
    out->uid = status.stx_uid;
    out->gid = status.stx_gid;
    out->size = status.stx_size;
    out->device = (quint64(status.stx_dev_major) << 32) | quint64(status.stx_dev_minor);
    out->inode = status.stx_ino;
    out->links = status.stx_nlink;
    out->modifiedMs = qint64(status.stx_mtime.tv_sec) * 1000
        + status.stx_mtime.tv_nsec / 1000000;
    out->accessedMs = qint64(status.stx_atime.tv_sec) * 1000
        + status.stx_atime.tv_nsec / 1000000;
    out->hasCreated = (status.stx_mask & STATX_BTIME) != 0;
    out->createdMs = out->hasCreated
        ? qint64(status.stx_btime.tv_sec) * 1000 + status.stx_btime.tv_nsec / 1000000
        : 0;
    return true;
}

} // namespace

bool statAt(int directoryFd, const char *name, bool follow, FileStat *out, int *error)
{
    return statWithFlags(directoryFd, name, follow ? 0 : AT_SYMLINK_NOFOLLOW, out, error);
}

bool statFd(int fd, FileStat *out, int *error)
{
    return statWithFlags(fd, "", AT_EMPTY_PATH, out, error);
}

bool statPath(const QByteArray &path, bool follow, FileStat *out, int *error)
{
    return statAt(AT_FDCWD, path.constData(), follow, out, error);
}

QString readLinkAt(int directoryFd, const char *name, int *error)
{
    return QString::fromUtf8(readLinkAtRaw(directoryFd, name, error));
}

QByteArray readLinkAtRaw(int directoryFd, const char *name, int *error)
{
    QByteArray buffer(4096, Qt::Uninitialized);
    for (;;) {
        const ssize_t count = ::readlinkat(directoryFd, name, buffer.data(), buffer.size());
        if (count < 0) {
            if (error)
                *error = errno;
            return {};
        }
        if (count < buffer.size()) {
            buffer.resize(count);
            return buffer;
        }
        if (buffer.size() >= 64 * 1024) {
            if (error)
                *error = ENAMETOOLONG;
            return {};
        }
        buffer.resize(buffer.size() * 2);
    }
}
