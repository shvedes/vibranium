#pragma once

#include "cancel.h"

#include <QByteArray>
#include <QByteArrayView>
#include <QString>
#include <QVector>
#include <dirent.h>
#include <functional>

// A directory held open for both enumeration and child-relative syscalls.
// readdir gives the names and, on every Linux filesystem, the d_type; keeping
// the descriptor lets statat/openat/unlinkat address children without
// re-resolving the parent path for every entry.
//
// Names are raw directory bytes. They are never decoded into QString before
// an operation: a listing that decoded invalid UTF-8 would lose the ability
// to address the entry it just found.
class Directory {
public:
    Directory() = default;
    ~Directory();
    Directory(Directory &&other) noexcept;
    Directory &operator=(Directory &&other) noexcept;
    Directory(const Directory &) = delete;
    Directory &operator=(const Directory &) = delete;

    static Directory open(const QByteArray &path, int *error);
    static Directory openAt(int parentFd, const QByteArray &name, int *error, bool follow = true);

    bool isOpen() const { return _stream != nullptr; }
    int fd() const { return _fd; }
    int error() const { return _error; }

    // False at end of directory or on error. A name that is not valid UTF-8
    // still enumerates; only its display text is lossy.
    bool next(QByteArray *name, unsigned char *type);
    // The view borrows the readdir buffer until the next read or rewind.
    bool nextView(QByteArrayView *name, unsigned char *type);
    void rewind();

private:
    DIR *_stream = nullptr;
    int _fd = -1;
    int _error = 0;
};

struct DirEntry {
    QByteArray name;
    unsigned char type = DT_UNKNOWN;
};

// Keep the `limit` smallest names (case-insensitive, bytewise tiebreak), then
// return them in name order with directories first. The stream is consumed.
QVector<DirEntry> sortedEntries(Directory &directory, bool showHidden, qsizetype limit,
                                const CancelToken &cancel, bool *truncated, int *error);

struct DirectoryPage {
    QVector<DirEntry> entries;
    bool hasMore = false;
    bool cursorMissing = false;
    bool overScanLimit = false;
};

// Select the next folders-first page plus a lookahead using O(pageSize)
// storage. An over-limit directory needs the full name-cap selection so
// the same set of entries survives truncation regardless of the cursor.
DirectoryPage selectDirectoryPage(Directory &directory, bool showHidden,
                                  const QByteArray &cursor, qsizetype pageSize,
                                  qsizetype scanLimit, const CancelToken &cancel);

// Read a directory in filesystem order, keeping at most `limit` names. Search
// sorts its result in the window, so paying for a sort in every visited folder
// buys nothing: this is the same stream without the heap or the final sort.
QVector<DirEntry> readEntries(Directory &directory, bool showHidden, qsizetype limit,
                              const CancelToken &cancel, bool *truncated, int *error);

struct TreeTotals {
    qint64 bytes = 0;
    qint64 files = 0;
    qint64 folders = 0;
    qint64 visited = 0;
    bool truncated = false;
};

// One traversal engine for usage, copy planning and trash sizing. It classifies
// children from d_type and only stats regular files, where the size matters.
// `maxVisits` <= 0 means unlimited; `includeRoot` counts the root itself.
TreeTotals measureTree(const QByteArray &path, const CancelToken &cancel,
                       qint64 maxVisits = 0, int maxDepth = 64, bool includeRoot = true,
                       const std::function<void()> &progress = {});

using RemovedCallback = std::function<void(const QByteArray &)>;

// Recursive unlink/rmdir. Children are removed relative to their parent
// descriptor; symlinks are unlinked, never followed.
bool removeTree(const QByteArray &path, QString *error, const RemovedCallback &removed = {},
                const CancelToken *cancel = nullptr);

struct CopyState {
    qint64 done = 0;
    qint64 total = 0;
    qint64 filesDone = 0;
    qint64 filesTotal = 0;
    qint64 foldersDone = 0;
    qint64 foldersTotal = 0;
    const CancelToken &cancel;
    std::function<void(const QByteArray &)> progress;
    QByteArray buffer;

    explicit CopyState(const CancelToken &token) : cancel(token) {}
    void report(const QByteArray &path) const
    {
        if (progress)
            progress(path);
    }
};

// Copy a tree into a new target. On failure the partial target is removed.
// Existing names are never replaced.
bool copyTree(const QByteArray &source, const QByteArray &target, CopyState &state,
              QString *error);

enum class RenameResult { Moved, CrossDevice, Failed };
RenameResult renameNoReplace(const QByteArray &source, const QByteArray &target, QString *error);
bool publishReplacement(const QByteArray &staged, const QByteArray &target, QString *error);
bool withinDirectory(const QByteArray &path, const QByteArray &ancestor);
