#pragma once

#include "filestat.h"

#include <QByteArray>
#include <QString>

// Effective-permission checks used by bulk rename and the directory listing.
//
// The kernel answers the questions: faccessat(AT_EACCESS) applies the effective
// uid/gid, supplementary groups and ACLs, fstatvfs reports a read-only mount,
// and FS_IOC_GETFLAGS reports an immutable inode through a descriptor opened
// for reading (an O_PATH descriptor cannot carry that ioctl). No mode-bit
// arithmetic is repeated here, so a directory that merely belongs to the user
// is never mistaken for one this process can modify.
struct AccessCheck {
    bool allowed = true;
    QString reason;
};

// Open a directory for descriptor-relative work. The returned descriptor owns
// the directory identity; callers compare its FileStat before every operation
// that must stay in the same directory.
int openDirectoryFd(const QByteArray &rawPath, FileStat *stat, int *error);

// W_OK|X_OK on the directory through the effective credentials, plus the
// mount's read-only flag and the directory's immutable attribute.
AccessCheck directoryModifiable(int directoryFd);

// Whether one immediate child may be renamed by this process. A sticky parent
// narrows the answer to the file owner, the directory owner or root. Symlinks
// are judged by their parent, because their targets are never followed. The
// immutable attribute is queried only for regular files and directories, so no
// device node or FIFO is opened to read its flags.
AccessCheck entryModifiable(int directoryFd, const char *name, const FileStat &entry,
                            const FileStat &directory);

// Operation-specific capabilities of one directory, answered by the kernel
// rather than by mode arithmetic. `create` is the litter a UI needs before it
// offers New Folder / New File / Paste into this directory; `readable` and
// `traversable` describe entering it. Each denied fact carries the kernel's
// reason, so a disabled action can explain itself instead of guessing.
struct DirectoryCapabilities {
    bool readable = true;
    QString readReason;
    bool traversable = true;
    QString traverseReason;
    bool creatable = true;
    QString createReason;
};

DirectoryCapabilities directoryCapabilities(int directoryFd);

// Whether one immediate child may be removed from its parent (rename, trash
// and delete share this requirement): the parent itself must accept a new
// entry, a sticky parent must not protect another owner's entry, and the
// entry must not be immutable. The entry's own write bit is irrelevant here,
// because unlink never opens the entry.
AccessCheck entryRemovable(int directoryFd, const char *name, const FileStat &entry,
                           const FileStat &directory);
