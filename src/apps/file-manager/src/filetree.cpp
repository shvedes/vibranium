#include "filetree.h"
#include "fileentry.h"
#include "filestat.h"
#include "pathkey.h"

#include <QByteArray>

#include <algorithm>
#include <cerrno>
#include <cstring>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

namespace {

constexpr int maxDepthLimit = 64;

QString errorText(const QByteArray &path, int code)
{
    return QStringLiteral("%1: %2").arg(displayPathText(path),
                                       QString::fromLocal8Bit(std::strerror(code)));
}

bool errorAt(QString *error, const QByteArray &path, int code)
{
    *error = errorText(path, code);
    return false;
}

// Split a clean absolute path into the parent folder and the final name.
bool splitPath(const QByteArray &path, QByteArray *parent, QByteArray *name)
{
    const int slash = path.lastIndexOf('/');
    if (slash < 0 || slash + 1 >= path.size())
        return false;
    *parent = slash == 0 ? QByteArrayLiteral("/") : path.left(slash);
    *name = path.mid(slash + 1);
    return true;
}

int openDirectory(const QByteArray &path, int *error)
{
    const int fd = ::open(path.constData(), O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fd < 0 && error)
        *error = errno;
    return fd;
}

// ASCII case-insensitive comparison of raw names, bytewise tiebreak. The
// window's order has always been case-insensitive for the ASCII range; this
// keeps that order without decoding a name that may not be text.
int compareNames(QByteArrayView left, QByteArrayView right)
{
    const int shared = std::min(left.size(), right.size());
    for (int index = 0; index < shared; ++index) {
        unsigned char a = static_cast<unsigned char>(left.at(index));
        unsigned char b = static_cast<unsigned char>(right.at(index));
        if (a >= 'A' && a <= 'Z')
            a = static_cast<unsigned char>(a - 'A' + 'a');
        if (b >= 'A' && b <= 'Z')
            b = static_cast<unsigned char>(b - 'A' + 'a');
        if (a != b)
            return a < b ? -1 : 1;
    }
    if (left.size() != right.size())
        return left.size() < right.size() ? -1 : 1;
    return left.compare(right);
}

bool pageOrderLess(QByteArrayView left, unsigned char leftType,
                   QByteArrayView right, unsigned char rightType)
{
    const bool leftDirectory = leftType == DT_DIR;
    const bool rightDirectory = rightType == DT_DIR;
    if (leftDirectory != rightDirectory)
        return leftDirectory;
    return compareNames(left, right) < 0;
}

void measureInto(Directory &directory, TreeTotals &totals, const CancelToken &cancel,
                 qint64 maxVisits, int depth, int maxDepth,
                 const std::function<void()> &progress)
{
    QByteArray name;
    unsigned char type = DT_UNKNOWN;
    while (!cancel.cancelled() && directory.next(&name, &type)) {
        if (maxVisits > 0 && totals.visited >= maxVisits) {
            totals.truncated = true;
            return;
        }
        ++totals.visited;
        if (progress)
            progress();

        bool isDir = type == DT_DIR;
        bool isSymlink = type == DT_LNK;
        FileStat stat;
        bool haveStat = false;
        if (type == DT_UNKNOWN) {
            if (statAt(directory.fd(), name.constData(), false, &stat, nullptr)) {
                isDir = stat.isDir();
                isSymlink = stat.isSymlink();
                haveStat = true;
            }
        }

        if (isDir && !isSymlink) {
            ++totals.folders;
            if (depth >= maxDepth) {
                totals.truncated = true;
                continue;
            }
            int openError = 0;
            Directory child = Directory::openAt(directory.fd(), name, &openError, false);
            if (child.isOpen())
                measureInto(child, totals, cancel, maxVisits, depth + 1, maxDepth, progress);
            continue;
        }

        ++totals.files;
        if (isSymlink) // never followed: it is one entry with no new bytes
            continue;
        if (!haveStat)
            haveStat = statAt(directory.fd(), name.constData(), false, &stat, nullptr);
        if (haveStat)
            totals.bytes += stat.size;
    }
}

bool removeAt(int parentFd, const QByteArray &path, const QByteArray &name, QString *error,
              const RemovedCallback &removed, const CancelToken *cancel, int depth)
{
    if (depth > maxDepthLimit)
        return errorAt(error, path, ELOOP);
    if (cancel && cancel->cancelled())
        return errorAt(error, path, ECANCELED);

    FileStat stat;
    int code = 0;
    if (!statAt(parentFd, name.constData(), false, &stat, &code))
        return errorAt(error, path, code);

    if (stat.isDir()) {
        Directory directory = Directory::openAt(parentFd, name, &code, false);
        if (!directory.isOpen())
            return errorAt(error, path, code);
        QByteArray child;
        unsigned char type = DT_UNKNOWN;
        while (directory.next(&child, &type)) {
            if (!removeAt(directory.fd(), joinRawPath(path, child), child, error, removed,
                          cancel, depth + 1))
                return false;
        }
        if (directory.error())
            return errorAt(error, path, directory.error());
        if (::unlinkat(parentFd, name.constData(), AT_REMOVEDIR) != 0)
            return errorAt(error, path, errno);
    } else if (::unlinkat(parentFd, name.constData(), 0) != 0) {
        return errorAt(error, path, errno);
    }

    if (removed)
        removed(path);
    return true;
}

bool copyFileAt(int sourceFd, const QByteArray &source, const QByteArray &name,
                const FileStat &stat, const QByteArray &target, CopyState &state,
                QString *error, bool &created)
{
    // O_NONBLOCK prevents a swapped-in FIFO from stalling the worker at open.
    const int input = ::openat(sourceFd, name.constData(),
                               O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW);
    if (input < 0)
        return errorAt(error, source, errno);
    struct stat verified;
    const int statResult = ::fstat(input, &verified);
    if (statResult != 0 || !S_ISREG(verified.st_mode)) {
        const int code = statResult != 0 ? errno : EOPNOTSUPP;
        ::close(input);
        return errorAt(error, source, code);
    }

    const int output = ::open(target.constData(),
                              O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
    if (output < 0) {
        const int code = errno;
        ::close(input);
        return errorAt(error, target, code);
    }
    created = true;

    constexpr int copyChunk = 1024 * 1024;
    bool terminal = false;
    bool useRange = true;
    while (!state.cancel.cancelled()) {
        qint64 count = 0;
        if (useRange) {
            // Same-filesystem copies can stay in the kernel (and may reflink).
            // Anything the kernel declines falls back to the buffered loop.
            const ssize_t copied = ::copy_file_range(input, nullptr, output, nullptr,
                                                     copyChunk, 0);
            if (copied > 0) {
                count = copied;
            } else if (copied == 0) {
                // Zero is not universally end-of-file. A virtual filesystem can
                // decline the range while the file still yields data through
                // read(2), and a directory entry can report a size that does not
                // describe its readable content. Fall back to the buffered loop
                // once; a genuine EOF costs a single extra read.
                useRange = false;
                continue;
            } else if (errno == EINTR) {
                continue;
            } else if (errno == EXDEV || errno == ENOSYS || errno == EOPNOTSUPP
                       || errno == EINVAL) {
                useRange = false;
                continue;
            } else {
                *error = errorText(source, errno);
                break;
            }
        } else {
            if (state.buffer.isEmpty())
                state.buffer = QByteArray(copyChunk, Qt::Uninitialized);
            const ssize_t read = ::read(input, state.buffer.data(), state.buffer.size());
            if (read < 0) {
                if (errno == EINTR)
                    continue;
                *error = errorText(source, errno);
                break;
            }
            if (read == 0) {
                terminal = true;
                break;
            }
            qint64 written = 0;
            while (written < read) {
                const ssize_t batch = ::write(output, state.buffer.constData() + written,
                                              size_t(read - written));
                if (batch <= 0) {
                    if (batch < 0 && errno == EINTR)
                        continue;
                    *error = errorText(target, batch == 0 ? EIO : errno);
                    terminal = false;
                    written = -1;
                    break;
                }
                written += batch;
            }
            if (written < 0)
                break;
            count = read;
        }
        state.done += count;
        state.report(source);
    }

    if (terminal) {
        const struct timespec times[2] = {
            {.tv_sec = 0, .tv_nsec = UTIME_OMIT},
            {.tv_sec = time_t(stat.modifiedMs / 1000),
             .tv_nsec = long((stat.modifiedMs % 1000) * 1000000)},
        };
        // The mode is copied whole, including the special bits: a copy is meant
        // to be faithful, and ownership is not copied, so an unprivileged copy
        // cannot gain privilege from a source's set-id bits. A mount that cannot
        // represent the source mode (or a setgid bit the process may not set)
        // falls back to the ordinary permission bits rather than failing a
        // completed transfer: the data is already durable, and the file stays
        // owned by the caller at 0600 if even that fails. Timestamps are equally
        // best-effort; neither failure is presented as a failed copy.
        if (::fchmod(output, stat.mode & 07777u) != 0)
            ::fchmod(output, stat.mode & 0777u);
        ::futimens(output, times);
    } else if (error->isEmpty()) {
        *error = errorText(source, ECANCELED);
    }

    const int closeCode = ::close(output) == 0 ? 0 : errno;
    ::close(input);
    if (terminal && closeCode != 0)
        return errorAt(error, target, closeCode);
    if (!terminal)
        return false;

    ++state.filesDone;
    state.report(source);
    return true;
}

bool copyAt(int sourceFd, const QByteArray &source, const QByteArray &name, const FileStat &stat,
            const QByteArray &target, CopyState &state, QString *error, bool &created, int depth)
{
    if (depth > maxDepthLimit)
        return errorAt(error, source, ELOOP);
    if (state.cancel.cancelled())
        return errorAt(error, source, ECANCELED);

    if (stat.isSymlink()) {
        int linkError = 0;
        const QByteArray link = readLinkAtRaw(sourceFd, name.constData(), &linkError);
        if (linkError)
            return errorAt(error, source, linkError);
        if (::symlink(link.constData(), target.constData()) != 0)
            return errorAt(error, target, errno);
        created = true;
        ++state.filesDone;
        state.report(source);
        return true;
    }

    if (!stat.isDir()) {
        if (!stat.isRegular())
            return errorAt(error, source, EOPNOTSUPP);
        return copyFileAt(sourceFd, source, name, stat, target, state, error, created);
    }

    int openError = 0;
    Directory children = Directory::openAt(sourceFd, name, &openError, false);
    if (!children.isOpen())
        return errorAt(error, source, openError);

    if (::mkdir(target.constData(), 0700) != 0)
        return errorAt(error, target, errno);
    created = true;

    QByteArray child;
    unsigned char type = DT_UNKNOWN;
    while (children.next(&child, &type)) {
        if (state.cancel.cancelled())
            return errorAt(error, source, ECANCELED);
        FileStat childStat;
        if (!statAt(children.fd(), child.constData(), false, &childStat, &openError))
            return errorAt(error, joinRawPath(source, child), openError);
        if (!copyAt(children.fd(), joinRawPath(source, child), child, childStat,
                    joinRawPath(target, child), state, error, created, depth + 1))
            return false;
    }
    if (children.error())
        return errorAt(error, source, children.error());

    ::chmod(target.constData(), stat.mode & 07777u);
    ++state.foldersDone;
    state.report(source);
    return true;
}

} // namespace

Directory::~Directory()
{
    if (_stream)
        ::closedir(_stream);
}

Directory::Directory(Directory &&other) noexcept
    : _stream(other._stream), _fd(other._fd), _error(other._error)
{
    other._stream = nullptr;
    other._fd = -1;
    other._error = 0;
}

Directory &Directory::operator=(Directory &&other) noexcept
{
    if (this == &other)
        return *this;
    if (_stream)
        ::closedir(_stream);
    _stream = other._stream;
    _fd = other._fd;
    _error = other._error;
    other._stream = nullptr;
    other._fd = -1;
    other._error = 0;
    return *this;
}

Directory Directory::open(const QByteArray &path, int *error)
{
    Directory result;
    const int fd = openDirectory(path, error);
    if (fd < 0)
        return result;
    result._stream = ::fdopendir(fd);
    if (!result._stream) {
        if (error)
            *error = errno;
        ::close(fd);
        return result;
    }
    result._fd = ::dirfd(result._stream);
    return result;
}

Directory Directory::openAt(int parentFd, const QByteArray &name, int *error, bool follow)
{
    const int fd = ::openat(parentFd, name.constData(),
                            O_RDONLY | O_DIRECTORY | O_CLOEXEC | (follow ? 0 : O_NOFOLLOW));
    if (fd < 0) {
        if (error)
            *error = errno;
        return {};
    }
    Directory result;
    result._stream = ::fdopendir(fd);
    if (!result._stream) {
        if (error)
            *error = errno;
        ::close(fd);
        return result;
    }
    result._fd = ::dirfd(result._stream);
    return result;
}

bool Directory::next(QByteArray *name, unsigned char *type)
{
    QByteArrayView view;
    if (!nextView(&view, type))
        return false;
    *name = view.toByteArray();
    return true;
}

bool Directory::nextView(QByteArrayView *name, unsigned char *type)
{
    if (!_stream)
        return false;
    for (;;) {
        errno = 0;
        const dirent *entry = ::readdir(_stream);
        if (!entry) {
            _error = errno;
            return false;
        }
        const char *text = entry->d_name;
        if (text[0] == '.' && (text[1] == '\0'
                || (text[1] == '.' && text[2] == '\0')))
            continue;
        *name = QByteArrayView(text);
        if (type)
            *type = entry->d_type;
        return true;
    }
}

void Directory::rewind()
{
    ::rewinddir(_stream);
    _error = 0;
}

DirectoryPage selectDirectoryPage(Directory &directory, bool showHidden,
                                  const QByteArray &cursor, qsizetype pageSize,
                                  qsizetype scanLimit, const CancelToken &cancel)
{
    DirectoryPage result;
    QByteArrayView name;
    unsigned char type = DT_UNKNOWN;
    unsigned char cursorType = DT_UNKNOWN;
    if (!cursor.isEmpty()) {
        // A non-directory is always in the file group. For directories,
        // consult readdir: a filesystem can report DT_UNKNOWN even when
        // stat says the entry is a directory.
        FileStat stat;
        if (!statAt(directory.fd(), cursor.constData(), false, &stat, nullptr) || stat.isDir()) {
            bool found = false;
            while (!cancel.cancelled() && directory.nextView(&name, &type)) {
                if (name == cursor && (showHidden || !name.startsWith('.'))) {
                    cursorType = type;
                    found = true;
                    break;
                }
            }
            if (!found) {
                result.cursorMissing = true;
                return result;
            }
            directory.rewind();
        }
    }

    const auto less = [](const DirEntry &a, const DirEntry &b) {
        return pageOrderLess(a.name, a.type, b.name, b.type);
    };
    const qsizetype capacity = pageSize + 1;
    qsizetype visited = 0;
    bool heap = false;
    bool cursorStillPresent = cursor.isEmpty();
    auto &entries = result.entries;
    entries.reserve(qMin<qsizetype>(capacity, 4096));
    while (!cancel.cancelled() && directory.nextView(&name, &type)) {
        if (!showHidden && name.startsWith('.'))
            continue;
        if (++visited > scanLimit)
            return DirectoryPage{.overScanLimit = true};
        if (name == cursor && (type == DT_DIR) == (cursorType == DT_DIR))
            cursorStillPresent = true;
        if (!cursor.isEmpty() && !pageOrderLess(cursor, cursorType, name, type))
            continue;
        if (entries.size() < capacity) {
            entries.append({name.toByteArray(), type});
            continue;
        }
        if (!heap) {
            std::make_heap(entries.begin(), entries.end(), less);
            heap = true;
        }
        if (pageOrderLess(name, type, entries.front().name, entries.front().type)) {
            std::pop_heap(entries.begin(), entries.end(), less);
            entries.back() = {name.toByteArray(), type};
            std::push_heap(entries.begin(), entries.end(), less);
        }
    }
    if (directory.error() || cancel.cancelled())
        return result;
    result.cursorMissing = !cursorStillPresent;
    if (heap)
        std::sort_heap(entries.begin(), entries.end(), less);
    else
        std::sort(entries.begin(), entries.end(), less);
    result.hasMore = entries.size() > pageSize;
    if (result.hasMore)
        entries.removeLast();
    return result;
}

QVector<DirEntry> sortedEntries(Directory &directory, bool showHidden, qsizetype limit,
                                const CancelToken &cancel, bool *truncated, int *error)
{
    QVector<DirEntry> names;
    if (limit <= 0)
        return names;
    names.reserve(qMin<qsizetype>(limit, 4096));
    const auto less = [](const DirEntry &left, const DirEntry &right) {
        return compareNames(left.name, right.name) < 0;
    };

    bool heap = false;
    QByteArrayView name;
    unsigned char type = DT_UNKNOWN;
    while (!cancel.cancelled() && directory.nextView(&name, &type)) {
        if (!showHidden && name.startsWith('.'))
            continue;
        if (names.size() < limit) {
            names.append({name.toByteArray(), type});
            continue;
        }
        if (truncated)
            *truncated = true;
        if (!heap) {
            std::make_heap(names.begin(), names.end(), less);
            heap = true;
        }
        if (compareNames(name, names.front().name) < 0) {
            std::pop_heap(names.begin(), names.end(), less);
            names.back() = {name.toByteArray(), type};
            std::push_heap(names.begin(), names.end(), less);
        }
    }
    if (error)
        *error = directory.error();
    if (!cancel.cancelled()) {
        // The name comparator is a total order. Sort each partition so
        // grouping folders never needs a second buffer of directory entries.
        const auto firstFile = std::partition(names.begin(), names.end(), [](const DirEntry &entry) {
            return entry.type == DT_DIR;
        });
        std::sort(names.begin(), firstFile, less);
        std::sort(firstFile, names.end(), less);
    }
    return names;
}

QVector<DirEntry> readEntries(Directory &directory, bool showHidden, qsizetype limit,
                              const CancelToken &cancel, bool *truncated, int *error)
{
    QVector<DirEntry> names;
    if (limit <= 0)
        return names;
    names.reserve(qMin<qsizetype>(limit, 4096));
    QByteArray name;
    unsigned char type = DT_UNKNOWN;
    while (!cancel.cancelled() && directory.next(&name, &type)) {
        if (!showHidden && name.startsWith('.'))
            continue;
        if (names.size() >= limit) {
            if (truncated)
                *truncated = true;
            break;
        }
        names.append(DirEntry{name, type});
    }
    if (error)
        *error = directory.error();
    return names;
}

TreeTotals measureTree(const QByteArray &path, const CancelToken &cancel, qint64 maxVisits,
                       int maxDepth, bool includeRoot,
                       const std::function<void()> &progress)
{
    TreeTotals totals;
    if (cancel.cancelled())
        return totals;

    FileStat root;
    if (!statPath(path, false, &root, nullptr))
        return totals;
    if (root.isSymlink()) {
        if (includeRoot)
            ++totals.files;
        return totals;
    }
    if (!root.isDir()) {
        if (includeRoot) {
            ++totals.files;
            totals.bytes += root.size;
        }
        return totals;
    }
    if (includeRoot)
        ++totals.folders;

    Directory directory = Directory::openAt(AT_FDCWD, path, nullptr, false);
    if (!directory.isOpen())
        return totals;
    measureInto(directory, totals, cancel, maxVisits, 0, maxDepth, progress);
    return totals;
}

bool removeTree(const QByteArray &path, QString *error, const RemovedCallback &removed,
                const CancelToken *cancel)
{
    QByteArray parent;
    QByteArray name;
    if (!splitPath(path, &parent, &name))
        return errorAt(error, path, EINVAL);

    int openError = 0;
    const int parentFd = openDirectory(parent, &openError);
    if (parentFd < 0)
        return errorAt(error, path, openError);
    const bool result = removeAt(parentFd, path, name, error, removed, cancel, 0);
    ::close(parentFd);
    return result;
}

bool copyTree(const QByteArray &source, const QByteArray &target, CopyState &state, QString *error)
{
    QByteArray parent;
    QByteArray name;
    if (!splitPath(source, &parent, &name))
        return errorAt(error, source, EINVAL);
    int openError = 0;
    const int parentFd = openDirectory(parent, &openError);
    if (parentFd < 0)
        return errorAt(error, source, openError);

    FileStat stat;
    bool created = false;
    bool result = false;
    if (statAt(parentFd, name.constData(), false, &stat, &openError))
        result = copyAt(parentFd, source, name, stat, target, state, error, created, 0);
    else
        errorAt(error, source, openError);
    ::close(parentFd);

    if (result)
        return true;
    if (created) {
        QString cleanup;
        if (!removeTree(target, &cleanup))
            *error += QStringLiteral(" (cleanup: %1)").arg(cleanup);
    }
    return false;
}

RenameResult renameNoReplace(const QByteArray &source, const QByteArray &target, QString *error)
{
    if (::renameat2(AT_FDCWD, source.constData(), AT_FDCWD, target.constData(),
                    RENAME_NOREPLACE) == 0)
        return RenameResult::Moved;
    const int code = errno;
    if (code == EXDEV || code == EOPNOTSUPP || code == ENOSYS || code == EINVAL)
        return RenameResult::CrossDevice;
    errorAt(error, source, code);
    return RenameResult::Failed;
}

bool publishReplacement(const QByteArray &staged, const QByteArray &target, QString *error)
{
    if (::renameat2(AT_FDCWD, staged.constData(), AT_FDCWD, target.constData(),
                    RENAME_EXCHANGE) == 0)
        return true;
    const int code = errno;
    // Filesystems without exchange can still replace ordinary files with
    // rename. An incompatible or nonempty target survives a failed rename.
    if (code != ENOENT && code != EINVAL && code != ENOSYS && code != EOPNOTSUPP)
        return errorAt(error, target, code);
    if (::rename(staged.constData(), target.constData()) == 0)
        return true;
    return errorAt(error, target, errno);
}

bool withinDirectory(const QByteArray &path, const QByteArray &ancestor)
{
    return path == ancestor || ancestor == QByteArrayLiteral("/")
        || path.startsWith(ancestor + '/');
}
