#pragma once

#include <QByteArray>
#include <QString>
#include <cstdint>
#include <sys/stat.h>
#include <sys/types.h>

// The metadata a listing, a stat response or a traversal needs, captured in
// one Linux statx call. statx returns the file type, mode, uid/gid, size,
// timestamps and birth time together, which removes the sequence of lstat,
// statx, access and xattr syscalls that QFileInfo performs per entry.
struct FileStat {
    bool operator==(const FileStat &) const = default;
    quint32 mode = 0; // stx_mode, including the file type bits
    quint32 uid = 0;
    quint32 gid = 0;
    quint64 size = 0;
    // Device identity paired with `inode`. Bulk rename revalidates a source
    // against both, because an inode number alone can repeat across devices.
    quint64 device = 0;
    quint64 inode = 0;
    quint64 links = 0;
    qint64 modifiedMs = 0;
    qint64 accessedMs = 0;
    qint64 createdMs = 0;
    bool hasCreated = false;

    bool isDir() const { return (mode & S_IFMT) == S_IFDIR; }
    bool isSymlink() const { return (mode & S_IFMT) == S_IFLNK; }
    bool isRegular() const { return (mode & S_IFMT) == S_IFREG; }
    bool isCharDevice() const { return (mode & S_IFMT) == S_IFCHR; }
    bool isBlockDevice() const { return (mode & S_IFMT) == S_IFBLK; }
};

// Stat `name` relative to an open directory descriptor. `name` is raw
// directory bytes, avoiding the allocate-encode-resolve round trip of a full
// path for every child of a large folder.
bool statAt(int directoryFd, const char *name, bool follow, FileStat *out, int *error);
bool statFd(int fd, FileStat *out, int *error);

// Stat an absolute path. `follow` decides whether a final symlink is resolved.
// The path is raw bytes; a decoded display string is never resolved back.
bool statPath(const QByteArray &path, bool follow, FileStat *out, int *error);

// Read a symlink target relative to an open directory. Returns the decoded
// target for display, or an empty string with `error` set.
QString readLinkAt(int directoryFd, const char *name, int *error);

// Raw target bytes, for copying a link without re-encoding its value.
QByteArray readLinkAtRaw(int directoryFd, const char *name, int *error);
