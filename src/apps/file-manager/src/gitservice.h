#pragma once

#include "cancel.h"

#include <QByteArray>
#include <QHash>
#include <QJsonObject>
#include <QString>
#include <QVector>

#include <QtGlobal>

#include <array>

// Detailed repository facts for a local folder whose direct child is a
// `.git` folder. The shape and JSON keys match the clipboard probe
// (src/services/clipboard/src/probe.h), and libgit2 reads the repository
// in-process: there is no git child process or shell.
struct GitInfo {
    QString branch;
    QString upstream;
    qint64 ahead = 0;
    qint64 behind = 0;
    bool gone = false;
    bool detached = false;
    qint64 staged = 0;
    qint64 unstaged = 0;
    QString oid;
    QString chash;
    QString csubject;
    QString cauthor;
    QString cemail;
    QString ctime;
    QString remote;
};

// Reads `path` as a repository without searching parent folders. Returns
// false when the folder is not an openable repository, or when the probe is
// cancelled or reaches its deadline.
bool probeGitRepository(const QByteArray &path, const CancelToken &cancel,
                        GitInfo *info);

QJsonObject gitInfoToJsonObject(const GitInfo &info);

// Per-entry working-tree status for git signs. The bits are deliberately
// independent of libgit2's own enum so the wire format survives a build
// without libgit2 and the three UI surfaces share one canonical order.
enum GitSignBit : quint16 {
    GitSignNone = 0,
    GitSignConflict = 1u << 0,
    GitSignDeleted = 1u << 1,
    GitSignModified = 1u << 2,
    GitSignRenamed = 1u << 3,
    GitSignAdded = 1u << 4,
    GitSignUntracked = 1u << 5,
};

// The status snapshot for one listed folder. Paths are raw bytes relative to
// the repository workdir so names that are not UTF-8 stay exact. `exact`
// holds changed paths; `aggregate` holds the union of every changed
// descendant for each ancestor folder inside the listed folder.
struct GitSideStatus {
    QHash<QByteArray, quint16> exact;
    QHash<QByteArray, quint16> aggregate;
    // Per-folder counts of changed entries in the canonical bit order
    // (Conflict, Deleted, Modified, Renamed, Added, Untracked).
    QHash<QByteArray, std::array<quint32, 6>> aggregateCounts;
};

// Whole-folder totals from every status entry under the listed folder,
// including deleted, hidden and filtered-out paths that have no visible row.
struct GitFolderSummary {
    quint32 staged = 0;
    quint32 unstaged = 0;
    quint32 untracked = 0;
    quint32 conflicts = 0;
    quint32 restorable = 0;
};

struct GitSignProbe {
    bool available = false;
    QByteArray workdir;
    QByteArray relPrefix;
    QHash<QByteArray, quint16> exact;
    QHash<QByteArray, quint16> aggregate;
    QHash<QByteArray, std::array<quint32, 6>> aggregateCounts;
    GitSideStatus staged;
    GitSideStatus unstaged;
    GitFolderSummary summary;
};

// Probes the repository containing `folder` with a libgit2 status list so a
// large dirty tree can be aborted on cancellation or deadline.
// Never fails a listing: a non-repository, timeout, cancellation or a build
// without libgit2 leaves the probe unavailable and every entry clean.
bool probeGitSigns(const QByteArray &folder, const CancelToken &cancel,
                   int deadlineMs, GitSignProbe *probe);

// Cheap repository membership check for listing/column visibility without
// scanning the worktree. Returns true only for a folder inside a worktree
// repository.
bool gitSignsRepoAvailable(const QByteArray &folder);

// Status bits for an entry at `relativePath` (raw bytes below the listed
// folder, '/' separated). Folders also carry the union of their descendants.
quint16 gitSignsForRelative(const GitSignProbe &probe,
                            const QByteArray &relativePath, bool isDir);
quint16 gitStagedForRelative(const GitSignProbe &probe,
                             const QByteArray &relativePath, bool isDir);
quint16 gitUnstagedForRelative(const GitSignProbe &probe,
                               const QByteArray &relativePath, bool isDir);

// Directories the directory watcher should observe so repository metadata
// changes (index, HEAD, branch refs) refresh live file-view signs: the
// repository's gitdir plus its loose `refs/heads` directories. Empty when
// `folder` is not inside a worktree repository or libgit2 is unavailable.
bool gitSignWatchDirs(const QByteArray &folder, QVector<QByteArray> *dirs);

// The compact comma-separated six-counter string carried as `gitCounts`:
// canonical bit order, one count per category. Files count as one in each
// category they carry; folders count their changed descendants.
QString gitSignCountsText(const GitSignProbe &probe,
                          const QByteArray &relativePath, bool isDir,
                          quint16 bits);
QString gitStagedCountsText(const GitSignProbe &probe,
                            const QByteArray &relativePath, bool isDir,
                            quint16 bits);
QString gitUnstagedCountsText(const GitSignProbe &probe,
                              const QByteArray &relativePath, bool isDir,
                              quint16 bits);

// One Git write action over the raw paths selected in `folder`. The selected
// paths must be inside the folder; escaped literal pathspecs preserve names
// with glob characters. Failures carry a stable protocol code and a message
// for the shared notice stack.
struct GitActionResult {
    bool ok = false;
    QString code;
    QString message;
};

GitActionResult gitStagePaths(const QByteArray &folder,
                              const QVector<QByteArray> &paths);
GitActionResult gitUnstagePaths(const QByteArray &folder,
                                const QVector<QByteArray> &paths);
GitActionResult gitDiscardPaths(const QByteArray &folder,
                                const QVector<QByteArray> &paths);
GitActionResult gitRestorePaths(const QByteArray &folder,
                                const QVector<QByteArray> &paths);
GitActionResult gitStageAll(const QByteArray &folder);
GitActionResult gitUnstageAll(const QByteArray &folder);
GitActionResult gitDiscardAll(const QByteArray &folder);
GitActionResult gitRestoreAll(const QByteArray &folder);
