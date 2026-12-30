#pragma once

#include <QByteArray>
#include <QString>
#include <QMimeType>
#include <cstdint>

class QMimeDatabase;
struct FileStat;

// Everything the window needs to draw one row, produced from one statx(2)
// call plus (for symlinks) readlinkat and a follow-up stat. The previous
// implementation built a QFileInfo and asked it for isDir, size, permissions,
// owner, group, birth time, readability, writability and executability; each
// of those could issue its own syscall, and permissions could read an ACL
// xattr. A listing paid that cost per entry.
struct EntryFacts {
    QString name;
    QString path;
    // Authoritative raw path bytes. The protocol carries them as pathKey; the
    // display strings above are never resolved back into an operation.
    QByteArray pathBytes;
    QString mime;
    QString kind;
    QString typeLabel;
    QString permissions;
    QString octal;
    QString owner;
    QString group;
    QString target;

    quint64 size = 0;     // bytes; zero for folders
    qint64 modified = 0;  // milliseconds since the epoch
    qint64 created = 0;
    qint64 accessed = 0;
    quint64 inode = 0;
    quint64 links = 0;
    quint32 uid = 0;
    quint32 gid = 0;
    quint32 mode = 0;     // permission bits only (07777)
    bool isDir = false;
    bool isRegular = false;
    bool isSymlink = false;
    bool broken = false;
    bool hidden = false;
    bool readable = false;
    bool writable = false;
    bool executable = false;
    // True for a folder whose direct child is a `.git` folder (one level
    // deep, never a parent repository). The window paints file-folder-git
    // and Properties reads the repository details.
    bool isGitRepo = false;
    // Working-tree git signs for a local entry inside a repository: the
    // GitSignBit mask from gitservice.h (0 for clean, remote, admin, trash or
    // a build without libgit2). Folders carry the union of their descendants.
    quint16 gitStatus = 0;
    // Combined status split into staged (HEAD->index) and unstaged
    // (index->worktree) masks using the same GitSignBit categories.
    quint16 gitStaged = 0;
    quint16 gitUnstaged = 0;
    // Six comma-separated changed-entry counts in the same category order as
    // GitSignBit (Conflict, Deleted, Modified, Renamed, Added, Untracked).
    // Empty when gitStatus is zero.
    QString gitCounts;
    QString gitStagedCounts;
    QString gitUnstagedCounts;
    // True for an existing folder with no entries at all. Tree mode disables
    // its disclosure chevron up front instead of making the user expand it
    // and discover an empty branch.
    bool isEmpty = false;
    // Whether this process's credentials can change the mode bits (chmod is
    // owner-or-root, not file-write). The window disables the Properties
    // checkbox when false instead of offering a write the backend must refuse.
    bool executableEditable = false;
};

// The mime database and the passwd/group lookups are process-wide services
// with thread-local caches: QMimeDatabase is not documented as thread-safe,
// and passwd entries are small and stable.
QMimeDatabase &mimeDatabase();
QString userName(quint32 id);
QString groupName(quint32 id);

// Media classification. `inherit` is intentionally not used here: it takes a
// concrete mime type, so inherits("image/") is always false. Prefix matching
// is what the protocol means.
QString kindOfName(bool isDir, const QString &fileName, const QMimeType &mime);
QString typeLabelOfName(bool isDir, const QString &fileName, const QMimeType &mime);
QString permissionsFromMode(quint32 mode, bool isDir = false, bool isSymlink = false);

// True when any segment of a path relative to the walk root is a dotfile.
// A search result inside a hidden folder is itself hidden even when its own
// name is plain, so the window's local dotfile filter can drop the subtree.
bool hiddenPath(const QString &relative);

// Build facts for raw `name` inside `parentFd`/`parentPath`. One statx(2) for
// the entry, plus readlinkat and one follow-stat when it is a symlink. The
// caller opts into bounded header inspection for executable regular files.
bool describeAt(int parentFd, const QByteArray &parentPath, const QByteArray &name,
                EntryFacts *facts, int *error, bool inspectExecutable = false);

// Build facts for an absolute raw path. Used by stat, create, rename and trash
// replies, where the single extra path resolution is irrelevant. This one
// entry may be inspected for ELF/shebang classification.
bool describePath(const QByteArray &path, EntryFacts *facts, int *error);

// Describe a private output with the public name and a synthetic row path.
// An empty source means fd addresses the file itself.
void describeStaged(int fd, const QByteArray &source, const QString &name,
                    const QString &path, const FileStat &stat, EntryFacts *facts);

// Append one entry as compact JSON. `appendEntryBody` omits the surrounding
// braces so stat can add its extra fields without reparsing.
void appendJsonString(QByteArray &out, const QString &text);
void appendEntryBody(QByteArray &out, const EntryFacts &facts);
void appendEntry(QByteArray &out, const EntryFacts &facts);
