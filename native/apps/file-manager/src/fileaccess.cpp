#include "fileaccess.h"

#include <cerrno>
#include <fcntl.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <unistd.h>

#ifdef __linux__
#include <linux/fs.h>
#endif

#ifndef AT_EACCESS
#define AT_EACCESS 0x200
#endif

namespace {

bool hasImmutableFlag(int fd)
{
#ifdef FS_IOC_GETFLAGS
    int flags = 0;
    if (::ioctl(fd, FS_IOC_GETFLAGS, &flags) != 0)
        return false;
    return (flags & FS_IMMUTABLE_FL) != 0;
#else
    Q_UNUSED(fd)
    return false;
#endif
}

bool entryImmutable(int directoryFd, const char *name)
{
#ifdef FS_IOC_GETFLAGS
    // FS_IOC_GETFLAGS reads the inode attribute through the file description,
    // so it needs a descriptor that was opened for reading. An O_PATH
    // descriptor only supports the *at() family and fstat, and this ioctl
    // fails on it with EBADF, which would report every immutable entry as
    // writable. O_NONBLOCK keeps a FIFO from waiting for a writer, and
    // O_NOFOLLOW leaves a symlink to its parent's rules. An entry that cannot
    // be opened read-only reports no immutable flag: claiming one from an
    // error would lock a writable entry the caller may modify.
    const int fd = ::openat(directoryFd, name,
                            O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0)
        return false;
    const bool immutable = hasImmutableFlag(fd);
    ::close(fd);
    return immutable;
#else
    Q_UNUSED(directoryFd)
    Q_UNUSED(name)
    return false;
#endif
}

} // namespace

int openDirectoryFd(const QByteArray &rawPath, FileStat *stat, int *error)
{
    const int fd = ::open(rawPath.constData(), O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fd < 0) {
        if (error)
            *error = errno;
        return -1;
    }
    if (!statFd(fd, stat, error)) {
        ::close(fd);
        return -1;
    }
    if (!stat->isDir()) {
        ::close(fd);
        if (error)
            *error = ENOTDIR;
        return -1;
    }
    return fd;
}

AccessCheck directoryModifiable(int directoryFd)
{
    AccessCheck check;
    FileStat directory;
    int error = 0;
    if (!statFd(directoryFd, &directory, &error)) {
        check.allowed = false;
        check.reason = QStringLiteral("The folder identity could not be read");
        return check;
    }

    struct statvfs space;
    if (::fstatvfs(directoryFd, &space) == 0 && (space.f_flag & ST_RDONLY) != 0) {
        check.allowed = false;
        check.reason = QStringLiteral("The filesystem is mounted read-only");
        return check;
    }

    if (hasImmutableFlag(directoryFd)) {
        check.allowed = false;
        check.reason = QStringLiteral("The folder is immutable");
        return check;
    }

    if (::faccessat(directoryFd, ".", W_OK | X_OK, AT_EACCESS) != 0) {
        check.allowed = false;
        check.reason = QStringLiteral("The folder is not writable with the current permissions");
    }
    return check;
}

DirectoryCapabilities directoryCapabilities(int directoryFd)
{
    DirectoryCapabilities caps;
    const AccessCheck create = directoryModifiable(directoryFd);
    caps.creatable = create.allowed;
    caps.createReason = create.reason;

    if (::faccessat(directoryFd, ".", R_OK, AT_EACCESS) != 0) {
        caps.readable = false;
        caps.readReason = QStringLiteral("The folder is not readable with the current permissions");
    }
    if (::faccessat(directoryFd, ".", X_OK, AT_EACCESS) != 0) {
        caps.traversable = false;
        caps.traverseReason = QStringLiteral("The folder cannot be entered with the current permissions");
    }
    return caps;
}

AccessCheck entryRemovable(int directoryFd, const char *name, const FileStat &entry,
                           const FileStat &directory)
{
    AccessCheck check = directoryModifiable(directoryFd);
    if (!check.allowed)
        return check;

    // A sticky directory protects entries owned by someone else from being
    // removed, even when the directory itself is writable. This is the same
    // rule entryModifiable applies to rename; unlike that check, removal
    // never consults the entry's own write bit.
    if ((directory.mode & S_ISVTX) != 0) {
        const uid_t euid = ::geteuid();
        if (euid != 0 && entry.uid != euid && directory.uid != euid) {
            check.allowed = false;
            check.reason = QStringLiteral("A sticky directory protects another owner's entry");
            return check;
        }
    }

    if ((entry.isRegular() || entry.isDir()) && entryImmutable(directoryFd, name)) {
        check.allowed = false;
        check.reason = QStringLiteral("The entry is immutable");
    }
    return check;
}

AccessCheck entryModifiable(int directoryFd, const char *name, const FileStat &entry,
                            const FileStat &directory)
{
    AccessCheck check;

    // A sticky directory protects entries owned by someone else from being
    // renamed away, even when the directory itself is writable.
    if ((directory.mode & S_ISVTX) != 0) {
        const uid_t euid = ::geteuid();
        if (euid != 0 && entry.uid != euid && directory.uid != euid) {
            check.allowed = false;
            check.reason = QStringLiteral("A sticky directory protects another owner's entry");
            return check;
        }
    }

    // The attribute query opens the entry for reading, so it is limited to the
    // types whose immutability is both meaningful and safe to inspect. A device
    // node or FIFO is never opened here: its driver could act on the open, and
    // bulk rename does not need an immutable answer for it.
    if ((entry.isRegular() || entry.isDir()) && entryImmutable(directoryFd, name)) {
        check.allowed = false;
        check.reason = QStringLiteral("The entry is immutable");
        return check;
    }

    // A symlink is renamed as a link; its target's permissions are irrelevant
    // and its target is never resolved here.
    if (entry.isSymlink())
        return check;

    if (::faccessat(directoryFd, name, W_OK, AT_EACCESS) != 0) {
        check.allowed = false;
        check.reason = QStringLiteral("The entry is not writable with the current permissions");
    }
    return check;
}
